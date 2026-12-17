# Withdrawable swept receive contract

`Runtime.Io.recvStallWithdrawable` is the public swept-stall read seam on a connection whose owner is a carrier loop. A normal read completion resumes once with the data (a short read is still data), a clean end of stream resumes once with `none` inside the result, a sweep expiry resumes once with the outer `none`, and the returned withdrawal action is idempotent, never resumes, erases exactly that registration's stall slot and ticket, and leaves a separate slot or later read unaffected. A public refusal resumes once with an error carrying a non-empty detail and returns an inert withdrawal action.

The actor is a public Lean caller running in a temporary executable compiled by the shell fixture, using only public `LeanIn.Runtime` operations. The boundary is the public `LeanIn.Runtime.Io.recvStallWithdrawable (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64) (resume : Option (Except IO.Error (Option ByteArray)) -> IO Unit) : IO (IO Unit)` over a real local loopback TCP connection on a carrier loop, with the stall slot swept by the carrier loop under a `Runtime.HarnessClock` installed on that loop's wheel and the returned `IO Unit` action invoked at the public boundary. No private field, internal table or test-only hook is reached.

**Mock/fake shape.** An in-process loopback peer (`tests/pinned-recv/PR-a-peer.c`) listens on `127.0.0.1` with an ephemeral port and accepts connections on a dedicated thread; the caller writes a fixed payload, shuts down the write side for a clean EOF, or remains silent. A real `Runtime.HarnessClock` is installed on the carrier loop's own wheel through `HarnessClock.clock` and `Clock.schedule`, so a wheel advance is deterministic and no live clock is read. Synchronization uses explicit completion cells, harness markers and wheel advances, not elapsed sleeps. A watchdog only bounds a hang and is never the `Then`.

## Record

The caller prints one structured line; the shell rejects a missing, repeated, extra or malformed record or field, and every comparison binds a named field.

```
record:pinnedRecv|case=PR-a|dataCount=<n>|dataClass=<data|eof|error|none>|dataHex=<hex>|dataLen=<n>|dataSize=<n>|eofCount=<n>|eofClass=<...>|sweepCount=<n>|sweepClass=<...>|sweepAfterAdvanceCount=<n>|sweepAfterLateCount=<n>|withdrawImmediateCount=<n>|withdrawRepeatCount=<n>|withdrawSweepCount=<n>|withdrawLateCount=<n>|withdrawLaterSweepCount=<n>|slotACount=<n>|slotAAfterFirstAdvance=<n>|slotBAfterFirstAdvance=<n>|slotBCount=<n>|slotBClass=<...>|slotALater=<n>|refusalRoute=<retired-loop>|refusalCount=<n>|refusalClass=<...>|refusalDetailLen=<n>|refusalRepeatCount=<n>|done=1
```

Numeric fields are decimal; `dataHex` is lower-case hexadecimal of the bytes the read callback received and is paired with `dataLen`; `dataSize` is the requested size passed to the read. `resume` is recorded once per call with its classification (`none` for outer `none`, `data` for `some (some bytes)`, `eof` for `some none`, `error` for `some (.error e)`); the first call's classification and payload are kept while the count accumulates.

## PR-a — swept stall read, withdrawal and refusal on an owner carrier loop

**Actor.** A public Lean caller in a temporary executable compiled from the shell fixture, using only public `LeanIn.Runtime` operations.

**Boundary.** Public `Runtime.Io.recvStallWithdrawable` on a `Conn` opened by `Runtime.Io.connect` from a carrier loop established with `Runtime.withCarrierLoop`, with a `Runtime.HarnessClock` installed on that loop's wheel. A second connection's read and a second read on the same connection provide the same-run slot controls.

**Given.** One fresh carrier loop, one in-process loopback listener/peer, one harness clock installed on the loop's wheel, and fresh connections whose owner is the loop. Each episode has its own resume record cell.

**When.** In separate synchronized episodes the caller invokes `Runtime.Io.recvStallWithdrawable`:

