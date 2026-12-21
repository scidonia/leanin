import Lake
open Lake DSL

package handlerPackage where
  version := v!"0.1.0"
  description := "An external package that authors LeanIn machine handlers against the public surface"

require leanin from "../.."
require «leanin-core» from "../../leanin-core"

@[default_target]
lean_lib HandlerPackage where

/-- The check executable links the dependency's socket shim, which Lake builds into the dependency's own
build directory. `lake build netuv` in the dependency produces it; the static relative path is the dependency
package's root, which this package sits two levels under. -/
lean_exe handlerCheck where
  root := `HandlerCheck
  moreLinkArgs := #["-L", "../../.lake/build/lib", "-lnetuv", "-luv"]
