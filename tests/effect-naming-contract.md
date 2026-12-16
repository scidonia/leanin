# Effect-naming contract

The effect surface is named by awaitability: a machine-awaitable form carries a plain verb, a
machine-direct raw leaf carries the verb-final `Raw` marker, a completion-callback-only form carries the
verb-final `WithCompletion` marker, and every public effect verb has exactly one row in the awaitability
table in `docs/interface.md` labeled from the closed class vocabulary. This contract pins that surface in
both directions: EN1 pins the awaitability table against the compiled Lean environment, and EN2 pins the
`async def` classifier's recognized names against the table's `machine-direct` rows.

Commands, from the repository root:

```
nix develop -c bash tests/effect-naming-contract.sh EN1
nix develop -c bash tests/effect-naming-contract.sh EN2
```

Exit 2 is a setup failure (the library or loader did not build, the parser self-test failed, an affirmative
control failed, or a recorded absence was observed at the base revision); exit 1 is the selected scenario's
own `Then` failing; exit 0 is every assertion of the selected scenario holding. The table location defaults
to `docs/interface.md`; `EFFECT_TABLE` overrides it, which is how EN1 runs its mutated-table control.

## The fixture

The script builds `LeanIn:static`, `netuv` and `pinned_cell`, compiles the package's interpreter loader from
their archives, and writes its generated probes under `.lake/`, removing them on exit. The enumeration probe
is compiled with `lake env lean`; the machine probes run against a fresh single-carrier executor and a fresh
in-memory `HarnessClock` through `Runtime.runVirtual`. Nothing reaches a network service, a language model, or
a live clock.

The awaited forms in the probes are the loop-free raw leaves (`Io.sleepRaw`, `Io.recvRaw`) and `RawCell.await`,
with time supplied by the harness clock rather than a live timer.

## The table and its enumeration rule

The awaitability table lives in `docs/interface.md` under a heading whose title contains `awaitability`
(case-insensitive). Its data rows are Markdown pipe-table rows whose first cell is a **fully qualified** Lean
declaration name beginning with `LeanIn.` (optional backticks are stripped), whose second cell is the class
label, and whose remaining cells are the route note. Rows in other tables under that heading whose first cell
is not a `LeanIn.` name — including the convention's marker table — are not table rows. The class vocabulary is
closed:

`machine-op`, `machine-direct`, `cps-only`, `io`, `pinned`, `shared`, `vmof`, `task-op`, `driver`, `plumbing`.

The four classifier-recognized immediate effects carry an `in-step` marker in the row's note:
`LeanIn.Runtime.RawCell.new`, `LeanIn.Runtime.RawCell.resolve`, `LeanIn.Runtime.timerRaw` and
`LeanIn.Runtime.Io.closeRaw`. `LeanIn.Runtime.timeoutRaw` has no declaration and gets a syntax-only row
(`machine-direct`, no `#check`); it is the single row exempt from declaration resolution.

The enumeration probe imports `Lean` for the environment API, `LeanIn`, and the four modules D3's annotation
coverage names outside the umbrella's import closure: `LeanIn.Net.Udp`, `LeanIn.Net.Process`,
`LeanIn.Net.Unix` and `LeanIn.Net.BufWriter` (the module whose declaration namespace is
`LeanIn.Net.BufferedWriter`). The walked environment is the widened import closure of `LeanIn` plus those
four modules (53 modules), and the enumeration predicate is the four top-level prefixes `LeanIn.Runtime`,
`LeanIn.Task`, `LeanIn.Async` and `LeanIn.Net` plus kind, result head and the exclusion rules below,
emitting every public (non-`_private`) constant with its kind, result-type head, and projection, instance
and `@[extern]` flags. It fails if any declared prefix yields zero constants. The
checker keeps a constant as an effect verb when all of these hold:

- its kind is a definition or an opaque definition (types, inductives, constructors, recursors, theorems and
  quotients are excluded by kind; types whose result is a sort are excluded);
