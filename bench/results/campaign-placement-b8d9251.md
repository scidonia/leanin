# Placement measurement sidecar — b8d9251

## Provenance, host, and window

- **Measured commit:** `b8d9251` (full `b8d925133c146e99dcd3a75805480034a4422155`).
- **Raw records:** `bench/results/placement-b8d9251.txt` — 40 `placement|protocol=1|...` lines at commit `b8d9251`, all carrying `commit=b8d9251` and `dirty=0`; sha256 `493eafbbdfe94f504c7e1d3d0305c1365edf23c7be58ffef1d8b21fa8a39790f` (at `b8d9251`).
- **UTC date/window:** measured-commit timestamp `2026-12-21T00:48:28Z` (`git` metadata for `b8d9251`); raw file birth metadata `2026-12-21T00:48:37.851271620Z`; raw file modification metadata `2026-12-21T00:48:49.946654429Z`. The record lines do not carry a wall-clock timestamp; the file metadata brackets the write.
- **Hostname:** `guanyin`.
- **Kernel:** `6.18.68` (identical on all 40 records at `b8d9251`).
- **CPU platform:** `AMD_Ryzen_9_7950X3D_16-Core_Processor` (identical on all 40 records at `b8d9251`).
- **Cores:** `32` (identical on all 40 records at `b8d9251`).
- **Pinning (`cpus_allowed_list`):** `0-31` (identical on all 40 records at `b8d9251`).

## Commands and load shape

The external machine-wide lock command, at commit `b8d9251`:

```bash
flock -x /tmp/maren-heavy-build.lock -c 'nix develop -c bash bench/placement.sh --build --workload all --rounds 5 --workers 3 --targets 2 --connections 8 --requests 1000 --out bench/results/placement-b8d9251.txt'
```

The build commanded by `--build` inside that same held lock (the driver takes no nested lock; it invokes the controls build and compiles the temporary public caller against `bench/placement.lean` in scratch):

```bash
nix develop -c lake build controls
```

Load shape at commit `b8d9251`: `--workers 3 --targets 2 --connections 8 --requests 1000 --rounds 5 --workload all`.

- Queued arms: `requests=1000` roots behind one caller-owned release gate; `nsPerOp = floor(elapsedNs / requests)`.
- Serve arms: `requests=1000` framed request-reply exchanges per loopback connection on `connections=8` connections, so `8000` total exchanges per arm record at `b8d9251`; `nsPerOp = floor(elapsedNs / (requests * connections))`.
- All four pairs run rounds `1..5` in one invocation at `b8d9251`: odd rounds use order `AB` (A then B) and even rounds use order `BA` (B then A). The raw file has 40 records at `b8d9251` (20 queued-placement, 20 rehomed-serve; 24 `order=AB`, 16 `order=BA`).

| Commit | Workload | Pair | A arm | B arm |
| --- | --- | --- | --- | --- |
| `b8d9251` | `queued-placement` | `queued-single` | `queued-spawn-shared` | `queued-spawn-home-single` |
| `b8d9251` | `queued-placement` | `queued-multi` | `queued-spawn-shared` | `queued-spawn-home-multi` |
| `b8d9251` | `rehomed-serve` | `serve-single` | `serve-general` | `serve-rehomed-single` |
| `b8d9251` | `rehomed-serve` | `serve-multi` | `serve-general` | `serve-rehomed-multi` |

**Queued prelude ordering (two-phase, `b8d9251`).** `queued-spawn-shared` starts carrier `0` alone, spawns all `1000` roots on worker `0`, and waits until all `1000` roots are parked on the release gate before starting carriers `1..2`; this prevents later-started carriers from stealing a worker-0 local-ring root. The home arms enqueue their roots on the unstarted target `PinnedCell` lanes, start carriers `1..2`, and then wait until all `1000` roots are parked on the gate. In every queued arm the final started carriers are `0..2`, and all setup/start occurs before the timed span; `elapsedNs` spans gate release through all roots' body completion and join observation.

