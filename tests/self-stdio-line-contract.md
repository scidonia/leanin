# Self-stdio line protocol contract

The subject is the self-stdio line protocol surface: `LeanIn.Net.SelfStdio.sendWhole` (a whole-send write over a
`ConnectedStream` that refuses a short accept with the typed voice `shortWriteMessage`, matched by `isShortWrite`,
and flushes only after a full write completes), `LeanIn.Net.SelfStdio.sendLine` (the line emit that appends `\n`),
and `LeanIn.Net.SelfStdio.stdinReader` (the adopted self-stdin wrapped through `BufReader.create` and
`Pipe.connectedStream`), together with the line-read behavior `BufReader.readLine` carries unchanged. The public
executable is `selfStdioLineTest` (`LeanIn.Exe.SelfStdioLineDriver`): `<mode>` is one of `SL1`, `SL2`, `SL3`,
`SL3-read`, `SL4`, `SL5`.

```
nix develop -c lake build selfStdioLineTest
nix develop -c bash tests/self-stdio-line-contract.sh SL1
nix develop -c bash tests/self-stdio-line-contract.sh SL2
nix develop -c bash tests/self-stdio-line-contract.sh SL3
nix develop -c bash tests/self-stdio-line-contract.sh SL4
nix develop -c bash tests/self-stdio-line-contract.sh SL5
```

Each driver mode prints its structured `record:selfstdioline|case=<id>|...` line(s) on stdout using
`|`-separated named fields. `SL1` prints two records distinguished by `leg` (`short` then `full`); `SL2`, `SL4`
and `SL5` print one record; `SL3`'s child (`SL3-read`) prints one record per payload leg in the order `alpha`,
`oversize`, `crlf`, `bareCR` when the stream carries all four legs, and only the `alpha` record when the stream
ends before the oversize leg (the affirmative control). The fixture is `tests/self-stdio-line-contract.sh`; it
invokes the public executable and parses every record field by field, rejecting a missing, repeated, empty,
reordered or malformed field. No network service, model or live clock is reached: the only inputs are local pipes
the fixture wires between the driver processes, temporary files, and the driver's own standard descriptors.

## Records

```
record:selfstdioline|case=SL1|leg=short|shortWrite=<yes|no>|accepted=<n>|size=<n>|ops=<list>
record:selfstdioline|case=SL1|leg=full|shortWrite=<yes|no>|accepted=<n>|size=<n>|ops=<list>
record:selfstdioline|case=SL2|ops=<list>|accepted=<n>|size=<n>|opLog=<list>
record:selfstdioline|case=SL3|leg=alpha|outcome=<found|eof|capped>|bytes=<n>|hex=<hex>|delimiter=<decision>
record:selfstdioline|case=SL3|leg=oversize|first=<found|eof|capped>|retry=<found|eof|capped>|bytes=<n>|hex=<hex>|delimiter=<decision>
record:selfstdioline|case=SL3|leg=crlf|outcome=<found|eof|capped>|stripped=<yes|no>|bytes=<n>|hex=<hex>|delimiter=<decision>
record:selfstdioline|case=SL3|leg=bareCR|outcome=<found|eof|capped>|stripped=<yes|no>|bytes=<n>|hex=<hex>|delimiter=<decision>
record:selfstdioline|case=SL4|variant=plain|plainFirst=<ok|refused>|plainSecond=<ok|refused>|plainSecondVoice=<voice>
record:selfstdioline|case=SL4|variant=carrier|carrierFirst=<ok|refused>|carrierSecond=<ok|refused>
record:selfstdioline|case=SL5|lines=<n>|echoed=<n>|cappedResponses=<n>|exitReason=<capped|eof>|eof=<yes|no>
```

