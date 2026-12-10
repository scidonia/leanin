# Transport acceptance runner

`tests/transport-acceptance.sh` runs the remaining carrier contracts and the runtime contract together on one
tree, carries the downstream-consumer contract for the public module boundary, and gates the standalone runtime
contracts CI runs. It is a harness over the existing fixtures; apart from AP1 it adds no scenario of its own and
does not change any contract.

```sh
nix develop -c bash tests/transport-acceptance.sh              # the manual aggregate carrier run
nix develop -c bash tests/transport-acceptance.sh STANDALONE   # the standalone contracts CI runs
nix develop -c bash tests/transport-acceptance.sh AP1          # the downstream-import contract
```

## The aggregate run

From the repository root. The script builds the public boundary first —

```sh
lake build tcpClient tcpClaim controls
```

— and aborts as a setup error before running any fixture if the build fails. It then runs each group with every
scenario ID and prints one line per group:

```
transport-acceptance|build|ok
transport-acceptance|tcp|ok|scenarios=8
transport-acceptance|claim|ok|scenarios=5
transport-acceptance|runtime|ok|scenarios=3
transport-acceptance|result|ok|groups=3
```

## Groups

| group | fixture | scenarios | contract |
|---|---|---|---|
| `tcp` | `tests/tcp-client-contract.sh` | `TC1`–`TC8` | `tests/tcp-client-contract.md` |
| `claim` | `tests/tcp-claim-contract.sh` | `C1a`–`C1e` | `tests/tcp-claim-contract.md` |
| `runtime` | `tests/service-runtime-contract.sh` | `R1`–`R3` | `tests/service-runtime-contract.md` |

`TC1`–`TC8` cover the requirements' `T1`–`T6`; the fixture's own header carries the exact mapping (`TC4`–`TC8` are
`T2`–`T6`, and `TC2`/`TC3` are the refused-connect and idle-receive-deadline cases). The runtime group drives
`controls` and needs neither a socket nor a live clock.

## STANDALONE — the standalone contracts CI runs

From the repository root. The selector builds the two executables the standalone fixtures drive —

```sh
lake build controls tcpClient
```

— and aborts as a setup error before any fixture if the build fails. It then runs the runtime group and each
standalone fixture serially on the shared `.lake`, one result line per invocation:

```
transport-acceptance|standalone|build|ok|targets=controls,tcpClient
transport-acceptance|runtime|ok|scenarios=3
transport-acceptance|standalone|PC1|ok|scenarios=1
# … further ok rows for the remaining selectors, including the counted fixtures:
transport-acceptance|standalone|happy-eyeballs|ok|scenarios=4
transport-acceptance|standalone|resolver-cache|ok|scenarios=11
transport-acceptance|standalone|result|ok|groups=11|scenarios=62
```

The two counted invocations echo their fixture output indented beneath their result line, so the fixture's own
per-scenario `ok`/`fail` rows and any setup error it printed stay the record of what happened. A counted
invocation that exits nonzero prints a raw `|exit=<status>` row instead of a class; any nonzero status makes the
selector exit nonzero and the result row reads `|result|failed|exit=<status>` rather than naming an assertion or
setup class inferred from mixed fixture statuses.

The `runtime` row is the same `R1`–`R3` group the manual aggregate runs, and it is this selector's affirmative
control: `transport-acceptance|runtime|ok` must be observed, not assumed, before the standalone rows are read
against it. The selector runs neither the manual TCP `TC1`–`TC8` group nor the claim `C1a`–`C1e` group.

| fixture | selectors | contract |
|---|---|---|
| `tests/service-runtime-contract.sh` | `R1`–`R3` | `tests/service-runtime-contract.md` |
| `tests/per-loop-context-contract.sh` | `PC1` | `tests/per-loop-context-contract.md` |
| `tests/per-carrier-loop-contract.sh` | `SC28`–`SC35` | `tests/per-carrier-loop-contract.md` |
| `tests/ipv6-listener-contract.sh` | `IL1`–`IL3` | `tests/ipv6-listener-contract.md` |
| `tests/raw-vm-multi-carrier-contract.sh` | `RV1`–`RV6` | `tests/raw-vm-multi-carrier-contract.md` |
| `tests/happy-eyeballs-contract.sh` | `HE1`–`HE4` | `tests/happy-eyeballs-contract.md` |
| `tests/resolve-cancel-contract.sh` | `RC1` | `tests/resolve-cancel-contract.md` |
| `tests/resolver-cache-contract.sh` | `C1`–`C11` | `tests/resolver-cache-contract.md` |
| `tests/resolve-telemetry-contract.sh` | `RT1`–`RT15` | `tests/resolve-telemetry-contract.md` |
| `tests/effect-interface-contract.sh` | none | `tests/effect-interface-contract.md` |
| `tests/pinned-api-contract.sh` | `PA1`–`PA7`, `PA10`, `SCR1` | `tests/pinned-api-contract.md` |

