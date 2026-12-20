# Core and proof package contract

This page fixes the checks for the LeanIn package split into the `«leanin-core»` package under
[`leanin-core/`](../leanin-core) and the separate `«leanin-core-proofs»` package under
[`leanin-core-proofs/`](../leanin-core-proofs), with executable checks in the adjacent fixture
[`tests/core-package-contract.sh`](core-package-contract.sh). It covers the root and package Lake
graphs, the root, core and proof builds, the `RuntimeContract` module split and the moved
`sync_core` trace-driver paths.

## Actor, boundary, commands and records

**Actor.** A developer or downstream tooling check invoking Lake builds from the repository root or
a package directory, and resolving package manifests, Lean module paths and C trace-driver paths in
the repository tree.

**External boundary.** Root and package `lakefile.lean` and `lake-manifest.json`, `lean-toolchain`,
stripped Lean source module imports and namespaces/declarations, tracked C driver paths, clean-copy
Lake builds under `mktemp -d`, git object content for the pinned base archive comparison, and the
fixture's exit status and `|`-separated records. No private runtime internals are reached and no
scenario starts a network service, language model, live clock or entropy source.

**Commands.** From the repository root:

```bash
nix develop -c bash tests/core-package-contract.sh CP1
nix develop -c bash tests/core-package-contract.sh CP2
nix develop -c bash tests/core-package-contract.sh CP3
nix develop -c bash tests/core-package-contract.sh CP4
nix develop -c bash tests/core-package-contract.sh CP5
nix develop -c bash tests/core-package-contract.sh base
nix develop -c bash tests/core-package-contract.sh base --base-root /absolute/path/to/isolated/base/archive
```

CP1–CP3 build in clean scratch copies with `lake build` bounded by
`LEANIN_CORE_PACKAGE_BUILD_WATCHDOG` (default `1800` seconds). CP4, CP5 and `base` are pure
filesystem/source/git checks and run their whole path under `LEANIN_CORE_PACKAGE_WATCHDOG` (default
`300` seconds). A watchdog expiry is a setup failure (exit `2`), never a scenario assertion failure.
Scratch files live only under `mktemp -d` outside the repository with an exit trap removing them,
and the fixture rejects a temporary directory inside the repository. No tracked file is written.

**Exit status.**

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds and all same-invocation controls behaved |
| `1` | the selected scenario's own observable relation failed on the real tracked files or real build artifacts |
| `2` | a setup, build, malformed/missing/repeated record, watchdog or same-invocation detector or self-control failure |
| `3` | the base absence observation completed on the isolated base archive and the three separately named role records were printed and verified; not a scenario failure and not a setup failure |

**Records and parsing.** Each passing scenario prints exactly one `cp1|...`/`cp2|...`/`cp3|...`/
`cp4|...`/`cp5|...` record on stdout: a single line of `|`-separated `key=value` members where each
key appears once with a nonempty value and the line ends `|done=1`. When a scenario's own relation
fails, it exits `1` with `core-package-contract: <selector> assertion failed: ...` diagnostics and
the collected facts on stderr and prints no record on stdout. The base selector prints exactly three
`core-package-contract|role=...|...|done=1` records and one non-record diagnostic line
`core-package-contract: base absence observation complete (not a scenario red)`. Malformed or
repeated records are setup failures (exit `2`). Diagnostic detail goes to stderr only.

Relations bind compared values to named fields or parsed structures rather than checking token
presence in concatenated text: require directives are parsed into package/path pairs, manifests
are parsed as JSON objects, Lean imports and namespaces/declarations are parsed from stripped Lean
source, and path sets are compared as exact sets.

**Same-invocation controls.** Every detector runs a positive control on a valid synthetic image
and one or more negative near-miss controls under `mktemp -d` in the same invocation. A control that
accepts what it must reject, or rejects a valid copy, is a setup failure (exit `2`), never a
scenario pass and never a scenario failure (exit `1`). The real tree's own relation failures remain
exit `1`.

