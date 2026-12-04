# Per-loop context contract

The socket shim (`c/netuv.c`) keeps every mutable loop object — the loop and its handles, the
connection slot table, the submission and event queues, the raw registry, the resolve state, the
signal watcher and the timing-wheel timer — in a context. The legacy `np_uv_*` exports drive one
default context, and the `np_uv_ctx_*` exports drive a context made by `np_uv_ctx_new`. Connection
identity comes from one process-wide generation namespace shared by every context; the namespace
masks the generation to 20 bits and can wrap, so this contract claims only the narrower promise PC1
observes: the live connection ids the mode reports in a run are distinct. This contract pins the
public mode that exposes the split: one process creates two contexts, binds a loopback listener
in each, queues one connect on each, drives both loops before reading either event queue, and then
frees the first context and uses the second again.

Command: `nix develop -c bash tests/per-loop-context-contract.sh PC1`. The fixture runs
`lake exe controls --per-loop-context` once and asserts on its stdout and exit status. Each listener
binds an ephemeral `127.0.0.1` port inside the process; there is no external service, mock, live
clock, signal, or filesystem fixture.

## PC1 — two contexts in one process own separate queues and distinct connection ids, and freeing one leaves the other usable

**Actor.** The `controls` executable, acting as a client of the socket shim.

**Boundary.** `nix develop -c bash tests/per-loop-context-contract.sh PC1`, which invokes
`lake exe controls --per-loop-context` and observes stdout and exit status only.

**Given.** One same-process invocation creates two shim contexts, each binding its own ephemeral
`127.0.0.1` loopback listener and queuing one connect with a distinct token.

**When.** The executable runs `--per-loop-context` once.

**Then.** It prints exactly one well-formed record for each of the six phases below and exits `0`;
the records establish that each context's queue held only its own events, that the two contexts
allocated distinct live connection ids, and that freeing the first context left the second usable.

```
perLoopContext|phase=queues|aEvents=...|bEvents=...|aAccepts=...|bAccepts=...|aOwnToken=...|bOwnToken=...|aForeignToken=...|bForeignToken=...|isolated=...
perLoopContext|phase=contextA|listener=...|accept=...|connect=...|token=...
perLoopContext|phase=contextB|listener=...|accept=...|connect=...|token=...
perLoopContext|phase=distinct|aAccept=...|bAccept=...|aConnect=...|bConnect=...|distinct=...
perLoopContext|phase=teardown|freedA=...|bSecondEvents=...|bSecondAccepts=...|bSecondAccept=...|bSecondOwnToken=...|bUsable=...
perLoopContext|phase=done|aAccept=...|bAccept=...|aConnect=...|bConnect=...|distinct=...|aEvents=...|bEvents=...|aAccepts=...|bAccepts=...|aForeignToken=...|bForeignToken=...|isolated=...|freedA=...|bSecondAccept=...|bSecondConnect=...|bUsable=...|ok=...
```

The `queues` record is read from each context's own event queue after both loops have run. For each
context independently, `aEvents`/`bEvents` must be exactly two, `aAccepts`/`bAccepts` must be
exactly one, its own-token boolean must be `true`, its foreign-token boolean must be `false`, and
`isolated` must be `true`. The count of two binds the one accepted connection and the one
own-token connect completion to the complete event set each context produced: a third record is an
extra or mixed event, and a missing one means the queue did not carry everything the context
queued. A queue shared across the contexts would carry both contexts' records when the first is
read, so the per-context event count, accept count or foreign-token boolean would fail.

The `contextA` and `contextB` records carry each context's listener port, accepted connection id,
completed connect id, and connect token. The listener ports must be nonzero and distinct, and the
tokens must be distinct. The accepted ids must differ and the connect ids must differ. All four
initial live connection ids — the two accepted ids and the two completed connect ids — must be
pairwise distinct: an id is a live connection's identity, so two contexts reporting the same id
means the identity, not only the record, is shared. The `distinct` record repeats these four ids and
must bind to the `contextA` and `contextB` records; its `distinct` boolean must be `true`, but the
fixture reads the ids themselves rather than trusting the boolean.

The `teardown` record is printed after context A is freed and context B queues, drives and drains a
second connection. `freedA` must be `1`, `bSecondEvents` must be greater than zero,
`bSecondAccepts` must be exactly one, `bSecondOwnToken` must be `true`, and `bUsable` must be
`true`. `bUsable` is the mode's derived survivor condition: context B's own fresh connect
completion and token arrived, its fresh accept succeeded, and no context A token was seen in its
queue.

The `done` record is the mode's summary printed after context B is freed. It repeats the four
initial live connection ids (`aAccept`, `bAccept`, `aConnect`, `bConnect`), the selected queue
fields `aEvents`, `bEvents`, `aAccepts`, `bAccepts`, `aForeignToken`, `bForeignToken` and
`isolated`, then `distinct`, `freedA`, `bSecondAccept` and `bUsable`, and adds `bSecondConnect` and
`ok`. It carries no listener port, connect token, own-token flag, `bSecondEvents`,
`bSecondAccepts` or `bSecondOwnToken` field, and nothing in it stands for those. Each repeated field
must bind to its own earlier record: the four initial ids to `contextA`/`contextB`, `aEvents`,
`bEvents`, `aAccepts`, `bAccepts`, `aForeignToken`, `bForeignToken` and `isolated` to `queues`,
`distinct` to its record, and `freedA`, `bSecondAccept` and `bUsable` to `teardown`; `ok` must be
`true`. The second B accepted id and the second B connect id must each be positive, fresh relative
to the four initial live connection ids, and different from one another. A successful process exit
together with `ok=true` establishes that context B freed successfully before the mode returned.

A missing, repeated or malformed phase record is PC1's Then failing, and the fixture exits `1`. The
ordinary `controls for the bridge axioms` header is setup evidence: without it the executable did
not run, and the fixture exits `2` rather than treating the absence as the behaviour under test.

**Why.** The shim's reason to have contexts is that two loops in one process must not share a
connection slot table, a submission queue or an event queue, and that tearing one down must not
release another's handles, requests or state. The legacy `np_uv_*` API remains the default-context
wrapper; this mode is the public route that makes the separate contexts observable.

## Limits

- The check drives only the public `--per-loop-context` mode. It does not call a shim export,
  inspect the C context, or read a raw event tuple; the mode's records are the boundary.
- It does not exercise Lean per-loop state or a one-loop-per-carrier arrangement. The shim context
  is the socket layer's own state, not the runtime's loop state.
- The mode's queue booleans and `bUsable` are the executable's own derivations. The fixture binds
  every field the executable repeats, checks both contexts' queue reports independently, and reads
  the connection ids from their named fields; it does not re-derive a boolean from raw events.
- Listener ports are ephemeral and the tokens are the mode's fixed per-context values; no live
  clock, signal, external service or filesystem fixture participates.
- Connection identity is process-wide by design, so distinctness is required of the live ids, not a
  private allocator per context.
