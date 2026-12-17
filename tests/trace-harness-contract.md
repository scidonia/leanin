# Trace-pairing harness contract

The subject is the reusable trace-pairing harness: the public `tracePair` executable (`LeanIn.Exe.TracePairing`)
over the library surface `LeanIn.Test.TracePairing`. The harness records a child program's observable trace at
its base revision into a self-describing artifact, replays the child against that artifact on a ported tree, and
fails on divergence — byte-exact stdout transcript comparison that names the first divergent line and its
differing fields, declared arm-count columns compared alongside the bytes, recorded exit status, and stderr.
The contract fixes the artifact format, the divergence report lines, the exit-code discipline, and thirteen
scenarios TH1–TH13 at the public executable boundary.

```
nix develop -c lake build tracePair bufReaderTest selfStdioLineTest
nix develop -c lake build tracePair
nix develop -c bash tests/trace-harness-contract.sh TH1
nix develop -c bash tests/trace-harness-contract.sh TH2
nix develop -c bash tests/trace-harness-contract.sh TH3
nix develop -c bash tests/trace-harness-contract.sh TH4
nix develop -c bash tests/trace-harness-contract.sh TH5
nix develop -c bash tests/trace-harness-contract.sh TH6
nix develop -c bash tests/trace-harness-contract.sh TH7
nix develop -c bash tests/trace-harness-contract.sh TH8
nix develop -c bash tests/trace-harness-contract.sh TH9
nix develop -c bash tests/trace-harness-contract.sh TH10
nix develop -c bash tests/trace-harness-contract.sh TH11
nix develop -c bash tests/trace-harness-contract.sh TH12
nix develop -c bash tests/trace-harness-contract.sh TH13
```

No network service, model or live clock is reached: the scenarios drive a scripted bash fake in a temporary
directory (TH1–TH4), canned stdin staged in that directory, two existing drivers through their directly built
binaries (TH5–TH6), or the built `tracePair shape` subcommand over scripted in-process effects (TH7–TH13; the
timer shape is driven on a fresh virtual `HarnessClock` under `Runtime.runVirtual`, and no shape spawns a child
process or reads a live clock). Every subject invocation is bounded by the fixture watchdog (`LEANIN_WATCHDOG`,
default 60 s).

## Command-line boundary

Flags precede `--`; everything after `--` is the child argv.

```
tracePair record --scenario <id> --base <rev> --out <path> [--column <label>=<prefix>:<field>]... [--stdin-file <path>] -- <cmd> [args...]
tracePair pair   --record <path> [--scenario <id>] [--stdin-file <path>] -- <cmd> [args...]
tracePair shape --shape <linear|result|trycatch|machinecall|spawnawait|finalizer|timer> --side <compiled|cps>
```

`pair` takes no `--column` flags: column declarations travel in the record artifact and are re-applied to the
replay transcript, so record and replay cannot drift apart. `record` refuses to overwrite an existing `--out`
(exit 2) so a committed record cannot be silently replaced; re-pinning deletes the old record deliberately first.
An argv element containing a literal newline is refused at record time (exit 2, naming the index). Without
`--stdin-file` the child's stdin is null; with it the file's bytes are written to the child's stdin and closed.

### Shape subcommand

```
tracePair shape --shape <linear|result|trycatch|machinecall|spawnawait|finalizer|timer> --side <compiled|cps>
```

The seven accepted shape names are `linear`, `result`, `trycatch`, `machinecall`, `spawnawait`, `finalizer` and
`timer`; the two side names are `compiled` and `cps`. On a known shape and side the command exits `0` and prints
`shape-step|name=<shape>|step=<label>|value=<v>` lines followed by one
`shape-summary|name=<shape>|arms=<n>` line on stdout, with nothing on stderr; the side name is never printed, so
both sides of a matching pair are byte-identical. An unknown shape, unknown side, missing flag, duplicate flag
or extra argument exits `2` on stderr naming the problem and prints no stdout trace. `record` and `pair` keep
their existing argument grammar, artifact format, exit statuses, verdict line and divergence lines unchanged
(TH1–TH6). The `arms` column declaration `arms=shape-summary|name=<shape>|:arms` extracts `arms` from the first
stdout line beginning with the literal prefix `shape-summary|name=<shape>|` (including its trailing `|`), which
matches the summary line and never a `shape-step|...` line.

