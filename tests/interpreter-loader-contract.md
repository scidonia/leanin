# Interpreter loader contract

`lake env lean --run` interprets Lean code and resolves LeanIn's `@[extern]` declarations through shared
library symbols. A LeanIn interpreter run loads one library, `.lake/build/lib/libleanin_LeanIn.so`; the
package does not require a downstream script to name each native archive or to load them in a particular
order. The shared library folds the root package's production native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `stream_job`) and the required `«leanin-core»` package's
`sync_core` archive (`leanin-core/.lake/build/lib/libsync_core.a`) into the Lean module objects, including
the dependency `LeanInCore` objects, at link time. The benchmark-only `pinned_cell_bench` archive is not
folded. Compiled executables keep their existing static-archive links; this change is the interpreter path
only, with no runtime semantics or initialization change.

The loader is built by the package's own Lake configuration (`lakefile.lean`, `lean_lib LeanIn`) and the
quoted core package's `extern_lib sync_core` declaration (`leanin-core/lakefile.lean`): the `moreLinkArgs`
entry links the production archives from the root and core build directories and uses the Lean toolchain's
normal shared-library link flags. A future production native archive is added on the LeanIn build side
(`productionNativeLibs` in `lakefile.lean`); downstream scripts, which only name the one shared library,
need no edit. Adding a new archive without folding it leaves its symbols unresolved and is caught by the
archive-symbol check below.

## Commands

From the repository root:

```sh
nix develop -c bash tests/interpreter-loader-contract.sh NL1
nix develop -c bash tests/interpreter-loader-contract.sh NL2
nix develop -c bash tests/interpreter-loader-contract.sh NL3
nix develop -c bash tests/interpreter-loader-contract.sh NL4
```

`NL1`–`NL3` build what they need under `LEANIN_INTERPRETER_LOADER_BUILD_WATCHDOG` (default 1800 s) and bound
each interpreter run under `LEANIN_INTERPRETER_LOADER_WATCHDOG` (default 300 s). `NL4` is pure text and runs
no build or executable. Exit status `0` means the selected scenario and its controls hold; `1` means the
selected scenario's own `Then` does not hold (an unresolved `np_*`/`uv_*` symbol, a LeanIn native `NEEDED`
entry, a benchmark symbol, a missing archive symbol, a probe that does not load or print its record, a copied
closure that fails, a missing loader path that does not fail loudly, or an absent required documentation
phrase); `2` is a setup error before the assertion (unknown scenario, build failure, missing archive or
scratch input, missing tool, watchdog expiry, or a failing fixture detector control). A watchdog expiry is a
setup error, never a red.

## Red observation at the base revision

At the nominated base revision `f6d09dae536d347972850f9231f586212bb702a4`, `lake build LeanIn:shared` produces
`.lake/build/lib/libleanin_LeanIn.so` with no `np_*` symbols defined and 233 undefined `np_*` symbols. A
downstream-style single-entry run fails before interpretation:

```text
lean: symbol lookup error: .lake/build/lib/libleanin_LeanIn.so: undefined symbol: np_atomic_u64_new
```

The fixture reconstructs each scenario's own red in an isolated copy of the base revision, with the fixture
and this page copied in and the base README, AGENTS.md and `docs/design/10-using.md` unchanged:

- `NL1` exits `1` at its probe load assertion: status `127`, `undefined symbol: np_atomic_u64_new`.
- `NL2` exits `1` at its downstream package probe load assertion after building the copied base dependency:
  status `127`, `undefined symbol: np_atomic_u64_new` in the copied LeanIn build directory.
- `NL3` exits `1` at its copied-closure probe load assertion: status `127`, `undefined symbol:
  np_atomic_u64_new` in the closure directory.
- `NL4` exits `1` at its README phrase assertion: the base `README.md` lacks `lake build LeanIn:shared`.