1. The peer sends a short payload (fewer bytes than the requested `size`) before expiry.
2. The peer sends a clean write-side EOF.
3. The peer stays silent and the harness wheel is advanced to the stall deadline; later a wheel advance and a late peer payload are applied.
4. A parked read is withdrawn; the returned withdrawal action is called twice; the wheel is advanced to the deadline and later a late peer payload arrives; another advance follows.
5. Two reads are parked on one connection at 10 ms (A, withdrawn) and 20 ms (B, kept); the wheel is advanced to 10 ms and then to 20 ms.
6. A connection created on a fresh loop is retained after that loop is shut down and retired, and the public receive is invoked on the retained connection.

**Then.**

1. The data read resumes exactly once with `data` and the peer's exact short payload (`dataLen < dataSize`); the EOF read resumes exactly once with `eof`.
2. The swept read resumes exactly once with `none`; a later wheel advance and a late native completion each leave the count at one.
3. The withdrawal action invoked twice resumes nothing; advancing the wheel to the deadline and a late native completion both leave the withdraw resume count at zero; the withdrawn 10 ms slot does not stop the separate 20 ms slot from sweeping once with `none`, and the withdrawn slot remains silent across that sweep. The later wheel sweep after the late payload also leaves the withdraw count unchanged.
4. The retired-loop refusal resumes exactly once with `error` and a non-empty detail; calling its returned withdrawal action twice leaves the count at one.
5. The same record's affirmative fields (the present short data completion, the present EOF, the present swept expiry and the present 20 ms slot sweep) are checked before the absence fields (all withdraw counts zero), so an inert detector cannot pass.

**Why.** A swept read that can be withdrawn must make its exact slot and ticket inert without disturbing a sibling or later read, must report expiry as the inner `none` rather than data or an error, and must refuse a retired loop through the same public result channel without leaving a live registration behind.

**Reachability / Base observation — new surface.** At the nominated pre-slice base `49ebd33477b703bfaa97b43cea1ac25f2f06feb8`, the intended boundary is absent under any name. The base observation has two separately named roles on the same public-import/compile probe and the same exact-name search detector, plus an equivalent-exposure check:

- *Absence evidence.* The exact-name search over `LeanIn/` finds zero occurrences of `recvStallWithdrawable` (grep exit 1), and the elaboration probe importing `LeanIn.Runtime.Io` and naming `LeanIn.Runtime.Io.recvStallWithdrawable` fails with `error(lean.unknownIdentifier): Unknown identifier 'LeanIn.Runtime.Io.recvStallWithdrawable'` (exit 1). See `tests/pinned-recv/PR-a-base-probe.lean`.
- *Detector-validity control.* On the same base revision, the same search finds `LeanIn.Runtime.Io.recvTimeoutWithdrawable` and `LeanIn.Runtime.Io.recvStallRaw`, and the same elaboration probe naming those two resolves both signatures (exit 0): `recvTimeoutWithdrawable` returns `IO (IO Unit)` with a `scheduleCancel` argument, and `recvStallRaw` returns `IO Unit`. See `tests/pinned-recv/PR-a-base-control.lean`.
- *Equivalent exposure check.* At base, `recvStallRaw` has no returned withdrawal action (`IO Unit`); `recvWithdrawable` and `recvTimeoutWithdrawable` return withdrawal actions for plain and scheduled reads but carry no swept stall slot (`recvTimeoutWithdrawable` takes an external `scheduleCancel` and `recvWithdrawable` has no deadline). No public declaration under `LeanIn/Runtime` combines a swept stall bound with an idempotent withdrawal action.

The intended boundary is established at the S1 change.

## Command and exit status

In a clean checkout run the setup step once; it resolves local dependencies and builds the executable the fixture links against, without `lake update` or manifest changes:

```bash
nix develop -c lake build controls
```

Then run the scenario:

```bash
nix develop -c bash tests/pinned-recv-contract.sh PR-a
```

Exit status: `0` when the record and every assertion hold; `1` when the scenario's own `Then` does not hold; `2` on a setup condition before the assertion (build, compile, link, caller failure, watchdog or a missing, repeated, extra or malformed record or field).