- it is not a projection (structure field), an instance, or a compiler-generated auxiliary definition
  (`noConfusion`/`casesOn`/`recOn`/`brecOn`/`below`/`induct`/`ctorElim`/`ctorIdx`/`elim`/`inj`/`injEq`/
  `sizeOf_spec`/`_sizeOf_`/`mk`/`_default`/`_flat_ctor`/`_unsafe_rec` and match/proof/equation helpers);
- it is not a public `@[extern]` FFI binding (this excludes the `npUv*` and `npRaw*` shim bindings in
  `Runtime/Io.lean` and `Runtime/Net.lean`, and the externs declared in `Runtime/AtomicUInt64.lean` and
  `Runtime/PinnedCell.lean`);
- its result-type head is one of `IO`, `BaseIO`, `LeanIn.Task.Async`, `LeanIn.Task.EAsync`,
  `LeanIn.Runtime.Pinned`, `LeanIn.Runtime.Shared` or `LeanIn.Runtime.VMOf` (`LeanIn.Net.Udp.Async`, the
  module's local `abbrev Async α := Task.EAsync IO.Error α`, is the same head and is certified as
  `LeanIn.Task.EAsync`). Pure helpers, converters,
  readback accessors and pure value constructors returning a resource value are excluded by this head rule;
  by module file, the examples are `Task/Send.lean:63` (`Task.Item.sendable`), `Net/Transport.lean`
  (`Net.normalizeReadSize`, `Net.findDelimiter`), `Net/Resolver.lean` (`Resolved.ofAddress`,
  `Resolved.sourceOf`, `TraceEvent.durationNanos?`, `Resolver.default`), `Net/ResolverCache.lean`
  (`ResolverCache.Cache.resolver`) and `Net/Pipe.lean` (`Net.Pipe.connectedStream`). Public IO-headed verbs
  over an effect-adjacent resource are retained as `io` rows (`Net/ResolverCache.lean`'s
  `ResolverCache.new` and `Cache.purge`, `Net/Resolver.lean`'s `TraceGauge.new` and `Resolver.withTrace`).

The walked environment is the widened import closure of `LeanIn` plus the four coverage modules (53
modules), and the enumeration predicate is the four prefixes plus kind, result head and the exclusion rules
above — there is no per-declaration module-membership check. The enumerated surface includes the task layer,
`LeanIn.Async`'s op/await adapters and the `LeanIn.Net` verbs from the umbrella plus `Udp`, `Process`,
`Unix` and `BufWriter`; names moved into `Runtime.Time`, `Runtime.Leaf` or `Runtime.Spawn` are enumerated by
their new names. Six prefixed closure modules are not named by D3's annotation coverage and today contribute
no retained rows (structures, non-effect heads, externs): `LeanIn.Net.Capability`, `LeanIn.Net.Error`,
`LeanIn.Net.Pipe` (pulled in transitively by `LeanIn.Net.Unix`), `LeanIn.Runtime.AtomicUInt64`,
`LeanIn.Runtime.PinnedCell` and `LeanIn.Task.Send`; any future effect verb in them must either join D3's
coverage list or the exclusion list — the guarantee here is procedural honesty, not a mechanical
module-membership check.

## EN1 — the awaitability table is complete, unique, and truthfully labeled

**Actor.** The repository's public effect surface, enumerated from the compiled Lean environment.

**Boundary.** `nix develop -c bash tests/effect-naming-contract.sh EN1`, which compiles the enumeration
probe into the live Lean environment and reads the awaitability table from `EFFECT_TABLE` (default
`docs/interface.md`).

**Given.** A built `LeanIn` library and `docs/interface.md` carrying the awaitability table under the
awaitability heading.

**When.** The contract runs the environment probe, parses the table, and applies checks (a)–(e), then runs
the mutated-table affirmative control.

**Then.** Every enumerated effect verb and every table row satisfy:

- **(a) completeness and uniqueness.** Every enumerated verb appears exactly once in the table; every
  table row is an enumerated verb or the single syntax-only row `LeanIn.Runtime.timeoutRaw`; no name
  repeats.
- **(b) declaration resolution.** A generated probe containing `#check @Name` for every table row other
  than `LeanIn.Runtime.timeoutRaw` compiles with `lake env lean`.
- **(c) closed vocabulary.** Every row's class is one of the ten labels above.
- **(d) name-label consistency.** A verb-final `Raw` name is labeled `machine-direct`; a verb-final
  `WithCompletion` name is labeled `cps-only`.
- **(e) type-head certification.** A `LeanIn.Task.Async`/`LeanIn.Task.EAsync` head requires the class
  `machine-op` or `task-op`; a `LeanIn.Runtime.Pinned`/`Shared`/`VMOf` head requires exactly `pinned`,
  `shared` or `vmof`; a `machine-op` row carries a `Task.Async`/`Task.EAsync` head; a `task-op` row carries
  a `Task.Async`/`Task.EAsync` or `IO`/`BaseIO` head; a row labeled `io` carries an `IO`/`BaseIO` head;
  `machine-direct` and `cps-only` rows are exempt from head certification and governed by (d) and EN2(a).
  An `IO` head does not force `io`: `driver` and `plumbing` rows, and `task-op` rows, legitimately return
  `IO`/`BaseIO`.

**Affirmative control.** The fixture copies the table to a temporary file with three labels flipped and runs
the same checker through `EFFECT_TABLE` expecting exit 1 naming all three rows:

- `LeanIn.Runtime.Io.recv` relabeled `io` — caught by (e): a `Task.Async` head requires `machine-op` or
  `task-op`;
- `LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion` relabeled `machine-direct` — caught by (d):
  a `WithCompletion` name requires `cps-only`;
- `LeanIn.Runtime.PinnedConn.awaitLeaf` relabeled `machine-op` — caught by (e): a `Pinned` head requires
  `pinned` and `machine-op` requires a `Task.Async`/`Task.EAsync` head.

The unmutated table must pass first, and the parser self-test runs in the same invocation (a synthetic
document's marker-table row and out-of-section row are ignored while its two effect rows are read with
class).

**Why.** A table that omitted an effect verb, duplicated one, named a non-declaration, used a label outside
the vocabulary, or mislabeled a classifier leaf or completion form would state an awaitability the runtime
does not have; the mutated-table control proves the checker rejects exactly that kind of misstatement.

**Reachability — new surface.** At `c7d0742` (working tree clean before this fixture was added) no
awaitability table or convention section exists in `docs/interface.md`: the table-section detector's heading
search reads 0 hits, and the same detector's affirmative control on the existing `## 4. Task layer` heading
reads 1 in the same run, proving the detector finds real headings. No equivalent exposure exists under
another name: `tests/awaitable-contract.md` and `tests/effect-interface-contract.md` pin `awaitOp`
signatures and awaitability behavior for individual verbs, not a surface-complete labeled table. The
contract is pinned green on the final bytes; no reconstructed baseline is staged.

Base run: `nix develop -c bash tests/effect-naming-contract.sh EN1` against the unfixed tree exits 2 and
prints:

```
effect-naming: EN1 new surface — awaitability table section absent from docs/interface.md (heading matches=0; affirmative control "## 4. Task layer" matches=1)
```

**Reachability — boundary amendment (module-set rule).** EN1's boundary was widened from the `import LeanIn`
closure to the module set D3's annotation coverage names: the probe imports `LeanIn` plus `LeanIn.Net.Udp`,
`LeanIn.Net.Process`, `LeanIn.Net.Unix` and `LeanIn.Net.BufWriter` (`LeanIn.Net.BufferedWriter` namespace).
The widened boundary adds 22 public effect verbs, each already carrying its `**Awaitability:**` tag:

- `Udp.lean:103,111,119,149,167,299,324,344,399,481` — `LeanIn.Net.Udp.open`,
  `LeanIn.Net.Udp.Client.sendTo`, `LeanIn.Net.Udp.Client.recvFrom`, `LeanIn.Net.Udp.Client.close`,
  `LeanIn.Net.Udp.Client.localAddr`, `LeanIn.Net.Udp.PinnedClient.open`,
  `LeanIn.Net.Udp.PinnedClient.sendTo`, `LeanIn.Net.Udp.PinnedClient.recvFrom`,
  `LeanIn.Net.Udp.PinnedClient.close`, `LeanIn.Net.Udp.PinnedClient.localAddr` (ten);
- `Process.lean:177,214,230,237,357,384` — `LeanIn.Net.Process.spawn`,
  `LeanIn.Net.Process.spawnPinned`, `LeanIn.Net.Process.wait`, `LeanIn.Net.Process.kill`,
  `LeanIn.Net.Process.withSpawn`, `LeanIn.Net.Process.withSpawnPinned` (six);
- `Unix.lean:132,145` — `LeanIn.Net.Unix.connectPinned`, `LeanIn.Net.Unix.servePinned` (two);
- `BufWriter.lean:316,330,350,375` — `LeanIn.Net.BufferedWriter.new`,
  `LeanIn.Net.BufferedWriter.write`, `LeanIn.Net.BufferedWriter.flush`,
  `LeanIn.Net.BufferedWriter.close` (four).

Against the production tree as it stands with the 457-row table (the 22 rows not yet landed), the amended
EN1 exits 1 with `(a) missing awaitability table row` naming exactly those 22 verbs — the amended contract's
own assertion red on the gap, not a setup failure. EN2 is unaffected and exits 0.

## EN2 — the classifier agrees with the table, in both directions

**Actor.** A compiled `async def` machine probe, the classifier's own pattern table in `LeanIn/Async.lean`,
and the awaitability table in `docs/interface.md`.

**Boundary.** `nix develop -c bash tests/effect-naming-contract.sh EN2`, which extracts the
classifier-recognized names from the `classify` patterns in `LeanIn/Async.lean`, compiles and runs the
positive await probe, compiles the expected-failure probe, and compares the classifier groups against the
table's `machine-direct` rows.

**Given.** A built `LeanIn` library, `LeanIn/Async.lean`'s classifier patterns, and `docs/interface.md`'s
awaitability table.

**When.** The contract extracts and de-duplicates the classifier's `LeanIn.Runtime.*` and `LeanIn.Async.*`
pattern names, runs a HarnessClock-driven positive machine awaiting `Io.sleepRaw` and `RawCell.await`, runs
the negative probe awaiting `LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion`, and compares the two
groups with the table.

**Then.** The following hold:

- **(a) classifier groups and table agreement.**
  - The extracted `LeanIn.Runtime.*` group is exactly the fifteen pinned names — `Io.acceptRaw`,
    `Io.closeRaw`, `Io.recvRaw`, `Io.recvStallRaw`, `Io.recvTimeoutRaw`, `Io.sendAllRaw`, `Io.sendRaw`,
    `Io.sleepRaw`, `RawCell.await`, `RawCell.new`, `RawCell.resolve`, `VM.runAsync`, `selectRaw`,
    `timeoutRaw`, `timerRaw` (with `Io.recvRaw` in its two pattern arities counted once). It equals exactly
    the table's `machine-direct` rows under `LeanIn.Runtime` plus the `timeoutRaw` syntax-only row.
  - The extracted `LeanIn.Async.*` group is exactly the six pinned adapter names — `Op.read`, `Op.send`,
    `Op.sendAll`, `Op.close`, `Machine.awaitOp`, `awaitOp`. It equals exactly the table's six
    `machine-direct` adapter rows with no side-union exemptions.
  - The four in-step names (`RawCell.new`, `RawCell.resolve`, `timerRaw`, `Io.closeRaw`) each have exactly
    one machine-direct row carrying the `in-step` marker.
- **(b) positive await probe.** A `HarnessClock`-driven machine that awaits `Io.sleepRaw` and
  `RawCell.await` compiles and runs green through `Runtime.runVirtual`, reporting `positive=ok:41`.
- **(c) expected-failure probe.** Awaiting `LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion` fails
  compilation with the classifier's `async: unsupported effect in await` diagnostic. A successful compile
  or a different diagnostic fails the scenario.
- **(d) affirmative control.** The same probe harness awaiting `Io.sleepRaw` (the positive machine above,
  plus the name-existence detector resolving `LeanIn.Runtime.Io.sleepRaw`) compiles and runs green, proving
  the failure detector distinguishes supported from unsupported forms.

**Why.** The classifier's recognized-name set is the actual boundary of what `async def` can await. If a
`machine-direct` table row named a form the classifier does not recognize, or a classifier-recognized leaf
was unmarked, labeled with another class, or missing from the table, the convention would disagree with the
compiler; a `WithCompletion` form the classifier recognizes would be machine-awaitable despite its label.

**Reachability — new surface.** At `c7d0742` the await-behavior facts themselves already hold (awaiting
`recvTimeoutRawAfterSubmit` already fails with `async: unsupported effect in await`), so the behavior probes
are not a red; the boundary genuinely absent at base is the name-to-class binding and its surface-complete
pin. At base the post-rename declaration `LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion` is absent
(`Unknown identifier`), while the same detector's affirmative control `LeanIn.Runtime.Io.sleepRaw` resolves;
the classifier groups already extract to the pinned fifteen and six names; and no test document labels or
pins the classifier's recognized-name set. The substantive absence search over tracked test documents,
`git grep -nicE "machine-direct|recognized.-name|recognized.*name set|what you can await" -- 'tests/*.md'`,
reads 0, while the identical pattern over `docs/design/07-compiled-machines.md` reads 2 (its "What you can
await" section), proving the pattern matches real content in the same corpus class. The stated limit is that
a prose search cannot rule out a paraphrase; the binding check is EN2(a) against the final table. The
contract is pinned green on the final bytes; no reconstructed baseline is staged.

Base run: `nix develop -c bash tests/effect-naming-contract.sh EN2` against the unfixed tree exits 2 and
prints the recorded base observations:

```
effect-naming: EN2 base observation — classifier groups match the pinned sets (Runtime=15, Async=6)
effect-naming: EN2 base observation — positive sleepRaw/RawCell.await probe ran green (positive=ok:41)
effect-naming: EN2 base observation — post-rename declaration LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion is absent: Unknown identifier `LeanIn.Runtime.Io.recvTimeoutAfterSubmitWithCompletion` (affirmative control LeanIn.Runtime.Io.sleepRaw resolved)
effect-naming: EN2 base observation — negative WithCompletion await probe rejected: async: unsupported effect in await
effect-naming: EN2 base observation — awaitability table section absent from docs/interface.md (heading matches=0; affirmative control "## 4. Task layer" matches=1)
effect-naming: EN2 new surface — name-to-class binding and surface-complete pin absent at base
```

## Limits

- The table parser reads Markdown pipe-table rows under the awaitability heading and requires fully
  qualified `LeanIn.` names in the first cell and the class label in the second cell; formatting changes
  outside those cells are ignored, and a malformed row without a class is a scenario failure.
- The enumeration filter is the rule stated above: kind, generated-auxiliary, projection/instance,
  `@[extern]` and result-head rules. A new public declaration whose result head is outside the listed
  effect heads is treated as a pure helper/converter/accessor and is outside the table; a new IO-headed
  public declaration is inside it.
- EN1's `#check` probe certifies name resolution, not whether a declaration is an effect verb; the
  environment enumeration supplies that classification.
- EN2 extracts the classifier names from the pattern lines in `LeanIn/Async.lean` by source shape; a
  pattern written outside the recognized `| \`(LeanIn....)` form would not be extracted, and the pinned
  fifteen/six-name comparison is the check that the expected surface is present.
- The prose absence search is a reachability record only; it cannot rule out a paraphrase, and the binding
  is carried by EN2(a) executed against the final table.