## base — Base absence observation roles

At base revision `9c87618209d35921148e57cb36ec710165b488b9`, the intended `«leanin-core»` and
`«leanin-core-proofs»` path-package boundary, root-to-core path dependency, separate proof build
and proof/trace payload placement are absent under any name. The base selector either extracts an
isolated `git archive 9c87618209d35921148e57cb36ec710165b488b9` into a `mktemp -d` directory
outside the repository or reads the absolute directory supplied with `--base-root`. A supplied
directory must exist, lie outside the repository (resolved with `realpath`), and be verified
against a fresh isolated `git archive` extraction of the same pinned base commit by one predicate:
equal sorted relative path/type set (regular files, directories, symlinks), byte equality
(`cmp -s`) of every regular file and equal `readlink` targets for every symlink. Any modified,
added, removed or type-changed path, an inside-repository or missing directory, or unavailable
`git`/`tar` is a precondition failure (exit `2`) before any role record is printed. The same
predicate runs same-invocation root-verification controls: a clean archive copy is accepted, while
copies with a mutated `README.md` and with an added file are rejected; a control behaving opposite
its required result exits `2`. The base selector never mutates the repository and stages no cut,
builds nothing and reports no scenario failure; it prints three separately named roles and exits
`3`.

Each role record is a single `|`-separated line of unique nonempty `key=value` members ending
`|done=1`, carrying `baseRoot=<absolute resolved archive path>`, `baseRootVerified=1` and
`baseCommit=9c87618209d35921148e57cb36ec710165b488b9`.

- **`role=absence-evidence`.** The file-presence detector returns absent for `leanin-core/`,
  `leanin-core-proofs/` and every listed package/module path under them:
  `leanin-core/lakefile.lean`, `leanin-core/lake-manifest.json`,
  `leanin-core/lean-toolchain`, `leanin-core/LeanInCore.lean`,
  `leanin-core/LeanInCore/Model/RuntimeContract.lean`,
  `leanin-core-proofs/lakefile.lean`, `leanin-core-proofs/lake-manifest.json`,
  `leanin-core-proofs/lean-toolchain`, `leanin-core-proofs/LeanInCoreProofs.lean`,
  `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`,
  `leanin-core-proofs/C/sync-core-channel-trace-driver.c` and
  `leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c`. The same `require`-directive
  parser finds `0` require lines in base root `lakefile.lean` (which declares only
  `package leanin where` at line `4`). The same manifest JSON parser finds base root `"name":
  "leanin"` and `"packages": []` (`0` path packages, `0` names `"«leanin-core»"` or
  `"«leanin-core-proofs»"`). A tracked-surface literal line scan over base `docs/`, `LeanIn/`,
  `LeanIn.lean`, `c/`, `tests/`, `lakefile.lean` and `lake-manifest.json` finds `0` matches for
  `leanin-core`, `leanin-core-proofs`, `LeanInCore`, `LeanInCoreProofs`,
  `LeanInCore.Model.RuntimeContract` and `LeanInCoreProofs.Model.SyncCoreConcrete`.
  `ROADMAP.md` is reported separately as roadmap metadata only (`14` matching lines for
  `leanin-core`/`LeanInCore`, `9` for `leanin-core-proofs`/`LeanInCoreProofs`) and is not an
  exposure. Base has `LeanIn/Model/RuntimeContract.lean` (`57140` lines) holding both abstract and
  concrete model in one root package module, and both trace drivers under `tests/`. Therefore the
  intended boundary — separate `«leanin-core»` and `«leanin-core-proofs»` path packages, root
  requiring core only, proof package requiring core and building separately, with proof/trace
  payloads outside the root package — is genuinely absent under any name.
