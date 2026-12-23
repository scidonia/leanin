import Lake
open System Lake DSL

package leanin where
  version := v!"0.34.0"
  description := "A concurrency runtime and work-stealing scheduler for Lean 4: Tokio's algorithms, an async that compiles to data rather than closures, and machine-checked proofs for the properties that matter."
  keywords := #["concurrency", "scheduler", "async", "runtime", "software-verification", "ffi"]
  license := "Apache-2.0"
  licenseFiles := #["LICENSE", "NOTICE"]
  /- The library needs this toolchain and no other: `Std.WP`, which the proof strategy leans on, does not exist
  before 4.35. Saying so makes `lake update` prefer it for downstream packages rather than resolving them onto a
  toolchain the library cannot build on. -/
  fixedToolchain := true

require «leanin-core» from "leanin-core"

/-- The package's production native archives, folded into `libleanin_LeanIn.so` so a Lean interpreter
run needs one `--load-dynlib` entry rather than a hand-maintained library list. A new production
`extern_lib` adds its name here (downstream scripts do not change); the benchmark-only
`pinned_cell_bench` archive is deliberately excluded. -/
private def productionNativeLibs : Array String :=
  #["netuv", "pinned_cell", "lane_handoff_common", "lane_handoff_mpsc", "lane_handoff_spsc", "stream_job", "sync_core", "file_core"]

/-- The production native archives owned by the required `leanin-core` package and folded from that
package's build directory. -/
private def coreNativeLibs : Array String :=
  #["sync_core", "file_core"]

/-- The dependency package's exported Lean objects, linked directly into the root shared loader.
The core library's shared facet builds these objects during `LeanIn:shared`; listing them rather than
its static archive keeps the root static archive free of a nested archive member. -/
private def coreLeanObjectPaths : Array String :=
  let cfg := _package.config
  let irDir := __dir__ / "leanin-core" / cfg.buildDir.normalize / "ir"
  #[
    (irDir / "LeanInCore.c.o.export").toString,
    (irDir / "LeanInCore" / "Model" / "RuntimeContract.c.o.export").toString,
    (irDir / "LeanInCore" / "Native" / "SyncCore.c.o.export").toString,
    (irDir / "LeanInCore" / "Native" / "FileCore.c.o.export").toString,
    (irDir / "LeanInCore" / "Sync" / "Ops.c.o.export").toString
  ]

/-- The shared library's link arguments: every production native archive is linked whole into the
Lean library, next to the Lean module objects and the dependency's exported Lean object files, and
the Lean toolchain supplies libuv and the other runtime libraries. The `sync_core` and `file_core`
archives belong to the required `leanin-core` package and are folded from that package's build directory. -/
private def interpreterLinkArgs : Array String :=
  let cfg := _package.config
  let libDir := __dir__ / cfg.buildDir.normalize / cfg.nativeLibDir.normalize
  let coreLibDir := __dir__ / "leanin-core" / cfg.buildDir.normalize / cfg.nativeLibDir.normalize
  coreLeanObjectPaths ++
    #["-Wl,--whole-archive"] ++
    productionNativeLibs.map (fun name =>
      let dir := if coreNativeLibs.contains name then coreLibDir else libDir
      (dir / s!"lib{name}.a").toString) ++
    #["-Wl,--no-whole-archive"]

/-- The **library**: the concurrency toolkit — runtime, scheduler, task/async, data structures, and the model and
theory that verify them. It imports nothing from `LeanIn/Examples/` or `LeanIn/Exe/`. -/
@[default_target] lean_lib LeanIn where
  moreLinkArgs := interpreterLinkArgs
  globs := #[.one `LeanIn,
             .one `LeanIn.Async, .submodules `LeanIn.Async,
             .submodules `LeanIn.Data,
             .submodules `LeanIn.FS,
             .submodules `LeanIn.Model,
             .submodules `LeanIn.Runtime,
             .submodules `LeanIn.Net,
             .submodules `LeanIn.Sched,
             .submodules `LeanIn.Task,
             .submodules `LeanIn.Theory]

