# Caller-owned stdio descriptor contract

The public executable is `processTest`. This family pins `LeanIn.Net.Process.spawn`'s three caller-owned
descriptor options (`stdinFd`/`stdoutFd`/`stderrFd : Option Nat`), where `none` keeps today's managed pipe and
`some fd` wires the child's channel to a duplicate of the caller's descriptor without allocating a connection
slot for it. Each scenario drives one `processTest sf<N>` invocation. The fixture stages a local file, opens it as
descriptor 7 in the shell (`exec 7<>file`), and invokes the driver with descriptor 7 inherited; the driver passes 7
to the public spawn option; the child writes through the inherited descriptor into the staged file; the fixture
reads the file back through a separate descriptor and the driver's stdout records. The inherited descriptor
arrives from the fixture rather than the library because `Pipe.End`'s descriptor sits behind a private spec and
`npUvPipePair` is private; the driver's argv names the fd number it was handed. No network, model live clock, or
shell parsing is involved. The adjacent `tests/stdio-fd-contract.sh` holds the assertions and owns the exit
statuses: `0` passes, `1` is the scenario's own `Then`, `2` is a setup failure, `124` is the watchdog expiry
(neither `Then` nor setup), and `137` is a SIGKILL termination (neither `Then` nor setup). **Mock shape: none.**

The sf modes emit these records:

```
process|spawn|route=default|case=<label>|result=ok|pid=<decimal>|stdin=<some|none>|stdout=<some|none>|stderr=<some|none>
process|stdio|route=default|case=<label>|op=write|channel=stdin|bytes=<hex>|accepted=<decimal>
process|stdio|route=default|case=<label>|op=bytes|channel=stderr|bytes=<hex>
process|wait|route=default|case=<label>|result=exited|status=<decimal>
```

On the spawn record, `some` names a managed pipe end returned by the accessor and `none` names a caller-owned
inherited slot; the record binds each of the three accessor kinds to its named field. The fixture parses these
records structurally and binds every compared value to its named field.

## Base observation (all three scenarios)

The nominated base is `854e362edb1e89d7e9318335ea93c66afa296386`. In an isolated copy made with
`git archive 854e362edb1e89d7e9318335ea93c66afa296386 | tar -x -C <temp dir>`:

* **Absent boundary under any name.** `LeanIn/Net/Process.lean:149-159` declares `spawn` with only
  `(file args cwd env)` and no descriptor option; `LeanIn/Net/Process.lean:119-128` `spawnProblem` has no fd
  validation; `LeanIn/Net/Process.lean:361-367` returns total `Conn` accessors; `LeanIn/Runtime/Io.lean:7515-7517`
  `processSpawn` accepts only `(file args cwd env)`; `LeanIn/Exe/ProcessTest.lean:2540-2562` has no
  `sf1`/`sf2`/`sf3` dispatch, and its usage line lists only the existing modes; `c/netuv.c:3553-3556` builds
  every stdio slot through `spawn_stdio_pipe` (`c/netuv.c:2011-2032`), which sets `UV_CREATE_PIPE` only.
* **Search and affirmative control.** From the isolated base copy,
  `grep -RIn -- 'stdinFd\|stdoutFd\|stderrFd\|UV_INHERIT_FD\|stdioFd' LeanIn c tests` produced no matches
  (exit `1`); the same grep form over the existing pipe route finds `spawn_stdio_pipe` at `c/netuv.c:2011` and
  `c/netuv.c:3554` (exit `0`). The base driver invocation
  `.lake/build/bin/processTest sf1 <tmp> <self> 7` with descriptor 7 inherited from a staged file was observed
  exiting `2` with stderr `processTest: usage: processTest c1|c2|c3|c4|c5|c6|c7|c8|c9|p1|p1b|p1c|p2|p2b|pp3|pp4|ss1|ss2|ss3|ss4 <report-dir> <self>`;
  the `sf2` and `sf3` invocations were observed identically. The modes and the descriptor boundary do not exist
  at base, so the sf scenarios cannot run there and no manufactured behavior cut is staged.
* **Equivalent-exposure control.** In the isolated base copy, after `nix develop -c lake build processTest`,
  `nix develop -c bash tests/process-contract.sh C6` was observed exiting `0` with `process-contract: C6 passed`.
  The same record-reading detector family therefore finds the existing pipe-based stdio boundary that the
  all-`none` case preserves.

## SF1 — an inherited output fd delivers the echo, and the caller's fd stays usable after the child exits

**Actor.** The `processTest sf1` driver process, acting as the library caller, launched by the fixture with
descriptor 7 inherited.

