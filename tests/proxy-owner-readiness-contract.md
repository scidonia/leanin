# Proxy owner readiness contract

The owner-lane readiness/select surface extends `PinnedConn` with two public operations beside the existing
`recvAsync`, `shutdown` and `close` members: `PinnedConn.readEvent` observes one typed readiness event over a
pinned connection, and `PinnedConn.state` reads a monotonic snapshot of the connection's observed state flags.
`PinnedConnEvent` names the typed event (`.readable bytes`, `.peerClose`, `.peerReset`) and `PinnedConnState`
names the four monotonic flags (`closed`, `writeShutdown`, `peerClosed`, `peerReset`). `readEvent` performs the
owner-lane guard first, short-circuits on the sticky peer reset and peer close flags without submitting a socket
read, and otherwise delegates one read to `PinnedConn.recvAsync`: bytes are returned losslessly as
`.readable bytes`, clean EOF sets `peerClosed` release and returns `.peerClose`, an `ECONNRESET` read failure
sets `peerReset` release and returns `.peerReset`, and every other `.io`/`.closed`/`.cancelled` failure is
preserved unchanged. Successful `PinnedConn.shutdown` records the connection's `writeShutdown` flag while a
failed/refused shutdown leaves it unchanged.

**Limits and non-claims.** `LeanIn.Net.Error` has no typed errno constructor, so reset classification matches the
libuv `ECONNRESET` message text (and its connection-reset wording); a different reset message is preserved as
`.error (.io ...)`. The sticky `PinnedConnState` peer flags are set only by `PinnedConn.readEvent`, while the
separate readiness `peerHalfClosed`/`peerReset` flags are recorded by readiness observation/wait and by
`PinnedConn` receive surfaces; `state` reports a point-in-time
read of separate monotonic flags rather than an atomic bundle, and its peer flags report only what `readEvent`
has observed. Each `readEvent` call performs at most one read with no hidden retry or accumulation; no
lossless-cancelable receive promise is made, and a native read already accepted by a loop cannot be recalled.
The sticky peer-close shortcut that avoids submitting a new socket read on a later call is code/documentation
behavior; the contract observes that the third call returns `.peerClose` again and that the sticky state flag
remains set, not whether a new socket read was submitted. No new compiler form, classifier name, `Awaitable`
instance or awaitability class is added; `readEvent` is a plain `Task.EAsync` operation (`machine-op`) and
`state` is a `Pinned` operation (`pinned`, no `Awaitable` instance). No blocking-pool thread, no live clock and
no external network service is used by the scenarios. Peer marker polling and shell sleeps are fixture setup
handshakes only; no `Then` depends on elapsed time or a timing assertion.

**Repr note.** `PinnedConnEvent` derives `BEq` and `Inhabited` and carries an explicit diagnostic `Repr`
instance because this Lean version has no `Repr ByteArray`; contract assertions pattern-match the constructors
and bind the actual `ByteArray` bytes and length, never the `Repr` text.

## Interface boundary

```lean
namespace LeanIn.Runtime
inductive PinnedConnEvent where
  | readable (bytes : ByteArray)
  | peerClose
  | peerReset
deriving BEq, Inhabited

structure PinnedConnState where
  closed : Bool := false
  writeShutdown : Bool := false
  peerClosed : Bool := false
  peerReset : Bool := false
deriving BEq, Repr, Inhabited

namespace PinnedConn
  def readEvent (pc : PinnedConn) (size : UInt64 := 65536) :
      Task.EAsync LeanIn.Net.Error PinnedConnEvent
  def state (pc : PinnedConn) : Pinned PinnedConnState
  def shutdown (pc : PinnedConn) : Pinned Unit  -- records writeShutdown on success
  def close (pc : PinnedConn) : Pinned Unit     -- records the explicit-close flag
end PinnedConn
end
```

Every scenario drives this boundary through the standalone linked driver in
`tests/proxy-owner-readiness-contract.lean`, built and run by `tests/proxy-owner-readiness-contract.sh`. The
driver uses only public operations: `Runtime.connectPinned`, `PinnedConn.readEvent`/`state`/`shutdown`/`close`/
`route`/`awaitLeaf`/`liftIO`, `Submitted.start`/`take?`/`waiterCount`, `SelectArm.cell`/`.timer`/`.submitted`,
`selectOwner`, `Mpsc`/`MpscControl`, `SharedWake`/`WakeRegistration`, `Task.Join`/`Task.Async`/`Task.Task`/
`Task.Cancel`/`Task.Ctx.unbound`, `Runtime.HarnessClock`, `Runtime.Spawn.spawnCallerLane`,
`Runtime.startCarriers`/`Carriers.stop`/`Carriers.join`, `Sched.Executor` identity and stop, `Runtime.sharedPush`
and `Runtime.loopback`, plus the driver's own mutex/condvar gates and record writer. No scenario inspects private
fields, `PinnedConnImpl`, or a test hook.

