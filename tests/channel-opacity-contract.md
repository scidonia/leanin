# The public channel boundary — compile-time opacity checks

`LeanIn.Task.Sync.Channel` is a bounded channel handed to callers as a value. Its representation — the queue, the closed bit, the waiter lists and the caller's bound — is private: `Channel α` is defined through a private opaque spec, so a caller cannot name `ChanState`, read `state` or `cap`, use the generated constructor, or pattern-match a channel. The module header also no longer states the single-carrier warning: the synchronisation it described is a critical section that reads the monotone atomic cancellation flag with an acquire load, as the header now says.

This contract pins both promises at the boundary a downstream library sees: a module that imports only `LeanIn.Task.Sync`. It is compile-time only.

Command: `nix develop -c bash tests/channel-opacity-contract.sh OC1`.

## OC1 — a consumer resolves the channel operations and cannot forge or inspect a channel

**Actor.** A downstream Lean library module whose only import is `LeanIn.Task.Sync`.

**Boundary.** The contract compiles that module with `lake env lean` against the tree under test, after building `LeanIn.Task.Sync` from that same tree's source into that tree's own `.lake/build`.

**Given.** A positive consumer module that resolves `LeanIn.Task.Sync.Channel`, `Std.Mutex`, and all seven operations — `new`, `send`, `trySend`, `recv`, `drain`, `tryRecv`, `close` — and typechecks one call of each, plus the constructors of `SendResult` and `RecvResult`. Ten negative consumer modules attempt, one at a time: the constructor name `Channel.mk`; the `Channel.state` and `Channel.cap` constants; the `state` and `cap` members; the type `ChanState`; a `Std.Mutex (ChanState α)` annotation; an anonymous-constructor application; a `match` on a channel; and `cases` on a channel.

**When.** The contract compiles each module.

**Then.**

- The positive module compiles: every listed name resolves and each call typechecks.
- Each negative module fails, and its diagnostic names the unavailable public name or representation: `Unknown constant` for `Channel.mk`, `Channel.state` and `Channel.cap`; `Unknown identifier` for `ChanState`; `Invalid field notation` for the two member accesses; and `is not an inductive type` — or the tactic's `major premise type is not an inductive type` — for construction and elimination.
- No negative module is accepted. A module that compiles is the contract failing: the representation is reachable from the consumer boundary.

**Why.** A caller that can construct or destructure a channel can bypass the operations that maintain the queue and the bound; a caller that can read the state mutex or the capacity can reach the representation the module keeps private. The operations are the whole public surface.

### The warning marker

The same invocation runs one literal detector, `Single-carrier, for now.`, over two sources: the `LeanIn/Task/Sync.lean` of the pinned pre-slice revision, which must match, and the candidate `LeanIn/Task/Sync.lean` in the tree under test, which must not. The base input is the pinned revision's own file, bound by its sha256 — read from git when that object is in the tree's history, or supplied by the isolated base tree's own source, whose hash is checked. The control is read first, so an absence is meaningful only when the detector has just found the marker in the pinned base source.

### Running the pre-slice base

The pre-slice run copies this pair into a tree holding the base revision and builds `LeanIn.Task.Sync` there, in that tree's own `.lake/build`, from that tree's `LeanIn/Task/Sync.lean`. The same command then runs unchanged, so its consumer resolves an olean built from the base source; an olean built from the changed source is never used. On that tree the positive consumer compiles, every negative module compiles, and the candidate carries the marker, so the contract exits 1 at its own assertions.

## Exit codes

| status | meaning                                                                                                                                                                                                                                                                                                                            |
| ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0      | every assertion holds                                                                                                                                                                                                                                                                                                              |
| 1      | OC1's own assertion failed: a negative module compiled, or the candidate still carries the marker                                                                                                                                                                                                                                  |
| 2      | setup failure: the generated artifacts could not be removed or were not rebuilt from the tree's own source, the target did not build, the positive consumer did not compile, a negative probe failed for an unrelated reason, the pinned base source could not be read, or the warning detector could not run or missed the marker |

A setup failure is never red; it means the run did not reach the assertion.

## Limits

- Compile-time only. No channel operation is executed; nothing here speaks to runtime behaviour, concurrency, fairness, timing, routing, cancellation, or close/retry semantics.
- The negative diagnostics are the pinned toolchain's own wording; a compiler message change needs review rather than a silent pass.
- The warning check is a text match over the module header, not a compiler diagnostic. The green run needs the pinned base revision's git object; a checkout that lacks it and is not itself the base source is a setup failure, not a pass.
- The positive consumer proves that the seven operations resolve and typecheck; it does not exercise them.