- **`role=detector-validity-control`.** On the same archive the same file-presence detector
  resolves base `lakefile.lean`, `lake-manifest.json`, `LeanIn/Model/RuntimeContract.lean`,
  `tests/sync-core-channel-trace-driver.c` and `tests/sync-core-semaphore-waiter-trace-driver.c`
  as present (and the example package files). The same `require` parser resolves base
  `examples/handler-package/lakefile.lean:8` `require leanin from "../.."` (count `1`) while root
  has `0`. The same package/manifest parser resolves base `package leanin where`
  (`lakefile.lean:4`), `package handlerPackage where`
  (`examples/handler-package/lakefile.lean:4`), root manifest `"name": "leanin"`, and
  `examples/handler-package/lake-manifest.json` package `"name": "handlerPackage"` with one path
  dependency `"leanin"`. The same stripped-source/namespace detector resolves
  `namespace LeanIn.Model.RuntimeContract` at base `LeanIn/Model/RuntimeContract.lean:43` and
  `inductive CNodeState` at line `42507`, while returning `0` for `LeanInCore`, `LeanInCoreProofs`
  and `SyncCoreConcrete` outside `ROADMAP.md`. Same-run synthetic controls under `mktemp -d`: a
  clean base copy is accepted with all absence counts zero; a copy adding
  `require «leanin-core» from "leanin-core"` or a synthetic `leanin-core/lakefile.lean` or
  `leanin-core-proofs/lakefile.lean` marker is rejected by the same detector; a control behaving
  opposite its required result exits `2`.
- **`role=equivalent-exposure`.** The same parser inspects all six base tracked Lake/toolchain
  paths (`lakefile.lean`, `lake-manifest.json`, `lean-toolchain`,
  `examples/handler-package/{lakefile.lean,lake-manifest.json,lean-toolchain}`). Base has exactly
  one root package `leanin` whose single default `LeanIn` library globs include `LeanIn.Model`,
  `LeanIn.Runtime` and `LeanIn.Theory` together; the only other package is the downstream example
  `handlerPackage` requiring root `leanin from "../.."`, not a core/proof split; root manifest
  `packages` is empty; no Sealean dependency appears in any lakefile or manifest; both model bodies
  live in the one root module and both drivers under `tests/`. Result: `equivalentBoundary=0`,
  `equivalentExposure=core-proof-package-split-absent`,
  `equivalentSurfaceUnderAnotherName=none`,
  `examplePackageClassification=downstream-example`; the example package is recorded as a
  downstream example, not an equivalent boundary. Same-run near-equivalent controls on scratch
  copies of the base archive: clean base accepted; a synthetic alternately named sibling
  core+proofs package pair with a root path require detected as a complete equivalent
  (`equivalentBoundary=1`, `detected=1`); a partial single extra require/sibling package without a
  proof separation stays below threshold (`equivalentBoundary=0`); a control behaving opposite its
  required result exits `2`.

A base root containing an owned path or exposing the intended package split, or differing from the
pinned base archive in any path, type, regular-file byte or symlink target, is a precondition
failure (exit `2`) with no role record printed, never exit `1` or `3`. The same contract bytes run
green on the final files.

## CP1 — Root/default/`LeanIn` build resolves and builds `«leanin-core»` only

**Actor.** A developer or downstream tooling check running Lake builds from the repository root
and inspecting the root package graph and build artifacts.

**Boundary.** Root `lakefile.lean` require declarations, root `lake-manifest.json` resolved
package list, and clean-copy invocations of `lake build` (default target), `lake build LeanIn` and
`lake build LeanInCore.Model.RuntimeContract` from the root.

**Given.** The root package files, `LeanIn/`, `LeanIn.lean`, `c/`, `leanin-core/` and
`leanin-core-proofs/` source trees, copied without `.lake` into a fresh `mktemp -d` directory, with
both package lakefiles present before the build as an affirmative input control.

**When.** The fixture parses and binds the root require set and manifest package entry, then runs
bounded `lake build`, `lake build LeanIn` and `lake build LeanInCore.Model.RuntimeContract` in the
clean scratch copy.

**Then.**

