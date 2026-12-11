#!/usr/bin/env bash
# Resolver cache contract checks: see tests/resolver-cache-contract.md.
#
#   nix develop -c bash tests/resolver-cache-contract.sh C1
#   nix develop -c bash tests/resolver-cache-contract.sh C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11
#
# Each scenario drives a temporary downstream native client against an in-process fake upstream and an injected
# clock, and reads the single record the client prints. The fixture builds `tcpClient` first so Lake refreshes
# the native link response the driver links against.
#
# A failure before a scenario's own assertion — the build, the driver link, an absent or repeated record, a
# malformed field, or a non-numeric reading — is a setup error with exit 2. A scenario's own Then that does not
# hold exits 1. The two are never confused.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-300}"
DRIVER=""
RECORD_LINE=""
failures=0

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }

# bounded <command...> — run the invocation under the watchdog.
bounded() {
  timeout "$WATCHDOG" "$@"
}

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/resolver-cache.XXXXXX")"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or
# from the tail of a longer one.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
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

# is_nat <value> — true for a nonempty decimal reading.
is_nat() {
  case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# bound_nat_field <variable> <key> <record> <what> — bind the record's single numeric `key` value, or report a
# setup error naming <what>. It writes through `printf -v` rather than stdout so that a setup error here exits
# this shell instead of a command-substitution subshell.
bound_nat_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  is_nat "$val" ||
    setup_error "$what's $key is not a numeric reading" "record: [$rec]" "$key=$val"
  printf -v "$var" '%s' "$val"
}

# bound_field <variable> <key> <record> <what> — bind the record's single nonempty `key` value.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# --- the downstream native client the scenarios drive ————————————————————————————————————————————————————————

# driver_source <path> — write the temporary Lean driver. It imports the public `LeanIn` toolkit and the
# `LeanIn.Net` umbrella, drives the cache through `ResolverCache.Cache.resolver`, and prints one parsed record
# per scenario.
driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net

open LeanIn

private abbrev CacheE (α : Type) := LeanIn.Task.EAsync LeanIn.Runtime.Io.ResolveFailure α

private def cacheIO {α : Type} (act : IO α) : CacheE α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : CacheE α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩

private def resolveJoin {α : Type} (j : LeanIn.Task.Join α) (v : α) : CacheE Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve j push v))

private def capture {α : Type} (a : CacheE α) : CacheE (Except LeanIn.Runtime.Io.ResolveFailure α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def spawnE {α : Type} (a : CacheE α) :
    CacheE (LeanIn.Task.Task (Except LeanIn.Runtime.Io.ResolveFailure α)) :=
  LeanIn.Task.MonadAsync.spawn a

private def awaitE {α : Type} (h : LeanIn.Task.Task (Except LeanIn.Runtime.Io.ResolveFailure α)) :
    CacheE α :=
  LeanIn.Task.MonadAwait.await h

private def cancelE {α : Type} (h : LeanIn.Task.Task α) (v : α) : CacheE Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel h push v))

private def resolvedV4 (port : UInt16) (label : String) : LeanIn.Net.Resolved :=
  { LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback port) with source? := some label }

private def resolvedV6 (port : UInt16) (label : String) : LeanIn.Net.Resolved :=
  { LeanIn.Net.Resolved.ofAddress
      (.v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 0 0 1, port⟩) with source? := some label }

private def withTtl (r : LeanIn.Net.Resolved) (ttl : Nat) : LeanIn.Net.Resolved :=
  { r with ttl? := some (Std.Time.Millisecond.Offset.ofNat ttl) }

private def addrText (r : LeanIn.Net.Resolved) : String :=
  let family := if r.family == Std.Net.AddressFamily.ipv4 then "v4" else "v6"
  let port := match r.address with
    | .v4 a => a.port
    | .v6 a => a.port
  s!"{family}/{r.source?.getD "-"}/{port}"

private def arrayText (rs : Array LeanIn.Net.Resolved) : String :=
  String.intercalate "," (rs.toList.map addrText)

private def ttlText (r : LeanIn.Net.Resolved) : String :=
  match r.ttl? with
  | some ttl => toString ttl.toInt.toNat
  | none => "-"

private def failureText : LeanIn.Runtime.Io.ResolveFailure → String
  | .failed _ => "failed"
  | .local _ => "local"

private def resultText (r : Except LeanIn.Runtime.Io.ResolveFailure
    (Array LeanIn.Net.Resolved)) : String :=
  match r with
  | .ok rs => if rs.isEmpty then "empty" else arrayText rs
  | .error e => s!"err:{failureText e}"

private def ttlArrayText (r : Except LeanIn.Runtime.Io.ResolveFailure
    (Array LeanIn.Net.Resolved)) : String :=
  match r with
  | .ok rs => if rs.isEmpty then "empty" else String.intercalate "," (rs.toList.map ttlText)
  | .error e => s!"err:{failureText e}"

private def cacheConfig (ttl negativeTtl maxEntries : Nat) :
    LeanIn.Net.ResolverCache.Config :=
  { ttl := Std.Time.Millisecond.Offset.ofNat ttl
    negativeTtl := Std.Time.Millisecond.Offset.ofNat negativeTtl
    maxEntries := maxEntries }

private def hookedClock (instant : IO.Ref Nat) : IO LeanIn.Runtime.Clock := do
  let live ← LeanIn.Runtime.Clock.live <$> LeanIn.Runtime.Hooks.new
  return { live with now := do return (← instant.get) * 1000000 }

private def mkResolver (f : String → Nat → CacheE (Array LeanIn.Net.Resolved)) :
    LeanIn.Net.Resolver :=
  { resolve := f }

private def bump (calls : IO.Ref Nat) : CacheE Nat :=
  cacheIO (calls.modifyGet fun n => (n + 1, n + 1))

private def ask (cache : LeanIn.Net.ResolverCache.Cache) (name : String) (port : Nat) :
    CacheE (Array LeanIn.Net.Resolved) :=
  (LeanIn.Net.ResolverCache.Cache.resolver cache).resolve name port

