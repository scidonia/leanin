import Lake
open System Lake DSL

package «leanin-core-proofs» where
  version := v!"0.28.0"
  description := "Concrete models, refinement work and C trace harnesses for the LeanIn core seam."
  keywords := #["concurrency", "verification", "proofs"]
  license := "Apache-2.0"
  licenseFiles := #["../LICENSE", "../NOTICE"]
  fixedToolchain := true

require «leanin-core» from "../leanin-core"

@[default_target] lean_lib LeanInCoreProofs where
  globs := #[.one `LeanInCoreProofs, .submodules `LeanInCoreProofs]