In `SL1` the three `size`/`accepted` fields are decimal byte counts and `ops` lists the stub's high-level
operations in call order (`write` or `write,flush`). In `SL2` `opLog` lists the stub's low-level log entries in
order separated by commas: `write-start`, `write-end:<accepted>` and `flush`. In `SL3` `bytes` is the number of
bytes the `readLine` found result consumed from the stream including its trailing delimiter; `hex` is the
lowercase even-length hexadecimal encoding of the returned line bytes (after `readLine`'s line-break stripping);
and `delimiter` is the adopted delimiter-decision token
`strip-lf-and-one-cr` (the line break is stripped: the single trailing `\n` and at most one preceding `\r`; a bare
`\r` is never stripped). In `SL4` `variant=plain` and `variant=carrier` are the two separate invocation records;
`plainSecondVoice` carries the driver's captured error message verbatim, and the fixture derives `claimVerified`
from both legs' outcomes. In `SL5` `lines`, `echoed` and `cappedResponses` are decimal counts.

The shell binds every compared value to its named field. Exit statuses: `0` the scenario's `Then` holds; `1` the
scenario's own `Then` failed (a named field relation or a captured-byte relation did not hold, or the driver
reported its own scenario assertion failed); `2` a setup condition before the assertion (the executable is
missing, an invocation failed, the watchdog expired, a record is missing/repeated/malformed, or an affirmative
control was false). The watchdog bounds a hang only and is never the scenario's result.

## Base observation (all five scenarios)

The nominated base is `c7d0742f2bf44ad7647f976f23b41e6f00593ec4`. The intended boundary — the `selfStdioLineTest`
executable and every `SL` mode — does not exist at base under any name. No manufactured cut is staged.

* **Absent mode/record vocabulary under any name.** On the pristine base tree,
  `grep -RIn -- 'selfstdioline|SelfStdioLineDriver|selfStdioLineTest' LeanIn tests c` exited `1` with zero
  matches. The equivalent alternation check `grep -RInE -- 'selfstdioline|SelfStdioLineDriver|selfStdioLineTest'
  LeanIn tests c` also exited `1` with zero matches.
* **Equivalent-exposure search with its affirmative control.** On the pristine base tree,
  `grep -RIn -- 'connectedStream' LeanIn tests` exited `0` with 133 matches (for example
  `LeanIn/Exe/BufReaderTest.lean:772`), and `grep -RIn -- 'readLine' LeanIn tests` exited `0` with matches
  including `LeanIn/Net/BufReader.lean:373` (`def readLine`), `LeanIn/Net/BufReader.lean:384` (`def readLine?`)
  and `LeanIn/Exe/BufReaderTest.lean:598` (`reader.readLine 32`). Those are the #182 dictionary and the #184
  reader — neighboring boundaries, not this one under another name. (The literal search
  `grep -RIn -- 'BufReader.readLine' LeanIn tests` exited `1` with zero matches at base; the equivalent-exposure
  positive control is the same search form over `connectedStream` and `readLine`, whose matches are recorded
  above.)
* **Run-level affirmative control, same revision.** `NETUV_RAW_CHECK=1 nix develop -c lake exe controls
  --raw-registry` exited `0` with its tail
  `raw registry: register/take/no-double-take/replace/withdraw, live count 0 -- ok`, proving the fixture's
  executable path and harness machinery work at the same revision where the `SL` modes are absent.
* **The drafted fixture at base.** Running `nix develop -c bash tests/self-stdio-line-contract.sh` for each of
  `SL1`, `SL2`, `SL3`, `SL4`, `SL5` against the base tree exits `2` with
  `self-stdio-line-contract: SETUP ERROR: missing executable: .lake/build/bin/selfStdioLineTest` and the
  build hint — the recorded absent-mode shape (missing executable before any mode is invoked), never a `Then`
  failure and never an assertion red. No pre-fix red is manufactured for this `new surface`; the approved
  contracts are pinned and green on the final bytes.

**Reachability:** `new surface` (all five scenarios).

## SL1 — a short accept is a typed refusal with no flush after it

**Actor.** One `selfStdioLineTest SL1` process.

**Boundary.** The driver's stdout record lines and the captured stderr error line, external to the stub's
internals.