## Scenarios

The actor is a downstream Lean server-engine consumer driving public `Runtime`/`LeanIn.Net` operations in a
temporary compiled caller executable on fresh metered executors, with a same-host loopback TCP peer and
application-owned `Mpsc`/`Task.Join` actors. The external boundary is the public API above plus the local
loopback socket and the fixture's own peer/marker files. No assertion reads a live clock or elapsed time; peer
marker polling and shell sleeps are setup handshakes only, and the external watchdog only bounds hangs.

| ID | Scenario | Given / When | Then (observable) | Same-run controls |
| --- | --- | --- | --- | --- |
| **POR1** | Readable data lossless via `readEvent` | Loopback peer sends a fixed payload containing NUL and high bytes; driver reads once on the owner lane and snapshots `state` before/after. | The event is `.readable bytes`; its hex and byte length equal the peer's recorded `sentHex`/`sentLen`; `state` is all false before and after; no error. | Peer record bound to driver bytes; pre-read flags false; post-read peer flags remain false for data alone. |
| **POR2** | Clean peer half-close | Peer sends a fixed payload then half-closes (`SHUT_WR`); driver performs three `readEvent` calls and snapshots `state`. | First event is `.readable` matching the peer payload; second is `.peerClose`; third returns `.peerClose` again; `state.peerClosed=true`, `peerReset=false`, `closed=false`, `writeShutdown=false`. | Affirmative first readable relation; peer half-close record; pre-read flags false. The third call's sticky state is asserted observably; the code's no-new-read shortcut is documented behavior, not a contract assertion. |
| **POR3** | `SO_LINGER(1,0)` reset classification with clean control | Peer waits for the driver's arm marker, applies `SO_LINGER(1,0)` and closes with no data; a second connection sends a payload and half-closes. | Reset connection returns `.peerReset`, with `state.peerReset=true`, `peerClosed=false`; clean control returns `.readable` then `.peerClose`, with `state.peerClosed=true`, `peerReset=false`. | Peer reset and clean-half-close records; pre-read flags false; clean close is not misclassified as reset. |
| **POR4** | Write-shutdown observation and read-side preservation | Driver snapshots `state`, calls `shutdown` twice, snapshots again, and reads the peer's follow-up payload plus EOF; a control connection closes first and then attempts `shutdown`. | Pre `writeShutdown=false`; first and repeat `shutdown` are `ok` and `writeShutdown=true`; peer records EOF; read side still yields `.readable` follow-up matching the peer record and then `.peerClose`; failed/refused shutdown after close leaves `writeShutdown=false`. | Pre-shutdown false; peer EOF record; idempotent repeat; failed-shutdown control; read-side data bound to peer bytes. |
| **POR5** | First-ready `selectOwner` over socket event, `Mpsc` await and `Join` promise | On a 2-worker metered owner lane episodes (a)–(c) park `selectOwner` over a submitted `readEvent`, a submitted `Mpsc.awaitOwner` (strict `SharedWake`/`Mpsc.attachOwner`), a `Task.Join` cell and a `HarnessClock` timer, wait for positive waiter/timer counts, then release exactly one source: (a) peer socket payload arrives after registration; (b) Mpsc control/data offers arrive after registration; (c) Join resolution arrives after registration. Episode (d) is a non-parking pre-ready list-order control: the cell is already resolved before `selectOwner` is called, with no pre-winner checkpoint claimed. | Parked episodes (a)–(c) record positive pre-winner waiter/timer readings and then zero post-winner counts; the first-ready winner is the socket's `.readable` bytes, `OwnerReady.work`, the promise value, or the pre-resolved cell; the measured continuation count is one on owner worker 0 with matching executor token; timer pending is zero after parked winners and remains zero for (d); for (b) control/data items drain once as 101/201. | Peer sent bytes bound to socket winner; offers accepted; owner worker/token equality; positive pre-winner and zero post-winner waiter/timer readings on parked episodes (a)–(c); measured continuation counts; promise value intact; for (d) post-run zero socket/mail waiter counts and zero pending timer only. |
| **POR6** | Losing-arm retention, no-loss, no-lost-wake | Park `selectOwner` with submitted readEvent, submitted `Mpsc.awaitOwner` and a `HarnessClock` timer; record the positive pre-winner waiter/timer-pending readings and armed owner wake; advance the explicit harness clock so the timer wins while both submitted operations are pending; then peer sends bytes and Mpsc offers control/data; re-arm the same `Submitted` slots and consume once. | The record carries positive `prePend`/`preWcSock`/`preWcMail`/`preArmed` pre-winner readings; timer wins (`ok:timer`) with measured continuation count one; waiter counts drop to zero and timer pending is zero; re-armed readEvent yields the exact peer bytes; re-armed Mpsc arm yields `work`; control/data drain as 301/201; `Submitted.take?` after consumption is `none`; no duplicate or loss. | Affirmative harness advance observed; positive pre-win timer-pending and waiter counts in the record; peer bytes bound to re-armed socket value; Mpsc item values bound; post-consumption `take?` none. |
| **POR7** | Stop/cancel/close settlement | (a) `PinnedConn.close` while a submitted readEvent is parked in `selectOwner`; (b) external cancellation of a direct parked readEvent's operation-context token, repeated; (c) `Sched.Executor.stop` while a readEvent is parked on its owner executor; (d) cancelling the selecting task while parked over a submitted readEvent, then delivering a later peer payload and re-arming. | (a) explicit close on a live owner executor surfaces the parked readEvent as a typed `.error (.io)` error (preserved `recvAsync` behavior; the error text is diagnostic only), the select continuation runs once, `state.closed=true`, waiter 0, timer 0; (b) `.error .cancelled`, measured continuation count one, flags unchanged; (c) owner stop settles `.error .closed` with measured readEvent continuation count one; (d) selecting task yields the cancelled value, withdraws waiter/timer, measured select continuation count is zero, the submitted readEvent is not cancelled and later yields the exact peer bytes once. | Positive parked pre-winner waiter/timer counts or parked handshake before close/cancel/stop; pre-action state/flags; measured continuation counters; peer bytes bound to (d) re-armed readEvent. |
| **POR8** | Foreign/wrong-lane refusal and no shared fallback | Two fresh one-worker executors each hold a loopback connection; the second executor's owner lane calls `PinnedConn.state` and `readEvent` on the first connection, calls `selectOwner` on a slot owned by the first executor, and calls `Submitted.start`/`selectOwner` from an unbound context; then the first owner lane reads a peer payload and consumes its slot. | `state` refuses with a pinned `userError` naming `PinnedConn.state`; `readEvent` refuses `.error (.io)` naming `PinnedConn.readEvent` before socket submission; foreign slot select refuses with exact `err:foreignSubmitted:selectOwner:0:0`; unbound calls refuse `.noOwnerCapability` for `Submitted.start`/`selectOwner`; the proxied foreign/unbound refusal calls record `sharedPushes=0`; owner lane still reads matching peer payload, consumes the slot's `some:5` once, and all flags remain false. | Affirmative owner-lane success beside each refusal; exact refusal kinds/constructors; public `Ctx` proxy shared-route push counter zero; slot value still present after refusal; peer bytes bound; flags unchanged. |
| **POR9** | Negative controls and parser controls | Data-only, clean half-close and reset connections each read and snapshot flags; an unbound `selectOwner` refusal is followed by owner consumption; a resolved cell wins `selectOwner` over an offered Mpsc arm; the shell parser self-control mutates valid records. | Data-only leaves `peerClosed=false`/`peerReset=false`; clean EOF leaves `peerReset=false` and sets `peerClosed=true`; reset leaves `peerClosed=false` and sets `peerReset=true`; unbound refusal consumes nothing (`some:9` still taken); losing Mpsc arm leaves waiter 0 and data count 1 while data/control drain once as 77/88; parser rejects reordered/repeated/missing/empty fields and malformed Nat/hex. | Affirmative readable/EOF/reset records bound to peer bytes/actions; slot/queue/promise presence controls; detector validity on the same parser. |

