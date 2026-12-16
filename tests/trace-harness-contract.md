# Trace-pairing harness contract

The subject is the reusable trace-pairing harness: the public `tracePair` executable (`LeanIn.Exe.TracePairing`)
over the library surface `LeanIn.Test.TracePairing`. The harness records a child program's observable trace at
its base revision into a self-describing artifact, replays the child against that artifact on a ported tree, and
fails on divergence — byte-exact stdout transcript comparison that names the first divergent line and its
differing fields, declared arm-count columns compared alongside the bytes, recorded exit status, and stderr.
The contract fixes the artifact format, the divergence report lines, the exit-code discipline, and six scenarios
TH1–TH6 at the public executable boundary.

```
nix develop -c lake build tracePair bufReaderTest selfStdioLineTest
nix develop -c lake build tracePair
nix develop -c bash tests/trace-harness-contract.sh TH1
nix develop -c bash tests/trace-harness-contract.sh TH2
nix develop -c bash tests/trace-harness-contract.sh TH3
nix develop -c bash tests/trace-harness-contract.sh TH4
nix develop -c bash tests/trace-harness-contract.sh TH5
nix develop -c bash tests/trace-harness-contract.sh TH6
```

No network service, model or live clock is reached: the scenarios drive a scripted bash fake in a temporary
directory (TH1–TH4), canned stdin staged in that directory, or two existing drivers through their directly built
binaries (TH5–TH6). Every subject invocation is bounded by the fixture watchdog (`LEANIN_WATCHDOG`, default 60 s).

## Command-line boundary

Flags precede `--`; everything after `--` is the child argv.

```
tracePair record --scenario <id> --base <rev> --out <path> [--column <label>=<prefix>:<field>]... [--stdin-file <path>] -- <cmd> [args...]
tracePair pair   --record <path> [--scenario <id>] [--stdin-file <path>] -- <cmd> [args...]
```

`pair` takes no `--column` flags: column declarations travel in the record artifact and are re-applied to the
replay transcript, so record and replay cannot drift apart. `record` refuses to overwrite an existing `--out`
(exit 2) so a committed record cannot be silently replaced; re-pinning deletes the old record deliberately first.
An argv element containing a literal newline is refused at record time (exit 2, naming the index). Without
`--stdin-file` the child's stdin is null; with it the file's bytes are written to the child's stdin and closed.

## Harness exit statuses

| status | meaning |
| --- | --- |
| `0` | `record` wrote the artifact; `pair` found no divergence |
| `1` | `pair` found a divergence, with the structured report below on stdout |
| `2` | setup: usage, unparseable record, refused overwrite, child spawn failure, missing stdin file, header/`--scenario` mismatch, or record-integrity self-check mismatch (reported on stderr) |

`record` stays quiet on stdout on success. `pair` prints a verdict record on **both** outcomes, exactly one stdout
line before any `trace-diverge` lines:

```
trace-pair|verdict=match|scenario=<id>|base=<rev>      (exit 0)
trace-pair|verdict=diverge|scenario=<id>|base=<rev>    (exit 1)
```

A consumer binds `verdict`, `scenario` and `base` from that line's named fields; the verdict is never inferred
from the exit status alone.

## Fixture exit statuses

| status | meaning |
| --- | --- |
| `0` | the scenario's `Then` holds |
| `1` | the scenario's own `Then` failed: a named artifact/report field relation did not hold, a clean-pair control arm diverged, or a corrupt arm did not diverge |
| `2` | setup only: missing executable or committed record, staged-file failure, malformed committed record header or column, or the subject reported its own setup failure (exit 2) |
| `124` | the subject outlived the bounded invocation (watchdog expiry; neither `Then` nor setup) |
| `137` | the subject was terminated by SIGKILL (neither `Then` nor setup) |

## Record artifact format

One text file: header and metadata lines, then raw byte sections whose lengths make the split unambiguous.

```
trace-record|scenario=<id>|base=<rev>|exit=<n>|bytes-out=<n>|bytes-err=<m>
trace-arg|<i>|<arg>
trace-column|label=<l>|where=<prefix>:<field>|value=<n>
trace-stdout
<bytes-out raw transcript bytes>
trace-stderr
<bytes-err raw bytes>
```