**`serve-general` baseline note.** At `b8d9251`, `serve-general` uses `Runtime.serveSingleOwner` on a fresh acceptor loop driven on the calling thread and starts no target carriers (no carriers started): worker `0` is reserved for the acceptor driver and serves locally. The rehomed arms instead start target carriers `1..2` and reserve worker `0` for the acceptor driver. All serve arms use the same inline `Conn → CompletionOf IO.Error Unit → IO Unit` framed-body shape and the same direct-view qualification.

## Host load ranges

All values are `/proc/loadavg` `1m/5m/15m` tuples printed by the records at `b8d9251`.

| Commit | Distinct `loadBefore` tuples | Distinct `loadAfter` tuples | Overall range (1m / 5m / 15m) |
| --- | --- | --- | --- |
| `b8d9251` | `2.20/3.33/3.33`, `2.03/3.28/3.32`, `1.87/3.22/3.30` | `2.20/3.33/3.33`, `2.03/3.28/3.32`, `1.87/3.22/3.30` | 1m `1.87–2.20`; 5m `3.22–3.33`; 15m `3.30–3.33` |

## Observed placement correctness (separated from timing)

Each row covers five paired rounds (`1..5`) for that pair/arm at `b8d9251`. Counts are identical across the five records in each row.

| Commit | Workload | Pair | Arm | Records | accepted / settled | placedByWorker | bodyTargetWorkerMatches | bodyTargetTidMatch | directHits | fallbacks | bytesIn | bytesOut |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `b8d9251` | `queued-placement` | `queued-single` | `queued-spawn-shared` | 5 | 1000 / 1000 | `w0:1000` | 1000/1000 | 1 | 0 | 0 | 0 | 0 |
| `b8d9251` | `queued-placement` | `queued-single` | `queued-spawn-home-single` | 5 | 1000 / 1000 | `w1:1000` | 1000/1000 | 1 | 0 | 0 | 0 | 0 |
| `b8d9251` | `queued-placement` | `queued-multi` | `queued-spawn-shared` | 5 | 1000 / 1000 | `w0:1000` | 1000/1000 | 1 | 0 | 0 | 0 | 0 |
| `b8d9251` | `queued-placement` | `queued-multi` | `queued-spawn-home-multi` | 5 | 1000 / 1000 | `w1:500,w2:500` | 1000/1000 | 1 | 0 | 0 | 0 | 0 |
| `b8d9251` | `rehomed-serve` | `serve-single` | `serve-general` | 5 | 8 / 8 | `w0:8` | 8/8 | 1 | 16000 | 0 | 144000 | 128000 |
| `b8d9251` | `rehomed-serve` | `serve-single` | `serve-rehomed-single` | 5 | 8 / 8 | `w1:8` | 8/8 | 1 | 16000 | 0 | 144000 | 128000 |
| `b8d9251` | `rehomed-serve` | `serve-multi` | `serve-general` | 5 | 8 / 8 | `w0:8` | 8/8 | 1 | 16000 | 0 | 144000 | 128000 |
| `b8d9251` | `rehomed-serve` | `serve-multi` | `serve-rehomed-multi` | 5 | 8 / 8 | `w1:4,w2:4` | 8/8 | 1 | 16000 | 0 | 144000 | 128000 |

Notes at `b8d9251`:

- `accepted`/`settled` count roots for queued arms and connections for serve arms.
- `bodyTargetTids` is present on every record and lists the owner TID(s) for the expected started target worker(s): `w0:<tid>` for `queued-spawn-shared` and `serve-general`; `w1:<tid>` for `queued-spawn-home-single` and `serve-rehomed-single`; `w1:<tid>,w2:<tid>` for `queued-spawn-home-multi` and `serve-rehomed-multi`. All 40 records at `b8d9251` have `bodyTargetTidMatch=1`.
- Queued arms print `directHits=0`, `fallbacks=0`, `bytesIn=0`, `bytesOut=0` because those counters do not apply to the queued workload; serve arms print the exact totals above for all `8000` exchanges per record.