`per-loop-context`, `per-carrier-loop`, `ipv6-listener`, `raw-vm-multi-carrier`, `resolve-cancel`,
`resolve-telemetry` and `pinned-api` dispatch on one selector, so each of their selectors is its own invocation
and its exit status is the single-scenario classification below. `happy-eyeballs` and `resolver-cache` take their
whole selector set in one invocation and exit the number of scenarios whose own Then failed, but that same status
also covers the fixture's own setup error (exit 2) and a watchdog expiry (124). The runner therefore reports each
of those invocations' raw status — `|ok|scenarios=N` on 0, `|exit=<status>` otherwise — and echoes its unmodified
output, whose own `ok`, `fail` and setup-error lines are the fixture's classification; the status is not
relabelled as an assertion failure or a setup error. The `effect-interface` fixture takes no selector and runs its
one check in a single invocation.

## AP1 — a downstream consumer cannot import the removed TLS module

**Actor:** a downstream Lean package consumer that invokes `nix develop -c bash tests/transport-acceptance.sh AP1`
and compiles temporary consumer files with `lake env lean`; it does not call LeanIn internals.

**Given:** the tree's own manifest. If it pins the `sc_tls` package, the run requires that package already
resolved at `.lake/packages/sc_tls` at the revision the manifest records — it never fetches — and an absent
checkout or a different revision is a setup error.

**When:** the run cleans the package's Lake outputs, builds the `LeanIn` library, and then compiles three
one-line temporary consumers in turn: `import LeanIn.Net.Tcp`, `import LeanIn.Net.AP1KnownMissingControl`, and
`import LeanIn.Net.Tls`.

**Then:** the `LeanIn.Net.Tcp` consumer compiles; the `LeanIn.Net.AP1KnownMissingControl` consumer is rejected by
the module-not-found detector, whose diagnostic names that module; and `import LeanIn.Net.Tls` is rejected by the
same detector, whose diagnostic names `LeanIn.Net.Tls`. On a tree that still provides the TLS module the TLS
consumer compiles, so AP1's own assertion fails while both controls pass.

The clean rebuild belongs to the scenario: a stale `LeanIn/Net/Tls.olean` left by an earlier build would let the
import succeed, so the run measures module availability in the sources it was given.

```
transport-acceptance|AP1|build|ok|target=LeanIn
transport-acceptance|AP1|tcp|ok|import LeanIn.Net.Tcp compiled
transport-acceptance|AP1|known-missing|ok|rejected|… error: object file '…' of module LeanIn.Net.AP1KnownMissingControl does not exist
transport-acceptance|AP1|tls|ok|rejected|… error: object file '…' of module LeanIn.Net.Tls does not exist
transport-acceptance|AP1|result|ok|probes=3
```

The detector accepts Lean's two module-resolution diagnostics — the object-file error for an absent module under
a resolvable prefix, and the unknown-module-prefix error — and requires the exact module name in either. A compile
that fails for any other reason is a setup error, not the assertion. The controls run before the target probe: a
control that does not pass, a failed `lake clean` or `lake build LeanIn`, and an absent or differently pinned
dependency checkout are all setup errors (exit 2), not AP1's own outcome.

## Failure classification

The runner's standard classification reads a fixture's own exit status and does not reinterpret it; every
invocation except the two counted ones follows it. The counted `STANDALONE` invocations are reported raw, as
described above, and the `STANDALONE` result row is `|ok` or `|failed|exit=<status>` rather than an inferred
class:

- **0** — every scenario in the group reported its own outcome and passed. The runner prints `|ok`.
- **1** — a scenario's own `Then` assertion failed. The runner prints `|assertion-failed` and echoes that
  group's output; the other groups still run, and the script exits 1 unless a setup error also occurred.
- **2** — a setup error: a missing executable before the fixture's first assertion, a malformed or absent
  fixture record, or a missing dev-shell tool. The runner prints `|setup-error|exit=2` and exits 2.
- **124** — the group exhausted `LEANIN_ACCEPTANCE_WATCHDOG` (default 900 seconds per group). The group never
  reached its assertions, so it is reported as `|setup-error|timeout=…` and exits 2; a counted invocation reports
  the expiry raw as `|exit=124` and fails the selector.

AP1 prints one line per probe and then its result line. Exit 1 is the target probe's own `Then`: the TLS import
was accepted. Exit 2 is a failed clean build, a control probe that did not show the expected outcome, a compile
that failed without the module-not-found diagnostic, a probe watchdog expiry, or an unresolved pinned dependency.

The build has its own `LEANIN_BUILD_WATCHDOG` (default 1800 seconds), because a first build of the socket
executables is longer than any group. Each fixture keeps its own `LEANIN_WATCHDOG` for the individual
executable invocations.

## Why the aggregate stays manual

The no-argument aggregate includes the TCP and claim groups, which run by hand against local loopback peers, and
`.github/workflows/ci.yml` keeps those socket-backed client fixtures manual. CI runs the `STANDALONE` selector
instead: it builds `controls` and `tcpClient` first, then drives the standalone runtime contracts against them.
The script adds no new dependency; it requires `lake` and `python3` from the dev shell, and it fails as a setup
error before the first fixture if one is absent. AP1 additionally needs `git` to read the cached dependency
revision.

## What it does not include

`T7` is a runtime read-registration scenario with its own scripted order, not a carrier group:
`nix develop -c bash tests/read-deadline-contract.sh T7`. The transport semantics are stated in
[`docs/transport.md`](../docs/transport.md).