`trace-arg` lines are 0-based, one per child argv element. The header's `scenario`, `base`, `exit`,
`bytes-out` and `bytes-err` fields name the recorded run; `base` is the revision whose behavior the trace pins.
`trace-column` lines carry one declared arm-count extractor and the decimal integer it extracted from the
recorded stdout; each declaration is `<label>=<prefix>:<field>` split at the last `:`, with `<prefix>` a literal
stdout-line prefix and `<field>` a `k=v` token on that line. At record time the first matching line's first
`<field>=` token must be a decimal integer, otherwise `record` exits 2 naming the label.

## Pairing semantics and divergence report

Comparison order, first failure reported:

1. header/`--scenario` mismatch → setup exit 2;
2. record integrity self-check: every declared column re-extracted from the record's own stdout section must
   equal its recorded `value`, else `record-integrity|label=...` on stderr with exit 2;
3. stdout bytes byte-exact;
4. declared columns;
5. recorded exit status;
6. stderr bytes.

A port that changes only its exit status is a divergence (`kind=exit`). The machine-readable report on stdout
names each relation. Field values are escaped in this order: `\` → `\\`, then `|` → `\|`, then `\n` and `\r`,
and other non-printable bytes as `\xNN`:

**Pinned reading rule for `trace-pair` and `trace-diverge` lines.** Split the line on `|` **not** preceded by a
backslash, take each field's `key=value`, then unescape the value (`\\` → `\`, `\|` → `|`, `\n` → newline,
`\r` → carriage return, `\xNN` → the byte NN). A rendered transcript line's pipes therefore stay inside its
named `expected`/`replayed` field instead of delimiting fields.

```
trace-pair|verdict=diverge|scenario=<id>|base=<rev>
trace-diverge|kind=line-bytes|index=<1-based>|expected=<escaped>|replayed=<escaped>
trace-diverge|kind=line-fields|index=<n>|field=<k>|expected=<v>|replayed=<r>
trace-diverge|kind=line-lost|index=<n>|expected=<escaped>
trace-diverge|kind=line-extra|index=<n>|replayed=<escaped>
trace-diverge|kind=column|label=<l>|expected=<n>|replayed=<n|absent|rendered>
trace-diverge|kind=exit|expected=<n>|replayed=<m>
trace-diverge|kind=stderr|first-difference-byte=<i>|expected-bytes=<n>|replayed-bytes=<m>
```

Line splitting is on `\n`. The stdout divergence names the first divergent line and, when that line carries
`|k=v` fields, the differing fields (`kind=line-fields`, one line per differing field). A trailing-newline-only
difference (equal line lists) is reported `kind=line-bytes` at the final line index with the end-of-line fact in
the rendered values. Only a replay transcript that is a strict prefix of the recorded transcript is reported
`kind=line-lost`, naming the first missing index and the lost line's text; any other shape divergence is a first
divergent line. All declared column divergences are reported alongside a line divergence, then exit, then stderr
when nothing earlier failed.

## Scripted fake

TH1–TH4 share one bash fake staged in a temporary directory. Its argument `<leg>` selects `good`, `bytes`,
`count` or `loss`; its baseline stdout is fixed:

```
fake|start
fake|stats|count=7
fake|end
```

Stdin lines are echoed as `fake|stdin-echo|<line>`. Each corrupt leg injects exactly one defect: `bytes` prints
`fake|stat` where the baseline prints `fake|start`; `count` prints `fake|stats|count=8`; `loss` omits the final
`fake|end` line. No leg name appears in the transcript.

## Base observation (all six scenarios)

The nominated base is `6a7559941ef82575429410f585c5abc7a54d3b5f`. The intended boundary — a `tracePair`
executable driven by a trace-harness fixture — is genuinely absent at base under any name, so all six scenarios
are `new surface` and no pre-fix assertion red is manufactured; no cut is staged.

* **Absent target, module and fixture vocabulary under any name.** On the base tree, `grep -c tracePair` against
  `git show <base>:lakefile.lean` is `0` while the same pipeline parses existing `selfStdioLineTest` with a count
  of `1`; `git ls-tree -r --name-only <base> tests/ | grep -c 'trace-harness'` is `0` while the same pipeline
  finds `self-stdio-line-contract.sh` with a count of `1`; and
  `git ls-tree -r --name-only <base> LeanIn/Test/ LeanIn/Exe/ | grep -ci 'pairing\|tracepair'` is `0` while the
  same pipeline finds `Machines.lean` with a count of `1`. The detector demonstrably finds existing routes; the
  pairing boundary has no equivalent exposure at base.
* **Drafted fixture at base.** Each of the six documented invocations exits `2` with
  `trace-harness-contract: SETUP ERROR: missing executable: .lake/build/bin/tracePair` followed by
  `build it first: nix develop -c lake build tracePair` — a missing-executable setup observation before any
  mode is reached, never a `Then` failure, never a silent pass, and never a hang. TH5 and TH6 separately report
  a missing committed record as exit 2 naming its capture command once the executable exists.

**Reachability:** `new surface` (all six scenarios). The approved contracts are pinned and green on the final
bytes.

## TH1 — record then pair over a scripted fake with canned stdin

**Actor.** The fixture staging a temporary-dir fake and a canned stdin file.

**Boundary.** The public `tracePair record` invocation followed by `tracePair pair` on the staged fake, with the
record artifact and the recorded stdout transcript as observable outcomes.

**Given.** The bash fake's `good` leg, whose baseline stdout is `fake|start`, `fake|stats|count=7`, `fake|end`
and which echoes each stdin line as `fake|stdin-echo|<line>`; a canned stdin file containing `hello-trace\n`; a
declared column `count=fake|stats|:count`.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH1`, which runs
`tracePair record --scenario TH1 --base <base> --out <temp record> --column count=fake|stats|:count --stdin-file <file> -- <fake> good`
and then `tracePair pair --record <temp record> --stdin-file <file> -- <fake> good`.