private def runC1 : CacheE Unit := do
  let instant ← cacheIO (IO.mkRef 0)
  let clock ← cacheIO (hookedClock instant)
  let calls ← cacheIO (IO.mkRef 0)
  let fake := mkResolver fun _ port => do
    let n ← bump calls
    let isFirst := n == 1
    pure #[resolvedV6 port.toUInt16 (if isFirst then "a" else "e"),
      resolvedV4 port.toUInt16 (if isFirst then "b" else "f"),
      resolvedV6 port.toUInt16 (if isFirst then "c" else "g"),
      resolvedV4 port.toUInt16 (if isFirst then "d" else "h")]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake
    { cacheConfig 1000 60000 8 with clock := some clock })
  let first ← capture (ask cache "mixed.example" 7001)
  let n1 ← cacheIO calls.get
  cacheIO (instant.set 200)
  let mid ← capture (ask cache "mixed.example" 7002)
  let n2 ← cacheIO calls.get
  cacheIO (instant.set 1000)
  let after ← capture (ask cache "mixed.example" 7003)
  let n3 ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c1|firstCalls={n1}|midCalls={n2}|afterCalls={n3}|first={resultText first}|firstTtl={ttlArrayText first}|mid={resultText mid}|midTtl={ttlArrayText mid}|after={resultText after}|afterTtl={ttlArrayText after}")

private def runC2 : CacheE Unit := do
  let instant ← cacheIO (IO.mkRef 0)
  let clock ← cacheIO (hookedClock instant)
  let calls ← cacheIO (IO.mkRef 0)
  let fake := mkResolver fun _ port => do
    let n ← bump calls
    let isFirst := n == 1
    pure #[withTtl (resolvedV4 port.toUInt16 (if isFirst then "a" else "e")) 1000,
      withTtl (resolvedV4 port.toUInt16 (if isFirst then "b" else "f")) 1200,
      withTtl (resolvedV4 port.toUInt16 (if isFirst then "c" else "g")) 1400,
      withTtl (resolvedV4 port.toUInt16 (if isFirst then "d" else "h")) 1600]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake
    { cacheConfig 60000 60000 8 with clock := some clock })
  let first ← capture (ask cache "ttl.example" 7001)
  let n1 ← cacheIO calls.get
  cacheIO (instant.set 201)
  let mid ← capture (ask cache "ttl.example" 7001)
  let n2 ← cacheIO calls.get
  cacheIO (instant.set 1000)
  let after ← capture (ask cache "ttl.example" 7001)
  let n3 ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c2|firstCalls={n1}|midCalls={n2}|afterCalls={n3}|first={resultText first}|firstTtl={ttlArrayText first}|mid={resultText mid}|midTtl={ttlArrayText mid}|after={resultText after}|afterTtl={ttlArrayText after}")

private def runC3 : CacheE Unit := do
  let calls ← cacheIO (IO.mkRef 0)
  let started ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gate ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let entered ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let fake := mkResolver fun _ port => do
    let n ← bump calls
    if n == 1 then
      resolveJoin started ()
      let _ ← awaitJoin gate
      pure #[withTtl (resolvedV4 port.toUInt16 "g1") 1200]
    else
      pure #[withTtl (resolvedV4 port.toUInt16 s!"g{n}") 1200]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake (cacheConfig 60000 60000 8))
  let ha ← spawnE (capture (ask cache "same.example" 7001))
  let _ ← awaitJoin started
  let hb ← spawnE (do
    resolveJoin entered ()
    capture (ask cache "same.example" 7002))
  let _ ← awaitJoin entered
  resolveJoin gate ()
  let a ← awaitE ha
  let b ← awaitE hb
  let n ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c3|calls={n}|a={resultText a}|b={resultText b}|aTtl={ttlArrayText a}|bTtl={ttlArrayText b}")

private def runC4 : CacheE Unit := do
  let instant ← cacheIO (IO.mkRef 0)
  let clock ← cacheIO (hookedClock instant)
  let calls ← cacheIO (IO.mkRef 0)
  let fake := mkResolver fun _ _ => do
    let _ ← bump calls
    throw (.failed "refused")
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake
    { cacheConfig 60000 1000 8 with clock := some clock })
  let first ← capture (ask cache "refused.example" 7001)
  let n1 ← cacheIO calls.get
  cacheIO (instant.set 500)
  let within ← capture (ask cache "refused.example" 7001)
  let n2 ← cacheIO calls.get
  cacheIO (instant.set 1000)
  let after ← capture (ask cache "refused.example" 7001)
  let n3 ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c4|firstCalls={n1}|withinCalls={n2}|afterCalls={n3}|first={resultText first}|within={resultText within}|after={resultText after}")

private def runC5 : CacheE Unit := do
  let instant ← cacheIO (IO.mkRef 0)
  let clock ← cacheIO (hookedClock instant)
  let calls ← cacheIO (IO.mkRef 0)
  let fake := mkResolver fun _ _ => do
    let _ ← bump calls
    pure (#[] : Array LeanIn.Net.Resolved)
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake
    { cacheConfig 60000 1000 8 with clock := some clock })
  let first ← capture (ask cache "empty.example" 7001)
  let n1 ← cacheIO calls.get
  cacheIO (instant.set 500)
  let within ← capture (ask cache "empty.example" 7001)
  let n2 ← cacheIO calls.get
  cacheIO (instant.set 1000)
  let after ← capture (ask cache "empty.example" 7001)
  let n3 ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c5|firstCalls={n1}|withinCalls={n2}|afterCalls={n3}|first={resultText first}|within={resultText within}|after={resultText after}")

private def runC6 : CacheE Unit := do
  let calls ← cacheIO (IO.mkRef 0)
  let fake := mkResolver fun _ _ => do
    let _ ← bump calls
    throw (.local "loop failed")
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake (cacheConfig 60000 60000 8))
  let first ← capture (ask cache "local.example" 7001)
  let second ← capture (ask cache "local.example" 7001)
  let n ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c6|calls={n}|first={resultText first}|second={resultText second}")