## Harness exit statuses

| status | meaning |
| --- | --- |
| `0` | `record` wrote the artifact; `pair` found no divergence |
| `1` | `pair` found a divergence, with the structured report below on stdout |
| `2` | setup: usage, unparseable record, refused overwrite, child spawn failure, missing stdin file, header/`--scenario` mismatch, or record-integrity self-check mismatch (reported on stderr) |

`shape` exits 0 with its trace and summary; setup failures (unknown shape/side, missing, duplicate or extra
flags) exit 2 on stderr with no stdout trace.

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

## Base observation (TH7–TH13)

The nominated base is `335275db0d2047f8f732cf7fc52d538a5bfe8083`. All seven TH7–TH13 scenarios are `new surface`
at that base; no pre-fix assertion red is manufactured and no cut is staged, and the approved contracts are pinned
and green on the final bytes.

* **Absence evidence.** On the base revision:
  `git show 335275db0d2047f8f732cf7fc52d538a5bfe8083:LeanIn/Exe/TracePairing.lean | grep -c '"shape" ::'`
  reports `0` (no `shape` subcommand dispatch at base);
  `git show 335275db0d2047f8f732cf7fc52d538a5bfe8083:LeanIn/Test/TracePairing.lean | grep -Ec 'namespace Shapes|shapeLinear|shapeResult|shapeTryCatch|shapeMachineCall|shapeSpawnAwait|shapeFinalizer|shapeTimer|runShape|isKnownShape'`
  reports `0` (no shape oracle or equivalent exposure under another name); and
  `git ls-tree -r --name-only 335275db0d2047f8f732cf7fc52d538a5bfe8083 tests/trace-harness/records/ | grep -c 'shape-'`
  reports `0` (no shape records at base). A base-tree search for the shape trace protocol (`shape-summary`,
  `shape-step`, `--shape`) also finds no matches.
* **Detector-validity control.** On the same detectors and base revision:
  `git show 335275db0d2047f8f732cf7fc52d538a5bfe8083:LeanIn/Exe/TracePairing.lean | grep -c '"pair" ::'`
  reports `1` and `'"record" ::'` reports `1` (the same dispatch detector finds the existing subcommands), and
  `git ls-tree -r --name-only 335275db0d2047f8f732cf7fc52d538a5bfe8083 tests/trace-harness/records/ | grep -c 'bufreader-until-straddle.trace'`
  reports `1` (the same records listing detector finds an existing record). The existing TH1–TH6 contract
  scenarios and the `record`/`pair` routes are present at base and green on base.
* **Equivalent-exposure check.** The identifier search covers the seven shape names, `namespace Shapes`, `runShape`
  and `isKnownShape`, and the protocol search covers `shape-summary`, `shape-step` and `--shape`; no other route
  at base emits the shape trace format or the `shape-summary|name=<shape>|arms=<n>` line. The shape-specific
  record `tests/trace-harness/records/shape-<shape>.trace` and the
  `shape --shape <shape> --side <compiled|cps>` invocation are absent at base under any name.

**Reachability:** `new surface` (all seven scenarios). The approved contracts are pinned and green on the final
bytes.

## TH7 — linear shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-linear.trace`,
replaying the child `.lake/build/bin/tracePair shape --shape linear --side compiled` (clean control) and
`.lake/build/bin/tracePair shape --shape linear --side cps` (CPS arm); the record header, declared `arms` column,
replay verdict fields and byte transcript are the observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-linear|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=linear|:arms|value=3`; raw stdout section byte-equal
to:

```
shape-step|name=linear|step=step1|value=1
shape-step|name=linear|step=step2|value=2
shape-step|name=linear|step=step3|value=3
shape-summary|name=linear|arms=3
```

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH7`: it checks the record header,
declared column, re-extracted column and pinned stdout, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-linear.trace -- .lake/build/bin/tracePair shape --shape linear --side compiled`,
then runs the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-linear`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, `exit=0`,
decimal `bytes-out` whose extracted raw stdout section has exactly that length, and `bytes-err=0`; exactly one
`trace-column` line parses to `label=arms`, `where=shape-summary|name=linear|:arms` and decimal `value=3`;
re-extracting `arms` from the record's own raw stdout by that `where` yields `3`; exactly one record stdout line
begins with `shape-summary|name=linear|` and equals `shape-summary|name=linear|arms=3`; the record's raw stdout
section is byte-equal to the pinned transcript above. The compiled clean control pair exits `0` with exactly one
verdict line binding `verdict=match`, `scenario=shape-linear`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`
and no `trace-diverge|` lines; the CPS arm pair exits `0` binding the same verdict fields with no divergence
lines. Missing executable is setup exit `2` naming `nix develop -c lake build tracePair`; missing record is setup
exit `2` naming the exact capture command for this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=linear|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=linear|`; pinned transcript comparison via `cmp -s`
against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token `trace-pair`,
required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound by name and
compared to `match`, `shape-linear`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture also asserts no line
begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `3` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape, no
live clock. No fake, no network service, no model.