/-- The socket shim: `c/netuv.c` compiled and archived by Lake rather than by the dev shell, so that a plain
`lake build` produces it and no store path appears in any build flag. Lake traces the source, so editing the C
rebuilds the object and relinks everything that uses it. -/
extern_lib netuv pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "netuv.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "netuv.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "netuv") #[oJob]

/-- The private pinned lane's cell: `c/pinned_cell.c` compiled and archived the same way, into
`.lake/build/lib/libpinned_cell.a`. A Lake-built executable includes the package's extern archives itself, so it
needs no `-lpinned_cell`; a manual `leanc` link adds `-lpinned_cell` after `-lleanin_LeanIn`. -/
extern_lib pinned_cell pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "pinned_cell.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "pinned_cell.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "pinned_cell") #[oJob]

/-- The lane-handoff common core's native slot support: `c/lane_handoff_common.c` compiled and archived the same
way, into `.lake/build/lib/liblane_handoff_common.a`. A Lake-built executable includes the package's extern
archives itself; a manual `leanc` link adds `-llane_handoff_common` after `-lleanin_LeanIn`. -/
extern_lib lane_handoff_common pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "lane_handoff_common.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "lane_handoff_common.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "lane_handoff_common") #[oJob]
/-- The bounded MPSC handoff coordinator: `c/lane_handoff_mpsc.c` compiled and archived the same way, into
`.lake/build/lib/liblane_handoff_mpsc.a`. A Lake-built executable includes the package's extern archives itself;
a manual `leanc` link adds `-llane_handoff_mpsc` before `-llane_handoff_common`. -/
extern_lib lane_handoff_mpsc pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "lane_handoff_mpsc.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "lane_handoff_mpsc.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "lane_handoff_mpsc") #[oJob]

/-- The single-producer/single-consumer lane handoff's native ring: `c/lane_handoff_spsc.c` compiled and archived
the same way, into `.lake/build/lib/liblane_handoff_spsc.a`. A Lake-built executable includes the package's extern
archives itself; a manual `leanc` link adds `-llane_handoff_spsc` after `-lleanin_LeanIn`. -/
extern_lib lane_handoff_spsc pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "lane_handoff_spsc.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "lane_handoff_spsc.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "lane_handoff_spsc") #[oJob]
/-- The bounded stream-job queue coordinator: `c/stream_job.c` compiled and archived the same way, into
`.lake/build/lib/libstream_job.a`. A Lake-built executable includes the package's extern archives itself; a
manual `leanc` link adds `-lstream_job` before `-llane_handoff_common`. -/
extern_lib stream_job pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "stream_job.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "stream_job.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "stream_job") #[oJob]


/-- The benchmark's variant object: the same C source compiled with the bench-only guard, so it carries a second
copy of the cell under `np_pinned_bench_cell_*` plus the `np_pinned_probe_*` helpers, including the MT sample
between the mark and the append. The production archive above contains no probe and no bench symbol. A Lake-built
executable links both package archives; the bench object is pulled only by an executable that references one of
its symbols, so the other executables carry none of it. -/
extern_lib pinned_cell_bench pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "pinned_cell.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "pinned_cell_bench.o") srcJob
    #["-fPIC", "-DPINNED_CELL_BENCH_ONLY", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "pinned_cell_bench") #[oJob]