1. The stripped root `lakefile.lean` require directive set is exactly one entry binding package
   name `«leanin-core»` to path `"leanin-core"`; it contains no `leanin-core-proofs` token and no
   name matching `sealean` (case-insensitive).
2. Parsed root `lake-manifest.json`: root package `"name"` is `"leanin"`; `"packages"` contains
   exactly one entry parsed as `name == "«leanin-core»"`, `dir == "leanin-core"`,
   `type == "path"`, `configFile == "lakefile.lean"`; no entry names `«leanin-core-proofs»` or any
   Sealean package.
3. All three builds exit `0`; root `LeanIn` build artifacts exist (`LeanIn…olean`) and dependency
   `leanin-core/.lake/build/lib/lean/LeanInCore/Model/RuntimeContract.olean` exists.
   `leanin-core-proofs/.lake` is absent after the builds, no `LeanInCoreProofs` `.olean` exists
   anywhere in the scratch copy, the proof package source tree remained present and unchanged, the
   root manifest still lists exactly the single `«leanin-core»` path package, and no Sealean
   package directory or artifact appears.

A build failure or watchdog expiry is setup exit `2`. A successful build with a proof artifact,
changed proof source, proof/Sealean manifest entry or Sealean artifact is the scenario's own `Then`
failure (exit `1`).

**Controls.** The root parser accepts a valid synthetic root lakefile/manifest image and rejects
near-miss copies with an extra proof require, extra Sealean require, a sole core require whose path
is wrong (count unchanged), wrong manifest dir, extra proof or Sealean manifest entry, or wrong
manifest root name; any control behaving opposite exits `2`. The artifact and proof-tree detectors
run in the same invocation on synthetic scratch images under `mktemp -d`: a clean image with a
root `LeanIn.olean` and proof source file is accepted, while an image containing
`leanin-core-proofs/.lake`, a `LeanInCoreProofs` `.olean`, a `sealean`-named artifact, or a mutated
proof-tree copy is rejected; any control behaving opposite exits `2`.

**Base observation.** At `9c87618` no `«leanin-core»`/`«leanin-core-proofs»` package boundary or
root-to-core path dependency exists under any name; the shared `base` role records establish the
absence, detector validity and no equivalent exposure. No cut is staged.

**Limits.** CP1 observes the package graph and the real Lake root/default builds in a clean copy;
it proves no runtime, native ABI, weak-memory, refinement or proof claim.

## CP2 — `«leanin-core»` builds standalone and dependency-light

**Actor.** A developer or downstream tooling check building the `«leanin-core»` package from its
own directory and inspecting its package dependencies, manifest and source import closure.

**Boundary.** `leanin-core/lakefile.lean`, `leanin-core/lake-manifest.json`,
`leanin-core/lean-toolchain`, stripped Lean imports under `leanin-core/`, and a clean-copy
`lake build` run from the copied `leanin-core/` directory.

**Given.** The copied `leanin-core/` source tree without `.lake` and parent `LICENSE`/`NOTICE`
under a fresh `mktemp -d` directory.

**When.** The fixture parses and binds the core package declaration, require count, default
library target, manifest, toolchain and Lean module import closure, then runs bounded
`lake build` from the copied `leanin-core/` directory.

**Then.**

1. Parsed `leanin-core/lakefile.lean`: package declaration name is `«leanin-core»`; `require`
   directive count is `0`; default library target is `LeanInCore` with `.one LeanInCore` and
   `.submodules LeanInCore`.
2. Parsed `leanin-core/lake-manifest.json`: `"name" == "«leanin-core»"`, `"packages"` is an empty
   array, and no Sealean/other dependency entry exists. `leanin-core/lean-toolchain` bytes equal
   root `lean-toolchain` bytes (`leanprover/lean4:v4.35.0`).
