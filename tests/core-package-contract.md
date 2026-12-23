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
stripped Lean source module imports and namespaces/declarations, tracked C source/driver paths,
clean-copy Lake builds under `mktemp -d`, built loader/archive artifacts inspected with `nm`,
`readelf` and `ar`, an interpreter probe run from a copied closure and an unrelated directory, git
object content for the pinned base archive comparison, and the fixture's exit status and
`|`-separated records. No private runtime internals are reached and no scenario starts a network
service, language model, live clock or entropy source.

**Commands.** From the repository root:

```bash
nix develop -c bash tests/core-package-contract.sh CP1
nix develop -c bash tests/core-package-contract.sh CP2
nix develop -c bash tests/core-package-contract.sh CP3
nix develop -c bash tests/core-package-contract.sh CP4
nix develop -c bash tests/core-package-contract.sh CP5
nix develop -c bash tests/core-package-contract.sh CP6
nix develop -c bash tests/core-package-contract.sh CP7
nix develop -c bash tests/core-package-contract.sh CP8
nix develop -c bash tests/core-package-contract.sh CP9
nix develop -c bash tests/core-package-contract.sh CP10
nix develop -c bash tests/core-package-contract.sh base
nix develop -c bash tests/core-package-contract.sh base --base-root /absolute/path/to/isolated/base/archive
nix develop -c bash tests/core-package-contract.sh base-native-seam
nix develop -c bash tests/core-package-contract.sh base-native-seam --base-root /absolute/path/to/isolated/base/archive
```

CP1–CP3 and CP6–CP8 build in clean scratch copies with `lake build` bounded by
`LEANIN_CORE_PACKAGE_BUILD_WATCHDOG` (default `1800` seconds). CP4, CP5, CP7, CP9 and CP10 are pure
filesystem/Markdown/source checks (`base` and `base-native-seam` additionally read git objects for the
pinned archive comparison) and run their whole path under `LEANIN_CORE_PACKAGE_WATCHDOG` (default
`300` seconds); CP6 and CP8 run their source/control/probe steps under that watchdog while a build
is bounded only by the larger build watchdog. A watchdog expiry is a setup failure (exit `2`),
never a scenario assertion failure. Scratch files live only under `mktemp -d` outside the
repository with an exit trap removing them, and the fixture rejects a temporary directory inside
the repository. No tracked file is written.

**Exit status.**

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds and all same-invocation controls behaved |
| `1` | the selected scenario's own observable relation failed on the real tracked files or real build artifacts |
| `2` | a setup, build, malformed/missing/repeated record, watchdog or same-invocation detector or self-control failure |
| `3` | the base or `base-native-seam` absence observation completed on the isolated base archive and the three separately named role records were printed and verified; not a scenario failure and not a setup failure |