## Shared base observation (Reachability: `new surface`)

The nominated base is `edc92e5d20eb927b45a1247c6b07ac4ce715be4e`. All scenarios POR1–POR9 classify as `new
surface` at that revision: the intended external boundary (`PinnedConn.readEvent`, `PinnedConn.state`,
`PinnedConnEvent`, `PinnedConnState`) is genuinely absent under any name. NO pre-fix assertion red and no
reconstructed cut is staged; the approved contract is pinned green on the final bytes. The base observation was
taken from an isolated checkout extracted with

```bash
base=$(mktemp -d)
git -C <repository-root> archive \
  edc92e5d20eb927b45a1247c6b07ac4ce715be4e | tar -x -C "$base"
cd "$base"
nix develop -c lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc \
  lane_handoff_spsc sync_core
nix develop -c lake build LeanIn:shared
```
`<repository-root>` is the checkout root whose `leanin` package is archived; `$base` is a fresh scratch
directory outside the repository, removed after observation.

Both builds exited `0` (172 jobs for the static targets, 194 jobs for the shared loader). The base copy was
removed after observation. It carries two separately named roles on the same detectors:

- **Absence evidence (compile probe).** A probe importing `LeanIn.Runtime.Net` and `LeanIn.Runtime.VM` from the
  base checkout, run with the base shared loader
  (`nix develop -c lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --stdin`), checks each new
  name and exits `1` with its own error:
  - `LeanIn.Runtime.PinnedConn.readEvent`: `error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.readEvent``
  - `LeanIn.Runtime.PinnedConn.state`: `error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.state``
  - `LeanIn.Runtime.PinnedConnEvent`: `error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedConnEvent``
  - `LeanIn.Runtime.PinnedConnState`: `error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedConnState``

  (A bare interpreter probe without the shared loader failed before elaboration on
  `Could not find native implementation of external declaration 'LeanIn.Runtime.AtomicUInt64.new'`; the shared
  loader is the base build that reaches elaboration and is the detector used for both roles.)
