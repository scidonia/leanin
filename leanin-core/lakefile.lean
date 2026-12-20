import Lake
open System Lake DSL

package «leanin-core» where
  version := v!"0.28.0"
  description := "The low-level native/runtime seam and primitive contracts for LeanIn."
  keywords := #["concurrency", "runtime", "ffi"]
  license := "Apache-2.0"
  licenseFiles := #["../LICENSE", "../NOTICE"]
  fixedToolchain := true

@[default_target] lean_lib LeanInCore where
  globs := #[.one `LeanInCore, .submodules `LeanInCore]

/-- The sync core's native state and waiter storage: `c/sync_core.c` compiled and archived the same way,
into `.lake/build/lib/libsync_core.a`. A Lake-built executable includes the package's extern archives itself. -/
extern_lib sync_core pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "sync_core.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "sync_core.o") srcJob
    #["-fPIC", "-pthread", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "sync_core") #[oJob]
