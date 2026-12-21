# Wait-path sleep-polling source contract

This contract pins that the seven targeted wait functions no longer poll with `IO.sleep`: the driver
drain waits, the carrier wait and pinned-carrier-loop wait, and the executor's finished and
post-stop drain waits. The check is a pure shell text scan of the repository source tree: no Lean
executable is built or run, no socket is opened, no live clock is read, and no external system is
reached.

## AP1 — the seven targeted wait function blocks contain no IO.sleep call

**Actor.** The contract fixture's source-boundary detector runner (shell script).

**Boundary.** The source blocks of the seven named wait functions in the tree rooted at
`LEANIN_ROOT` (when set) or the repository root derived from the fixture script's own path:

- `LeanIn/Runtime/Driver.lean` — `def blockOnWith`
- `LeanIn/Runtime/Driver.lean` — `def blockOnIo`
- `LeanIn/Runtime/Driver.lean` — `def blockOnCarrierLoop`
- `LeanIn/Runtime/Net.lean` — `private def waitCarriers`
- `LeanIn/Runtime/Net.lean` — `private def blockOnPinnedCarrierLoop`
- `LeanIn/Sched/Executor.lean` — `def Executor.waitFinished`
- `LeanIn/Sched/Executor.lean` — `def Executor.drainAfterStop`

Explicitly excluded: `LeanIn/Runtime/Io.lean` — `CarrierLoop.beginStopAndDrainRehomeDeliveries`,
which keeps a documented bounded 1 ms native-drive cadence because a pure condition wait there could
deadlock the delivery it must drive; and every other `IO.sleep` site in runtime, test or executable
files.

**Given.** A repository tree whose three source files contain each target declaration exactly once
at column 0. A block starts at that declaration line and ends immediately before the next non-empty
column-0 line beginning a top-level Lean command or comment (`def `, `private def `, `partial def `,
`protected def `, `theorem `, `lemma `, `structure `, `inductive `, `opaque `, `abbrev `,
`instance `, `namespace `, `end `, `section `, `mutual `, `@[`, `/--`, `/-!`, `#`) or end of file.
Extraction must find exactly seven non-empty blocks; a missing, duplicate or empty block is a setup
error (exit `2`). Before counting, each block is passed through the same state-machine comment
stripper that removes `--` line comments and nested `/- ... -/` block comments. The detector counts
comment-stripped lines matching `(^|[^A-Za-z0-9_])IO\.sleep([^A-Za-z0-9_]|$)`.

**When.** Run `bash tests/async-wait-contract.sh AP1` (or, through the dev shell,
`nix develop -c bash tests/async-wait-contract.sh AP1`). With `LEANIN_ROOT=<tree>` the same fixture
bytes scan that tree instead; the fixture does not change directory and reports the root it used on
stderr.

**Then.** The fixture's own assertion is

```
clean == 7 && sleepHits == 0 && affirmative == yes && nearMiss == clean
```

and the invocation exits `0` only when it holds. Both controls run in the same invocation on the
same scanner: an affirmative synthetic block with `IO.sleep 1` in code must report exactly one hit,
and a near-miss synthetic block with only `-- IO.sleep 1` in a comment plus an `IO.sleepy`
identifier must report zero hits. A control that does not hold is a setup error (exit `2`). The
record parser also self-tests its canonical record and rejects malformed near misses (exit `2` on a
self-test failure). On a well-formed record whose assertion fails, the fixture exits `1`.

**Record.** Exactly one record line is printed on stdout, with these fields in this order, no
trailing `|`, nonempty and unique:

```
record:asyncwait|case=AP1|targeted=7|clean=<n>|sleepHits=<n>|affirmative=<yes|no>|nearMiss=<clean|flagged>
```

`targeted` is the constant `7`; `clean` is the number of targeted blocks with zero code hits;
`sleepHits` is the sum of code hit lines across the seven blocks; `affirmative=yes` records that the
affirmative control was flagged; `nearMiss=clean` records that the comment-only near-miss snippet
reported zero hits. An absent, repeated, extra, reordered, empty or malformed record is a setup
error (exit `2`). Diagnostic lines naming the root and each block's hit count are written to stderr
and are not record lines.

**Reachability.** `red` at base `260dfda1988fcfa342b0ff178bab494389675663`.

**Base observation.** In an isolated extraction of `260dfda1988fcfa342b0ff178bab494389675663`
(`git archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C <fresh temporary directory
outside the repository>`), the seven targeted blocks contain seven code `IO.sleep 1` sites —
`Driver.lean:128,174,206`, `Net.lean:3939,6618`, `Executor.lean:1780,1987` — so the fixture prints

```
record:asyncwait|case=AP1|targeted=7|clean=0|sleepHits=7|affirmative=yes|nearMiss=clean
```

and exits `1` because its own zero-sleep assertion fails. No reconstructed or altered tree is used:
the failure is observed on unchanged base source. After the wait-path change, the same bytes report
`targeted=7|clean=7|sleepHits=0|affirmative=yes|nearMiss=clean` and exit `0`.

**Limits.** A static text detector cannot prove runtime latency, wake correctness, absence of
indirect sleeps, or that a wait blocks correctly; behavioral preservation is covered by the existing
executor, wake, stop-drain, scope-cancel, deadline and per-carrier-loop contracts. The detector does
not inspect the excluded `CarrierLoop.beginStopAndDrainRehomeDeliveries` 1 ms cadence, which is
documented as a residual bounded native-drive limit. No elapsed time or live clock is used.

**Paths.**

- `tests/async-wait-contract.md`
- `tests/async-wait-contract.sh`

**Command.**

```sh
nix develop -c bash tests/async-wait-contract.sh AP1
```

The fixture is pure shell and needs no build, so `bash tests/async-wait-contract.sh AP1` is
equivalent. To scan another tree with the same bytes:

```sh
LEANIN_ROOT=<tree> bash tests/async-wait-contract.sh AP1
```

**Exit codes.**

| status | meaning |
| ------ | ------- |
| 0 | the well-formed record's assertion holds: `clean=7`, `sleepHits=0`, `affirmative=yes`, `nearMiss=clean` |
| 1 | the well-formed record's assertion failed (one or more code `IO.sleep` hits in a targeted block, or a mismatched assertion field) |
| 2 | a setup condition before the assertion: unknown selector, absent root or source file, missing/duplicate/empty block, failed affirmative or near-miss control, record parser self-test failure, or absent/repeated/malformed record |