Each base failure is the scenario's own `Then`, not a setup error. On this tree the probes run and print
their records, the archive/ELF checks hold, and the documentation phrases are present.

## NL1 — one loader entry is self-contained and runs the native probe

**Actor.** A temporary Lean interpreter probe written into the fixture's scratch directory, plus the ELF
symbol and archive inspections over the built library.

**Boundary.** `lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --run <probe>`, the shared
library's dynamic symbol table and `NEEDED` entries, the production root `.lake/build/lib/lib*.a` archives and
the core `leanin-core/.lake/build/lib/libsync_core.a` archive, plus the root and quoted core `lakefile.lean`
`extern_lib` declarations.

**Given.** A built `LeanIn:shared` and its non-benchmark production native archives. The probe imports
`LeanIn.Runtime.AtomicUInt64`, `LeanIn.Runtime.PinnedCell`, `LeanIn.Runtime.LaneHandoff.Core`,
`LeanIn.Runtime.LaneHandoff.Spsc`, `LeanIn.Runtime.LaneHandoff.Mpsc` and `LeanIn.Task.Sync`, and calls one
native-backed operation from each archive: `AtomicUInt64.new`/`loadAcquire`/`storeRelease`/`fetchAddRelaxed`,
`PinnedCell.new`/`depth`/`destroy`, `SlotTable.new`/`capacity`/`close`/`destroy`,
`SpscRing.new`/`attachProducer` with `SpscProducer.close`, `Mpsc.new`/`destroy`, and
`Channel.new`/`tryRecv`/`close`.

**When.** The fixture parses both `lakefile.lean` and the quoted `«leanin-core»` package lakefile, builds the
library and every non-benchmark `extern_lib` archive named in either lakefile (including the core archive at
`leanin-core/.lake/build/lib/libsync_core.a`), runs the probe from the repository root with the one
`--load-dynlib` argument, and inspects the library's `nm` and `readelf -d` output against those archives.

**Then.**

- The probe runs and prints exactly one record:
  `loader|atomic=7,9,9,14|pinned=0|slot=2,1|mpsc=ok|channel=empty|done=1`. A load failure naming an unresolved
  symbol is the scenario's own `Then` failure; a failure to compile or run the probe for another reason is a
  setup error.
- `nm -D --undefined-only libleanin_LeanIn.so` has no `np_*`, `uv_*` or `lp_leanin_x2dcore_*` symbol;
  `readelf -d` has no `NEEDED` entry naming `libnetuv`, `libpinned_cell`, `liblane_handoff_*`, `libsync_core`
  or a dependency `LeanInCore` shared library.
- Every global symbol defined by each non-benchmark production archive named in the root or core lakefile
  (`.lake/build/lib/lib*.a` for the root archives and `leanin-core/.lake/build/lib/libsync_core.a` for the
  core archive) is defined in the shared library's dynamic symbol table and is not left unresolved there.
  The shared library defines no `np_pinned_bench_cell_*` or `np_pinned_probe_*` benchmark symbol.

## NL2 — downstream and benchmark package directories run with one loader entry

**Actor.** A temporary downstream Lake package and a separate temporary benchmark Lake package, both
requiring LeanIn from a copied source tree at an arbitrary temporary path.

**Boundary.** `lake build @leanin/LeanIn:shared` in the downstream package, and
`lake env lean --load-dynlib=<copied LeanIn>/.lake/build/lib/libleanin_LeanIn.so --run <probe>` from each
package's own directory.

**Given.** A copy of `LeanIn/`, `c/`, `leanin-core/` source package files including `leanin-core/c/`
(excluding `.lake`), `LeanIn.lean`, `lakefile.lean`, `lean-toolchain` and `lake-manifest.json` in a
temporary directory outside the repository; two downstream packages whose lakefiles
`require leanin from` that copy; the NL1 probe in each package directory.