3. Over stripped Lean source under `leanin-core/`, every `import` module token is exactly `Std`,
   `Init`, or starts with the `LeanInCore` module prefix (not `LeanInCoreProofs`); zero imports
   name `LeanIn.`, `LeanInCoreProofs`, or `Sealean`/`sealean`; `LeanInCore.lean` public-imports
   `LeanInCore.Model.RuntimeContract` and the module tree `LeanInCore.lean` plus `LeanInCore/`
   exists. The abstract model file declares `namespace LeanInCore.Model.RuntimeContract`.
4. The standalone build exits `0` and creates `LeanInCore.olean` and
   `LeanInCore/Model/RuntimeContract.olean`; the copied manifest remains zero-package and no
   Sealean package artifact exists.

**Controls.** The parser/import detector accepts a valid synthetic core package image and rejects
near-miss copies with an extra require, nonempty manifest, import of `LeanIn.*`, import of
`LeanInCoreProofs.*`, import of `Sealean.*`, non-prefix module token, mismatched toolchain, wrong
namespace or missing `.submodules`. It scans every `.lean` source file under the package directory
pruned of `.lake` except the package `lakefile.lean` (parsed as the package definition), so an added
`.lean` outside the module tree with a forbidden import is rejected while a forbidden import under
`.lake` is ignored. The post-build manifest detector accepts a valid
zero-package manifest and rejects changed copies (extra package, Sealean package, wrong name); the
Sealean artifact detector accepts a clean synthetic build image and rejects one containing a
sealean-named path. Any control behaving opposite exits `2`.

**Base observation.** At `9c87618` no `leanin-core/` package, `«leanin-core»` package declaration,
`LeanInCore` library target or standalone core build exists under any name; base evidence is the
shared role records.

**Limits.** CP2 observes the core package definition, import closure and standalone Lake build;
it makes no runtime or proof claim.

## CP3 — `«leanin-core-proofs»` builds separately, depends only on core, and holds the concrete model/trace drivers

**Actor.** A developer or downstream tooling check building the `«leanin-core-proofs»` package
from its own directory and inspecting its package graph, source import closure and concrete
`sync_core` model/driver placement.

**Boundary.** `leanin-core-proofs/lakefile.lean`, `leanin-core-proofs/lake-manifest.json`,
`leanin-core-proofs/lean-toolchain`, stripped Lean imports under `leanin-core-proofs/`, concrete
model/driver paths, and a clean-copy `lake build` run from a parent containing only `leanin-core/`
and `leanin-core-proofs/` (no root package).

**Given.** Copied `leanin-core/` and `leanin-core-proofs/` source trees without `.lake` and
parent `LICENSE`/`NOTICE` in a fresh `mktemp -d` directory with no root package source.

**When.** The fixture parses and binds the proof package declaration, require set, default library
target, manifest, toolchain, module import closure, concrete model declarations/drivers, then runs
bounded `lake build` from the copied `leanin-core-proofs/` directory.

**Then.**

1. Parsed `leanin-core-proofs/lakefile.lean`: package name is `«leanin-core-proofs»`; `require`
   directive set is exactly one entry binding `«leanin-core»` to `"../leanin-core"`; no
   `«leanin-core-proofs»`/Sealean/other require; default library target is `LeanInCoreProofs`.
2. Parsed manifest: `"name" == "«leanin-core-proofs»"`; `"packages"` contains exactly one path
   entry parsed as `name == "«leanin-core»"`, `dir == "../leanin-core"`, `type == "path"`,
   `configFile == "lakefile.lean"`; no Sealean package. Proof `lean-toolchain` bytes equal root
   `lean-toolchain` (`leanprover/lean4:v4.35.0`).
3. Over stripped Lean source under `leanin-core-proofs/`, every `import` module token is `Std`,
   starts with `LeanInCore.`, or starts with `LeanInCoreProofs`; zero imports name `LeanIn.` or
   `Sealean`/`sealean`; `LeanInCoreProofs.lean` public-imports
   `LeanInCoreProofs.Model.SyncCoreConcrete` and the module tree `LeanInCoreProofs.lean` plus
   `LeanInCoreProofs/` exists.