**Why.** The linear shape's compiled body and hand-written reference CPS body must run the same three sequential
scripted arms in the same order and emit byte-identical trace lines and equal arm counts.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape linear --side <compiled|cps>` invocation and `tests/trace-harness/records/shape-linear.trace` are
absent under any name, while the existing `record`/`pair` routes and records satisfy the detector-validity
control. **Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH7` (after
`nix develop -c lake build tracePair`).

## TH8 — result-bearing shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-result.trace`,
replaying `.lake/build/bin/tracePair shape --shape result --side compiled` (clean control) and `--side cps`
(CPS arm); the record header, declared `arms` column, replay verdict fields and byte transcript are the
observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-result|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=result|:arms|value=2`; raw stdout section
byte-equal to:

```
shape-step|name=result|step=seed|value=20
shape-step|name=result|step=result|value=42
shape-summary|name=result|arms=2
```

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH8`: it checks the record and
column, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-result.trace -- .lake/build/bin/tracePair shape --shape result --side compiled`,
then the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-result`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, `exit=0`,
decimal `bytes-out` matching the extracted stdout bytes, and `bytes-err=0`; the declared `arms` column parses
`label=arms`, `where=shape-summary|name=result|:arms` and decimal `value=2`; re-extracting `arms` from the
record stdout yields `2`; exactly one record stdout line begins with `shape-summary|name=result|` and equals
`shape-summary|name=result|arms=2`; the raw stdout section is byte-equal to the pinned transcript above. Both
pairs exit `0`, each prints exactly one verdict line binding `verdict=match`, `scenario=shape-result`,
`base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, with the verdict the only nonempty stdout line and no
`trace-diverge|` lines. Missing executable is setup exit `2` naming `nix develop -c lake build tracePair`;
missing record is setup exit `2` naming the exact capture command for this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=result|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=result|`; pinned transcript comparison via `cmp -s`
against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token `trace-pair`,
required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound by name and
compared to `match`, `shape-result`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture also asserts no line
begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `2` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape, no
live clock. No fake, no network service, no model.

**Why.** A result-bearing body must return and print the same computed value on both sides, with byte-identical
trace lines and equal arm counts.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape result --side <compiled|cps>` invocation and `tests/trace-harness/records/shape-result.trace` are
absent under any name, while the existing `record`/`pair` routes and records satisfy the detector-validity
control. **Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH8` (after
`nix develop -c lake build tracePair`).