**Then.** Both halves hold. Record-side: `record` exits `0` quiet on stdout and writes a nonempty artifact; the
artifact header binds `scenario=TH1`, `base=` equal to the nominated base, `exit=0`, and a decimal `bytes-out=`
matching the extracted raw stdout section length; its single `trace-column` line binds `label=count` and
`value=7`, equal to the fake's printed `count=7`; the artifact's raw stdout section is byte-equal to the fake's
baseline with the canned stdin echo: `fake|start`, `fake|stdin-echo|hello-trace`, `fake|stats|count=7`,
`fake|end`. Pair-side: `pair` exits `0` and its stdout carries exactly one
`trace-pair|verdict=match|scenario=TH1|base=<base>` line whose fields bind `verdict=match`, `scenario=TH1` and
`base=` the nominated base.

**Detector bindings.** The artifact header is parsed in its named field order (`trace-record|` then `scenario`,
`base`, `exit`, `bytes-out`, `bytes-err`), the raw stdout section is extracted by the header's decimal
`bytes-out`, the single `trace-column` line is parsed as `label`, `where`, `value`, and the transcript is
byte-compared with `cmp` against the fixture-derived expected file. The pair verdict line is parsed by the
escaped-field parser and bound by its named `verdict`, `scenario` and `base` fields, never inferred from the
exit status. Every compared value is bound to its own named field.

**Affirmative control, same run.** The `fake|stdin-echo|hello-trace` line in the recorded transcript proves the
canned stdin actually flowed into the child and the capture is real; `pair` on the same record, stdin file and
fake leg exits `0` and reports `verdict=match` through the same field parser.

**Mock shape.** Bash fake script with `<leg>` argument `good`; temp-dir stdin file; no network, model or clock.

**Why.** The wiring from record artifact to replay pairing must preserve the header fields, declared column
value and raw child streams, including canned stdin.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`tracePair` executable is absent and the fixture exits `2` naming the missing executable and build command.
**Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH1` (after
`nix develop -c lake build tracePair`).

## TH2 — corruption class K1: byte divergence names the first divergent line

**Actor.** The fixture staging the scripted fake whose replay leg carries one injected byte defect.

**Boundary.** `tracePair pair` over a record captured from the fake's `good` leg, replayed once with `good` and
once with `bytes`; the harness stdout report on divergence is the observable outcome.

**Given.** A record captured with `record --scenario TH2 --base <base> -- <fake> good`; the replay leg `bytes`
prints `fake|stat` where the recorded line 1 is `fake|start`, leaving lines 2 and 3 byte-identical.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH2`: it records the `good` leg,
pairs the `good` leg as the clean control, then pairs the `bytes` leg.

**Then.** The clean-pair control arm exits `0` and its single verdict line binds `verdict=match`,
`scenario=TH2` and `base=` the nominated base. The corrupt arm exits `1`, its verdict line binds
`verdict=diverge|scenario=TH2|base=<base>` through the same parser, and its report then binds
`trace-diverge|kind=line-bytes|index=1|expected=fake\|start|replayed=fake\|stat` on the wire: decoded by the
pinned reading rule, the first divergent line index and both rendered lines bind `expected=fake|start` and
`replayed=fake|stat`.