private def runC7 : CacheE Unit := do
  let seqCalls ← cacheIO (IO.mkRef 0)
  let seqFake := mkResolver fun _ port => do
    let _ ← bump seqCalls
    pure #[resolvedV4 port.toUInt16 "s"]
  let seqCache ← cacheIO (LeanIn.Net.ResolverCache.new seqFake
    { cacheConfig 60000 60000 1 with enabled := false })
  let seq1 ← capture (ask seqCache "seq.example" 7001)
  let seq2 ← capture (ask seqCache "seq.example" 7001)
  let sn ← cacheIO seqCalls.get
  let conCalls ← cacheIO (IO.mkRef 0)
  let started ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gate ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let entered ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let conFake := mkResolver fun _ port => do
    let n ← bump conCalls
    if n == 1 then
      resolveJoin started ()
      let _ ← awaitJoin gate
      pure #[resolvedV4 port.toUInt16 "g1"]
    else
      pure #[resolvedV4 port.toUInt16 s!"g{n}"]
  let conCache ← cacheIO (LeanIn.Net.ResolverCache.new conFake
    { cacheConfig 60000 60000 1 with enabled := false })
  let ha ← spawnE (capture (ask conCache "con.example" 7001))
  let _ ← awaitJoin started
  let hb ← spawnE (do
    resolveJoin entered ()
    capture (ask conCache "con.example" 7001))
  let _ ← awaitJoin entered
  resolveJoin gate ()
  let ca ← awaitE ha
  let cb ← awaitE hb
  let cn ← cacheIO conCalls.get
  cacheIO (IO.println s!"cache|c7|seqCalls={sn}|conCalls={cn}|seq1={resultText seq1}|seq2={resultText seq2}|conA={resultText ca}|conB={resultText cb}")

private def runC8 : CacheE Unit := do
  let instant ← cacheIO (IO.mkRef 0)
  let clock ← cacheIO (hookedClock instant)
  let calls ← cacheIO (IO.mkRef 0)
  let started ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gate ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let fake := mkResolver fun name port => do
    let n ← bump calls
    if name == "alpha" && n == 1 then
      resolveJoin started ()
      let _ ← awaitJoin gate
      pure #[resolvedV4 port.toUInt16 "alpha"]
    else if name == "alpha" then
      pure #[resolvedV4 port.toUInt16 "alpha"]
    else
      pure #[resolvedV4 port.toUInt16 "beta"]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake
    { cacheConfig 60000 60000 1 with clock := some clock })
  let ha ← spawnE (capture (ask cache "alpha" 7001))
  let _ ← awaitJoin started
  let beta ← capture (ask cache "beta" 7002)
  let betaWarm ← capture (ask cache "beta" 7003)
  resolveJoin gate ()
  let alpha ← awaitE ha
  let n ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c8|calls={n}|alpha={resultText alpha}|beta={resultText beta}|betaWarm={resultText betaWarm}")

private def runC9 : CacheE Unit := do
  let calls ← cacheIO (IO.mkRef 0)
  let purgeCalls ← cacheIO (IO.mkRef 0)
  let started ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gate ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let entered ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let fake := mkResolver fun name port => do
    let n ← bump calls
    if name == "seed-pos.example" then
      pure #[resolvedV4 port.toUInt16 s!"p{n}"]
    else if name == "seed-neg.example" then
      throw (.failed s!"refused{n}")
    else
      let pn ← cacheIO (purgeCalls.modifyGet fun k => (k + 1, k + 1))
      if pn == 1 then
        resolveJoin started ()
        let _ ← awaitJoin gate
        pure #[resolvedV4 port.toUInt16 s!"g{n}"]
      else
        pure #[resolvedV4 port.toUInt16 s!"g{n}"]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake (cacheConfig 60000 60000 8))
  let seedPosFirst ← capture (ask cache "seed-pos.example" 7001)
  let seedPosFirstCalls ← cacheIO calls.get
  let seedPosWarm ← capture (ask cache "seed-pos.example" 7002)
  let seedPosWarmCalls ← cacheIO calls.get
  let seedNegFirst ← capture (ask cache "seed-neg.example" 7001)
  let seedNegFirstCalls ← cacheIO calls.get
  let seedNegWarm ← capture (ask cache "seed-neg.example" 7002)
  let seedNegWarmCalls ← cacheIO calls.get
  let ha ← spawnE (capture (ask cache "purge.example" 7001))
  let _ ← awaitJoin started
  cacheIO (LeanIn.Net.ResolverCache.Cache.purge cache)
  let hb ← spawnE (do
    resolveJoin entered ()
    capture (ask cache "purge.example" 7002))
  let _ ← awaitJoin entered
  resolveJoin gate ()
  let a ← awaitE ha
  let b ← awaitE hb
  let inFlight ← cacheIO calls.get
  let c ← capture (ask cache "purge.example" 7100)
  let afterPurge ← cacheIO calls.get
  let d ← capture (ask cache "purge.example" 7100)
  let final ← cacheIO calls.get
  let posAfterPurge ← capture (ask cache "seed-pos.example" 7103)
  let posAfterPurgeCalls ← cacheIO calls.get
  let posAfterWarm ← capture (ask cache "seed-pos.example" 7104)
  let posAfterWarmCalls ← cacheIO calls.get
  let negAfterPurge ← capture (ask cache "seed-neg.example" 7101)
  let negAfterPurgeCalls ← cacheIO calls.get
  let negAfterWarm ← capture (ask cache "seed-neg.example" 7102)
  let negAfterWarmCalls ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c9|seedPosFirstCalls={seedPosFirstCalls}|seedPosFirst={resultText seedPosFirst}|seedPosWarmCalls={seedPosWarmCalls}|seedPosWarm={resultText seedPosWarm}|seedNegFirstCalls={seedNegFirstCalls}|seedNegFirst={resultText seedNegFirst}|seedNegWarmCalls={seedNegWarmCalls}|seedNegWarm={resultText seedNegWarm}|inFlightCalls={inFlight}|a={resultText a}|b={resultText b}|afterPurgeCalls={afterPurge}|c={resultText c}|finalCalls={final}|d={resultText d}|posAfterPurgeCalls={posAfterPurgeCalls}|posAfterPurge={resultText posAfterPurge}|posAfterWarmCalls={posAfterWarmCalls}|posAfterWarm={resultText posAfterWarm}|negAfterPurgeCalls={negAfterPurgeCalls}|negAfterPurge={resultText negAfterPurge}|negAfterWarmCalls={negAfterWarmCalls}|negAfterWarm={resultText negAfterWarm}")

private def cancelValue : Except LeanIn.Runtime.Io.ResolveFailure
    (Except LeanIn.Runtime.Io.ResolveFailure (Array LeanIn.Net.Resolved)) :=
  .ok (.error (.local "cancelled"))

