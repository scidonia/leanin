# Transport acceptance runner

`tests/transport-acceptance.sh` is the one command that runs the four carrier contracts and the runtime contract
together on one tree. It is a harness over the existing fixtures; it adds no scenario of its own and does not
change any contract.

```sh
nix develop -c bash tests/transport-acceptance.sh
```

From the repository root. The script builds the public boundary first —

```sh
lake build tcpClient wsClient wsCheck tlsClient tcpClaim controls
```

— and aborts as a setup error before running any fixture if the build fails. It then runs each group with every
scenario ID and prints one line per group:

```
transport-acceptance|build|ok
transport-acceptance|tcp|ok|scenarios=8
transport-acceptance|claim|ok|scenarios=5
transport-acceptance|tls|ok|scenarios=12
transport-acceptance|websocket|ok|scenarios=11
transport-acceptance|runtime|ok|scenarios=3
transport-acceptance|result|ok|groups=5
```

## Groups

| group | fixture | scenarios | contract |
|---|---|---|---|
| `tcp` | `tests/tcp-client-contract.sh` | `TC1`–`TC8` | `tests/tcp-client-contract.md` |
| `claim` | `tests/tcp-claim-contract.sh` | `C1a`–`C1e` | `tests/tcp-claim-contract.md` |
| `tls` | `tests/tls-client-contract.sh` | `S1`–`S12` | `tests/tls-client-contract.md` |
| `websocket` | `tests/websocket-client-contract.sh` | `WS1`–`WS3`, `W1`–`W8` | `tests/websocket-client-contract.md` |
| `runtime` | `tests/service-runtime-contract.sh` | `R1`–`R3` | `tests/service-runtime-contract.md` |

`TC1`–`TC8` cover the requirements' `T1`–`T6`; the fixture's own header carries the exact mapping (`TC4`–`TC8` are
`T2`–`T6`, and `TC2`/`TC3` are the refused-connect and idle-receive-deadline cases). The WebSocket group includes the pure codec check
`WS1` (driven at `wsCheck`) and the live `ws://` and `wss://` exchanges. The runtime group drives `controls` and
needs neither a socket nor a live clock.

## Failure classification

The fixture's own exit status is the classification, and the runner does not reinterpret it:

- **0** — every scenario in the group reported its own outcome and passed. The runner prints `|ok`.
- **1** — a scenario's own `Then` assertion failed. The runner prints `|assertion-failed` and echoes that
  group's output; the other groups still run, and the script exits 1 unless a setup error also occurred.
- **2** — a setup error: a missing executable before the fixture's first assertion, a malformed or absent
  fixture record, or a missing dev-shell tool. The runner prints `|setup-error|exit=2` and exits 2.
- **124** — the group exhausted `LEANIN_ACCEPTANCE_WATCHDOG` (default 900 seconds per group). The group never
  reached its assertions, so it is reported as `|setup-error|timeout=…` and exits 2.

The build has its own `LEANIN_BUILD_WATCHDOG` (default 1800 seconds), because a first build of the socket
executables is longer than any group. Each fixture keeps its own `LEANIN_WATCHDOG` for the individual
executable invocations.

## Why it stays manual

The fixtures bind loopback TCP and TLS listeners and run local Python peers; the TLS and `wss` groups also need
the dev shell's `openssl` to generate certificate material for the run. CI builds `tcpClient`, `wsClient`,
`wsCheck`, `tlsClient`, and `tcpClaim` so a compile or link failure cannot hide, but the socket-backed client
fixtures remain manual by the policy comment in `.github/workflows/ci.yml`. This script adds no CI job and no
new dependency; it requires `lake`, `python3`, and `openssl` from the dev shell, and it fails as a setup error
before the first fixture if one is absent.

## What it does not include

`T7` is a runtime read-registration scenario with its own scripted order, not a carrier group:
`nix develop -c bash tests/read-deadline-contract.sh T7`. The examples under `examples/ws-echo/` have their own
runner (`nix develop -c bash examples/ws-echo/run.sh`), and the aggregate script neither builds nor runs them.
The transport semantics, including the compiled default trust store's uncontracted status and the untested TLS
alert write, are stated in [`docs/transport.md`](../docs/transport.md).