## TH9 — try/catch shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-trycatch.trace`,
replaying `.lake/build/bin/tracePair shape --shape trycatch --side compiled` (clean control) and `--side cps`
(CPS arm); the record header, declared `arms` column, replay verdict fields and byte transcript are the
observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-trycatch|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=trycatch|:arms|value=2`; raw stdout section
byte-equal to:

```
shape-step|name=trycatch|step=body|value=attempt
shape-step|name=trycatch|step=catch|value=trycatch-boom
shape-summary|name=trycatch|arms=2
```

The typed error is caught by the handler's scripted catch arm; there is no uncaught error line and no non-zero
exit.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH9`: it checks the record and
column, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-trycatch.trace -- .lake/build/bin/tracePair shape --shape trycatch --side compiled`,
then the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-trycatch`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`,
`exit=0`, decimal `bytes-out` matching the extracted stdout bytes, and `bytes-err=0`; the declared `arms` column
parses `label=arms`, `where=shape-summary|name=trycatch|:arms` and decimal `value=2`; re-extracting `arms` from
the record stdout yields `2`; exactly one record stdout line begins with `shape-summary|name=trycatch|` and
equals `shape-summary|name=trycatch|arms=2`; the raw stdout section is byte-equal to the pinned transcript
above. Both pairs exit `0`, each prints exactly one verdict line binding `verdict=match`,
`scenario=shape-trycatch`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, with the verdict the only nonempty
stdout line and no `trace-diverge|` lines. Missing executable is setup exit `2` naming
`nix develop -c lake build tracePair`; missing record is setup exit `2` naming the exact capture command for
this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=trycatch|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=trycatch|`; pinned transcript comparison via `cmp -s`
against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token `trace-pair`,
required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound by name and
compared to `match`, `shape-trycatch`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture also asserts no
line begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `2` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape, no
live clock. No fake, no network service, no model.

**Why.** A typed throw inside a body must be caught by the handler on both sides, producing the same body and
catch arms, equal arm counts and a successful exit.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape trycatch --side <compiled|cps>` invocation and
`tests/trace-harness/records/shape-trycatch.trace` are absent under any name, while the existing `record`/`pair`
routes and records satisfy the detector-validity control. **Focused command:**
`nix develop -c bash tests/trace-harness-contract.sh TH9` (after `nix develop -c lake build tracePair`).

## TH10 — machine-call shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-machinecall.trace`,
replaying `.lake/build/bin/tracePair shape --shape machinecall --side compiled` (clean control) and `--side cps`
(CPS arm); the record header, declared `arms` column, replay verdict fields and byte transcript are the
observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-machinecall|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=machinecall|:arms|value=3`; raw stdout section
byte-equal to:

```
shape-step|name=machinecall|step=parent-before|value=1
shape-step|name=machinecall|step=child-step|value=5
shape-step|name=machinecall|step=parent-after|value=5
shape-summary|name=machinecall|arms=3
```

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH10`: it checks the record and
column, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-machinecall.trace -- .lake/build/bin/tracePair shape --shape machinecall --side compiled`,
then the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-machinecall`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`,
`exit=0`, decimal `bytes-out` matching the extracted stdout bytes, and `bytes-err=0`; the declared `arms` column
parses `label=arms`, `where=shape-summary|name=machinecall|:arms` and decimal `value=3`; re-extracting `arms`
from the record stdout yields `3`; exactly one record stdout line begins with
`shape-summary|name=machinecall|` and equals `shape-summary|name=machinecall|arms=3`; the raw stdout section is
byte-equal to the pinned transcript above. Both pairs exit `0`, each prints exactly one verdict line binding
`verdict=match`, `scenario=shape-machinecall`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, with the verdict
the only nonempty stdout line and no `trace-diverge|` lines. Missing executable is setup exit `2` naming
`nix develop -c lake build tracePair`; missing record is setup exit `2` naming the exact capture command for
this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=machinecall|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=machinecall|`; pinned transcript comparison via
`cmp -s` against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token
`trace-pair`, required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound
by name and compared to `match`, `shape-machinecall`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture
also asserts no line begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `3` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape, no
live clock. No fake, no network service, no model.