**Given.** A scripted in-process stub `ConnectedStream IO.Error StubConn` (same record type; no real fd):
`write` returns accepted `3` of a fixed 10-byte payload on the short leg and the full `10` of the same 10-byte
payload on the control leg; `flush` appends its entry to an `IO.Ref` op-log; `read` and `close` are inert. The
driver runs the short leg, catches the refused send, and runs the full-accept leg in the same process through the
same stub driver and record path.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-line-contract.sh SL1`, which invokes
`.lake/build/bin/selfStdioLineTest SL1` with stdout and stderr captured and parses both records and the stderr
error line.

**Then.** The `leg=short` record binds `shortWrite=yes`, `accepted=3`, `size=10`, `ops=write` (no `flush` entry
after the refusal), and the captured stderr error message is exactly the typed voice built from that record's own
accepted and size fields: `Net.SelfStdio: write accepted <accepted> of <size> bytes` (never retyped
independently). The `leg=full` control record binds `shortWrite=no`, `accepted=10`, `size=10`, `ops=write,flush`
with no error on stderr. A silent partial send, a missing typed refusal, a flush after the refusal, or a voice
that disagrees with the record's own accepted/size fields fails the comparison.

**Detector bindings.** Each record's `leg`, `shortWrite`, `accepted`, `size` and `ops` fields are bound in order
and checked as the named field; accepted and size are validated decimal counts; the expected stderr voice is
derived from the short record's bound `accepted` and `size` fields.

**Affirmative control, same run.** The `leg=full` second leg accepts the full 10-byte size through the same
stub, detector and record grammar and must record `shortWrite=no`, `accepted=size=10`, `ops=write,flush` with no
error; a false control is a setup failure. It proves the detector distinguishes a short accept from a full one.

**Mock shape.** Scripted stub `ConnectedStream IO.Error StubConn` recording its op-log in an `IO.Ref`; no real
fd.

**Why.** The whole-send primitive must make a short accept visible as the typed refusal and must not flush a
write the carrier refused, while a full accept flushes and reports the accepted count.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`selfStdioLineTest` executable is absent and the fixture reports its missing-executable setup shape (exit 2).
**Focused command:** `nix develop -c bash tests/self-stdio-line-contract.sh SL1` (after
`nix develop -c lake build selfStdioLineTest`).

## SL2 — a full send flushes strictly after the write completes

**Actor.** One `selfStdioLineTest SL2` process.

**Boundary.** The driver's stdout record line, external to the stub's internals.

**Given.** A scripted full-accept stub `ConnectedStream IO.Error StubConn` over a fixed 10-byte payload whose
op-log records `write-start`, `write-end:<accepted>` (accepted `10`) and `flush` in that order, in an `IO.Ref`;
`read` and `close` are inert.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-line-contract.sh SL2`, which invokes
`.lake/build/bin/selfStdioLineTest SL2` with stdout and stderr captured and parses the record and its op-log
field.

**Then.** The record binds `ops=write,flush`, `accepted=size`, with `accepted=10` and `size=10`, and
`opLog=write-start,write-end:10,flush`: the log begins with `write-start`, then `write-end` whose accepted count
equals the record's `accepted` field, and only after that `flush`. The driver exits `0` with empty stderr (no
throw). A flush recorded before `write-end`, a duplicate or missing log entry, or an accepted/size disagreement
fails the comparison.

**Detector bindings.** The record's `ops`, `accepted`, `size` and `opLog` fields are bound; `accepted`, `size`
and the `write-end` count are validated decimal; `opLog` is split on commas and bound to exactly three ordered
entries, with the `write-end:<n>` accepted count bound to the record's `accepted` field.

**Note on observability.** Over the real `Pipe.connectedStream` pair `flush` is a no-op completing on delivery
(`Pipe.lean:40`), so flush *ordering* relative to write completion is observable only through this scripted
op-log stub.

**Mock shape.** Scripted full-accept stub `ConnectedStream IO.Error StubConn` with its ordered op-log in an
`IO.Ref`; no real fd.

**Why.** The whole-send primitive must issue its flush only after the write has completed, not before or
concurrently, and report the accepted count.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`selfStdioLineTest` executable is absent and the fixture reports its missing-executable setup shape (exit 2).
**Focused command:** `nix develop -c bash tests/self-stdio-line-contract.sh SL2` (after
`nix develop -c lake build selfStdioLineTest`).

## SL3 — capped line read over the real self-stdio pair, with the delimiter decision recorded

**Actor.** Two fixture-wired processes: `selfStdioLineTest SL3` (parent; adopts `selfStdout` and sends the
scripted payload legs through `sendLine`) piped into `selfStdioLineTest SL3-read` (child; reads lines through
`SelfStdio.stdinReader`).