**Detector bindings.** The verdict line and the `kind=line-bytes` line are parsed by the pinned split-and-unescape
parser: split on `|` not preceded by a backslash, then unescape. The verdict fields `verdict`, `scenario`, `base`
and the divergence fields `kind`, `index`, `expected`, `replayed` are each bound and compared exactly; missing,
repeated, extra or malformed fields fail.

**Affirmative control, same run.** The clean-pair arm replays the same record through the same fake and the same
pair detector first and must exit `0` with `verdict=match`; the corrupt arm is read only after that control
passes. Within the corrupt arm, the same parser binds the known `expected=fake|start` value decoded from the
escaped wire field `fake\|start` — the parser's affirmative control that escaped pipes round-trip. So a detector
that reports divergence unconditionally cannot pass.

**Mock shape.** Bash fake script with `<leg>` argument `good` for record and control, `bytes` for the corrupt
replay.

**Why.** A port that changes a line's bytes must fail the gate and name the first divergent line with both
operands.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`tracePair` executable is absent and the fixture exits `2` naming the missing executable and build command.
**Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH2` (after
`nix develop -c lake build tracePair`).

## TH3 — corruption class K2: arm-count divergence names the field and the declared column

**Actor.** The fixture staging the scripted fake whose replay leg changes the count field.

**Boundary.** `tracePair pair` over a record carrying the declared column `count=fake|stats|:count`, replayed
with `good` and with `count`; the harness divergence report is the observable outcome.

**Given.** A record captured with `record --scenario TH3 --base <base> --column count=fake|stats|:count -- <fake> good`;
the replay leg `count` prints line 2 as `fake|stats|count=8` where the recorded line 2 is
`fake|stats|count=7`.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH3`: it records the `good` leg,
pairs `good` as the clean control, then pairs `count`.

**Then.** The clean-pair control arm exits `0` and its verdict line binds `verdict=match|scenario=TH3|base=<base>`.
The corrupt arm exits `1`, its verdict line binds `verdict=diverge|scenario=TH3|base=<base>` before any
divergence line is read, and the report binds both relations:
`trace-diverge|kind=line-fields|index=2|field=count|expected=7|replayed=8` and
`trace-diverge|kind=column|label=count|expected=7|replayed=8` — the count is named as a differing field of the
first divergent line and as the declared arm-count column alongside the byte compare.

**Detector bindings.** The verdict line, the single `kind=line-fields` line and the single `kind=column` line are
parsed by the pinned split-and-unescape parser; `verdict`, `scenario`, `base`, `index=2`, `field=count`,
`label=count`, expected `7` and replayed `8` are each bound and compared. The column line is read independently
of the byte verdict.

**Affirmative control, same run.** The clean-pair arm runs first through the same record, fake and detector and
must exit `0` with `verdict=match`; a column detector that always reports a mismatch or a line detector that finds
nothing fails the control before the corrupt arm is read.

**Mock shape.** Bash fake script with `<leg>` argument `good` for record and control, `count` for the corrupt
replay.

**Why.** "The same output with different scheduling is a different program": an arm-count change must be named
as a count by both the field decomposition and the declared column extractor, alongside the byte compare.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`tracePair` executable is absent and the fixture exits `2` naming the missing executable and build command.
**Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH3` (after
`nix develop -c lake build tracePair`).

## TH4 — corruption class K3: lost tail is reported as line-lost

**Actor.** The fixture staging the scripted fake whose replay leg omits the final line.

**Boundary.** `tracePair pair` over a record captured from the fake's `good` leg, replayed with `good` and with
`loss`; the harness divergence report is the observable outcome.

**Given.** A record captured with `record --scenario TH4 --base <base> -- <fake> good` whose stdout transcript
is `fake|start`, `fake|stats|count=7`, `fake|end`; the replay leg `loss` omits `fake|end`, so the replayed
transcript is a strict prefix of the recorded transcript.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH4`: it records the `good` leg,
pairs `good` as the clean control, then pairs `loss`.

**Then.** The clean-pair control arm exits `0` and its verdict line binds `verdict=match|scenario=TH4|base=<base>`.
The corrupt arm exits `1`, its verdict line binds `verdict=diverge|scenario=TH4|base=<base>` before any
divergence line is read, and the report binds `trace-diverge|kind=line-lost|index=3|expected=fake\|end` on the
wire: decoded by the pinned reading rule, the first missing line index and the lost line's text
`expected=fake|end`.