4. `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` declares
   `namespace LeanInCoreProofs.Model.SyncCoreConcrete`, imports and opens
   `LeanInCore.Model.RuntimeContract`, and carries the parsed declarations `CNodeState`,
   `CChanState`, `CChanInv`, `CSemState`, `cSemNew`; both trace drivers are present as nonempty
   files at `leanin-core-proofs/C/sync-core-channel-trace-driver.c` and
   `leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c`.
5. The separate proof build exits `0` and creates
   `LeanInCoreProofs/Model/SyncCoreConcrete.olean` while resolving/building
   `leanin-core/.lake/build/lib/lean/LeanInCore/Model/RuntimeContract.olean` from the sibling path
   package; the proof manifest remains one core package and no Sealean artifact appears.

**Controls.** The parser/import/concrete-model detector accepts a valid synthetic proof-package
image and rejects near-miss copies with an extra root require, wrong manifest dir or Sealean
package, import of `LeanIn.*` or `Sealean.*`, missing open, missing declaration, wrong namespace,
mismatched toolchain, missing or empty trace driver. It scans every `.lean` source file under the
package directory pruned of `.lake` except the package `lakefile.lean` (parsed as the package
definition), so an added `.lean` outside the module tree with a forbidden import is rejected while a
forbidden import under `.lake` is ignored. The post-build manifest detector
accepts a valid one-core-package manifest and rejects changed copies (extra package, Sealean
package, wrong dir, wrong name); the Sealean artifact detector accepts a clean synthetic build
image and rejects one containing a sealean-named path. Any control behaving opposite exits `2`.

**Base observation.** At `9c87618` no `leanin-core-proofs/` package, proof model path, moved
drivers or separate proof build exists under any name; base evidence is the shared role records.

**Limits.** CP3 observes the proof package definition, import closure, concrete model declarations
and separate Lake build; the concrete model and trace conformance behavior remain pinned by their
existing contract fixtures.

## CP4 — `RuntimeContract` split migration: old path absent, core/proof modules present, no shim or duplicate module

**Actor.** A downstream consumer or path-sensitive tooling check resolving Lean module paths and
namespaces in the repository tree (pure file/source detector; no import or build).

**Boundary.** Tracked Lean module paths and stripped Lean source namespaces/declarations/imports
under `LeanIn/`, `leanin-core/` and `leanin-core-proofs/`.

**Given.** The tracked Lean source tree.

**When.** The fixture scans Lean paths and stripped source and binds the exact `RuntimeContract`
and `SyncCoreConcrete` path sets, namespaces, imports/opens, split markers and old-namespace/alias
detectors.

**Then.**

1. The old combined path `LeanIn/Model/RuntimeContract.lean` is absent, and no
   `LeanIn/Model/RuntimeContract*.lean` path exists; the new abstract path
   `leanin-core/LeanInCore/Model/RuntimeContract.lean` and new concrete path
   `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` are present.
2. The repository's Lean paths named `RuntimeContract.lean` equal exactly
   `{leanin-core/LeanInCore/Model/RuntimeContract.lean}` and paths named `SyncCoreConcrete.lean`
   equal exactly `{leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean}` (no duplicate
   copy under `LeanIn/` or the other package).
3. Parsed stripped sources: the core file declares
   `namespace LeanInCore.Model.RuntimeContract`; `leanin-core/LeanInCore.lean` public-imports
   `LeanInCore.Model.RuntimeContract`; the proof file declares
   `namespace LeanInCoreProofs.Model.SyncCoreConcrete`, public-imports and opens
   `LeanInCore.Model.RuntimeContract`, and contains the concrete markers `inductive CNodeState`
   and `structure CChanState`; the core file contains neither concrete marker (split boundary
   preserved); `leanin-core-proofs/LeanInCoreProofs.lean` public-imports
   `LeanInCoreProofs.Model.SyncCoreConcrete`; `LeanIn/Model/EventLoopSeam.lean` imports
   `LeanInCore.Model.RuntimeContract` and its stripped code contains zero
   `LeanIn.Model.RuntimeContract` token.