**Records and parsing.** Each passing scenario prints exactly one `cp1|...`/`cp2|...`/`cp3|...`/
`cp4|...`/`cp5|...`/`cp6|...`/`cp7|...`/`cp8|...`/`cp9|...`/`cp10|...` record on stdout: a single
line of `|`-separated `key=value` members where each key appears once with a nonempty value and the
line ends `|done=1`. The CP9 and CP10 records carry `controls=ok` and `docsBaseCommit=19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb`.
When a scenario's own relation fails, it exits `1` with `core-package-contract: <selector>
assertion failed: ...` diagnostics and the collected facts on stderr and prints no record on stdout.
The base selectors print exactly three `core-package-contract|role=...|...|done=1` records and one
non-record diagnostic line: `base` carries `baseCommit=9c87618209d35921148e57cb36ec710165b488b9`
with `core-package-contract: base absence observation complete (not a scenario red)`, and
`base-native-seam` carries `baseCommit=5b3506461a787b28b23e7356db11b8e7c6e02bc6` with
`core-package-contract: base-native-seam absence observation complete (not a scenario red)`. Malformed or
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

A base root containing an extra path outside the pinned archive or exposing the intended package split, or differing from the
pinned base archive in any path, type, regular-file byte or symlink target, is a precondition
failure (exit `2`) with no role record printed, never exit `1` or `3`. The same contract bytes run
green on the final files.

## base-native-seam — Core native seam and callback-contract base absence observation roles

At base revision `5b3506461a787b28b23e7356db11b8e7c6e02bc6`, the intended core-package native
seam, generic extern binding module, operation/callback contract and core native-archive ownership
are absent under any name. The selector either extracts an isolated
`git archive 5b3506461a787b28b23e7356db11b8e7c6e02bc6` into a `mktemp -d` directory outside the
repository or reads the absolute directory supplied with `--base-root`. A supplied directory must
exist, lie outside the repository (resolved with `realpath`), and be verified against a fresh
isolated `git archive` extraction of the same pinned base commit by the same predicate as `base`:
equal sorted relative path/type set (regular files, directories, symlinks), byte equality
(`cmp -s`) of every regular file and equal `readlink` targets for every symlink. Any modified,
added, removed or type-changed path, an inside-repository or missing directory, or unavailable
`git`/`tar` is a precondition failure (exit `2`) before any role record is printed. The same
predicate runs same-invocation root-verification controls: a clean archive copy is accepted, while
copies with a mutated `README.md` and with an added file are rejected; a control behaving opposite
its required result exits `2`. The selector never mutates the repository, stages no cut and builds
nothing; it prints three separately named roles and exits `3`.

Each role record is a single `|`-separated line of unique nonempty `key=value` members ending
`|done=1`, carrying `role=<role>`, `baseRoot=<absolute resolved archive path>`,
`baseRootVerified=1` and `baseCommit=5b3506461a787b28b23e7356db11b8e7c6e02bc6`, followed by the
non-record diagnostic line
`core-package-contract: base-native-seam absence observation complete (not a scenario red)`.

- **`role=absence-evidence`.** On the verified base archive the file-presence detector returns
  absent for `leanin-core/LeanInCore/Native/SyncCore.lean`,
  `leanin-core/LeanInCore/Sync/Ops.lean`, `leanin-core/c/sync_core.c` and `leanin-core/c/`. The
  Lean source parser finds `leanin-core/LeanInCore.lean` public-imports exactly
  `{LeanInCore.Model.RuntimeContract}` (one public import), and the core `.lean` files excluding
  `lakefile.lean` are only `leanin-core/LeanInCore.lean` and
  `leanin-core/LeanInCore/Model/RuntimeContract.lean`. The lakefile parser finds `0` `extern_lib`
  declarations in base `leanin-core/lakefile.lean`; no `.lean` file under `leanin-core/` declares
  `ChanCore`, `SemCore`, `WaitNode`, `ChanSendFast`, `ChanRecvFast`, `CancelPort`, `ParkOutcome`
  or `watchOr`. Base root `productionNativeLibs` includes `"sync_core"` but the link-argument
  parser resolves it from the root build directory, and base root `extern_lib` names are exactly
  the seven-entry set `{netuv, pinned_cell, lane_handoff_common, lane_handoff_mpsc,
  lane_handoff_spsc, sync_core, pinned_cell_bench}` with the `sync_core` block sourcing
  `pkg.dir / "c" / "sync_core.c"`. Base `LeanIn/Task/Sync.lean` declares one `namespace Native`,
  three private `opaque` handles `ChanCore`/`SemCore`/`WaitNode`, two private `inductive` types
  `ChanSendFast`/`ChanRecvFast` carrying `List ChanWaiter`, and `25` private
  `@[extern "np_sync_*"]` declarations whose names are exactly the pinned 25-name set; stripped
  code under `LeanIn/` and `leanin-core/` contains `0` `CancelPort` or `watchOr` tokens.
- **`role=detector-validity-control`.** On the same archive the same detectors resolve existing
  base facts: `leanin-core/lakefile.lean`, `leanin-core/LeanInCore.lean`,
  `leanin-core/LeanInCore/Model/RuntimeContract.lean` (namespace
  `LeanInCore.Model.RuntimeContract` at line `43` with `0` `LeanIn.Model.RuntimeContract`
  namespace declarations), `LeanIn/Task/Sync.lean`, `c/sync_core.c` and root `lakefile.lean` are
  present; the `@[extern "np_sync_*"]` parser resolves the exact pinned 25-name set from base
  `LeanIn/Task/Sync.lean`; the lakefile parser resolves base root `extern_lib sync_core` (one
  declaration sourcing root `pkg.dir / "c" / "sync_core.c"`) and base core `0` `extern_lib`
  declarations; the source/import parser resolves base `LeanIn/Task/Sync.lean` imports exactly
  `{Std, LeanIn.Task.Basic, Std.Sync.Mutex}` (three imports). Same-invocation synthetic controls
  under `mktemp -d`: a clean base copy is accepted by the absence detector; copies adding
  `leanin-core/LeanInCore/Native/SyncCore.lean` with `opaque ChanCore`,
  `leanin-core/LeanInCore/Sync/Ops.lean` with `structure CancelPort`,
  `leanin-core/c/sync_core.c`, or a core `extern_lib sync_core` block are rejected; a copy removing
  base root `extern_lib sync_core` and a copy adding `CancelPort` to base `LeanIn/Task/Sync.lean`
  are flagged by the detector-validity expectation; a control behaving opposite exits `2`.
- **`role=equivalent-exposure`.** The same parser inspects the whole base `leanin-core/` package
  and base `LeanIn/Task/Sync.lean`/root `lakefile.lean`: base `leanin-core/` exposes one submodule
  (`LeanInCore/Model/RuntimeContract.lean`), `0` `extern_lib` declarations, no
  `LeanInCore/Native/` or `LeanInCore/Sync/` directory and no `leanin-core/c/` sources; base
  native bindings exist only as a root-private `LeanIn.Task.Sync.Native` block typed over LeanIn's
  private `ChanWaiter`/`SemWaiter`, with private `ParkOutcome` and no `CancelPort`; base
  CancelPort-style callback contract is absent (base Task/Sync uses `Cancel` directly). Result:
  `equivalentBoundary=0`, `equivalentExposure=core-native-seam-and-callback-contract-absent`,
  `equivalentSurfaceUnderAnotherName=none`,
  `baseNativeBindingsRole=root-private-typed-over-LeanIn`, `baseCorePackageModules=1`,
  `baseCoreExternLibs=0`. Same-invocation near-equivalent controls on scratch copies: clean base
  accepted with `equivalentBoundary=0`; a synthetic core package with
  `LeanInCore/Native/SyncCore.lean`, with `LeanInCore/Sync/Ops.lean`, or with a core
  `extern_lib sync_core` block is detected as exposure (`equivalentBoundary=1`); a partial change
  adding only an unrelated core module remains below threshold (`equivalentBoundary=0`); a control
  behaving opposite exits `2`.

A base root exposing the intended core seam or callback contract, or differing from the pinned
base archive in any path, type, regular-file byte or symlink target, is a precondition failure
(exit `2`) with no role record printed, never exit `1` or `3`.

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

## CP6 — Core native seam, generic extern bindings, operation/callback contract and dependency boundary

**Actor.** A developer or downstream package tooling check building the `«leanin-core»` package
standalone and inspecting its public Lean modules, import closure and declarations.

**Boundary.** `leanin-core/lakefile.lean`, `leanin-core/lake-manifest.json`,
`leanin-core/lean-toolchain`, `leanin-core/LeanInCore.lean`, every `.lean` file under
`leanin-core/` pruned of `.lake` (excluding `lakefile.lean` for Lean import/declaration scanning),
and a clean-copy standalone `cd leanin-core && lake build` run. No root package or proof-package
import.

**Given.** The current repository tree; a clean scratch copy of `leanin-core/` without `.lake`
plus parent `LICENSE`/`NOTICE`; the new module source files are present before the build as an
affirmative input control.

**When.** The fixture parses stripped Lean source (comments/docstrings removed) and runs bounded
`lake build` in the copied `leanin-core/` directory under the build watchdog.

**Then.**

1. Package/import closure: parsed `leanin-core/lakefile.lean` package name is `«leanin-core»`,
   require count is `0`, default library target is `LeanInCore` with `.one LeanInCore` and
   `.submodules LeanInCore`; parsed manifest `"name" == "«leanin-core»"`, `"packages" == []`;
   every import token across every `.lean` file under `leanin-core/` pruned of `.lake` (excluding
   `lakefile.lean`) is in `{Std, Init}` or equals `LeanInCore` or starts with the `LeanInCore.`
   module prefix (never `LeanInCoreProofs*`); zero imports name `LeanIn.*`, `LeanInCoreProofs` or
   `Sealean`/`sealean`;
   `leanin-core/LeanInCore.lean` public-imports exactly the set
   `{LeanInCore.Model.RuntimeContract, LeanInCore.Native.SyncCore, LeanInCore.Sync.Ops}` (each
   once).
2. `leanin-core/LeanInCore/Native/SyncCore.lean` declarations: declares `opaque ChanCore : Type`,
   `opaque SemCore : Type`, `opaque WaitNode : Type` exactly once each, with zero
   `structure`/`inductive`/`class`/`def`/`abbrev`/constructor/accessor declarations named
   `ChanCore`/`SemCore`/`WaitNode`; declares `inductive ChanSendFast (w : Type)` and
   `inductive ChanRecvFast (α w : Type)` with `w` as a type parameter; declares exactly the pinned
   25-name `@[extern "np_sync_*"]` set (each once; exact set equality: `np_sync_chan_attach_node`,
   `np_sync_chan_cancel_node`, `np_sync_chan_close`, `np_sync_chan_destroy`, `np_sync_chan_lock`,
   `np_sync_chan_new`, `np_sync_chan_park_recv_locked`, `np_sync_chan_park_send_locked`,
   `np_sync_chan_recv_ready_locked`, `np_sync_chan_send_ready_locked`,
   `np_sync_chan_try_recv`, `np_sync_chan_try_send`, `np_sync_chan_unlock`,
   `np_sync_node_destroy`, `np_sync_node_new`, `np_sync_sem_attach_node`,
   `np_sync_sem_cancel_node`, `np_sync_sem_destroy`, `np_sync_sem_lock`, `np_sync_sem_new`,
   `np_sync_sem_park_locked`, `np_sync_sem_release`, `np_sync_sem_try_acquire`,
   `np_sync_sem_try_acquire_locked`, `np_sync_sem_unlock`). The eight waiter-carrying bindings
   (`chanTrySend`, `chanTryRecv`, `chanClose`, `chanAttachNode`, `chanCancelNode`, `semRelease`,
   `semAttachNode`, `semCancelNode`) each bind a `w : Type` parameter and use `w` in the
   result/argument type (`ChanSendFast w`, `ChanRecvFast α w`, `List w`, `Option w`, and
   `waiter : w`); no core declaration or signature names `ChanWaiter`, `SemWaiter`, `Item`, `Join`,
   `Cancel`, `Ctx`, `OwnerStop` or `PinnedAdmission`.
3. `leanin-core/LeanInCore/Sync/Ops.lean` declarations: imports only `Std`; declares
   `structure CancelPort` with exactly fields `isSet : BaseIO Bool`,
   `watch : IO Unit → IO (Option Nat)`, `unwatch : Nat → IO Unit`; declares
   `inductive ParkOutcome` with exactly constructors `served`, `cancelled`, `parked`; declares
   `CancelPort.watchOr` with the existing callback-only signature
   `(p : CancelPort) (onCancel onCancelled : IO Unit) : IO (Option Nat)`; no LeanIn policy type
   declarations or imports.
4. Core code dependency boundary: over every `.lean` file under `leanin-core/` pruned of `.lake`
   (excluding `lakefile.lean`) with Lean comments/docstrings stripped, zero occurrences of
   `LeanIn.Task`, `LeanIn.Sched`, `LeanIn.Runtime`, `LeanIn.Model`, `Task.Join`, `Sched.Executor`,
   `Runtime.Io`, `PinnedConn`, `OwnerStop`, `PinnedAdmission`, `ChanWaiter`, `SemWaiter`, or
   exact-word `Item`, `Join`, `Cancel`, `Ctx`; docstring prose mentioning `LeanIn.`/`Cancel` is
   stripped and not a code token.
5. Standalone core build: copied `cd leanin-core && lake build` exits `0` under the build
   watchdog and creates `LeanInCore.olean`, `LeanInCore/Model/RuntimeContract.olean`,
   `LeanInCore/Native/SyncCore.olean` and `LeanInCore/Sync/Ops.olean`; the copied manifest remains
   zero-package and no `LeanInCoreProofs` or Sealean package/artifact appears.

**Controls.** Same-invocation positive and near-miss controls under `mktemp -d` for the core
package/import parser, declaration parser, extern-name/generic-signature parser,
`CancelPort`/`ParkOutcome` parser, stripped-code forbidden-token detector and core build
artifact/absence detectors: a valid synthetic core image is accepted; near-miss copies are
 rejected for missing or extra extern name, concrete `ChanWaiter`/`SemWaiter` in a generic
declaration, `structure ChanCore` instead of `opaque`, a zero-arg constructor `| ChanCore` or
brace-binder constructor `| ChanCore {x : Nat}`, a generated structure field/accessor named
`ChanCore`/`SemCore`/`WaitNode`, a zero-arg `| WaitNode` constructor, wrong or missing `CancelPort`
field, wrong `ParkOutcome` constructor, forbidden import `LeanIn.*`/`LeanInCoreProofs`/`Sealean.*`,
a non-module-prefix import `LeanInCoreExtra.Foo`, or a `.lean` outside the module tree with a
forbidden import, forbidden policy token in code (outside comments), a missing core module, or an
extra core-root public import; a bare `LeanInCore` import, a non-handle constructor/field and
`CancelPort` mentioned only in a comment are accepted; proof/sealean package manifests and
artifact paths are rejected by the post-build manifest and absence detectors while a clean
synthetic image is accepted; any control behaving opposite exits `2`.

**Base observation.** At `5b3506461a787b28b23e7356db11b8e7c6e02bc6` no core-package native seam,
opaque handle export, generic extern binding module, `CancelPort`/`ParkOutcome`/`watchOr`
operation/callback contract or core native-archive ownership exists under any name; the
`base-native-seam` role records establish the absence, detector validity and no equivalent exposure. No
cut is staged; CP6 exits `0` on the current tree.

**Limits.** CP6 observes the core package definition, public module declarations, stripped code
dependency boundary and standalone core Lake build; it makes no runtime, ABI or proof claim.

## CP7 — `sync_core.c` and native-extern path/ownership migration

**Actor.** A trace/loader tooling check or maintainer resolving native sync-core source paths,
package `extern_lib` ownership and Lean native-extern declarations (pure path/source detector; no
build).

**Boundary.** Repository file path set under the tree (walked pruned of `.git`, `.lake`, `.direnv`,
`node_modules`, `target`, `result`), `leanin-core/c/sync_core.c` bytes/digest,
`leanin-core/lakefile.lean`, root `lakefile.lean`,
`leanin-core/LeanInCore/Native/SyncCore.lean`, `LeanIn/Task/Sync.lean`, and production Lean
sources under `LeanIn/`, `leanin-core/`, `leanin-core-proofs/`.

**Then.**

1. Path migration: the repository file paths with basename `sync_core.c` equal exactly
   `{leanin-core/c/sync_core.c}`; `c/sync_core.c` is absent; `leanin-core/c/sync_core.c` is
   present, nonempty, `1148` lines and SHA-256 equals
   `1a41f7e415047c57e2257c0917dc1f13cf2d7a4bd83c7181cc99f8cce8d7036a`; no copy exists under
   `LeanIn/`, `tests/`, `bench/`, `leanin-core-proofs/` or root `c/`.
2. Package ownership: parsed `leanin-core/lakefile.lean` `extern_lib` name set equals exactly
   `{sync_core, file_core}`; its `sync_core` block binds source `pkg.dir / "c" / "sync_core.c"` and produces
   static archive `libsync_core.a` under the package build lib directory, keeping `-fPIC`,
   `-pthread`, the Lean include flag and `-O2`; its `file_core` block binds source
   `pkg.dir / "c" / "file_core.c"` and produces static archive `libfile_core.a` with `-fPIC`,
   the Lean include flag and `-O2` and no `-pthread`; parsed root `lakefile.lean` `extern_lib` name set
   is exactly `{netuv, pinned_cell, lane_handoff_common, lane_handoff_mpsc, lane_handoff_spsc,
   stream_job, pinned_cell_bench}` (no `sync_core` or `file_core`), and root `c/sync_core.c` is absent.
3. Native-extern migration: parsed `leanin-core/LeanInCore/Native/SyncCore.lean`
   `@[extern "np_sync_*"]` names equal exactly the pinned 25-name set above, each once, and match
   the pinned base 25-name set; `LeanIn/Task/Sync.lean` contains zero `@[extern` occurrences and
   zero `namespace Native` declarations; its parsed public import lines include
   `LeanInCore.Native.SyncCore` and `LeanInCore.Sync.Ops`; it has no private `opaque`
   `ChanCore`/`SemCore`/`WaitNode` and no private `ChanSendFast`/`ChanRecvFast` declarations;
   stripped core Native code contains zero concrete `ChanWaiter`/`SemWaiter` tokens.
4. Callback and generic instantiation: parsed `LeanIn/Task/Sync.lean` defines `cancelPort` with the
   anchored signature parameter `(c : Cancel)` and result type `CancelPort` (no extra parameter),
   whose body binds `isSet` to `Cancel.isSet` (written `c.isSet`), `watch` to `Cancel.watch`, and
   `unwatch` to `Cancel.unwatch`; its stripped code instantiates the eight generic core bindings
   (`chanTrySend`, `chanTryRecv`, `chanClose`, `chanAttachNode`, `chanCancelNode`, `semRelease`,
   `semAttachNode`, `semCancelNode`) with explicit waiter types only from `{ChanWaiter, SemWaiter}`,
   with the callee set exactly those eight bindings, both waiter types present, and exactly `12`
   `(w := ChanWaiter)` and `3` `(w := SemWaiter)` occurrences (15 total) and no other `(w := ...)`
   type.
5. No duplicate production extern: across production Lean sources under `LeanIn/`, `leanin-core/`
   and `leanin-core-proofs/` (excluding `tests/` fixtures), the only `@[extern "np_sync_*"]`
   declarations are the 25 in `leanin-core/LeanInCore/Native/SyncCore.lean`; zero production
   `@[extern "np_sync_*"]` declarations remain in `LeanIn/` or `leanin-core-proofs/`; no other
   Lean file in the repository declares `namespace LeanInCore.Native.SyncCore`.

**Controls.** Pure filesystem/source detector controls under `mktemp -d`: a valid synthetic moved
layout is accepted; near-miss copies with the old `c/sync_core.c` restored, a duplicate
`sync_core.c` under `tests/` or `LeanIn/`, a wrong SHA-256 or line count, root `extern_lib
sync_core` present, core `extern_lib` missing, wrong/missing/extra `np_sync_*` extern name, private
`namespace Native` or `@[extern` in `Task/Sync`, concrete `ChanWaiter` in core Native, a missing
`CancelPort` field mapping, a wrong waiter instantiation type or a missing SemWaiter instantiation,
an unrelated callee retaining `(w := SemWaiter)`, an extra `cancelPort` parameter, a restored
private `opaque ChanCore`, restored private `ChanSendFast`/`ChanRecvFast` declarations, or a
second `.lean` file declaring `namespace LeanInCore.Native.SyncCore` are rejected; any control
behaving opposite exits `2`.

**Base observation.** At `5b3506461a787b28b23e7356db11b8e7c6e02bc6`, `c/sync_core.c` exists
(`1148` lines, SHA-256 `1a41f7e415047c57e2257c0917dc1f13cf2d7a4bd83c7181cc99f8cce8d7036a`),
`leanin-core/c/sync_core.c` and core `extern_lib sync_core` are absent, root `lakefile.lean` owns
`extern_lib sync_core` sourcing root `c/sync_core.c`, and `LeanIn/Task/Sync.lean` carries the
private `namespace Native` block with 25 `@[extern "np_sync_*"]` declarations typed over
`ChanWaiter`/`SemWaiter`. On an isolated base archive with these contract files in its `tests/`,
CP7 exits `1` at its own first path assertion and prints diagnostics/facts on stderr only, with no
stdout record; the same bytes exit `0` on the current tree.

**Limits.** CP7 is a path/source-structure detector; it builds nothing and claims no runtime
behavior beyond the ownership, path and extern declaration relations.

## CP8 — Single loader, flat static archive and copied closure over the dependency package

**Actor.** A developer or downstream tooling check building the repository's loader artifacts in a
clean copy and running an interpreter probe through one `--load-dynlib` entry from a copied
closure and from a missing loader path.

**Boundary.** A clean scratch copy of root and core source packages (with `leanin-core/` as the
required path package and no proof package), bounded clean-copy Lake builds (`sync_core`,
`LeanIn:shared`, `LeanIn:static`), built `libleanin_LeanIn.so`/`libleanin_LeanIn.a`/core
`libsync_core.a`, ELF symbol/NEEDED inspections (`nm`, `readelf`), root static archive member
listing (`ar t`), copied closure directory with one `.so` plus merged root/core `.olean` tree, and
the interpreter probe and missing-loader invocation.

**Given.** Root files `LeanIn/`, `LeanIn.lean`, `c/`, `lakefile.lean`, `lake-manifest.json`,
`lean-toolchain` plus `leanin-core/` source tree (including `leanin-core/c/sync_core.c`, both new
Lean modules, lakefile/manifest/toolchain), copied without `.lake` into a fresh `mktemp -d`
directory outside the repository with parent `LICENSE`/`NOTICE`; proof package source is not
needed or required by the root build. As an affirmative input control before the build,
`leanin-core/c/sync_core.c` and the core `extern_lib sync_core` declaration are present in the
scratch copy and root `c/sync_core.c` is absent.

**When.** The fixture first parses and binds the root/core lakefile `extern_lib` ownership and
production-native-list/link-path relations, then runs bounded clean-copy
`lake build sync_core LeanIn:shared LeanIn:static` under the build watchdog, inspects artifacts,
builds the copied closure, and runs the probe plus the missing-loader invocation under the
scenario watchdog.

**Then.**

1. Dependency archive ownership and build: parsed `leanin-core/lakefile.lean` declares exactly one
   `extern_lib sync_core` sourcing `pkg.dir / "c" / "sync_core.c"` and building `libsync_core.a`
   and one `extern_lib file_core` sourcing `pkg.dir / "c" / "file_core.c"` and building
   `libfile_core.a` without `-pthread`; parsed root `lakefile.lean` declares no `extern_lib sync_core`
   or `extern_lib file_core`, its parsed `productionNativeLibs` array includes `"sync_core"` and
   `"file_core"` among the production libraries, its parsed `coreNativeLibs` array is exactly
   `["sync_core", "file_core"]` (both members required), and its link-argument relation routes both
   core archives to the dependency's core build lib directory (through `coreNativeLibs.contains`)
   while other production libraries resolve from the root build lib directory; the clean build exits `0`
   and produces `leanin-core/.lake/build/lib/libsync_core.a` containing `sync_core.o` and
   `leanin-core/.lake/build/lib/libfile_core.a` containing `file_core.o`, while root
   `.lake/build/lib/libsync_core.a` is absent.
2. Shared loader composition: `.lake/build/lib/libleanin_LeanIn.so` exists; `nm -D
   --undefined-only` has zero symbols matching `^(np_|uv_|lp_leanin_x2dcore_)`; `readelf -d`
   NEEDED entries contain none matching `^lib(netuv|pinned_cell|lane_handoff_|sync_core|.*LeanInCore)`;
   `nm -D --defined-only` contains no `np_pinned_bench_cell_*` or `np_pinned_probe_*` symbol; for
   each production archive — root `.lake/build/lib/libnetuv.a`, `libpinned_cell.a`,
   `liblane_handoff_common.a`, `liblane_handoff_mpsc.a`, `liblane_handoff_spsc.a` and core
   `leanin-core/.lake/build/lib/libsync_core.a` and `leanin-core/.lake/build/lib/libfile_core.a` —
   every global defined symbol (`T`/`D`/`B`/`R`) is defined in the `.so` and none is left in the
   `.so`'s undefined list.
3. Root static archive stays flat: after `LeanIn:static`,
   `.lake/build/lib/libleanin_LeanIn.a` exists and `ar t` lists a nonempty member set where every
   member is an object member (no member ends `.a`/`.a.export`/`.so`, contains `/`, or otherwise
   names a nested archive) and no nested-archive member is present.
4. Copied closure: copy only `libleanin_LeanIn.so` to `closure/lib/libleanin_LeanIn.so`, copy the
   root `.lake/build/lib/lean` tree and merge the core `leanin-core/.lake/build/lib/lean` tree
   into `closure/lib/lean`; the closure contains exactly one `.so` file (that loader path) and
   zero `.a` files; the merged tree contains
   `LeanInCore/Model/RuntimeContract.olean`, `LeanInCore/Native/SyncCore.olean`,
   `LeanInCore/Native/FileCore.olean`, `LeanInCore/Sync/Ops.olean` and `LeanIn/Task/Sync.olean`. A probe importing
   `LeanInCore.Native.SyncCore`, `LeanInCore.Sync.Ops` and `LeanIn.Task.Sync` — constructing a
   synthetic `CancelPort` (`isSet := pure false`, `watch := fun _ => pure none`,
   `unwatch := fun _ => pure ()`), calling `CancelPort.watchOr`, creating `Channel Unit 2`,
   calling `tryRecv` (expecting `.empty`) and `close` — run from an unrelated directory with
   `LEAN_PATH=closure/lib/lean` and one
   `--load-dynlib=closure/lib/libleanin_LeanIn.so` exits `0` and prints exactly one deterministic
   record `loader-core|watch=none|channel=empty|done=1`.
5. Missing loader fails loudly: running the same probe/closure with
   `--load-dynlib=<closure>/lib/missing/libleanin_LeanIn.so` exits nonzero, its output names the
   missing path, and reports `error loading library`; otherwise the scenario's own `Then` fails.

**Controls.** Same-invocation controls under `mktemp -d` exercise the lakefile
 ownership/link-path parser (valid synthetic source accepted; missing core extern, root extern
 present, production list lacking `sync_core`, `coreNativeLibs` lacking `file_core` or `sync_core`
 or absent altogether, root-build-dir link route, wrong core source path
 and wrong archive name rejected), symbol/NEEDED filters (clean synthetic `nm`/`readelf` text
accepted; `np_*`, `uv_*`, `lp_leanin_x2dcore_*`, forbidden `NEEDED` entries and benchmark symbols
rejected), the nested-archive member detector (all-`.o` list accepted; nested `.a`, `.a.export`,
`.so`, slash path and empty list rejected), the root duplicate-archive absence detector (clean
synthetic root image accepted; synthetic `root/.lake/build/lib/libsync_core.a` rejected) and the
closure-contents/olean detector (synthetic valid closure accepted; sibling `.so`/`.a`, missing
core/module oleans and wrong loader path rejected); any control behaving opposite exits `2`. A
watchdog expiry is setup exit `2`, never a red.

**Base observation.** At `5b3506461a787b28b23e7356db11b8e7c6e02bc6`, root `lakefile.lean` declares
`extern_lib sync_core` over root `c/sync_core.c`, root `productionNativeLibs` includes
`"sync_core"` resolved from root `.lake/build/lib`, and `moreLinkObjs` folds core Lean objects;
base `leanin-core/lakefile.lean` has `0` `extern_lib` declarations and no `leanin-core/c/` source,
and base `leanin-core` has only `Model/RuntimeContract` (no `Native/SyncCore`/`Sync/Ops`). On an
isolated base archive with these contract files in its `tests/`, CP8 exits `1` at its first
source-composition assertion before building and prints diagnostics/facts on stderr only, with no
stdout record; the same bytes exit `0` on the current tree.

**Limits.** CP8 observes the clean-copy loader/static-archive/closure composition and a probe
through the copied closure; it makes no claim about private runtime internals, GC/ABI isolation,
or live network services.

## CP9 — Reader-facing package boundary, build separation, limits, route target and historical-pointer documentation

**Actor.** A reader or documentation/tooling check inspecting the current reader-facing
documentation surfaces for the documented supported package/build/loader route and declared limits.

**Boundary.** Tracked `README.md`, `AGENTS.md`, `docs/decisions.md`, `docs/proof-strategy.md`,
`docs/primitive-theory.md`, `docs/interface.md`, `docs/channels.md`,
`docs/design/00-glossary.md`, `docs/design/03-synchronization.md`, `docs/design/10-using.md`,
`docs/design/13-runtime-contract.md`, `docs/design/14-direct-machine-fast-path.md`,
`docs/design/15-native-verification-spike.md`, `docs/design/16-machine-entry-spike.md`,
`docs/design/17-spsc-refinement.md`, `docs/design/19-runtime-boundary.md` and
`docs/design/20-event-loop-seam.md`; and read-only cross-checks against the real tree paths and
packages those docs name (`lakefile.lean`, `lake-manifest.json`, `leanin-core/lakefile.lean`,
`leanin-core/lake-manifest.json`, `leanin-core/c/sync_core.c`, `leanin-core/LeanInCore.lean`,
`leanin-core/LeanInCore/{Model/RuntimeContract,Native/SyncCore,Sync/Ops}.lean`,
`leanin-core-proofs/lakefile.lean`, `leanin-core-proofs/lake-manifest.json`,
`leanin-core-proofs/LeanInCoreProofs.lean`,
`leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`, `leanin-core-proofs/C/`,
`LeanIn/Task/Sync.lean` and `LeanIn/Model/EventLoopSeam.lean`). No build, import or private runtime
access.

**Given.** The current repository tree and the tracked Markdown pages; the fixture parses Markdown
into pages, headings, paragraphs/sentences, tables and fenced code blocks, preserving code/command
blocks separately from prose.

**When.** The fixture parses the required pages and relations, cross-checks referenced paths,
module↔file pairs, package names and documented build commands against the real tree, and runs
same-invocation synthetic-doc controls under `mktemp -d`.

**Then.**

1. **Package boundary and dependency direction.** The README §"Packages and build separation"
   section states a three-package Lake workspace: root `leanin` requires only the sibling path
   package `«leanin-core»` (`leanin-core/`), which has no Lake dependencies beyond Lean
   (`Std`/`Init`), and `«leanin-core»` holds `leanin-core/c/sync_core.c` (`extern_lib sync_core`),
   `LeanInCore.Model.RuntimeContract`, `LeanInCore.Native.SyncCore` and `LeanInCore.Sync.Ops`; the
   separate `«leanin-core-proofs»` package (`leanin-core-proofs/`) requires `«leanin-core»` and
   holds `LeanInCoreProofs.Model.SyncCoreConcrete` and `leanin-core-proofs/C/`. The AGENTS.md
   package bullet binds the same root/proof direction and normal-build exclusion. `docs/decisions.md`
   has `### D40` with paragraphs binding three packages,
   direction `leanin` -> `«leanin-core»` only and `«leanin-core-proofs»` -> `«leanin-core»`, core no
   Lake dependencies beyond `Std`/`Init`, no reverse or proof-to-runtime dependency, no Sealean
   dependency added now, core/proof contents, `LeanIn` keeping `LeanIn.Task.Sync`, `WaitGroup`,
   scheduler/task/net/pinned/serve policy and `LeanIn.Model.EventLoopSeam`, build separation,
   loader/closure, limits and route target, and `### D42` is the last `### D*` register entry. Equivalent bound placement/direction statements are
   checked in the owning blocks/rows of `docs/design/00-glossary.md` (Lake packages),
   `docs/design/13-runtime-contract.md`, `docs/proof-strategy.md`, `docs/design/19-runtime-boundary.md`,
   `docs/design/20-event-loop-seam.md`, `docs/interface.md`, `docs/channels.md`,
   `docs/design/03-synchronization.md` and `docs/primitive-theory.md`. D36's current-path
   `**Package placement (D40).**` paragraph, D38's current-path/split statements and D14's retained
   historical note pointing to `leanin-core/c/sync_core.c` are present. Parsed package declarations
   agree: root `package leanin` with require set exactly `{«leanin-core» from "leanin-core"}`; core
   `package «leanin-core»`; proof `package «leanin-core-proofs»` with require set exactly
   `{«leanin-core» from "../leanin-core"}`.
2. **Build separation and documented commands.** README's root build comment names the library and
   sync-core dependency `(not the proof package)`; its build-separation paragraph states normal
   `lake build`/`lake build LeanIn` from the root resolves/builds `«leanin-core»` only and never
   `«leanin-core-proofs»`, a Sealean dependency or proof-package modules; its fenced block gives
   `cd leanin-core && lake build` and `cd leanin-core-proofs && lake build` with core/proof labels.
   AGENTS.md, D40's **Build separation.** paragraph, proof-strategy, design/13, design/10, glossary,
   design/19, design/20, channels and interface state the corresponding build separation. Every
   documented `cd <dir> && lake build` command in the scoped pages binds `<dir>` to an existing
   directory whose `lakefile.lean` declares the expected quoted package name, with the proof package
   requiring core; no documented command places the proof package in the root/default build.
3. **`sync_core` source, contract and model placement and module↔path bindings.** `leanin-core/c/sync_core.c` is the only
   `sync_core.c` path, and core `leanin-core/lakefile.lean` declares `extern_lib sync_core` sourcing
   package-relative `c/sync_core.c` into `libsync_core.a`, alongside the `file_core` block yielding
   `libfile_core.a` without `-pthread`. Module↔path pairs and their parsed
   namespaces are bound: `LeanInCore.Model.RuntimeContract` ↔
   `leanin-core/LeanInCore/Model/RuntimeContract.lean` (`namespace LeanInCore.Model.RuntimeContract`),
   `LeanInCore.Native.SyncCore` ↔ `leanin-core/LeanInCore/Native/SyncCore.lean`
   (`namespace LeanInCore.Native.SyncCore`), `LeanInCore.Sync.Ops` ↔
   `leanin-core/LeanInCore/Sync/Ops.lean` (`namespace LeanInCore.Sync`), and
   `LeanInCoreProofs.Model.SyncCoreConcrete` ↔
   `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`
   (`namespace LeanInCoreProofs.Model.SyncCoreConcrete`), with both proof-package trace drivers
   present under `leanin-core-proofs/C/`. The designated pages bind these names to current paths.
4. **`LeanIn.Task.Sync` policy boundary.** The designated pages state that `LeanIn.Task.Sync`
   remains the public module/namespace with its existing public API and
   route/cancellation/owner-stop/close/drain policy, that `WaitGroup` and scheduler/task/net/pinned/
   serve policy stay in LeanIn, and that no public Task.Sync API change is claimed; parsed
   `LeanIn/Task/Sync.lean` declares `namespace LeanIn.Task.Sync`.
5. **Module/namespace migration and no-shim rule.** README, AGENTS.md, D40, proof-strategy,
   design/13 and primitive-theory each state the old `LeanIn/Model/RuntimeContract.lean`, root
   `c/sync_core.c` and old trace-driver paths are removed/deleted with no alias modules or re-export
   shims (AGENTS.md states the same as `old paths are removed with no alias modules or re-exports`).
   The old paths are actually absent from the tree, the new paths exist, and the absence detector
   has a same-run affirmative control showing it detects a path when present.
6. **ABI/GC non-isolation and no proof claims.** The designated pages state non-isolation of Lean
   ABI, GC, reference counting and `lean_mark_mt`; no C-source, weak-memory,
   concurrency/linearizability/progress/fairness or Lean/native ABI/compiler/FFI correspondence
   proof claim; concrete models pure Lean under their single-mutex serialization premise; CCT/SWT
   bounded empirical trace-conformance evidence; and all eight obligations undischarged. A second
   detector over scoped current docs rejects un-negated positive claim sentences for a
   C-source/weak-memory/concurrency/linearizability/progress/fairness proof, proving the C
   implementation, isolating Lean ABI/GC, or discharging an obligation, requiring negation in the
   same sentence; historical pages and design/17's base-revision section are excluded as in CP10.
7. **Stable single-loader and copied-closure limit.** README, AGENTS.md, D40, proof-strategy and
   design/10 bind the single `libleanin_LeanIn.so` folding root and core Lean objects and all
   production native archives including `leanin-core/.lake/build/lib/libsync_core.a`, no root
   native-library or dependency shared-library `NEEDED` entries, the flat root static archive with
   a manual static consumer adding the core exported archive, downstream
   `lake build @leanin/LeanIn:shared`, a copied closure with only one `.so` plus the merged root and
   `LeanInCore` `.olean` tree running without sibling native libraries, no per-library
   `--load-dynlib` list, loud missing/unreadable loader failure, and the NL1–NL4 contract reference.
8. **#263/#278 formal route target `leanin-core-proofs`.** The designated pages bind both `#263`
   and `#278` to the formal route target `leanin-core-proofs` (with the runtime seam in
   `leanin-core` where stated); D40 preserves the `#279` stable single-loader behavior.
9. **Historical records preserved with dated forward notes.** `docs/design/15-native-verification-spike.md`
   and `docs/design/16-machine-entry-spike.md` carry `**Package note (2026-12-20).**` naming the
   current path, package placement and route target and stating "The historical observations and
   pins below are unchanged."; their historical bodies still retain old `c/sync_core.c` observations.
   `docs/releases/0.21.0.md`, `0.22.0.md`, `0.27.0.md`, `docs/PERFORMANCE.md` retain their historical
   old-path records, design/17's `### Base-revision absence check` retains its base revision and old
   paths, and D14's historical note retains its marker and current-path pointer.

**Reachability.** `red`. The documentation boundary and all required documentation pages exist at
`19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb`, but they lack the package-boundary/build-separation/
limits/route-target/loader-closure statements, the D40 decision, the dated spike pointers and the
current path forms; the scenario's own relations fail at base.

**Base observation.** At `19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb` the scoped docs have `0`
occurrences of `«leanin-core»`, `«leanin-core-proofs»`, `LeanInCoreProofs.Model.SyncCoreConcrete`
and `leanin-core-proofs/C/`; README lacks the `### Packages and build separation` section, the
separate core/proof commands and the `(not the proof package)` comment; `docs/decisions.md` has
D0–D39 with no D40; design 15/16 lack the dated package note; the package split/no-Sealean/
no-proof-claim/single-loader statements are absent. On an isolated `git archive` of `19c39dd` with
the contract fixture files copied into its `tests/`, CP9 exits `1` at its own README
package/build-separation relation with `core-package-contract: CP9 assertion failed: ...` and facts
on stderr only, no stdout record; the same bytes exit `0` on the final tree.

**Controls.** Same-invocation positive and near-miss controls under `mktemp -d`: package/direction
statement accepted, reversed direction or a root also requiring `«leanin-core-proofs»` rejected,
and Markdown-level controls over the parsed README package section reject a reversed-direction or
root-requires-proof sentence added to that bound block while the semicolon-separated AGENTS form
is not falsely flagged; the package-direction and limit detectors run on the real bound README,
AGENTS and D40 blocks and combined limit blocks; the path-migration detector accepts a clean
synthetic tree with the new paths present, reports an old model path, a `RuntimeContract*.lean`
family file or a root `c/sync_core.c` as old-path hits, and reports a missing new path; documented
command to an existing directory/wrong package/missing directory accepted/rejected; module↔path/
namespace pair accepted, swapped/missing path or wrong namespace rejected; removal/no-shim
sentence accepted, old paths kept or missing no-alias clause rejected; limit/non-isolation
statement accepted, positive `isolates Lean ABI/GC` or missing limit rejected both directly and
when added to a parsed bound limit block; loader closure statement accepted, per-library
`--load-dynlib` list or missing loader statement rejected; route-target sentence with both issues
and `leanin-core-proofs` accepted, `leanin-core`-only or single-issue target rejected; dated
historical note plus retained old-path body accepted, missing note or rewritten body lacking the
historical old path rejected; negative proof-claim detector accepts negated limits and rejects
positive claim sentences; any control behaving opposite exits `2`. Real-tree detector validity
confirms an existing required statement/path pair is parsed.

**Focused command.** `nix develop -c bash tests/core-package-contract.sh CP9` from the repository
root. Base run: extract
`19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb`, copy the contract fixture files into that archive's
`tests/`, run the same selector from that archive root and expect exit `1`.

**Limits.** CP9 is a pure filesystem/Markdown/source detector; it builds nothing and claims no
theorem, runtime, ABI or proof behavior beyond the documented statements, command bindings, paths
and parsed package/source declarations.

## CP10 — Current-tree documentation reference reconciliation: stale deleted paths/namespaces and current path resolution

**Actor.** A path-sensitive documentation/tooling check or maintainer resolving current-tree
documentation references to source paths, deleted paths and namespaces.

**Boundary.** Tracked `README.md`, `AGENTS.md` and `docs/**/*.md`, parsed as Markdown; excluded
surfaces are historical `docs/releases/**`, `docs/PERFORMANCE.md`,
`docs/design/15-native-verification-spike.md`, `docs/design/16-machine-entry-spike.md`,
pre-existing planning page `docs/PLAN.md` (old 0.12 plan/roadmap page left unchanged by the package-split documentation update, with zero
deleted-path/old-namespace tokens and 12 pre-existing root-prefixed
relative links that resolve under `docs/docs/...`; ignored by the relative-link check), and the
`### Base-revision absence check` section of `docs/design/17-spsc-refinement.md` (from that heading
to the next `## ` heading). Referenced tree paths are read-only existence checks; no build, import
or private runtime access.

**Given.** The current repository tree and the scoped Markdown pages.

**When.** The fixture parses scoped pages into prose paragraphs/sentences, fenced code blocks,
inline code spans and relative Markdown link targets, scans for deleted path/namespace tokens and
stale current references, and resolves referenced paths and links against the tree, with
same-invocation synthetic-doc controls under `mktemp -d`.

**Then.**

1. **No stale current-tree deleted-path/namespace references.** In the scoped docs, occurrences of
   `c/sync_core.c` (as a path token, not the suffix of `leanin-core/c/sync_core.c`),
   `LeanIn/Model/RuntimeContract.lean`, `tests/sync-core-channel-trace-driver.c`,
   `tests/sync-core-semaphore-waiter-trace-driver.c` and the old namespace
   `LeanIn.Model.RuntimeContract` are permitted only inside a prose sentence that names the token as
   old (`old` before the token), states it was removed/deleted (`are removed` or `are deleted` after
   the token), and contains `with no alias modules or re-export shims`, with no `not removed`/
   `not deleted`. Occurrences in Markdown link targets, fenced code blocks/commands or any other
   prose sentence fail. At current bytes the only allowed prose mentions are the removal sentences
   in `README.md:81`, `docs/decisions.md:887`, `docs/proof-strategy.md:243`,
   `docs/design/13-runtime-contract.md:91` and `docs/primitive-theory.md:221`; there are zero
   old-namespace and zero exact old-driver references in scoped docs. Historical excluded surfaces
   retain old tokens and are not scanned.
2. **Current source paths resolve.** Every relative Markdown link target in the scoped docs
   (external `http(s)://`, `mailto:`, bare `#fragment` excluded; fragment stripped before path
  resolution) resolves to an existing tracked path relative to the page's directory (at current
  bytes 2668 relative links resolve; the uninstrumented 2687 count also included 19 resolved links
  in the now-excluded `docs/PLAN.md`, and historical page 16's old links and `docs/PLAN.md`'s
  pre-existing root-prefixed links are excluded by Boundary). Every occurrence in the scoped docs
   of the fixed current source-path set `leanin-core/c/sync_core.c`, `leanin-core/lakefile.lean`,
   `leanin-core/LeanInCore/Native/SyncCore.lean`, `leanin-core/LeanInCore/Sync/Ops.lean`,
   `leanin-core/LeanInCore/Model/RuntimeContract.lean`,
   `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`, `leanin-core-proofs/C/`,
   `leanin-core-proofs/C/sync-core-channel-trace-driver.c`,
   `leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c`, `LeanIn/Task/Sync.lean` and
   `LeanIn/Model/EventLoopSeam.lean` resolves to an existing file/directory; build-artifact paths
   under `.lake/` are excluded from existence checks.
3. **Detector validity on the real tree.** The same scanner finds and resolves at least one existing
   current tree path literal in the scoped docs, establishing that absence counts come from a
   detector that finds present paths.

**Reachability.** `red`. At `19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb` the documentation boundary
and pages exist and the deleted paths/files were already moved by the package split before `19c39dd`, so current normative docs
carry stale references under the same boundary; assertion-level red is required.

**Base observation.** In scoped current docs at base `c/sync_core.c` occurs 33 times as a current
path reference in 11 normative pages; `LeanIn/Model/RuntimeContract.lean` occurs as a current
reference at `README.md:137` (design/17:358 is in the excluded base-revision section); the old
namespace `LeanIn.Model.RuntimeContract` occurs at `AGENTS.md:62` and design/17:46,150,398.
Historical pages/sections also carry old tokens but are excluded. The stale references are
scenario own-relation facts (exit `1`), not setup errors; subject files already exist at base. On
an isolated `git archive` of `19c39dd` with the contract fixture files copied into its `tests/`,
CP10 exits `1` at its own stale-reference assertion with `core-package-contract: CP10 assertion
failed: ...` and file:line stale-reference facts on stderr only, no stdout record; the same bytes
exit `0` on the final tree.

**Controls.** Same-invocation controls: scoped doc with `leanin-core/c/sync_core.c` accepted while
standalone `c/sync_core.c` in a normal sentence rejected; old model path, old driver paths and old
namespace rejected; valid old-removal sentence accepted while "the old `c/sync_core.c` is not
removed with no alias modules or re-export shims", a sentence lacking "no alias modules or re-export
shims", an old path in a Markdown link target and an old path in a fenced code block rejected; an
old path inside an excluded historical page and inside design 17's base-revision section ignored;
relative link to existing path accepted and to missing path rejected; fixed current path present
accepted and a synthetic missing current path rejected; excluded `docs/PLAN.md` ignored by the
relative-link check; opposite control exits `2`.

**Focused command.** `nix develop -c bash tests/core-package-contract.sh CP10` from the repository
root. Base run: extract
`19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb`, copy the contract fixture files into that archive's
`tests/`, run the same selector from that archive root and expect exit `1`.

**Limits.** CP10 is a pure filesystem/Markdown/regex detector; it builds nothing, checks only the
named current-tree reference relations and makes no semantic documentation or runtime claim.