- **Absence evidence (declaration search).** Exact literal searches over base `LeanIn/Runtime/Net.lean`:
  `grep -n -F` for `PinnedConn.readEvent`, `PinnedConn.state`, `PinnedConnEvent`, `PinnedConnState` each exited
  `1` and matched `0` lines. No `tests/proxy-owner-readiness-contract.md`, `.sh` or `.lean` exists at the base.
- **Detector-validity control (same compile probe, separately named).** The same base checkout, import path and
  shared loader resolve existing declarations with exit `0`:
  `LeanIn.Runtime.PinnedConn.recvAsync`, `PinnedConn.shutdown`, `PinnedConn.close`, `PinnedConn.recv`,
  `LeanIn.Runtime.selectOwner`, `LeanIn.Runtime.Submitted.start`, `LeanIn.Runtime.SelectArm.submitted`,
  `LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner`, `LeanIn.Task.Join.new`. This control is not evidence for the
  absence role.
- **Detector-validity control (same declaration search, separately named).** The same literal search over base
  sources finds `def recvAsync` at `LeanIn/Runtime/Net.lean:2582`, `def shutdown (pc : PinnedConn)` at
  `LeanIn/Runtime/Net.lean:3329`, `def close (pc : PinnedConn)` at `LeanIn/Runtime/Net.lean:3337`,
  `inductive SelectArm` at `LeanIn/Runtime/VM.lean:460`, `def selectOwner` at `LeanIn/Runtime/VM.lean:810`,
  `def start` in `LeanIn/Runtime/VM.lean:367`, and `def awaitOwner` at
  `LeanIn/Runtime/LaneHandoff/Mpsc.lean:942`. This control is not evidence for the absence role.
- **Equivalent-exposure check.** No base public boundary exposes the outcome under another name:
  `PinnedConn.recvAsync` returns `Option ByteArray` with clean EOF as `none` and reset/errors as `.io` text, with
  no typed `.peerReset` vs `.peerClose` event and no sticky peer observation; `PinnedConn.shutdown` returns
  `Pinned Unit` and exposes no write-shutdown state; `PinnedConn.close`/`Io.isConnClosed` expose only the
  explicit-close flag; no `PinnedConn.state` or typed event exists; existing `selectOwner` is a ready-any selector
  over cells/timers/submissions, not a socket-event adapter. The new boundary is the typed event/state mapping
  over `recvAsync`/`shutdown`, so `new surface` applies.

### Exact base-observation outputs

The base copy was extracted into a fresh scratch directory outside the repository (`base=$(mktemp -d)`),
built there, observed, and removed (`rm -rf "$base"`; its absence was checked).