**Boundary.** Two calls to the public `LeanIn.Net.Process.spawn` with `stdinFd := none`, `stdoutFd := some 7`,
`stderrFd := none`, spawning the `child echo` program; the child's stdout is a duplicate of the caller's
descriptor 7. The fixture runs `nix develop -c bash tests/stdio-fd-contract.sh SF1`, which exercises
`.lake/build/bin/processTest sf1 <tmp> <self> 7` with descriptor 7 opened on a staged empty file.

**Given.** An empty staged file opened as `7<>file`; the `child echo` child mode, which writes the fixed stderr
banner `process-test-stderr-banner\n` and echoes stdin to stdout; the fixed 32-byte payload
`0123456789abcdef0123456789abcdef`; the absolute `self` executable path.

**When.** The driver performs two echo roundtrips in sequence. First it spawns `child echo` with stdout inherited
from fd 7, writes the payload to the pipe-backed stdin, reads the stderr banner through the pipe-backed stderr,
closes stdin, and waits for the child's exit (`case=sf1`). After that child exits, it repeats the spawn and the
same write/read/close/wait sequence reusing the same fd 7 (`case=sf1-reuse`).

**Then.** Eight stdout records appear, one four-record set per case, in order spawn, stdin write, stderr bytes and
wait, with the first wait before the second spawn:

* each spawn record has exactly the fields `route case result pid stdin stdout stderr`; `route=default`,
  `case=<label>`, `result=ok`, `pid` decimal, `stdin=some`, `stdout=none` and `stderr=some` — the inherited output
  slot reports `none` on the handle while the two managed pipe slots report `some`;
* each stdin write record names `route=default`, `case=<label>`, `op=write`, `channel=stdin`, `bytes` equal to
  the payload's hex, and `accepted=32`;
* each stderr bytes record names `route=default`, `case=<label>`, `op=bytes`, `channel=stderr`, and `bytes` equal
  to the banner's hex;
* each wait record reports `route=default`, `case=<label>`, `result=exited`, and `status=0`;
* the staged file, read back through a separate descriptor, holds exactly two payload echoes (`PAYLOAD` followed by
  `PAYLOAD`): the first child's echo landed through the inherited fd 7 and the second child's echo did the same
  after the first child exited. A runtime close of the caller-owned fd after the first child exits would make the
  second launch fail (`result=spawnFailed` with a native status) and the driver exit nonzero; an echo that
  bypassed fd 7 would leave the file byte relation wrong.

No value is matched by token presence: each compared value is bound to its named record field, and a missing,
repeated, malformed, empty or out-of-order record or field fails the `Then`.

**Reachability:** `new surface`.

**Base observation:** At `854e362edb1e89d7e9318335ea93c66afa296386` the fd-option boundary is absent under any
name: `LeanIn/Net/Process.lean:149-159` declares `spawn` with only `(file args cwd env)` and no descriptor
parameter, `LeanIn/Runtime/Io.lean:7515-7517` `processSpawn` accepts only `(file args cwd env)`,
`LeanIn/Exe/ProcessTest.lean:2540-2562` has no `sf1` dispatch, and `c/netuv.c:3553-3556` builds every stdio slot
through `spawn_stdio_pipe` (`c/netuv.c:2011-2032`, `UV_CREATE_PIPE` only). The base driver
`processTest sf1 <tmp> <self> 7` was observed exiting `2` with stderr
`processTest: usage: processTest c1|c2|c3|c4|c5|c6|c7|c8|c9|p1|p1b|p1c|p2|p2b|pp3|pp4|ss1|ss2|ss3|ss4 <report-dir> <self>`,
confirming the mode and boundary do not exist at base; no manufactured cut was staged. The equivalent-exposure
control in the isolated base copy, `nix develop -c bash tests/process-contract.sh C6` after
`nix develop -c lake build processTest`, was observed exiting `0` with `process-contract: C6 passed`, showing the
same record-reading detector family finds the existing pipe-based stdio boundary the all-`none` case preserves.
The fd-name absence search produced no matches while the same grep form found the existing `spawn_stdio_pipe`
route at `c/netuv.c:2011` and `c/netuv.c:3554`. **Mock shape:** none. **Focused command:**
`nix develop -c bash tests/stdio-fd-contract.sh SF1` (after `nix develop -c lake build processTest`).
**Exit status:** `0` pass; `1` the scenario's own `Then`; `2` setup failure; `124` watchdog expiry; `137` SIGKILL
termination.

## SF2 — mixed slots carry pipe and inherited channels in one spawn

**Actor.** The `processTest sf2` driver process, acting as the library caller, launched by the fixture with
descriptor 7 inherited.