**Why.** A machine-call await over a callee (no cell) must run the parent-before, child and parent-after arms in
the same order with the returned value bound identically on both sides.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape machinecall --side <compiled|cps>` invocation and
`tests/trace-harness/records/shape-machinecall.trace` are absent under any name, while the existing
`record`/`pair` routes and records satisfy the detector-validity control. **Focused command:**
`nix develop -c bash tests/trace-harness-contract.sh TH10` (after `nix develop -c lake build tracePair`).

## TH11 — spawn-await shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-spawnawait.trace`,
replaying `.lake/build/bin/tracePair shape --shape spawnawait --side compiled` (clean control) and `--side cps`
(CPS arm); the record header, declared `arms` column, replay verdict fields and byte transcript are the
observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-spawnawait|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=spawnawait|:arms|value=3`; raw stdout section
byte-equal to:

```
shape-step|name=spawnawait|step=parent-pre|value=1
shape-step|name=spawnawait|step=child-step|value=5
shape-step|name=spawnawait|step=parent-post|value=5
shape-summary|name=spawnawait|arms=3
```

The executor is single-worker, so the ordering `parent-pre`, `child-step`, `parent-post` is deterministic.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH11`: it checks the record and
column, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-spawnawait.trace -- .lake/build/bin/tracePair shape --shape spawnawait --side compiled`,
then the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-spawnawait`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`,
`exit=0`, decimal `bytes-out` matching the extracted stdout bytes, and `bytes-err=0`; the declared `arms` column
parses `label=arms`, `where=shape-summary|name=spawnawait|:arms` and decimal `value=3`; re-extracting `arms` from
the record stdout yields `3`; exactly one record stdout line begins with `shape-summary|name=spawnawait|` and
equals `shape-summary|name=spawnawait|arms=3`; the raw stdout section is byte-equal to the pinned transcript
above. Both pairs exit `0`, each prints exactly one verdict line binding `verdict=match`,
`scenario=shape-spawnawait`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, with the verdict the only
nonempty stdout line and no `trace-diverge|` lines. Missing executable is setup exit `2` naming
`nix develop -c lake build tracePair`; missing record is setup exit `2` naming the exact capture command for
this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=spawnawait|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=spawnawait|`; pinned transcript comparison via
`cmp -s` against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token
`trace-pair`, required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound
by name and compared to `match`, `shape-spawnawait`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture
also asserts no line begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `3` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape, no
live clock. No fake, no network service, no model.

**Why.** The spawn-await shape's compiled spawn-awaiter and hand-written reference CPS parent (genuine
continuation lambda with direct step invocation) must produce the same arms in the same single-worker order and
the same returned value.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape spawnawait --side <compiled|cps>` invocation and
`tests/trace-harness/records/shape-spawnawait.trace` are absent under any name, while the existing
`record`/`pair` routes and records satisfy the detector-validity control. **Focused command:**
`nix develop -c bash tests/trace-harness-contract.sh TH11` (after `nix develop -c lake build tracePair`).

## TH12 — finalizer shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-finalizer.trace`,
replaying `.lake/build/bin/tracePair shape --shape finalizer --side compiled` (clean control) and `--side cps`
(CPS arm); the record header, declared `arms` column, replay verdict fields and byte transcript are the
observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-finalizer|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=finalizer|:arms|value=4`; raw stdout section
byte-equal to:

```
shape-step|name=finalizer|step=body-ok|value=ok
shape-step|name=finalizer|step=fin-ok|value=ok
shape-step|name=finalizer|step=result|value=ok
shape-step|name=finalizer|step=body-raise|value=raise
shape-step|name=finalizer|step=fin-raise|value=ok
shape-step|name=finalizer|step=error|value=finalizer-raise-boom
shape-summary|name=finalizer|arms=4
```

The `result` and `error` lines are recorder lines that do not increment the arm counter; the four scripted arms
are `body-ok`, `fin-ok`, `body-raise` and `fin-raise`. The compiled side is the real compiled
`async def shapeFinalizer` with a top-level `finally do` in `LeanIn/Test/TracePairing.lean:894-904`, driven by
`runFinalizerCompiled` at `:932`; its generated `finally.St/.step/.run` family and wiring are pinned
structurally by `tests/machine-bracket-contract.md` MB16. The reference CPS side uses `Task.Async.«finally»`.
Four arms and the exact line order above are pinned for both sides.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH12`: it checks the record and
column, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-finalizer.trace -- .lake/build/bin/tracePair shape --shape finalizer --side compiled`,
then the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-finalizer`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`,
`exit=0`, decimal `bytes-out` matching the extracted stdout bytes, and `bytes-err=0`; the declared `arms` column
parses `label=arms`, `where=shape-summary|name=finalizer|:arms` and decimal `value=4`; re-extracting `arms` from
the record stdout yields `4`; exactly one record stdout line begins with `shape-summary|name=finalizer|` and
equals `shape-summary|name=finalizer|arms=4`; the raw stdout section is byte-equal to the pinned transcript
above. Both pairs exit `0`, each prints exactly one verdict line binding `verdict=match`,
`scenario=shape-finalizer`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, with the verdict the only nonempty
stdout line and no `trace-diverge|` lines. Missing executable is setup exit `2` naming
`nix develop -c lake build tracePair`; missing record is setup exit `2` naming the exact capture command for
this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=finalizer|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=finalizer|`; pinned transcript comparison via
`cmp -s` against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token
`trace-pair`, required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound
by name and compared to `match`, `shape-finalizer`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture
also asserts no line begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `4` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape, no
live clock. No fake, no network service, no model.