- Archive/extract: `git -C <repository-root> archive edc92e5d20eb927b45a1247c6b07ac4ce715be4e | tar -x -C "$base"` — exit `0`.
- Static/native build: `nix develop -c lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core` — exit `0`, `Build completed successfully (172 jobs).`
- Shared loader build: `nix develop -c lake build LeanIn:shared` — exit `0`, `Build completed successfully (194 jobs).`
- Absence compile probe source created before its command:
  ```bash
  cat >"$base/absence.lean" <<'LEAN'
  import LeanIn.Runtime.Net
  import LeanIn.Runtime.VM
  #check LeanIn.Runtime.PinnedConn.readEvent
  #check LeanIn.Runtime.PinnedConn.state
  #check LeanIn.Runtime.PinnedConnEvent
  #check LeanIn.Runtime.PinnedConnState
  LEAN
  nix develop -c lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --stdin < "$base/absence.lean"
  ```
  — exit `1`, full output:
  ```text
  leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
  <stdin>:3:7: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.readEvent`
  <stdin>:4:7: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.state`
  <stdin>:5:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedConnEvent`
  <stdin>:6:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedConnState`
  ```
- Detector-validity compile probe source created before its command:
  ```bash
  cat >"$base/control.lean" <<'LEAN'
  import LeanIn.Runtime.Net
  import LeanIn.Runtime.VM
  #check LeanIn.Runtime.PinnedConn.recvAsync
  #check LeanIn.Runtime.PinnedConn.shutdown
  #check LeanIn.Runtime.PinnedConn.close
  #check LeanIn.Runtime.PinnedConn.recv
  #check LeanIn.Runtime.selectOwner
  #check LeanIn.Runtime.Submitted.start
  #check LeanIn.Runtime.SelectArm.submitted
  #check LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner
  #check LeanIn.Task.Join.new
  LEAN
  nix develop -c lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --stdin < "$base/control.lean"
  ```
  — exit `0`, full output:
  ```text
  leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
  LeanIn.Runtime.PinnedConn.recvAsync (pc : LeanIn.Runtime.PinnedConn) (size : UInt64 := 65536) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option ByteArray)
  LeanIn.Runtime.PinnedConn.shutdown (pc : LeanIn.Runtime.PinnedConn) : LeanIn.Runtime.Pinned Unit
  LeanIn.Runtime.PinnedConn.close (pc : LeanIn.Runtime.PinnedConn) : LeanIn.Runtime.Pinned Unit
  LeanIn.Runtime.PinnedConn.recv (pc : LeanIn.Runtime.PinnedConn) (size : UInt64 := 65536) :
    LeanIn.Runtime.Pinned (Option ByteArray)
  LeanIn.Runtime.selectOwner {ρ : Type} (arm : LeanIn.Runtime.SelectArm ρ) (arms : List (LeanIn.Runtime.SelectArm ρ)) :
    LeanIn.Task.EAsync LeanIn.Runtime.OwnerArmRefusal ρ
  LeanIn.Runtime.Submitted.start {α : Type} (a : LeanIn.Task.Async α) :
    LeanIn.Task.EAsync LeanIn.Runtime.OwnerArmRefusal (LeanIn.Runtime.Submitted α)
  LeanIn.Runtime.SelectArm.submitted {ρ α : Type} (slot : LeanIn.Runtime.Submitted α) (onValue : α → ρ) :
    LeanIn.Runtime.SelectArm ρ
  LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner (q : LeanIn.Runtime.LaneHandoff.Mpsc) :
    LeanIn.Task.Async LeanIn.Runtime.LaneHandoff.OwnerReady
  LeanIn.Task.Join.new {α : Type} : IO (LeanIn.Task.Join α)
  ```
- Absence declaration searches: `grep -n -F 'PinnedConn.readEvent' LeanIn/Runtime/Net.lean`,
  `grep -n -F 'PinnedConn.state' LeanIn/Runtime/Net.lean`, `grep -n -F 'PinnedConnEvent' LeanIn/Runtime/Net.lean`
  and `grep -n -F 'PinnedConnState' LeanIn/Runtime/Net.lean` each exited `1` with no output; `ls tests/proxy-owner-readiness-contract.*` exited `2` with `No such file or directory`.
- Control declaration searches (all exit `0`): `def recvAsync` at `LeanIn/Runtime/Net.lean:2582`;
  `def shutdown` matched `def shutdownAndWait (w : @& ExternalWorker) : IO Unit` at `:1171` and `def shutdown (pc : PinnedConn)` at `:3329`;
  `def close` matched `WakeRegistration.close` at `:772`, `SharedWake.close` at `:920`, `def close (pc : PinnedConn)` at `:3337` (and other private helpers);
  `def selectOwner` at `LeanIn/Runtime/VM.lean:810`; `inductive SelectArm` at `:460`; `def start` at `:367`;
  `def awaitOwner` matched `awaitOwnerStep` at `LeanIn/Runtime/LaneHandoff/Mpsc.lean:724` and `def awaitOwner` at `:942`.