**When.** The fixture builds `@leanin/LeanIn:shared` from the downstream package directory and runs the probe
with one `--load-dynlib` entry from the downstream package directory and from the benchmark package directory.

**Then.** Both runs exit `0` and print the same exact NL1 loader record. The loader used by both runs is the
one built in the copied LeanIn package's `.lake/build/lib/`; no command names an individual native archive or
sets `LD_PRELOAD`.

## NL3 — copied closure and loud missing-loader failure

**Actor.** A copied closure directory holding only `libleanin_LeanIn.so` and the `.olean` tree, run from an
unrelated working directory with only the closure's Lean path in `LEAN_PATH`, plus a second invocation naming
an absent loader path.

**Boundary.** `lean --load-dynlib=<closure>/lib/libleanin_LeanIn.so --run <probe>` and
`lean --load-dynlib=<closure>/lib/missing/libleanin_LeanIn.so --run <probe>`.

**Given.** After building `LeanIn:shared`, the fixture copies `libleanin_LeanIn.so`, the root
`.lake/build/lib/lean` tree and the core `leanin-core/.lake/build/lib/lean` tree merged into one directory
into a temporary closure directory, and asserts that the closure contains no other `.so` or `.a` file and
holds the compiled `LeanInCore` oleans.

**When.** The fixture runs the probe from an unrelated directory with the closure on `LEAN_PATH`, then runs
it again with the loader path under `missing/`.

**Then.** The copied-closure run prints the exact NL1 record without any sibling native library. The missing
loader path exits nonzero, names the missing path, and reports a library load error (`error loading
library`); a missing path that succeeds or fails without naming the path is a `Then` failure.

## NL4 — documentation names the supported loader entry

**Actor.** A pure-text phrase detector over `README.md`, `docs/design/10-using.md`, `AGENTS.md` and this
page.

**Boundary.** Text-file reads only; no build, executable, network, clock or scratch input outside a temporary
detector control.

**Given.** The four tracked documentation files. The fixture checks its own phrase detector with a synthetic
present line (must be accepted) and a synthetic absent line (must be rejected) before reading the documents.

**When.** The detector requires the stable build and invocation phrases: `lake build LeanIn:shared`,
`lake env lean --load-dynlib=` with `libleanin_LeanIn.so`, the downstream `lake build @leanin/LeanIn:shared`
entry, the loud-failure sentence, this contract page's link, and the AGENTS command `interpreter-loader-contract.sh NL1`.

**Then.** Every required phrase is present and the NL1–NL4 section headings are present on this page; an
absent phrase is the scenario's own `Then` failure. The fixture's synthetic detector control holds.

## Limits and assumptions

- The Lean interpreter itself still supplies Lean's own runtime symbols (`initialize_Lean*`, `l_*` and the
  Lean shared runtime), as it does for any `--load-dynlib` library. This contract covers LeanIn's `np_*` and
  `uv_*` native symbols and the absence of LeanIn native-library `NEEDED` entries; it does not claim the
  shared library is a standalone Lean executable.
- The folding is a link-time property of `LeanIn:shared`: the same Lake/toolchain linker flags that build the
  package's extern shared libraries are used, and the resulting library has only system-library `NEEDED`
  entries. It does not change LeanIn's Lean runtime, scheduler, lowering, ABI, initialization order or
  compiled-executable archive links.
- `NL2` uses a copied source dependency, not a network dependency or a real Nix store binary cache; `NL3`
  copies the built `.so` and the merged root and core `.olean` trees rather than invoking Nix. Both exercise the artifact shape a Nix
  closure or offline worker carries: one loader file and the compiled Lean tree, with no sibling LeanIn
  native libraries.
- The copied-closure and downstream runs invoke the single loader entry only; static native archives are
  still built for NL1's archive-symbol check and for compiled executables. Dependency package build artifacts
  (`leanin-core/.lake/build/lib/libsync_core.so` or a dependency shared library) are not loader entries and
  do not enter the copied closure.