/-- Link arguments for the socket layer: the shim Lake builds above (at the package's own build directory), and
the `libuv` it wraps, which stays a system dependency -- `uv.h` and `-luv` are needed to link it at all. -/
def netuvLinkArgs : Array String := #["-L", ".lake/build/lib", "-lnetuv", "-luv"]

/-- The private pinned lane's instrument, driven by `tests/pinned-private-lane.sh`'s native selectors. It links
the socket shim (the cell uses libuv's mutex) and Lake includes the package's extern archives, so the cell's
archive comes with it. -/
lean_exe pinnedPrivateBench where
  root := `LeanIn.Exe.PinnedPrivateBench
  moreLinkArgs := netuvLinkArgs

/- The library is the only default target, and that is deliberate. Every executable of this package links the
socket shim, so building **any** of them needs `libuv` -- a bare `lake build` is what a registry and a
first-time user run, and it must not need anything outside the Lean toolchain. The executables, and the shim
with them, are built on demand: `lake exe controls`, and so on, which is how the fixtures reach them. -/

lean_exe controls where
  root := `LeanIn.Exe.Controls
  moreLinkArgs := netuvLinkArgs

lean_exe dynamics where root := `LeanIn.Exe.Dynamics

lean_exe bridgecontrols where root := `LeanIn.Exe.BridgeControls

lean_exe defuncEcho where
  root := `LeanIn.Exe.DefuncEcho
  moreLinkArgs := netuvLinkArgs

lean_exe asyncRelay where
  root := `LeanIn.Exe.AsyncRelay
  moreLinkArgs := netuvLinkArgs

lean_exe asyncFailure where
  root := `LeanIn.Exe.AsyncFailure
  moreLinkArgs := netuvLinkArgs

lean_exe multiCarrier where
  root := `LeanIn.Exe.MultiCarrier
  moreLinkArgs := netuvLinkArgs

lean_exe queueScaling where
  root := `LeanIn.Exe.QueueScaling
  moreLinkArgs := netuvLinkArgs

lean_exe vmScope where
  root := `LeanIn.Exe.VMScope

lean_exe scopeCancel where
  root := `LeanIn.Exe.ScopeCancel
  moreLinkArgs := netuvLinkArgs

lean_exe drainDeadline where
  root := `LeanIn.Exe.DrainDeadline
  moreLinkArgs := netuvLinkArgs

lean_exe stopDeadline where
  root := `LeanIn.Exe.StopDeadline
  moreLinkArgs := netuvLinkArgs

lean_exe asyncResult where
  root := `LeanIn.Exe.AsyncResult
  moreLinkArgs := netuvLinkArgs

lean_exe awaitcontrols where
  root := `LeanIn.Exe.AwaitControls
  moreLinkArgs := netuvLinkArgs

lean_exe handlerService where
  root := `LeanIn.Exe.HandlerService
  moreLinkArgs := netuvLinkArgs

lean_exe tcpClient where
  root := `LeanIn.Exe.TcpClient
  moreLinkArgs := netuvLinkArgs

lean_exe tcpClaim where
  root := `LeanIn.Exe.TcpClaim
  moreLinkArgs := netuvLinkArgs

lean_exe pinAcceptTest where
  root := `LeanIn.Exe.PinAcceptTest
  moreLinkArgs := netuvLinkArgs

lean_exe rehomeTest where
  root := `LeanIn.Exe.RehomeTest
  moreLinkArgs := netuvLinkArgs

lean_exe processTest where
  root := `LeanIn.Exe.ProcessTest
  moreLinkArgs := netuvLinkArgs

lean_exe streamContract where
  root := `LeanIn.Exe.StreamContract
  moreLinkArgs := netuvLinkArgs

lean_exe bufReaderTest where
  root := `LeanIn.Exe.BufReaderTest
  moreLinkArgs := netuvLinkArgs

lean_exe capabilityTest where
  root := `LeanIn.Exe.CapabilityTest
  moreLinkArgs := netuvLinkArgs

lean_exe pipeTest where
  root := `LeanIn.Exe.PipeTest
  moreLinkArgs := netuvLinkArgs


lean_exe bufWriterTest where
  root := `LeanIn.Exe.BufWriterTest
  moreLinkArgs := netuvLinkArgs

lean_exe selfStdioLineTest where
  root := `LeanIn.Exe.SelfStdioLineDriver
  moreLinkArgs := netuvLinkArgs

lean_exe tracePair where
  root := `LeanIn.Exe.TracePairing
  moreLinkArgs := netuvLinkArgs

lean_exe perfBench where
  root := `LeanIn.Exe.PerfBench
  moreLinkArgs := netuvLinkArgs

lean_exe perfWorkloads where
  root := `LeanIn.Exe.PerfWorkloads
  moreLinkArgs := netuvLinkArgs

lean_exe perfDispatch where
  root := `LeanIn.Exe.PerfDispatch
  moreLinkArgs := netuvLinkArgs
