# HTTP build-target contract

`LeanIn.Http` — the HTTP/1.1 codec, server, handler layer and compatibility shims under `LeanIn/Http/` — is a
target of its own. A plain `lake build`, which is what a registry and a first-time consumer run, builds the
default `LeanIn` library and must not compile `LeanIn.Http.Server`; the HTTP library is built on demand by
naming `LeanIn.Http`.

The check copies the tree into a fresh temporary directory, keeping the resolved dependency checkouts but not
the subject's `.lake/build`, so cached oleans cannot hide what the default target compiles. It reaches no
network and resolves nothing new.

```
nix develop -c bash tests/http-target-contract.sh HT1
```

## HT1 — the default build leaves the HTTP server unbuilt

| | |
|---|---|
| **Actor** | a downstream LeanIn package consumer invoking the documented Lake builds |
| **Boundary** | the Lake CLI, invoked from a fresh copy of the package |
| **Given** | a copy of the package with its resolved local dependencies and no `LeanIn/Http` build artifacts |
| **When** | it runs `lake build`, then `lake build LeanIn.Http` |
| **Then** | after the plain build, `.lake/build/lib/lean/LeanIn/Http/Server.olean` is absent; after the optional build, the same detector finds it |
| **Why** | a first-time `lake build` must not need the socket stack, and the HTTP library must still be reachable by name |

The affirmative control is the optional build in the same run: the detector that reports the artifact absent
after the default build is the detector that reports it present after `lake build LeanIn.Http`, so the absence
is a property of the default target rather than of a detector that can never see the file.

The check prints the `LeanIn/Http` olean list after the default build and the artifact state after each build,
which is the evidence for the compiled module set.

## Exit status

- **0** — both statements hold.
- **1** — an assertion failed: the default build created `Server.olean`, or the optional build did not.
- **2** — setup: the given tree lacks the manifest or a resolved `.lake/packages`, the fresh copy cannot be
  made, or a build failed before its artifact state could be observed.

## Limits

The check observes the artifact after the builds finish; it does not trace which job produced it, and it says
nothing about incremental builds in a tree that already holds artifacts. It runs Lake against the pinned
toolchain and the packages already resolved in `lake-manifest.json`; it never fetches.