- The archive copy carried no `.git` directory (`git rev-parse HEAD` exit `128`); the compiler banner is the one shown above, and `nix develop -c lean --version` exited `0` with `Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)`.

## Shared mock shape and determinism

No external system is reached: no external network service, language model, live clock, or filesystem outside
the temporary fixture scratch directory. Each invocation starts one local Python peer on `127.0.0.1` port `0`; the
peer writes its ephemeral port and a peer-side record of its own actions (sent bytes hex/length, half-close, EOF,
`SO_LINGER` reset) to the temporary directory. Ordering is by deterministic marker files, positive
waiter/timer-pending checkpoints and socket EOFs, never by elapsed time. Peer marker polling and shell sleeps
are fixture setup handshakes only and no `Then` depends on them. Executors are fresh metered executor(s) served
through `Runtime.connectPinned` on the owner lane; select arms use strict
`SharedWake.new`/`SharedWake.attach` plus `Mpsc.attachOwner`, `Task.Join` cells, and fresh
`Runtime.HarnessClock` clocks with explicit `HarnessClock.advance` where a timer must win. The watchdog bounds
the invocation only and supplies no `Then`.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR1
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR2
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR3
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR4
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR5
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR6
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR7
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR8
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR9
```

The fixture builds `LeanIn:static`, the core exported archive (`@leanin-core/LeanInCore:static.export`) and the
native archives (`netuv`, `pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`,
`sync_core`), compiles `tests/proxy-owner-readiness-contract.lean` from stdin with `lake env lean --stdin -c`
into a temporary directory, and links it there with `lake env leanc` against the tree's static libraries. It
tracks no executable and adds no Lake target. The selector names the scenario; no argument or an unknown selector
is a setup error. The driver reports observations; every claim is asserted in the shell at its own named
assertion. A scenario result that does not hold fails the selected scenario's `Then` (exit `1`); only a missing,
repeated or malformed record or field, a non-running executable, a failed build or run, a missing peer record, a
setup failure marker, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The driver writes the baseline header `proxy-owner-readiness-contract driver` and, for the selected scenario, one
record or one setup failure marker. It emits no stage markers.

- **Record.** Exactly `record:proxyOwnerReadiness|case=<scenario>|<key>=<value>|...`: one line, fields joined by
  `|` with no trailing `|`, each `<key>` present once in the fixture's documented order, each value nonempty and
  free of `|` and of a newline. The shell selects lines with the exact prefix
  `record:proxyOwnerReadiness|case=<scenario>|`, excluding `|setupError=` and `|stage=`. Zero records or more
  than one is a setup condition (`2`).
- **Setup failure marker.** Exactly `record:proxyOwnerReadiness|case=<scenario>|setupError=<text>` when the
  driver could not complete the scenario (for example a caught program or carrier error). It is not a record —
  no `Then` was observed — so the fixture reports setup (`2`) and prints the marker.
- **Parsed fields.** `record_is` checks the exact field names in order with nonempty values; `field` binds one
  key's value only when it is present once and nonempty; `require_nat_field` rejects a non-decimal value in a
  `Nat` field; `is_lower_hex`/`hex_len_ok`/`check_hex_len` reject uppercase, non-hex, empty or wrong-length hex
  and a zero length with no payload. A malformed hex/length value in a scenario record fails that scenario's
  `Then` (exit `1`), because it is one of the asserted record relations. Every relational assertion binds parsed
  fields to their own named observations (driver event bytes hex/length to the peer's `sentHex`/`sentLen`,
  worker indexes, positive pre-winner and zero post-winner waiter/timer counts, measured continuation counters,
  `OwnerArmRefusal` constructors, Mpsc item values), never token presence in concatenated text. A same-run
  parser self-control rejects a reordered record, a repeated field, a missing field, an empty field value, a
  repeated/absent/empty field lookup, a non-decimal Nat string and malformed hex/length predicate cases; a
  failure of that self-control is a setup condition (`2`).

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a typed event/state field, peer byte relation, refusal constructor, waiter/timer count, owner lane/continuation count, malformed hex/length in a record field, or Mpsc item did not hold |
| 2 | a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed, non-decimal Nat field, a parser self-control predicate failure, missing peer record, setup failure marker, or external watchdog expiry |

The watchdog bounds the invocation only; it neither reads a clock towards any relation nor supplies a `Then`.