**Boundary.** One call to the public `LeanIn.Net.Process.spawn` with `stdinFd := none` (a managed pipe),
`stdoutFd := some 7` (the inherited caller descriptor), and `stderrFd := none` (a managed pipe), spawning the
`child echo` program. The fixture runs `nix develop -c bash tests/stdio-fd-contract.sh SF2`, which exercises
`.lake/build/bin/processTest sf2 <tmp> <self> 7` with descriptor 7 opened on a staged empty file.

**Given.** An empty staged file opened as `7<>file`; the `child echo` child mode and its fixed stderr banner; the
fixed 32-byte payload; the absolute `self` executable path.

**When.** The driver spawns `child echo` with those mixed slot options, writes the payload to the pipe-backed
stdin, reads the stderr banner through the pipe-backed stderr, closes stdin, and waits for the child's exit.

**Then.** Four stdout records appear in order spawn, stdin write, stderr bytes and wait:

* the spawn record has exactly the fields `route case result pid stdin stdout stderr`, with `route=default`,
  `case=sf2`, `result=ok`, a decimal `pid`, `stdin=some`, `stdout=none` and `stderr=some`: the two `none` options
  yield managed pipe ends while the `some 7` option yields an inherited slot;
* the stdin write record names `op=write`, `channel=stdin`, `bytes` equal to the payload's hex and `accepted=32`;
* the stderr bytes record names `op=bytes`, `channel=stderr` and `bytes` equal to the banner's hex, read through
  the pipe end in the same spawn;
* the wait record reports `result=exited` with `status=0`;
* the staged file, read back through a separate descriptor, holds exactly one payload echo (`PAYLOAD`): the echo
  landed through the inherited fd 7 while the stdin and stderr pipe slots carried the payload and banner in the
  same launch.

The record set is parsed structurally with each value bound to its named field; a wrong slot kind, a missing or
repeated record, or a file that does not hold exactly the payload echo fails the `Then`.

**Reachability:** `new surface`.

**Base observation:** At `854e362edb1e89d7e9318335ea93c66afa296386` no fd input exists to mix with a pipe slot:
`LeanIn/Net/Process.lean:149-159` declares `spawn` with only `(file args cwd env)`;
`LeanIn/Runtime/Io.lean:7515-7517` `processSpawn` accepts only `(file args cwd env)`;
`LeanIn/Exe/ProcessTest.lean:2540-2562` has no `sf2` dispatch; `c/netuv.c:3553-3556` builds all three stdio
slots through `spawn_stdio_pipe` (`c/netuv.c:2011-2032`, `UV_CREATE_PIPE` only). The base driver
`processTest sf2 <tmp> <self> 7` was observed exiting `2` with stderr
`processTest: usage: processTest c1|c2|c3|c4|c5|c6|c7|c8|c9|p1|p1b|p1c|p2|p2b|pp3|pp4|ss1|ss2|ss3|ss4 <report-dir> <self>`,
confirming the mode and mixed-slot boundary do not exist at base; no manufactured cut was staged. The
equivalent-exposure control in the isolated base copy,
`nix develop -c bash tests/process-contract.sh C6` after `nix develop -c lake build processTest`, was observed
exiting `0` with `process-contract: C6 passed`, showing the same record-reading detector family finds the
existing pipe-based stdio boundary the all-`none` slots preserve. The fd-name absence search produced no matches
while the same grep form found the existing `spawn_stdio_pipe` route at `c/netuv.c:2011` and `c/netuv.c:3554`.
**Mock shape:** none. **Focused command:** `nix develop -c bash tests/stdio-fd-contract.sh SF2` (after
`nix develop -c lake build processTest`). **Exit status:** `0` pass; `1` the scenario's own `Then`; `2` setup
failure; `124` watchdog expiry; `137` SIGKILL termination.

## SF3 — the same fd on stdin, stdout and stderr shares one file description

**Actor.** The `processTest sf3` driver process, acting as the library caller, launched by the fixture with
descriptor 7 inherited.

**Boundary.** One call to the public `LeanIn.Net.Process.spawn` with `stdinFd = stdoutFd = stderrFd = some 7`,
spawning the `child echo3 32` program; the child reads its input from, echoes to, and writes its banner to the
same open file description behind fd 7. The fixture runs `nix develop -c bash tests/stdio-fd-contract.sh SF3`,
which exercises `.lake/build/bin/processTest sf3 <tmp> <self> 7` with descriptor 7 opened on a file pre-staged
with the payload.

**Given.** A staged file pre-filled with the 32-byte payload `0123456789abcdef0123456789abcdef` and then opened as
`7<>file`; the `child echo3 32` child mode, which reads exactly 32 bytes from stdin, writes them back to stdout,
writes the fixed stderr banner `process-test-stderr-banner\n`, and exits 0; the absolute `self` executable path.