private def runC10 : CacheE Unit := do
  let calls ← cacheIO (IO.mkRef 0)
  let started ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gate ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let entered ← cacheIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let fake := mkResolver fun _ port => do
    let n ← bump calls
    if n == 1 then
      resolveJoin started ()
      let _ ← awaitJoin gate
      pure #[resolvedV4 port.toUInt16 "g1"]
    else
      pure #[resolvedV4 port.toUInt16 s!"g{n}"]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake (cacheConfig 60000 60000 8))
  let ha ← spawnE (capture (ask cache "detach.example" 7001))
  let _ ← awaitJoin started
  let hb ← spawnE (do
    resolveJoin entered ()
    capture (ask cache "detach.example" 7002))
  let _ ← awaitJoin entered
  cancelE ha cancelValue
  let a ← awaitE ha
  resolveJoin gate ()
  let b ← awaitE hb
  let n ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c10|calls={n}|a={resultText a}|b={resultText b}")

private def runC11 : CacheE Unit := do
  let instant ← cacheIO (IO.mkRef 0)
  let clock ← cacheIO (hookedClock instant)
  let calls ← cacheIO (IO.mkRef 0)
  let fake := mkResolver fun name port => do
    let n ← bump calls
    let label := if name == "alpha" then s!"a{n}" else s!"b{n}"
    pure #[resolvedV4 port.toUInt16 label]
  let cache ← cacheIO (LeanIn.Net.ResolverCache.new fake
    { cacheConfig 60000 60000 1 with clock := some clock })
  let alphaFirst ← capture (ask cache "alpha" 7001)
  let afterAlpha ← cacheIO calls.get
  let warm ← capture (ask cache "alpha" 7001)
  let afterWarm ← cacheIO calls.get
  let beta ← capture (ask cache "beta" 7002)
  let afterBeta ← cacheIO calls.get
  let alphaFinal ← capture (ask cache "alpha" 7001)
  let final ← cacheIO calls.get
  cacheIO (IO.println s!"cache|c11|afterAlpha={afterAlpha}|afterWarm={afterWarm}|afterBeta={afterBeta}|final={final}|alphaFirst={resultText alphaFirst}|warm={resultText warm}|beta={resultText beta}|alphaFinal={resultText alphaFinal}")

private def runScenario (prog : CacheE Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"cache|driver-error={failureText err}"
      return 1

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["c1"] => runScenario runC1
  | ["c2"] => runScenario runC2
  | ["c3"] => runScenario runC3
  | ["c4"] => runScenario runC4
  | ["c5"] => runScenario runC5
  | ["c6"] => runScenario runC6
  | ["c7"] => runScenario runC7
  | ["c8"] => runScenario runC8
  | ["c9"] => runScenario runC9
  | ["c10"] => runScenario runC10
  | ["c11"] => runScenario runC11
  | _ =>
      IO.eprintln "resolver-cache-contract driver: expected c1 to c11"
      return 2
LEAN
}

# build_driver — refresh the native link response, compile the temporary driver to C, and link it against the
# response with the executable's main object removed and the resolver objects added if the response omits them.
build_driver() {
  local link="$tmp/link.rsp" obj

  bounded lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "lake build tcpClient failed" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"

  driver_source "$tmp/ResolverCacheContract.lean"
  bounded lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/ResolverCacheContract.c" <"$tmp/ResolverCacheContract.lean" \
    >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary driver did not compile" "$(tail -n 20 "$tmp/lean.log")"
  [ -s "$tmp/ResolverCacheContract.c" ] || setup_error "the temporary driver produced no C output"

  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$link" ||
    setup_error "could not read the link response file: $RSP"
  for name in Resolver ResolverCache; do
    if ! grep -q "LeanIn/Net/$name\\.c\\.o\\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/Net/$name.c.o.export"
      [ -f "$obj" ] || setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  bounded lake env leanc -o "$tmp/cacheDriver" "$tmp/ResolverCacheContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary driver did not link" "$(tail -n 20 "$tmp/link.log")"
  [ -x "$tmp/cacheDriver" ] || setup_error "the temporary driver was not produced"
  DRIVER="$tmp/cacheDriver"
}

# run_driver <scenario> — run one driver scenario and bind its single record line to RECORD_LINE.
run_driver() {
  local scenario="$1" output status lines
  RECORD_LINE=""
  output="$(bounded "$DRIVER" "$scenario" 2>&1)"
  status=$?
  [ "$status" -eq 124 ] &&
    setup_error "$scenario: the driver did not finish within ${WATCHDOG}s" \
      "output: [$output]" \
      "the invocation was bounded, not budgeted; nothing is asserted either way"
  [ "$status" -eq 0 ] ||
    setup_error "$scenario: the driver exited $status" "output: [$output]"
  lines="$(grep -c "^cache|$scenario|" <<<"$output" || true)"
  [ "$lines" -eq 1 ] ||
    setup_error "$scenario: the driver's record is missing or repeated" \
      "expected exactly one cache|$scenario| record, saw ${lines:-0}" \
      "exit status: $status (context only)" "output: [$output]"
  printf -v RECORD_LINE '%s' "$(grep "^cache|$scenario|" <<<"$output")"
}

# --- C1 — a warm answer is reused, keeps the resolver's order, is retargeted, and expires ——————————————————————

