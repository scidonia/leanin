# Pipe-pair contract

The subject is `LeanIn.Net.Pipe`, the local pipe-pair surface built on `socketpair(AF_UNIX, SOCK_STREAM)`:
`Pipe.pair` creates one pair whose two ends are returned unadopted, and `Pipe.End.adopt` gives one end to the
carrier loop selected for it, returning a `Runtime.Conn` that lives in that loop's native context. The test-only
`pipeTest` executable is the downstream consumer these scenarios drive. It prints one structured stdout
`pipe|...` record per observation, and `tests/pipe.sh` parses the named fields and owns the assertions.

On a fresh checkout, build the test executable before running any scenario:
`nix develop -c lake build pipeTest`.

Run one scenario with `nix develop -c bash tests/pipe.sh C1` from the repository root. The script's exit status
classifies the run exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: an adoption refusal, or a missing, repeated, malformed or empty `pipe` record or required field, or a reported endpoint/loop relation that does not hold |
| `2` | setup failed: the build executable is missing, the subject could not establish its premise (the two selected loops did not report distinct native contexts and owner threads), or GNU `timeout` could not run the subject (its own statuses `125`-`127`) |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`124` and `137` are neither a `Then` failure nor a setup failure: the subject produced no complete record set to
assert against, and the fixture reports the expiry on stderr as `pipe-contract: WATCHDOG EXPIRED` (SIGKILL as
`pipe-contract: TERMINATED`) rather than folding it into a contract outcome. The invocation is bounded by
`LEANIN_WATCHDOG` seconds (default `60`).

## The executable

`pipeTest c1` starts two carrier loops on two dedicated threads. Each thread creates, bootstraps and registers its
own loop, publishes that loop, and then drives it; the driving thread, which owns neither selected loop, creates
one pair and adopts one end on each selected loop in turn. The executable reports what the public operations
returned and asserts no relation itself. Records, one line each and flushed:

* `pipe|pair|ends=2` — both ends of one freshly created pair were created.
* `pipe|adopt|caller=<tid>|first=a|second=b` — the thread that adopted both ends, and the adoption order.
* `pipe|loop|name=<a|b>|tid=<n>|ctx=<n>` — each selected loop's owner thread and native context handle.
* `pipe|end|name=<a|b>|ctx=<n>` — the native context each adopted endpoint's slot actually lives in.

The endpoint context is read through `Runtime.Conn.nativeContext?`, whose shim query locates the connection
identity in the live connection table and answers with the context that owns that slot. It therefore reports where
the endpoint was opened, not a loop argument a caller stored beside it. A refusal before both ends are adopted
prints `pipeTest|c1|error=<text>` on stderr and exits 1. A premise the scenario cannot express — the two selected
loops sharing a native context or an owner thread — is a setup failure and exits 2.

## C1 — a pair has two independently adoptable ends, each owned by the loop selected for it

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which selects two
carrier loops on two dedicated threads and creates and adopts the pair from a third thread that owns neither.

**Boundary:** the supported shell contract command, which launches the executable's `c1` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, or any record function itself.

**Given:** two carrier loops, each created, bootstrapped and registered on its own dedicated thread, with distinct
native contexts and distinct owner thread ids; one fresh pipe pair; and one adoption of each end on the loop
selected for that end. The adopting thread is not the owner of either loop.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C1`.

**Then:** the six declared records are the executable's complete stdout, each appearing exactly once with its
declared field shape, and these relations hold:

* the pair record reports `ends=2`, so the one created pair exposed both ends and both were adopted;
* the adoption record reports one decimal caller thread id, with `first=a` and `second=b`;
* loop `a` and loop `b` each report one decimal owner thread id and one decimal native context; the two contexts
  differ and the two thread ids differ;
* end `a`'s reported context equals loop `a`'s native handle and end `b`'s reported context equals loop `b`'s
  native handle, so each adopted end's actual live-slot context is the loop selected for it, not the other loop
  and not the adoption caller;
* end `a`'s and end `b`'s reported contexts differ; and
* the adopting caller's thread id differs from both loops' owner thread ids.

The fixture re-checks each loop's distinctness from the parsed records rather than trusting the executable's own
premise. A `nativeContext?` result of `none`, printed as `-`, fails the endpoint-to-loop equality as the
scenario's `Then`; it is not a setup failure. A missing, repeated, malformed or empty record or field likewise
fails the `Then`.

**Limits:** the scenario observes the public adoption result and the live-slot context of each returned
connection. It does not inspect the shim's descriptor table, prove descriptor ownership, or establish native
buffer lifetime; those remain implementation properties. The fixture reaches no external network, service, model,
or live clock, and uses only the local pair and the executable's staged records.
