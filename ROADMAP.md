# Roadmap: 0.29.0 - leanin-core split and sequential helper formalization

This release creates the low-level `leanin-core` and separate `leanin-core-proofs` packages, migrates the `sync_core` family as the first vertical slice, and then starts the bounded Sealean 0.3.0 sequential-helper formalization route on the new proof package. The package split keeps ordinary runtime builds free of Sealean and proof payloads while making the native seam and its assumptions explicit.

The v0.28.1 bug-fix patch lane (#286/#287) is separate and will be reconciled before this release is cut.

```json
{
  "version": 2,
  "collector": "dag/0.29",
  "base": "b99e894f1af982c73e08485ae515a83efd967e69",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "COREPKG",
      "name": "leanin-core package boundary and sync_core contract surface",
      "owner": "C285",
      "surface": [
        "leanin-core/",
        "leanin-core-proofs/"
      ]
    }
  ],
  "items": [
    {
      "id": "C285",
      "title": "Create leanin-core and leanin-core-proofs packages and migrate the sync_core slice",
      "outcome": "A Lake workspace contains a dependency-light leanin-core package (native primitive seam, contract types and assumption register) and a separate leanin-core-proofs package (concrete Lean models, refinement proofs, Sealean integration and C trace harnesses). The sync_core channel/semaphore/mutex/waiter family is moved into that split without duplicate paths or public shims; LeanIn depends on core, ordinary LeanIn builds do not resolve Sealean or proof modules, and downstream interpreter loading keeps one stable entry.",
      "dependsOn": [],
      "ownedPaths": [
        "leanin-core/",
        "leanin-core-proofs/",
        "LeanIn/",
        "c/",
        "tests/",
        "docs/",
        "bench/",
        "lakefile.lean",
        "lake-manifest.json",
        "flake.nix",
        "flake.lock",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Foundational package split and sync_core migration; the conductor owns ROADMAP.md and shared pin reconciliation after the item lands.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "workspace manifests and builds show leanin-core and leanin-core-proofs as separate packages; normal LeanIn build has no Sealean/proof dependency",
        "sync_core family migration leaves no duplicate runtime/contract paths; existing runtime, trace, formal-impact, census and loader checks are re-pinned and green",
        "package boundary, dependency direction, ABI/GC non-isolation and stable interpreter-loader limits are documented; no public duplicate shim remains"
      ],
      "commit": "build: split leanin-core and leanin-core-proofs packages"
    },
    {
      "id": "S278",
      "title": "Formalize a bounded sequential sync_core helper family with Sealean 0.3.0",
      "outcome": "On leanin-core-proofs, one bounded sequential `sync_core` helper family (for example semaphore cold dec/inc and a list lock-held helper) is normalized into the admitted C subset, validated against an explicit compiler-checked layout table, given named opaque assumptions for pthread/allocator/Lean ABI, and proved through Sealean.External with postcondition-bearing sequential contracts and partial/abort handling. The theorem composes with the existing concrete model and empirical trace evidence while recording that concurrency/weak-memory/FFI and C-source correspondence remain explicit limits.",
      "dependsOn": [
        "C285"
      ],
      "consumes": [
        "COREPKG"
      ],
      "ownedPaths": [
        "leanin-core/",
        "leanin-core-proofs/",
        "tests/",
        "docs/",
        "lakefile.lean",
        "lake-manifest.json",
        "flake.nix",
        "flake.lock",
        "AGENTS.md",
        "README.md"
      ],
      "overlap": "advisory",
      "order": 2,
      "overlapNote": "Depends on C285's package layout and sync_core contract surface; package and documentation paths are shared sequentially after C285 lands.",
      "profile": "Assurance",
      "workflow": "lean-proof",
      "evidence": [
        "approved formalization contract and statement before proof effort; kernel-checked theorem(s) with non-triviality witness and allowed-axiom audit only (no sorryAx)",
        "C layout tables validated by the compiler-checked layout ABI harness; opaque/partial assumptions and trust boundary are explicitly listed and visible",
        "focused trace/contract harness and docs state the sequential-helper scope, composition with the P264 concrete model, and the non-claim limits (no C-source/weak-memory/concurrency proof)"
      ],
      "commit": "proof: formalize sequential sync_core helpers via Sealean.External"
    }
  ]
}
```