**Detector bindings.** The verdict line and the single `kind=line-lost` line are parsed by the pinned
split-and-unescape parser; `verdict`, `scenario`, `base`, `kind`, `index` and `expected` are bound and compared,
with the escaped pipe in `expected=fake\|end` decoded to `fake|end`.

**Affirmative control, same run.** The clean-pair arm runs first through the same record, fake and detector and
must exit `0` with `verdict=match`; a divergence detector that flags a byte-identical replay fails the control
before the corrupt arm is read.

**Mock shape.** Bash fake script with `<leg>` argument `good` for record and control, `loss` for the corrupt
replay.

**Why.** A port where an episode vanishes produces a strict-prefix transcript; the report must name the first
missing line rather than a fuzzy diff.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`tracePair` executable is absent and the fixture exits `2` naming the missing executable and build command.
**Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH4` (after
`nix develop -c lake build tracePair`).

## TH5 — demonstration pairing of `bufReaderTest until-straddle`

**Actor.** The fixture pairing the committed record of the existing `bufReaderTest until-straddle` driver.

**Boundary.** `tracePair pair` over the committed record
`tests/trace-harness/records/bufreader-until-straddle.trace`, driven against the directly built
`.lake/build/bin/bufReaderTest until-straddle`.

**Given.** A record captured by the harness itself from `.lake/build/bin/bufReaderTest until-straddle` with
columns `underlyingReads=bufReaderTest|until-straddle|:underlyingReads` and
`readSize=bufReaderTest|until-straddle|:readSize`, whose header carries
`scenario=bufreader-until-straddle`, `base=6a7559941ef82575429410f585c5abc7a54d3b5f`, and `exit=0`. The record
is absent until captured and committed under `tests/trace-harness/records/`.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH5`, which reads and checks the
committed record header, then runs
`tracePair pair --record tests/trace-harness/records/bufreader-until-straddle.trace -- .lake/build/bin/bufReaderTest until-straddle`.

**Then.** Before pairing, the fixture asserts setup-grade (exit 2 on failure) that the committed record header
binds `scenario=bufreader-until-straddle`, `base=6a7559941ef82575429410f585c5abc7a54d3b5f`, and `exit=0` through
the same header parser that also reads `bytes-out`/`bytes-err`, and that the raw stdout section matches
`bytes-out`; a missing built driver is a setup failure naming `nix develop -c lake build bufReaderTest`, and a
missing record is a setup failure naming the capture command. The pair invocation exits `0` on the final bytes
and its verdict line binds `verdict=match|scenario=bufreader-until-straddle|base=<base>` through the same
escaped-field parser.

**Detector bindings.** The committed artifact header is parsed in named field order and `scenario`, `base`,
`exit` and the decimal byte counts are bound; the raw stdout section is extracted by `bytes-out`. The `exit=0`
field is the affirmative control that the same parser binds a non-vacuous expected value. The pair verdict line
is parsed by the escaped-field parser and binds `verdict`, `scenario` and `base` by name.

**Affirmative control, same run.** The header parser binds `exit=0` alongside `base=` and `scenario=`, and the
fixture's own record-extraction path must find the raw stdout section at the promised byte count before the
subject is invoked. Pair exit `0` is the scenario's own outcome.

**Mock shape.** None — the real driver is invoked directly through `.lake/build/bin/bufReaderTest`, never
through `lake exe` (whose stderr carries build replay and whose stdout carries a toolchain banner).

**Why.** A record captured at base from a deterministic real driver must pair green on a tree whose driver
behavior is byte-identical, proving the harness works on real scripted-source executables without touching
their modes.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`tracePair` executable and the committed record are absent and the fixture exits `2` naming the missing
executable and build command. **Focused command:**
`nix develop -c bash tests/trace-harness-contract.sh TH5` (after
`nix develop -c lake build tracePair bufReaderTest`).

## TH6 — demonstration pairing of `selfStdioLineTest SL1` with column re-extraction