check_c1() {
  local line body first_calls mid_calls after_calls first first_ttl mid mid_ttl after after_ttl
  local expected_first expected_mid expected_after expected_ttl bad=0

  run_driver c1
  line="$RECORD_LINE"
  body="${line#cache|c1|}"
  record_is "$body" firstCalls midCalls afterCalls first firstTtl mid midTtl after afterTtl ||
    setup_error "C1: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field first_calls firstCalls "$body" "C1 record"
  bound_nat_field mid_calls midCalls "$body" "C1 record"
  bound_nat_field after_calls afterCalls "$body" "C1 record"
  bound_field first first "$body" "C1 record"
  bound_field first_ttl firstTtl "$body" "C1 record"
  bound_field mid mid "$body" "C1 record"
  bound_field mid_ttl midTtl "$body" "C1 record"
  bound_field after after "$body" "C1 record"
  bound_field after_ttl afterTtl "$body" "C1 record"

  expected_first="v6/a/7001,v4/b/7001,v6/c/7001,v4/d/7001"
  expected_mid="v6/cache/7002,v4/cache/7002,v6/cache/7002,v4/cache/7002"
  expected_after="v6/e/7003,v4/f/7003,v6/g/7003,v4/h/7003"
  expected_ttl="-,-,-,-"

  [ "$first_calls" -eq 1 ] || { note "  firstCalls=$first_calls, expected the first lookup to miss"; bad=1; }
  [ "$mid_calls" -eq 1 ] ||
    { note "  midCalls=$mid_calls, expected one upstream call in total for a hit inside the fallback lifetime"; bad=1; }
  [ "$after_calls" -eq 2 ] ||
    { note "  afterCalls=$after_calls, expected the fallback lifetime boundary at 1000 ms to miss and refill"; bad=1; }
  [ "$first" = "$expected_first" ] ||
    { note "  first=$first"; note "  expected the upstream labels at the first port: $expected_first"; bad=1; }
  [ "$first_ttl" = "$expected_ttl" ] ||
    { note "  firstTtl=$first_ttl"; note "  expected the upstream's absent lifetime on the miss: $expected_ttl"; bad=1; }
  [ "$mid" = "$expected_mid" ] ||
    { note "  mid=$mid"; note "  expected the hit tagged as cache, retargeted to 7002: $expected_mid"; bad=1; }
  [ "$mid_ttl" = "800,800,800,800" ] ||
    { note "  midTtl=$mid_ttl"; note "  expected the configured lifetime's remainder at the injected instant: 800,800,800,800"; bad=1; }
  [ "$after" = "$expected_after" ] ||
    { note "  after=$after"; note "  expected the refilled upstream labels retargeted to 7003: $expected_after"; bad=1; }
  [ "$after_ttl" = "$expected_ttl" ] ||
    { note "  afterTtl=$after_ttl"; note "  expected the fresh upstream answer's absent lifetime: $expected_ttl"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C1|fail|$line"; return 1; fi
  note "C1|ok|$line"
}

# --- C2 — an answer is reused until its lifetime expires, then refilled ————————————————————————————————————————

check_c2() {
  local line body first_calls mid_calls after_calls first first_ttl mid mid_ttl after after_ttl bad=0

  run_driver c2
  line="$RECORD_LINE"
  body="${line#cache|c2|}"
  record_is "$body" firstCalls midCalls afterCalls first firstTtl mid midTtl after afterTtl ||
    setup_error "C2: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field first_calls firstCalls "$body" "C2 record"
  bound_nat_field mid_calls midCalls "$body" "C2 record"
  bound_nat_field after_calls afterCalls "$body" "C2 record"
  bound_field first first "$body" "C2 record"
  bound_field first_ttl firstTtl "$body" "C2 record"
  bound_field mid mid "$body" "C2 record"
  bound_field mid_ttl midTtl "$body" "C2 record"
  bound_field after after "$body" "C2 record"
  bound_field after_ttl afterTtl "$body" "C2 record"

  [ "$first_calls" -eq 1 ] || { note "  firstCalls=$first_calls, expected 1"; bad=1; }
  [ "$mid_calls" -eq 1 ] ||
    { note "  midCalls=$mid_calls, expected the resolver-supplied lifetimes to keep the answer at 201 ms"; bad=1; }
  [ "$after_calls" -eq 2 ] ||
    { note "  afterCalls=$after_calls, expected the earliest resolver-supplied lifetime to expire at 1000 ms"; bad=1; }
  [ "$first" = "v4/a/7001,v4/b/7001,v4/c/7001,v4/d/7001" ] ||
    { note "  first=$first, expected the upstream's first answer in its own order"; bad=1; }
  [ "$first_ttl" = "1000,1200,1400,1600" ] ||
    { note "  firstTtl=$first_ttl, expected each upstream-supplied lifetime preserved on the miss"; bad=1; }
  [ "$mid" = "v4/cache/7001,v4/cache/7001,v4/cache/7001,v4/cache/7001" ] ||
    { note "  mid=$mid, expected the retained answer tagged as cache at the caller's port"; bad=1; }
  [ "$mid_ttl" = "799,999,1199,1399" ] ||
    { note "  midTtl=$mid_ttl, expected each record's own remaining supplied lifetime at 201 ms"; bad=1; }
  [ "$after" = "v4/e/7001,v4/f/7001,v4/g/7001,v4/h/7001" ] ||
    { note "  after=$after, expected the refilled upstream answer in its own order"; bad=1; }
  [ "$after_ttl" = "1000,1200,1400,1600" ] ||
    { note "  afterTtl=$after_ttl, expected the refilled answer's own lifetimes"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C2|fail|$line"; return 1; fi
  note "C2|ok|$line"
}

# --- C3 — concurrent lookups of one name share a single upstream request ————————————————————————————————————————

check_c3() {
  local line body calls a b a_ttl b_ttl bad=0

  run_driver c3
  line="$RECORD_LINE"
  body="${line#cache|c3|}"
  record_is "$body" calls a b aTtl bTtl ||
    setup_error "C3: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field calls calls "$body" "C3 record"
  bound_field a a "$body" "C3 record"
  bound_field b b "$body" "C3 record"
  bound_field a_ttl aTtl "$body" "C3 record"
  bound_field b_ttl bTtl "$body" "C3 record"

  [ "$calls" -eq 1 ] ||
    { note "  calls=$calls, expected one upstream call shared by both callers"; bad=1; }
  [ "$a" = "v4/g1/7001" ] ||
    { note "  a=$a, expected the shared answer with the upstream source at the first port v4/g1/7001"; bad=1; }
  [ "$b" = "v4/g1/7002" ] ||
    { note "  b=$b, expected the shared answer with the upstream source retargeted to 7002"; bad=1; }
  [ "$a_ttl" = "1200" ] ||
    { note "  aTtl=$a_ttl, expected the upstream's own lifetime on the shared fill"; bad=1; }
  [ "$b_ttl" = "1200" ] ||
    { note "  bTtl=$b_ttl, expected the upstream's own lifetime on the shared fill"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C3|fail|$line"; return 1; fi
  note "C3|ok|$line"
}

# --- C4 — a refusing resolver is consulted once within the negative lifetime, then again ————————————————————————

check_c4() {
  local line body first_calls within_calls after_calls first within after bad=0

  run_driver c4
  line="$RECORD_LINE"
  body="${line#cache|c4|}"
  record_is "$body" firstCalls withinCalls afterCalls first within after ||
    setup_error "C4: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field first_calls firstCalls "$body" "C4 record"
  bound_nat_field within_calls withinCalls "$body" "C4 record"
  bound_nat_field after_calls afterCalls "$body" "C4 record"
  bound_field first first "$body" "C4 record"
  bound_field within within "$body" "C4 record"
  bound_field after after "$body" "C4 record"

  [ "$first_calls" -eq 1 ] || { note "  firstCalls=$first_calls, expected 1"; bad=1; }
  [ "$within_calls" -eq 1 ] || { note "  withinCalls=$within_calls, expected 1 inside the negative lifetime"; bad=1; }
  [ "$after_calls" -eq 2 ] || { note "  afterCalls=$after_calls, expected 2 at the negative lifetime boundary"; bad=1; }
  [ "$first" = "err:failed" ] || { note "  first=$first, expected the resolver's .failed as err:failed"; bad=1; }
  [ "$within" = "err:failed" ] || { note "  within=$within, expected the cached .failed as err:failed"; bad=1; }
  [ "$after" = "err:failed" ] || { note "  after=$after, expected the fresh .failed as err:failed"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C4|fail|$line"; return 1; fi
  note "C4|ok|$line"
}

# --- C5 — an empty success is a negative answer with the same negative lifetime —————————————————————————————————

check_c5() {
  local line body first_calls within_calls after_calls first within after bad=0

  run_driver c5
  line="$RECORD_LINE"
  body="${line#cache|c5|}"
  record_is "$body" firstCalls withinCalls afterCalls first within after ||
    setup_error "C5: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field first_calls firstCalls "$body" "C5 record"
  bound_nat_field within_calls withinCalls "$body" "C5 record"
  bound_nat_field after_calls afterCalls "$body" "C5 record"
  bound_field first first "$body" "C5 record"
  bound_field within within "$body" "C5 record"
  bound_field after after "$body" "C5 record"

  [ "$first_calls" -eq 1 ] || { note "  firstCalls=$first_calls, expected 1"; bad=1; }
  [ "$within_calls" -eq 1 ] || { note "  withinCalls=$within_calls, expected 1 inside the negative lifetime"; bad=1; }
  [ "$after_calls" -eq 2 ] || { note "  afterCalls=$after_calls, expected 2 at the negative lifetime boundary"; bad=1; }
  [ "$first" = "empty" ] || { note "  first=$first, expected the empty success"; bad=1; }
  [ "$within" = "empty" ] || { note "  within=$within, expected the cached empty success"; bad=1; }
  [ "$after" = "empty" ] || { note "  after=$after, expected the fresh empty success"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C5|fail|$line"; return 1; fi
  note "C5|ok|$line"
}

# --- C6 — a local resolver failure is not cached ———————————————————————————————————————————————————————————————

check_c6() {
  local line body calls first second bad=0

  run_driver c6
  line="$RECORD_LINE"
  body="${line#cache|c6|}"
  record_is "$body" calls first second ||
    setup_error "C6: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field calls calls "$body" "C6 record"
  bound_field first first "$body" "C6 record"
  bound_field second second "$body" "C6 record"

  [ "$calls" -eq 2 ] || { note "  calls=$calls, expected both lookups to reach the upstream"; bad=1; }
  [ "$first" = "err:local" ] || { note "  first=$first, expected err:local"; bad=1; }
  [ "$second" = "err:local" ] || { note "  second=$second, expected err:local"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C6|fail|$line"; return 1; fi
  note "C6|ok|$line"
}

# --- C7 — a disabled cache stores nothing and coalesces nothing ————————————————————————————————————————————————

check_c7() {
  local line body seq_calls con_calls seq1 seq2 con_a con_b bad=0

  run_driver c7
  line="$RECORD_LINE"
  body="${line#cache|c7|}"
  record_is "$body" seqCalls conCalls seq1 seq2 conA conB ||
    setup_error "C7: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field seq_calls seqCalls "$body" "C7 record"
  bound_nat_field con_calls conCalls "$body" "C7 record"
  bound_field seq1 seq1 "$body" "C7 record"
  bound_field seq2 seq2 "$body" "C7 record"
  bound_field con_a conA "$body" "C7 record"
  bound_field con_b conB "$body" "C7 record"

  [ "$seq_calls" -eq 2 ] || { note "  seqCalls=$seq_calls, expected a disabled cache to store nothing"; bad=1; }
  [ "$con_calls" -eq 2 ] || { note "  conCalls=$con_calls, expected a disabled cache to coalesce nothing"; bad=1; }
  [ "$seq1" = "v4/s/7001" ] || { note "  seq1=$seq1, expected the upstream answer v4/s/7001"; bad=1; }
  [ "$seq2" = "v4/s/7001" ] || { note "  seq2=$seq2, expected the upstream answer v4/s/7001"; bad=1; }
  [ "$con_a" = "v4/g1/7001" ] || { note "  conA=$con_a, expected the first upstream answer v4/g1/7001"; bad=1; }
  [ "$con_b" = "v4/g2/7001" ] || { note "  conB=$con_b, expected the second upstream answer v4/g2/7001"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C7|fail|$line"; return 1; fi
  note "C7|ok|$line"
}

# --- C8 — distinct names fill concurrently and an in-flight fill does not consume the entry bound ———————————————

check_c8() {
  local line body calls alpha beta beta_warm bad=0

  run_driver c8
  line="$RECORD_LINE"
  body="${line#cache|c8|}"
  record_is "$body" calls alpha beta betaWarm ||
    setup_error "C8: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field calls calls "$body" "C8 record"
  bound_field alpha alpha "$body" "C8 record"
  bound_field beta beta "$body" "C8 record"
  bound_field beta_warm betaWarm "$body" "C8 record"

  [ "$calls" -eq 2 ] ||
    { note "  calls=$calls, expected the second beta lookup to hit the retained answer rather than start a third upstream call"; bad=1; }
  [ "$alpha" = "v4/alpha/7001" ] || { note "  alpha=$alpha, expected v4/alpha/7001"; bad=1; }
  [ "$beta" = "v4/beta/7002" ] ||
    { note "  beta=$beta, expected beta to complete while alpha is in flight, bound to v4/beta/7002"; bad=1; }
  [ "$beta_warm" = "v4/cache/7003" ] ||
    { note "  betaWarm=$beta_warm, expected the retained beta answer tagged as cache and retargeted to 7003"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C8|fail|$line"; return 1; fi
  note "C8|ok|$line"
}

# --- C9 — purge drops settled answers, keeps an in-flight cell, and never publishes a pre-purge result ——————————

check_c9() {
  local line body
  local seed_pos_first_calls seed_pos_first seed_pos_warm_calls seed_pos_warm
  local seed_neg_first_calls seed_neg_first seed_neg_warm_calls seed_neg_warm
  local in_flight a b after_purge c final d
  local pos_after_purge_calls pos_after_purge pos_after_warm_calls pos_after_warm
  local neg_after_purge_calls neg_after_purge neg_after_warm_calls neg_after_warm bad=0

  run_driver c9
  line="$RECORD_LINE"
  body="${line#cache|c9|}"
  record_is "$body" seedPosFirstCalls seedPosFirst seedPosWarmCalls seedPosWarm \
    seedNegFirstCalls seedNegFirst seedNegWarmCalls seedNegWarm \
    inFlightCalls a b afterPurgeCalls c finalCalls d \
    posAfterPurgeCalls posAfterPurge posAfterWarmCalls posAfterWarm \
    negAfterPurgeCalls negAfterPurge negAfterWarmCalls negAfterWarm ||
    setup_error "C9: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field seed_pos_first_calls seedPosFirstCalls "$body" "C9 record"
  bound_field seed_pos_first seedPosFirst "$body" "C9 record"
  bound_nat_field seed_pos_warm_calls seedPosWarmCalls "$body" "C9 record"
  bound_field seed_pos_warm seedPosWarm "$body" "C9 record"
  bound_nat_field seed_neg_first_calls seedNegFirstCalls "$body" "C9 record"
  bound_field seed_neg_first seedNegFirst "$body" "C9 record"
  bound_nat_field seed_neg_warm_calls seedNegWarmCalls "$body" "C9 record"
  bound_field seed_neg_warm seedNegWarm "$body" "C9 record"
  bound_nat_field in_flight inFlightCalls "$body" "C9 record"
  bound_field a a "$body" "C9 record"
  bound_field b b "$body" "C9 record"
  bound_nat_field after_purge afterPurgeCalls "$body" "C9 record"
  bound_field c c "$body" "C9 record"
  bound_nat_field final finalCalls "$body" "C9 record"
  bound_field d d "$body" "C9 record"
  bound_nat_field pos_after_purge_calls posAfterPurgeCalls "$body" "C9 record"
  bound_field pos_after_purge posAfterPurge "$body" "C9 record"
  bound_nat_field pos_after_warm_calls posAfterWarmCalls "$body" "C9 record"
  bound_field pos_after_warm posAfterWarm "$body" "C9 record"
  bound_nat_field neg_after_purge_calls negAfterPurgeCalls "$body" "C9 record"
  bound_field neg_after_purge negAfterPurge "$body" "C9 record"
  bound_nat_field neg_after_warm_calls negAfterWarmCalls "$body" "C9 record"
  bound_field neg_after_warm negAfterWarm "$body" "C9 record"

  [ "$seed_pos_first_calls" -eq 1 ] ||
    { note "  seedPosFirstCalls=$seed_pos_first_calls, expected the seeded positive lookup to consult the upstream once"; bad=1; }
  [ "$seed_pos_first" = "v4/p1/7001" ] ||
    { note "  seedPosFirst=$seed_pos_first, expected the first upstream positive answer v4/p1/7001"; bad=1; }
  [ "$seed_pos_warm_calls" -eq 1 ] ||
    { note "  seedPosWarmCalls=$seed_pos_warm_calls, expected the warm positive lookup to stay on the upstream's single call"; bad=1; }
  [ "$seed_pos_warm" = "v4/cache/7002" ] ||
    { note "  seedPosWarm=$seed_pos_warm, expected the seeded answer tagged as cache and retargeted to 7002"; bad=1; }
  [ "$seed_neg_first_calls" -eq 2 ] ||
    { note "  seedNegFirstCalls=$seed_neg_first_calls, expected the seeded refusal to be the second upstream call"; bad=1; }
  [ "$seed_neg_first" = "err:failed" ] ||
    { note "  seedNegFirst=$seed_neg_first, expected the resolver's .failed as err:failed"; bad=1; }
  [ "$seed_neg_warm_calls" -eq 2 ] ||
    { note "  seedNegWarmCalls=$seed_neg_warm_calls, expected the warm refusal to stay on the upstream's second call"; bad=1; }
  [ "$seed_neg_warm" = "err:failed" ] ||
    { note "  seedNegWarm=$seed_neg_warm, expected the cached refusal as err:failed"; bad=1; }
  [ "$in_flight" -eq 3 ] ||
    { note "  inFlightCalls=$in_flight, expected the purge to retain the in-flight cell for B to join on the third upstream call"; bad=1; }
  [ "$a" = "v4/g3/7001" ] ||
    { note "  a=$a, expected the in-flight answer v4/g3/7001"; bad=1; }
  [ "$b" = "v4/g3/7002" ] ||
    { note "  b=$b, expected the retained in-flight answer retargeted to the post-purge caller's own port"; bad=1; }
  [ "$after_purge" -eq 4 ] ||
    { note "  afterPurgeCalls=$after_purge, expected the pre-purge in-flight result to stay unpublished and the next lookup to refill"; bad=1; }
  [ "$c" = "v4/g4/7100" ] ||
    { note "  c=$c, expected the post-purge fresh answer v4/g4/7100"; bad=1; }
  [ "$final" -eq 4 ] ||
    { note "  finalCalls=$final, expected the post-purge fill to be stored once, not refilled again"; bad=1; }
  [ "$d" = "v4/cache/7100" ] ||
    { note "  d=$d, expected the stored post-purge answer tagged as cache v4/cache/7100"; bad=1; }
  [ "$pos_after_purge_calls" -eq 5 ] ||
    { note "  posAfterPurgeCalls=$pos_after_purge_calls, expected the purge to drop the seeded positive answer so the lookup consults the upstream again"; bad=1; }
  [ "$pos_after_purge" = "v4/p5/7103" ] ||
    { note "  posAfterPurge=$pos_after_purge, expected the refilled positive answer v4/p5/7103"; bad=1; }
  [ "$pos_after_warm_calls" -eq 5 ] ||
    { note "  posAfterWarmCalls=$pos_after_warm_calls, expected the refilled positive answer to be stored and served warm"; bad=1; }
  [ "$pos_after_warm" = "v4/cache/7104" ] ||
    { note "  posAfterWarm=$pos_after_warm, expected the stored positive answer tagged as cache v4/cache/7104"; bad=1; }
  [ "$neg_after_purge_calls" -eq 6 ] ||
    { note "  negAfterPurgeCalls=$neg_after_purge_calls, expected the purge to drop the seeded negative answer so the lookup consults the upstream again"; bad=1; }
  [ "$neg_after_purge" = "err:failed" ] ||
    { note "  negAfterPurge=$neg_after_purge, expected the fresh refusal as err:failed"; bad=1; }
  [ "$neg_after_warm_calls" -eq 6 ] ||
    { note "  negAfterWarmCalls=$neg_after_warm_calls, expected the refilled refusal to be stored and served warm"; bad=1; }
  [ "$neg_after_warm" = "err:failed" ] ||
    { note "  negAfterWarm=$neg_after_warm, expected the stored refusal as err:failed"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C9|fail|$line"; return 1; fi
  note "C9|ok|$line"
}

# --- C10 — a cancelled waiter does not stop the detached fill or strand the other waiter ————————————————————————

check_c10() {
  local line body calls a b bad=0

  run_driver c10
  line="$RECORD_LINE"
  body="${line#cache|c10|}"
  record_is "$body" calls a b ||
    setup_error "C10: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field calls calls "$body" "C10 record"
  bound_field a a "$body" "C10 record"
  bound_field b b "$body" "C10 record"

  [ "$calls" -eq 1 ] ||
    { note "  calls=$calls, expected the surviving waiter to keep the one upstream request"; bad=1; }
  [ "$a" = "err:local" ] ||
    { note "  a=$a, expected the cancelled caller to stop waiting with its cancellation value"; bad=1; }
  [ "$b" = "v4/g1/7002" ] ||
    { note "  b=$b, expected the surviving waiter to receive the shared answer retargeted to 7002"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C10|fail|$line"; return 1; fi
  note "C10|ok|$line"
}

# --- C11 — the entry bound evicts the oldest inserted settled name ——————————————————————————————————————————————

check_c11() {
  local line body after_alpha after_warm after_beta final alpha_first warm beta alpha_final bad=0

  run_driver c11
  line="$RECORD_LINE"
  body="${line#cache|c11|}"
  record_is "$body" afterAlpha afterWarm afterBeta final alphaFirst warm beta alphaFinal ||
    setup_error "C11: the record is not the fixture's shape" "record: [$line]"
  bound_nat_field after_alpha afterAlpha "$body" "C11 record"
  bound_nat_field after_warm afterWarm "$body" "C11 record"
  bound_nat_field after_beta afterBeta "$body" "C11 record"
  bound_nat_field final final "$body" "C11 record"
  bound_field alpha_first alphaFirst "$body" "C11 record"
  bound_field warm warm "$body" "C11 record"
  bound_field beta beta "$body" "C11 record"
  bound_field alpha_final alphaFinal "$body" "C11 record"

  [ "$after_alpha" -eq 1 ] ||
    { note "  afterAlpha=$after_alpha, expected the first alpha lookup to consult the upstream once"; bad=1; }
  [ "$after_warm" -eq 1 ] ||
    { note "  afterWarm=$after_warm, expected the warm alpha lookup to stay on the single upstream call"; bad=1; }
  [ "$after_beta" -eq 2 ] ||
    { note "  afterBeta=$after_beta, expected beta to fill the sole settled slot with one new upstream call"; bad=1; }
  [ "$final" -eq 3 ] ||
    { note "  final=$final, expected alpha to be evicted and refilled from the upstream"; bad=1; }
  [ "$alpha_first" = "v4/a1/7001" ] ||
    { note "  alphaFirst=$alpha_first, expected the first upstream alpha answer v4/a1/7001"; bad=1; }
  [ "$warm" = "v4/cache/7001" ] ||
    { note "  warm=$warm, expected the warm alpha answer tagged as cache v4/cache/7001"; bad=1; }
  [ "$beta" = "v4/b2/7002" ] ||
    { note "  beta=$beta, expected beta to fill the retained slot with its own upstream answer v4/b2/7002"; bad=1; }
  [ "$alpha_final" = "v4/a3/7001" ] ||
    { note "  alphaFinal=$alpha_final, expected alpha refilled from the upstream as v4/a3/7001"; bad=1; }

  if [ "$bad" -ne 0 ]; then note "C11|fail|$line"; return 1; fi
  note "C11|ok|$line"
}

# --- dispatch ————————————————————————————————————————————————————————————————————————————————————————————————————

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected C1 to C11"
fi
for id in "$@"; do
  case "$id" in
  C1 | C2 | C3 | C4 | C5 | C6 | C7 | C8 | C9 | C10 | C11) : ;;
  *) setup_error "unknown scenario: $id" "expected C1 to C11" ;;
  esac
done

build_driver

for id in "$@"; do
  case "$id" in
  C1) check_c1 || failures=$((failures + 1)) ;;
  C2) check_c2 || failures=$((failures + 1)) ;;
  C3) check_c3 || failures=$((failures + 1)) ;;
  C4) check_c4 || failures=$((failures + 1)) ;;
  C5) check_c5 || failures=$((failures + 1)) ;;
  C6) check_c6 || failures=$((failures + 1)) ;;
  C7) check_c7 || failures=$((failures + 1)) ;;
  C8) check_c8 || failures=$((failures + 1)) ;;
  C9) check_c9 || failures=$((failures + 1)) ;;
  C10) check_c10 || failures=$((failures + 1)) ;;
  C11) check_c11 || failures=$((failures + 1)) ;;
  esac
done

exit "$failures"
