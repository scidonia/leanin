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