**Boundary.** The parent's real fd 1 → OS pipe → the child's real fd 0; no in-process shadow connects them.

**Given.** Four payload legs sent by the parent with `sendLine` (which appends `\n`):
(a) payload `SL3-ALPHA`, wire line `SL3-ALPHA\n`;
(b) payload of exactly 5000 characters (`SL3-BIG-` followed by 4992 `x` characters), wire line 5001 bytes
including `\n`;
(c) payload `SL3-CRLF\r`, wire line `SL3-CRLF\r\n`;
(d) payload `SL3-BARE\rCR`, wire line `SL3-BARE\rCR\n`.
The child reads leg (a) with `readLine 4096`; reads leg (b) first with `readLine 4096` (capped), then retries
with `readLine 8192` (found); reads leg (c) with `readLine 4096`; reads leg (d) with `readLine 4096`. On a
stream ending before a leg (the control), the child stops cleanly without emitting that leg's record.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-line-contract.sh SL3`, which pipes the parent
process into the child process and parses the child's four leg records in order, deriving every expected hex and
byte count from the fixture's own payload strings.

**Then.** The child's records bind:
* `leg=alpha`: `outcome=found`, `bytes=10` (`SL3-ALPHA\n` scanned), `hex` equal to the hex of `SL3-ALPHA`;
* `leg=oversize`: `first=capped`, `retry=found`, `bytes=5001`, `hex` equal to the hex of the 5000-character
  payload; the capped first call restored every scanned byte, so the retry returned the complete line and the
  next leg was unaffected. The `first=capped` outcome itself is the multi-window evidence: a 5001-byte line
  cannot be consumed in one ≤4096-byte scan window, so the cap can only arise after the scan crossed window
  boundaries;
* `leg=crlf`: `outcome=found`, `stripped=yes`, `bytes=10` (`SL3-CRLF\r\n` scanned), `hex` equal to the hex of
  `SL3-CRLF` (the `\r\n` pair stripped);
* `leg=bareCR`: `outcome=found`, `stripped=no`, `bytes=12` (`SL3-BARE\rCR\n` scanned), `hex` equal to the hex of
  `SL3-BARE\rCR` (the mid-line bare `\r` preserved);
* every leg record carries the delimiter decision field `delimiter=strip-lf-and-one-cr`, recording the adopted
  `BufReader.readLine` semantics: `found` strips the single trailing `\n` and at most one preceding `\r`, a bare
  `\r` is never stripped, `capped` restores every scanned byte, and `eof` carries bytes as-is.

**Detector bindings.** Each leg record is parsed field by field with its named shape; `bytes` is validated as a
decimal count and compared to the length of the fixture-derived scanned line (including its delimiter), `hex` is
validated lowercase even-length hex and byte-compared against the fixture-derived hex of the expected returned
line (including the oversize payload hex constructed by the fixture), and `delimiter` is bound to
`strip-lf-and-one-cr`. Legs are bound in order `alpha`, `oversize`, `crlf`, `bareCR`. No fill-count field is
bound or asserted.

**Affirmative control, same run.** The fixture runs
`printf 'SL3-ALPHA\n' | .lake/build/bin/selfStdioLineTest SL3-read` — the identical child reader mode and
record detector reading a plain shell `printf` into its real fd 0, with no adoption on the source side — and
requires the single `leg=alpha` record to bind `outcome=found`, `bytes=10`, `hex` equal to the hex of
`SL3-ALPHA`, and the same `delimiter` value, exiting `0`. A failed control is a setup failure.

**Mock shape.** None — the parent's real fd 1 is piped to the child's real fd 0.

**Why.** The line reader over the real self-stdio pair must enforce the cap visibly with restoration across the
real OS pipe, preserve the delimiter rule byte-for-byte, and expose truncation and retry at the public record
boundary. A 5001-byte line cannot be consumed in one ≤4096-byte scan window, so `first=capped` can only arise
after the scan crossed window boundaries, and the retry's `found` with byte-equal bytes proves restoration
across them. Underlying fill counts are scheduling-dependent over the real pair (read-ahead can retain oversize
bytes in `unread` across legs, and both fill counts were observed at base), so fill counts are deliberately not
asserted here; the delimiter-straddling rescan rule has its deterministic scripted-source pin in RU1
(`tests/bufreader-recvuntil-contract.md`).

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`selfStdioLineTest` executable is absent and the fixture reports its missing-executable setup shape (exit 2).
**Focused command:** `nix develop -c bash tests/self-stdio-line-contract.sh SL3` (after
`nix develop -c lake build selfStdioLineTest`).