## Printed timing fields (not asserted)

The following ranges are printed fields only, over the five records in each pair/arm at `b8d9251`. They are not compared to a threshold, ratio, or throughput target. No headline ratio or speedup is claimed.

| Commit | Workload | Pair | Arm | Records | `elapsedNs` min..max | `nsPerOp` min..max |
| --- | --- | --- | --- | --- | --- | --- |
| `b8d9251` | `queued-placement` | `queued-single` | `queued-spawn-shared` | 5 | 5739554..6927527 | 5739..6927 |
| `b8d9251` | `queued-placement` | `queued-single` | `queued-spawn-home-single` | 5 | 5363026..8553323 | 5363..8553 |
| `b8d9251` | `queued-placement` | `queued-multi` | `queued-spawn-shared` | 5 | 4708670..7584408 | 4708..7584 |
| `b8d9251` | `queued-placement` | `queued-multi` | `queued-spawn-home-multi` | 5 | 3252235..5993487 | 3252..5993 |
| `b8d9251` | `rehomed-serve` | `serve-single` | `serve-general` | 5 | 161926077..166895222 | 20240..20861 |
| `b8d9251` | `rehomed-serve` | `serve-single` | `serve-rehomed-single` | 5 | 771145713..1053360320 | 96393..131670 |
| `b8d9251` | `rehomed-serve` | `serve-multi` | `serve-general` | 5 | 155497652..168744045 | 19437..21093 |
| `b8d9251` | `rehomed-serve` | `serve-multi` | `serve-rehomed-multi` | 5 | 568943744..576914467 | 71117..72114 |

## Decision

**Keep (at `b8d9251`).** Placement correctness is verified on all arms and all four pairs, including multi-target distribution: `queued-spawn-home-multi` placed `w1:500,w2:500` with `bodyTargetWorkerMatches=1000/1000`, and `serve-rehomed-multi` placed `w1:4,w2:4` with `bodyTargetWorkerMatches=8/8`; all 40 records at `b8d9251` have `accepted` equal to `settled`, `bodyTargetTidMatch=1`, and the expected worker distribution. Direct hits are observed on every serve arm (`directHits=16000`, `fallbacks=0`, `bytesIn=144000`, `bytesOut=128000` per record at `b8d9251`). Timing was printed only and is not treated as a speedup or throughput result. Keep the chosen-worker placement/rehome routes and `bench/placement.sh` with the limits below.

## Limits

- Local loopback only (`127.0.0.1`); no external network, HTTP codec, or `sc-http-lean` ceiling is measured or claimed.
- Placement correctness does not imply throughput; timing fields are printed only and not asserted, and no timing threshold, headline ratio, or throughput guarantee is derived from them.
- Serve arms share the same loopback Python client and framed body; the client is started after the announce callback, and client startup plus exchange time is included identically in the `elapsedNs` span of `serve-general` and the rehomed arms. Queued timing includes gate release through completion and join observation; setup is outside the timed span.
- Direct hits/fallbacks describe only these suite shapes and bodies; they do not predict other traffic shapes or payloads.
- Multi-target distribution is round-robin by accepted ordinal (queued: caller index over the non-empty target list; serve: accepted connection ordinal, with a stop-retired connection consuming no ordinal); the observed `w1`/`w2` counts are placement counts, not a fairness claim.
- The home-wake observation is a callback/dispatch count for accepted home pushes, not a proof of scheduler fairness or latency.
- Run-to-run drift of about ±30% is treated as normal for this paired design; only same-invocation paired readings at commit `b8d9251` are compared, and records from another commit are never substituted.
- Host load ranges are context from the records, not a controlled variable. The raw file has no per-record wall-clock timestamp; the UTC window comes from commit/file metadata.