**Actor.** The fixture pairing the committed record of the existing `selfStdioLineTest SL1` driver.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/selfstdio-sl1.trace`,
driven against the directly built `.lake/build/bin/selfStdioLineTest SL1`.

**Given.** A record captured by the harness itself from `.lake/build/bin/selfStdioLineTest SL1` with columns
`shortAccepted=record:selfstdioline|case=SL1|leg=short|:accepted` (value `3`) and
`fullAccepted=record:selfstdioline|case=SL1|leg=full|:accepted` (value `10`), whose header carries
`scenario=selfstdio-sl1`, `base=6a7559941ef82575429410f585c5abc7a54d3b5f`, and `exit=0`.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH6`, which reads and checks the
committed record header and columns, then runs
`tracePair pair --record tests/trace-harness/records/selfstdio-sl1.trace -- .lake/build/bin/selfStdioLineTest SL1`.

**Then.** Before pairing, the fixture asserts setup-grade (exit 2 on failure) the committed header's
`scenario=selfstdio-sl1`, `base=6a7559941ef82575429410f585c5abc7a54d3b5f` and `exit=0` through the same header
parser that binds the byte counts, and that the record declares exactly the two `trace-column` labels
`shortAccepted` and `fullAccepted` with decimal values. It re-extracts both declared columns from the record's
own raw stdout section using each `where=<prefix>:<field>` declaration, requires each re-extracted value to
equal the recorded `value` (record integrity), and binds `shortAccepted=3` and `fullAccepted=10`. A missing
built driver or missing record is a setup failure naming the build command or capture command respectively. The
pair invocation exits `0` on the final bytes and its verdict line binds
`verdict=match|scenario=selfstdio-sl1|base=<base>` through the same escaped-field parser.

**Detector bindings.** The header, both `trace-column` lines and the raw stdout section are parsed by named
field; the re-extraction takes the first stdout line beginning with the declaration's prefix and the first
`<field>=` token on that line, requires a decimal integer, and compares it with the recorded `value` and the
pinned values `3` and `10`. The pair verdict line is parsed by the escaped-field parser and binds `verdict`,
`scenario` and `base` by name.

**Affirmative control, same run.** The same header parser binds `exit=0` alongside `base=` and `scenario=`, and
the column re-extraction runs as the record-integrity self-check the harness itself performs on every pair; a
mismatch is a setup failure rather than a silent pass.

**Mock shape.** None — the real driver is invoked directly through `.lake/build/bin/selfStdioLineTest`, never
through `lake exe`.

**Why.** A second real driver's trace with two declared count columns must pair green and carry columns that
re-extract identically, exercising the arm-count mechanism on an existing executable without changing its mode.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base the
`tracePair` executable and the committed record are absent and the fixture exits `2` naming the missing
executable and build command. **Focused command:**
`nix develop -c bash tests/trace-harness-contract.sh TH6` (after
`nix develop -c lake build tracePair selfStdioLineTest`).

## Record capture commands

The two committed demonstration records are captured by the harness itself during implementation, on driver
sources byte-identical to base, and committed under `tests/trace-harness/records/`:

```
.lake/build/bin/tracePair record --scenario bufreader-until-straddle --base 6a7559941ef82575429410f585c5abc7a54d3b5f --out tests/trace-harness/records/bufreader-until-straddle.trace --column 'underlyingReads=bufReaderTest|until-straddle|:underlyingReads' --column 'readSize=bufReaderTest|until-straddle|:readSize' -- .lake/build/bin/bufReaderTest until-straddle
.lake/build/bin/tracePair record --scenario selfstdio-sl1 --base 6a7559941ef82575429410f585c5abc7a54d3b5f --out tests/trace-harness/records/selfstdio-sl1.trace --column 'shortAccepted=record:selfstdioline|case=SL1|leg=short|:accepted' --column 'fullAccepted=record:selfstdioline|case=SL1|leg=full|:accepted' -- .lake/build/bin/selfStdioLineTest SL1
```

The record header names the base revision as provenance; replay on a ported tree is expected to match it only
while the ports preserve the observable trace, and a mismatch is the harness's intended failure.

## Limits

* The harness compares observable child I/O, exit status and declared stdout fields; it does not observe
  scheduling or timing, and a count that drifts with scheduling is visible only when a consumer declares it as a
  `--column`.
* The fixture's watchdog bounds a hang and reads no clock towards any relation; exit `124`/`137` are neither a
  `Then` result nor a setup failure.
* Records are captured from local executables with direct binary invocation; `lake exe` is not part of the trace
  boundary because its build-replay stderr and toolchain banner are not the program's output.
* No scenario reaches a network service, language model or live clock.