## SL4 — adopting self-stdio under plain `Runtime.run` versus a carrier loop

**Actor.** Two driver invocations in one fixture run: `selfStdioLineTest SL4 plain` and
`selfStdioLineTest SL4 carrier`.

**Boundary.** Each driver's stdout record line and captured stdout bytes, with each process's stdout and stderr
captured by the fixture.

**Given.** The adoption singleton cell is process-global per end, so a single process cannot run the plain leg
and then the carrier leg — the plain leg's adoption binds `selfStdout` to its freed fresh loop and a later
carrier-leg re-await refuses too. The fixture therefore runs the two legs as separate processes in one fixture
run, preserving the same-run contrast at fixture level (the spike's probes B and C are separate processes).
`SL4 plain` runs two sequential plain `Runtime.run e` calls — the first awaits `selfStdout` and writes `P1\n`,
the second re-awaits the stored self-stdout connection and writes `P2\n`. `SL4 carrier` runs
`withCarrierLoop fun lp => ...` with two sequential `runOn lp e` calls on the same carrier loop, each
re-awaiting the stored connection and writing its payload (`C1\n` then `C2\n`). Both legs stay on `selfStdout`;
no `selfStderr` substitution is used. The doc-comment claim the scenario verifies, quoted verbatim:

> adopting self-stdio under plain `Runtime.run` supports a complete single-run exchange (the fresh branch
> registers and drives a loop for the calling thread, `Basic.lean:800-815`), but that loop is released when
> `run` returns (`shutdownAndFree` in `finally`) while the adoption's singleton cell keeps returning the stored
> connection — a later plain `run` re-returns it and its first operation fails with
> `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation
> cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop`. Carrying
> the adopted connection across calls requires `Runtime.withCarrierLoop` plus repeated `Runtime.runOn lp e` (loop
> lifetime spans the continuation, `Basic.lean:881-893`).

**When.** The fixture runs `nix develop -c bash tests/self-stdio-line-contract.sh SL4`, which invokes both
`.lake/build/bin/selfStdioLineTest SL4 plain` and `.lake/build/bin/selfStdioLineTest SL4 carrier` in one
fixture run, capturing each process's stdout and stderr, and parses the single record line from each.

**Then.** The `variant=plain` record binds `plainFirst=ok`, `plainSecond=refused`, and
`plainSecondVoice=Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop` byte-compared to the documented voice. The
`variant=carrier` record binds `carrierFirst=ok` and `carrierSecond=ok`. The fixture computes `claimVerified=yes`
from both legs' outcomes together: all four leg outcomes hold and the plain second-run voice equals the
documented voice. At the captured stdout boundary, the plain process's stdout with its single record line removed
is byte-equal to `P1\n` (`P2` never delivered), and the carrier process's stdout with its record line removed is
byte-equal to `C1\nC2\n`. A driver that reports `plainFirst=ok` without actually writing, a second plain write
that succeeds, a different voice, a carrier-loop leg that refuses, or a record shaped for the wrong leg fails
the comparison.

**Detector bindings.** Each invocation yields one record with its named shape (`variant`, `plainFirst`,
`plainSecond`, `plainSecondVoice` for `plain`; `variant`, `carrierFirst`, `carrierSecond` for `carrier`); every
field is bound by name, `plainSecondVoice` is compared byte-for-byte with the documented voice string, and
`claimVerified` is derived as the conjunction of both records' relations. The fixture also removes each
process's single record line from the captured stdout and compares the remaining bytes with `cmp` against the
expected files derived from the scripted writes (`P1\n` and `C1\nC2\n`).

**In-run contrast.** Both legs run in one fixture run as separate processes because the singleton cell is
process-global: `carrier` is the presence control for `plain`'s second-run refusal, showing the same real
adopted self-stdout connection works across calls when a carrier loop spans them and fails only when the plain
`run` released its loop.

**Mock shape.** None — real adopted connections and real standard descriptors across two driver processes; the
fixture captures each process's stdout and stderr files.

**Why.** The carrier-loop requirement stated on the adoption-facing surface is the verified contrast: the
singleton returns the stored connection after a plain `run` releases its loop, so a later plain `run` fails
with the documented `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop` voice, while `withCarrierLoop` plus repeated
`runOn` keeps it usable. Separate processes preserve the contrast without conflating the process-global
singleton cell, and the captured stdout bytes bind the writes to the process's real fd 1 rather than trusting
only the record's outcome fields.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`selfStdioLineTest` executable is absent and the fixture reports its missing-executable setup shape (exit 2).
**Focused command:** `nix develop -c bash tests/self-stdio-line-contract.sh SL4` (after
`nix develop -c lake build selfStdioLineTest`).

## SL5 — demo-grade REPL body end-to-end

**Actor.** One `selfStdioLineTest SL5` process whose program under test is the demo-grade eleven-domain-line
REPL body: `stream := Pipe.connectedStream`; `out ← Runtime.selfStdout`; `lines ← SelfStdio.stdinReader`; a
`while` loop on `lines.readLine 4096` sending `repl: {textOf line}` through `SelfStdio.sendLine` on `found`,
sending `repl: line too long` on `capped` and ending the loop, and stopping on `eof` (only the driver's
executor/entry scaffolding sits around that body).

**Boundary.** The process's real fd 0 (fixture-fed scripted lines through a pipe) and real fd 1 (captured by the
fixture).