**Why.** A finalizer must run after its body on both the success path and the typed-raise path, with the finalizer
arm executed and the preserved error reported identically on both sides. The compiled side is real
compiler-generated output (`async def shapeFinalizer` with its top-level `finally do`; generated family structure
pinned by MB16), and the reference CPS side uses `Task.Async.«finally»`.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape finalizer --side <compiled|cps>` invocation and
`tests/trace-harness/records/shape-finalizer.trace` are absent under any name, while the existing
`record`/`pair` routes and records satisfy the detector-validity control. **Focused command:**
`nix develop -c bash tests/trace-harness-contract.sh TH12` (after `nix develop -c lake build tracePair`).

## TH13 — timer shape

**Actor.** The fixture driving `.lake/build/bin/tracePair`.

**Boundary.** `tracePair pair` over the committed record `tests/trace-harness/records/shape-timer.trace`,
replaying `.lake/build/bin/tracePair shape --shape timer --side compiled` (clean control) and `--side cps`
(CPS arm); the record header, declared `arms` column, replay verdict fields and byte transcript are the
observable outcomes.

**Given.** The committed record captured from the compiled side with header
`trace-record|scenario=shape-timer|base=335275db0d2047f8f732cf7fc52d538a5bfe8083|exit=0|bytes-out=<n>|bytes-err=0`;
exactly one `trace-column|label=arms|where=shape-summary|name=timer|:arms|value=2`; raw stdout section
byte-equal to:

```
shape-step|name=timer|step=pre|value=start
shape-step|name=timer|step=post|value=done
shape-summary|name=timer|arms=2
```

The shape is driven under `Runtime.runVirtual` with a fresh `HarnessClock`; the 5 ms deadline advances only
through the virtual idle step, so no live clock is read. Only `pre` and `post` are recorded arms; the sleep
itself is not an arm.

**When.** The fixture runs `nix develop -c bash tests/trace-harness-contract.sh TH13`: it checks the record and
column, runs the clean control pair
`tracePair pair --record tests/trace-harness/records/shape-timer.trace -- .lake/build/bin/tracePair shape --shape timer --side compiled`,
then the CPS arm pair with `--side cps`; the control is read first.

**Then.** Header fields bind `scenario=shape-timer`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, `exit=0`,
decimal `bytes-out` matching the extracted stdout bytes, and `bytes-err=0`; the declared `arms` column parses
`label=arms`, `where=shape-summary|name=timer|:arms` and decimal `value=2`; re-extracting `arms` from the record
stdout yields `2`; exactly one record stdout line begins with `shape-summary|name=timer|` and equals
`shape-summary|name=timer|arms=2`; the raw stdout section is byte-equal to the pinned transcript above. Both
pairs exit `0`, each prints exactly one verdict line binding `verdict=match`, `scenario=shape-timer`,
`base=335275db0d2047f8f732cf7fc52d538a5bfe8083`, with the verdict the only nonempty stdout line and no
`trace-diverge|` lines. Missing executable is setup exit `2` naming `nix develop -c lake build tracePair`;
missing record is setup exit `2` naming the exact capture command for this shape.

**Detector bindings.** Record header parsed by `parse_artifact_header` in named field order (`scenario`, `base`,
`exit`, `bytes-out`, `bytes-err`); raw stdout extracted by `artifact_stdout` using the header's decimal
`bytes-out`; `trace-column` line parsed by `parse_ordered` binding `label`, `where`, `value`; column
re-extraction by `extract_column_value` on the record's raw stdout using the declared `where` (first line
beginning `shape-summary|name=timer|`, first `arms=` token on that line, decimal required); summary-line
uniqueness via a line scan for prefix `shape-summary|name=timer|`; pinned transcript comparison via `cmp -s`
against a fixture-staged expected file; verdict line parsed by `parse_message` with protocol token `trace-pair`,
required keys exactly `verdict`, `scenario`, `base` (via `check_pair_verdict_base`), values bound by name and
compared to `match`, `shape-timer`, `335275db0d2047f8f732cf7fc52d538a5bfe8083`; the fixture also asserts no
line begins with `trace-diverge|` and that the verdict is the only nonempty stdout line.

**Affirmative control, same run.** The pinned expected transcript (nonempty, carrying the named `shape-step`
lines and the `arms` summary line) is byte-compared with the record's raw stdout; the declared `arms` column is
independently re-extracted from that same stdout and must equal `2` (proves the extractor found the summary line
and a decimal value, not an absent line); the compiled-side clean pair runs first through the same verdict
parser and must exit `0` with `verdict=match` before the CPS arm is read (proves the detector/parser reports a
match on a matching replay, and a verdict that always diverges fails the control). Existing TH2–TH4 controls
cover the harness's own divergence reports.

**Mock shape.** None. The fixture stages only the expected-transcript file in its temporary directory; it drives
the real built `.lake/build/bin/tracePair` executable through `pair` (the harness itself spawns the child as
usual). The shape bodies use scripted in-process effects only: no network, no child spawn inside the shape; the
timer uses a fresh virtual `HarnessClock` under `Runtime.runVirtual` and reads no live clock. No fake, no network
service, no model.

**Why.** A sleep through the machine clock path and the reference `Runtime.Time.sleep` must produce the same
pre-sleep and post-sleep arms on both sides, driven only by the virtual clock's idle deadline.

**Reachability:** `new surface`. **Base observation:** see Base observation (TH7–TH13) above; at base the
`shape --shape timer --side <compiled|cps>` invocation and `tests/trace-harness/records/shape-timer.trace` are
absent under any name, while the existing `record`/`pair` routes and records satisfy the detector-validity
control. **Focused command:** `nix develop -c bash tests/trace-harness-contract.sh TH13` (after
`nix develop -c lake build tracePair`).

## Shape coverage and limits

**Covered shapes.** The seven shapes `linear` (3 arms), `result` (2), `trycatch` (2), `machinecall` (3),
`spawnawait` (3), `finalizer` (4) and `timer` (2). Each is paired as a compiled-side body against a hand-written
reference CPS body over shared scripted in-process effects, producing byte-identical trace lines and equal arm
counts. The pair runs deterministically on a single-worker executor (`LeanIn.Sched.Executor.new … 1`). The timer
shape is driven under `Runtime.runVirtual` with a fresh `HarnessClock`, whose virtual idle deadline fires the
sleep, and reads no live clock; the spawn-await shape is ordered `parent-pre`, `child-step`, `parent-post` on one
worker.

**Cannot establish / does not cover.**

- Layout or state-constructor/field ordering: only the driven trace bytes and declared arm counts are compared.
- Paths not exercised by the driven traces.
- Scheduling order, wall time, multiple carriers, preemption or live-clock behavior.
- Network, process, socket or external I/O behavior: all effects are scripted in-process and the shapes spawn no
  child.
- Native abort / transport-abort source and observer: not covered by this harness. The seven shape runs drive one simple `trycatch` shape through the machine raise channel; the VE8–VE10 raise-pairing runs (`tracePair record`/`pair` on `controls --vm-errors-raise-pair` for handler selection, rethrow and close-tail terminality) are an observational comparison over driven traces and arm counts, not a proof, and VE11's emitted-lowering structure check of the internal abort destination is a separate check. The first native abort source, observer and acceptance case are owned by M3A, tracked in #204.
- Pinned owner-lane delivery (M4) and multi-carrier wake routing.
- Finalizer family layout, state/capture ordering and wiring structure: the harness compares only the driven
  trace bytes and arm counts; the generated `finally` family structure is pinned by
  `tests/machine-bracket-contract.md` MB16.
- Completion-callback machine entries, inlining policy, dead-capture behavior and the full emitted declaration
  surface are checked by `tests/machine-inlining-contract.md` (MI1–MI6) and callback pairing by
  `tests/machine-composition-contract.md` (MC1–MC7); the oracle checks trace equivalence of the seven driven
  bodies, not `.lake` source layout.

## Record capture commands

The two committed demonstration records are captured by the harness itself during implementation, on driver
sources byte-identical to base, and committed under `tests/trace-harness/records/`:

```
.lake/build/bin/tracePair record --scenario bufreader-until-straddle --base 6a7559941ef82575429410f585c5abc7a54d3b5f --out tests/trace-harness/records/bufreader-until-straddle.trace --column 'underlyingReads=bufReaderTest|until-straddle|:underlyingReads' --column 'readSize=bufReaderTest|until-straddle|:readSize' -- .lake/build/bin/bufReaderTest until-straddle
.lake/build/bin/tracePair record --scenario selfstdio-sl1 --base 6a7559941ef82575429410f585c5abc7a54d3b5f --out tests/trace-harness/records/selfstdio-sl1.trace --column 'shortAccepted=record:selfstdioline|case=SL1|leg=short|:accepted' --column 'fullAccepted=record:selfstdioline|case=SL1|leg=full|:accepted' -- .lake/build/bin/selfStdioLineTest SL1
```

The record header names the base revision as provenance; replay on a ported tree is expected to match it only
while the ports preserve the observable trace, and a mismatch is the harness's intended failure.

The seven shape records are captured by the harness itself from the compiled side at base
`335275db0d2047f8f732cf7fc52d538a5bfe8083`, one per shape, and committed under `tests/trace-harness/records/`:

```
.lake/build/bin/tracePair record --scenario shape-linear --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-linear.trace --column 'arms=shape-summary|name=linear|:arms' -- .lake/build/bin/tracePair shape --shape linear --side compiled
.lake/build/bin/tracePair record --scenario shape-result --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-result.trace --column 'arms=shape-summary|name=result|:arms' -- .lake/build/bin/tracePair shape --shape result --side compiled
.lake/build/bin/tracePair record --scenario shape-trycatch --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-trycatch.trace --column 'arms=shape-summary|name=trycatch|:arms' -- .lake/build/bin/tracePair shape --shape trycatch --side compiled
.lake/build/bin/tracePair record --scenario shape-machinecall --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-machinecall.trace --column 'arms=shape-summary|name=machinecall|:arms' -- .lake/build/bin/tracePair shape --shape machinecall --side compiled
.lake/build/bin/tracePair record --scenario shape-spawnawait --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-spawnawait.trace --column 'arms=shape-summary|name=spawnawait|:arms' -- .lake/build/bin/tracePair shape --shape spawnawait --side compiled
.lake/build/bin/tracePair record --scenario shape-finalizer --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-finalizer.trace --column 'arms=shape-summary|name=finalizer|:arms' -- .lake/build/bin/tracePair shape --shape finalizer --side compiled
.lake/build/bin/tracePair record --scenario shape-timer --base 335275db0d2047f8f732cf7fc52d538a5bfe8083 --out tests/trace-harness/records/shape-timer.trace --column 'arms=shape-summary|name=timer|:arms' -- .lake/build/bin/tracePair shape --shape timer --side compiled
```

Each shape record header carries `scenario=shape-<shape>`, `base=335275db0d2047f8f732cf7fc52d538a5bfe8083`,
`exit=0`, a decimal `bytes-out`, `bytes-err=0`, and exactly one
`trace-column|label=arms|where=shape-summary|name=<shape>|:arms|value=<n>` line whose `<n>` is the shape's arm
count:

| shape | arms `<n>` |
| --- | --- |
| `linear` | 3 |
| `result` | 2 |
| `trycatch` | 2 |
| `machinecall` | 3 |
| `spawnawait` | 3 |
| `finalizer` | 4 |
| `timer` | 2 |

## Limits

* The harness compares observable child I/O, exit status and declared stdout fields; it does not observe
  scheduling or timing, and a count that drifts with scheduling is visible only when a consumer declares it as a
  `--column`.
* The fixture's watchdog bounds a hang and reads no clock towards any relation; exit `124`/`137` are neither a
  `Then` result nor a setup failure.
* Records are captured from local executables with direct binary invocation; `lake exe` is not part of the trace
  boundary because its build-replay stderr and toolchain banner are not the program's output.
* No scenario reaches a network service, language model or live clock.
* The shape oracle's covered shapes and its cannot-cover list are stated in Shape coverage and limits; the oracle
  compares only the seven driven traces and declared arm counts.