**When.** The driver spawns `child echo3 32` with the same fd 7 on all three stdio options and waits for its
termination (it performs no standard-stream writes of its own).

**Then.** Two stdout records appear in order spawn then wait:

* the spawn record has exactly the fields `route case result pid stdin stdout stderr`, with `route=default`,
  `case=sf3`, `result=ok`, a decimal `pid`, and `stdin=none`, `stdout=none`, `stderr=none` — all three inherited
  slots report `none` on the handle;
* the wait record reports `route=default`, `case=sf3`, `result=exited` and `status=0`;
* the staged file, read back through a separate descriptor, holds exactly the pre-staged payload followed by the
  echo followed by the banner (`PAYLOAD` + `PAYLOAD` + `BANNER`) in that order. The shared file description
  means the child's 32-byte read advances the offset past the pre-staged payload, its echoed stdout write lands
  next, and its stderr banner write follows; any ordinary-file copy or separate description would place a write
  at offset 0 or leave only the pre-staged bytes and fail the exact byte relation.

Each compared value is bound to its named record field; a wrong slot kind, a missing or repeated record, or a file
whose exact bytes differ fails the `Then`.

**Reachability:** `new surface`.

**Base observation:** At `854e362edb1e89d7e9318335ea93c66afa296386` no descriptor option exists to pass once, let
alone on all three channels: `LeanIn/Net/Process.lean:149-159` declares `spawn` with only `(file args cwd env)`;
`LeanIn/Net/Process.lean:361-367` exposes total `Conn` accessors; `LeanIn/Runtime/Io.lean:7515-7517`
`processSpawn` accepts only `(file args cwd env)`; `LeanIn/Exe/ProcessTest.lean:2540-2562` has no `sf3` dispatch
and no `child echo3` mode; `c/netuv.c:3553-3556` builds all three stdio slots through `spawn_stdio_pipe`
(`c/netuv.c:2011-2032`, `UV_CREATE_PIPE` only). The base driver `processTest sf3 <tmp> <self> 7` was observed
exiting `2` with stderr
`processTest: usage: processTest c1|c2|c3|c4|c5|c6|c7|c8|c9|p1|p1b|p1c|p2|p2b|pp3|pp4|ss1|ss2|ss3|ss4 <report-dir> <self>`,
confirming the mode and three-fd boundary do not exist at base; no manufactured cut was staged. The
equivalent-exposure control in the isolated base copy,
`nix develop -c bash tests/process-contract.sh C6` after `nix develop -c lake build processTest`, was observed
exiting `0` with `process-contract: C6 passed`, showing the same record-reading detector family finds the
existing pipe-based stdio boundary the all-`none` slots preserve. The fd-name absence search produced no matches
while the same grep form found the existing `spawn_stdio_pipe` route at `c/netuv.c:2011` and `c/netuv.c:3554`.
**Mock shape:** none. **Focused command:** `nix develop -c bash tests/stdio-fd-contract.sh SF3` (after
`nix develop -c lake build processTest`). **Exit status:** `0` pass; `1` the scenario's own `Then`; `2` setup
failure; `124` watchdog expiry; `137` SIGKILL termination.

## Focused observation: local descriptor validation

The fixture's scenario record set does not drive the local-refusal posture, so the driver's own spawn records
were observed directly on the built executable:

* **Cannot fit the ABI range.** `nix develop -c .lake/build/bin/processTest sf1 <tmpdir> <self> 2147483648`
  exited `1` with stdout record
  `process|spawn|route=default|case=sf1|result=refused|message=Process.spawn: stdoutFd 2147483648 is outside the descriptor range (< 2^31)`
  and stderr `processTest|sf1|error=processTest: the sf1 echo child was not spawned`. The refusal names the
  offending option and arrives before a native launch; the driver's nonzero exit is its own requirement that an
  `sf1` child was spawned.
* **Well-formed descriptor not open.** `nix develop -c .lake/build/bin/processTest sf1 <tmpdir> <self> 900`
  (descriptor 900 closed) exited `1` with stdout record
  `process|spawn|route=default|case=sf1|result=spawnFailed|status=-9|name=<self absolute path>` and the same
  driver error on stderr: libuv's `EBADF` status (`-9`) reaches the caller as the typed `.spawnFailed` result
  rather than a local refusal.

## Command

Build the driver once in a clean checkout:

```bash
nix develop -c lake build processTest
```

Then run one scenario:

```bash
nix develop -c bash tests/stdio-fd-contract.sh SF1
```

Substitute `SF2` or `SF3` for `SF1`.