**Given.** The fixture feeds four lines then end of stream on real fd 0: three normal lines
`SL5-LINE-ONE`, `SL5-LINE-TWO`, `SL5-LINE-THREE`, then one oversize line of 5000 characters (`SL5-BIG-`
followed by 4992 `x` characters), then EOF. The fixture routes the scripted input through a pipe
(`cat "$input" | selfStdioLineTest SL5`), not a regular-file redirect: adopting `selfStdin` with a
regular-file descriptor 0 aborts (exit 134) — a pre-existing base behavior of the #182 adoption surface,
reproduced with the landed `controls --self-stdio SS6-read` (same abort on a regular-file fd 0, clean record on
a pipe), not an N6 regression and not fixable within this item; do not simplify the fixture back to the
aborting redirect. The over-cap line is a typed read failure the REPL answers by sending its too-long
diagnostic and ending the loop (consumer posture); the loop never reaches EOF.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-line-contract.sh SL5`, which invokes
`.lake/build/bin/selfStdioLineTest SL5` with the scripted input piped to its stdin, captures stdout and stderr,
parses the single record line, removes that record line from the captured stdout, and compares the remaining
response bytes with the expected responses derived from the fixture's own input lines.

**Then.** The captured response bytes, with the single `record:selfstdioline|case=SL5|` line removed, are
byte-equal to the expected responses derived from the fixture's input lines: `repl: SL5-LINE-ONE\n`,
`repl: SL5-LINE-TWO\n`, `repl: SL5-LINE-THREE\n`, and `repl: line too long\n` (one diagnostic for the capped read). The record binds
`lines=4`, `echoed=3`, `cappedResponses=1`, `exitReason=capped`, `eof=no` (the loop ended on the capped outcome;
EOF was never reached).

**Detector bindings.** The record's `lines`, `echoed`, `cappedResponses`, `exitReason` and `eof` fields are bound
by name with decimal validation on the counts; the response stream is compared byte-for-byte (`cmp`) against the
expected file derived from the fixture's input lines, not by token presence.

**Mock shape.** None — real fd 0 scripted input and real fd 1 capture.

**Why.** The demo-grade REPL shape must be expressible using only the line-protocol primitives end to end, with
normal lines echoed, a capped oversize line answered with the visible too-long response and ending the loop, and
EOF ending the loop when reached.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`selfStdioLineTest` executable is absent and the fixture reports its missing-executable setup shape (exit 2).
**Focused command:** `nix develop -c bash tests/self-stdio-line-contract.sh SL5` (after
`nix develop -c lake build selfStdioLineTest`).