4. No alias/shim/duplicate exposure: zero `.lean` files under the repository declare
   `namespace LeanIn.Model.RuntimeContract`; zero stripped Lean files contain an
   `abbrev`/alias/re-export shim or reference to `LeanIn.Model.RuntimeContract`; no module path
   `LeanIn/Model/RuntimeContract.lean` or alternative old-namespace facade exists.

Declaration, theorem, witness and axiom preservation remain pinned by the existing lower-layer,
runtime-boundary, event-loop-seam and trace conformance contract fixtures.

**Base observation.** At `9c87618`, `LeanIn/Model/RuntimeContract.lean` exists (`57140` lines,
blob `1f1d567cdda1a21ffa8cf4227475921658161f09`, SHA-256
`e8f676e43371a186f4bddc7dd5fadb8fd80f211ec1e383a83b9c0458d77c2ea0`) with
`namespace LeanIn.Model.RuntimeContract` at line `43` and the concrete channel state machine at
line `42505` (`inductive CNodeState` at line `42507`); the new core and proof model paths are
absent. On such a base tree CP4 exits `1` at its own first presence assertion, not a setup error,
watchdog or staged cut.

**Controls.** The migration detector accepts a valid synthetic split layout and rejects near-miss
copies with a restored old path, duplicate `RuntimeContract.lean` path, old-namespace facade, alias
shim, concrete marker inside the core model, or old token in `EventLoopSeam`; any control behaving
opposite exits `2`.

**Limits.** CP4 is a path/source-structure detector; it builds nothing and claims no theorem or
native behavior beyond the path and namespace split.

## CP5 — Trace harness path migration: old driver paths absent, new proof-package driver paths present, no duplicate copy

**Actor.** A trace fixture or maintainer resolving C trace-harness driver paths in the repository
tree (pure path detector; no compile).

**Boundary.** Tracked relative paths and basenames for `sync-core-channel-trace-driver.c` and
`sync-core-semaphore-waiter-trace-driver.c`.

**Given.** The repository tree.

**When.** The fixture scans the repository paths for both driver basenames and binds the exact
path sets and nonempty copies.

**Then.**

1. The repository paths with basename `sync-core-channel-trace-driver.c` equal exactly
   `{leanin-core-proofs/C/sync-core-channel-trace-driver.c}`; the old
   `tests/sync-core-channel-trace-driver.c` is absent; the new path is present and nonempty.
2. The repository paths with basename `sync-core-semaphore-waiter-trace-driver.c` equal exactly
   `{leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c}`; the old
   `tests/sync-core-semaphore-waiter-trace-driver.c` is absent; the new path is present and
   nonempty.
3. No duplicate driver copy exists under `tests/`, `leanin-core/` or any other location; the new
   driver paths are the unique occurrences.

The channel and semaphore-waiter trace conformance fixtures compile the moved driver paths and
remain preservation controls.

**Base observation.** At `9c87618` both drivers exist under `tests/`:
`tests/sync-core-channel-trace-driver.c` (`1082` lines, SHA-256
`24a2e179c075d03739d18c98b23411109c72e61c39c19868598114ae3afb5b32`) and
`tests/sync-core-semaphore-waiter-trace-driver.c` (`1017` lines, SHA-256
`3fd726d3a862f7b0653a9c71517cbd066796bc52f7dca0b890f3ea0b6d15133b`); the
`leanin-core-proofs/C/` paths are absent. On such a base tree CP5 exits `1` at its own first
presence assertion, not a setup error, watchdog or staged cut.

**Controls.** The path detector accepts a synthetic new-only driver layout and rejects near-miss
copies with the old `tests/` path back, a duplicate under `leanin-core/`, the old semaphore path,
a missing driver or an empty driver file; any control behaving opposite exits `2`.

**Limits.** CP5 checks path placement and nonemptiness only; driver compilation and trace
conformance remain with the existing trace contract fixtures.
