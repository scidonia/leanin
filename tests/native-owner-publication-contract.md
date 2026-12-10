# Native owner-publication contract

A nonzero shim context publishes its immutable owner record once, before any loop-affine work on that context.
The record names the owner thread and holds one reference in the context's use count; an owner check
acquire-loads it after the registry lock has resolved the identity and taken the use reference, and the free
path retires the record only after every admitted call has retired. This file is the source-review record for
that property: its five propositions, the boundary argument that puts each one outside what the public ABI can
assert, and the regression set that stands beside it.

There is no adjacent executable check. The repository's evidence form allows a documented source-review record
where no public boundary reaches the property (the carrier owner-record item in `ROADMAP.md`), and no
scenario in this file is executable: the propositions below are statements about the representation and its
memory ordering, which the exports do not expose.

## Properties

1. **Published exactly once.** A context's native owner record is published once, after the native bind
   (`np_uv_ctx_bind_owner`) and before the carrier loop's first body work. A same-thread rebind observes the
   published record and stores nothing; a second thread is refused.
2. **Owner-check record loads are lock-free; lifecycle serialization remains.** After identity resolution and
   use admission, the owner-check path acquire-loads the published record without a mutex: the five direct
   owner-checked exports (`np_uv_ctx_resolved`, `np_uv_ctx_listener_mode`, `np_uv_ctx_events`,
   `np_uv_ctx_events_ticketed`, `np_uv_ctx_take_t`) call `ctx_owner_check`, which takes no lock.
   `ctx_admit_affine` still takes `g_ctx_lock` to look the identity up and take the use reference, releases it,
   and only then reads the record. The lifecycle sides keep that lock: `np_uv_ctx_bind_owner` serializes
   publication, `np_uv_ctx_free` serializes sealing, drain and retirement, and `ctx_uses_retired` is read under
   it. The registry is not lock-free, and nothing here claims it is.
3. **The publication carries the context reference count.** The published value is a pointer to an immutable
   record that holds one reference counted in `ctx_entry.uses`, not a bare thread id or storage pointer. The
   record's reference is taken before the release store and released only when the record retires, after the
   registry entry has left the registry.
4. **No half-published owner.** A reader that observes the publication observes a fully initialized record. The
   record's fields are written before a release store into `ctx_entry.owner`, and readers acquire-load it, so
   either no owner or a complete record is visible.
5. **No free under a live reader.** A reader's live context reference keeps the context storage alive while it
   uses the owner record. The free path seals the entry, waits for the admitted uses to retire, retires the loop
   and callbacks, and only then removes the entry and releases the record; an admitted reader therefore cannot
   have the record or the storage under it freed under itself.

## Boundary argument

The public boundary is the native ABI — `np_uv_ctx_new`, `np_uv_ctx_bind_owner`, the owner-checked and affine
exports, and `np_uv_ctx_free` — plus the Lean `CarrierLoop` bind, drive and shutdown path. It cannot establish
any of the five propositions as a non-vacuous assertion:

- **Property 1.** A carrier's first body step can exercise an owner-affine export and observe success, but that
  already holds on the pre-change implementation: the bind path established the owner before body work before
  this publication existed, so a scenario asserting it would pass unfixed production and is vacuous for the
  change. The bind's results are observable (1 for the binding thread, 1 for a same-thread rebind, 0 for another
  thread, 0 for a stale or sealed context), but the publication count is not: a second same-thread store would
  produce identical records, and no production behaviour distinguishes it. Counting publications needs an
  instrumented store, a test-only seam rather than a boundary the shim's callers have.
- **Property 2.** A mutex-protected owner read and an atomic one have the same ABI outcomes. Contention or
  elapsed time is not the lock-free proposition, so no result the boundary can produce would separate them or
  make a valid red.
- **Property 3.** The representation is invisible to callers. Its only behavioural shadow is the storage
  liveness that property 5 covers, so a scenario for the pointer-versus-count distinction would be the property
  5 race under another name.
- **Property 4.** A torn read is reachable only by racing the publication. Forcing a reader to observe the
  publication mid-update needs a store or allocator barrier — a seam the shipped code does not have — and an
  outcome that depends on which thread wins a race is not a valid red for this contract.
- **Property 5.** The deterministic shape would hold one admitted lifetime-only call across `np_uv_ctx_free`.
  The only fixture in the tree that does this is `tests/native-registration-contract.sh` NR12: a resolver call
  held inside a link-wrapped `uv_async_send`. That is fixture instrumentation, not a production seam, and the
  selector is setup-blocked at this tree's base — `np_uv_ctx_run_nowait` refuses an unbound nonzero context, so
  the loop is never created and the resolver refuses before the gate (`scidonia/leanin#72`). A contract of its
  own cannot construct the hold from the public ABI either: every admitted lifetime-only export returns after
  enqueue, so an overlap with `np_uv_ctx_free` is scheduling-dependent rather than deterministic.

**Strength.** This is source review plus the regression set below. It is weaker than assertion-red evidence: it
does not observe the representation, and no scenario asserts it. It rests on the code that reads and writes the
record — the bind's release store under `g_ctx_lock`, the acquire loads in the owner checks and admissions, the
seal and drain predicate that excludes exactly the record's own reference, and the retirement of the record
after the registry removal — not on an external observation of those operations.

## Regression set

Focused checks on the changed surface. Run each from the repository root.

```sh
NETUV_RAW_CHECK=1 nix develop -c lake exe controls --raw-registry
nix develop -c bash tests/pinned-lane-contract.sh PL1-PL2
nix develop -c bash tests/per-loop-listener-contract.sh PL1
nix develop -c bash tests/per-loop-listener-contract.sh PL2
nix develop -c bash tests/per-loop-listener-contract.sh PL3
nix develop -c bash tests/per-loop-listener-contract.sh C4
nix develop -c bash tests/transport-acceptance.sh
nix develop -c bash tests/native-registration-contract.sh NR18
nix develop -c bash tests/native-registration-contract.sh NR19
nix develop -c bash tests/native-registration-contract.sh NR20
```

The raw-registry control requires `NETUV_RAW_CHECK=1`; it checks register, take, no double take, replace,
withdraw and that the live count returns to zero. `tests/pinned-lane-contract.sh PL1-PL2` guards the delivered
connection route, not this publication. `tests/per-loop-listener-contract.sh` accepts one selector per
invocation. `tests/transport-acceptance.sh` runs the aggregate transport contracts and adds no scenario of its
own. NR18, NR19 and NR20 pin the owner-binding and refusal behaviour this publication preserves.

**Excluded.** NR10, NR12, NR14d and NR24 are not evidence for this contract, green or red. NR14d and NR24
remain setup-blocked by the owner-binding requirement, recorded in the latest comment on
`scidonia/leanin#72`:

- **NR14d** exits 1 with `control signals: got [0], want [1]`: its control context is created with the driver's
  `new_plain` helper, which calls `np_uv_ctx_new` only.
- **NR24** exits 2 with no control, stop or stale records: it also creates its context with `new_plain` and
  calls `np_uv_ctx_run_nowait` immediately, and the kept record carries `kind=error`, not a deletion or build
  error.

NR10 and NR12 were formerly setup-blocked for the same reason: their fixtures treated an unbound nonzero
context as drivable, while `np_uv_ctx_bind_owner` is the only linearization point that publishes an owner and
the loop-affine calls refuse an unbound context. The NR10 and NR12 fixtures now bind the owner on their
designated threads before the first drive, so neither selector stops before its When on that account. They
remain excluded here because they exercise owner admission and teardown, not this publication's
representation. Their earlier base observations remain historical: NR12 stopped before its When after
`event=nr12-new|ctx=target`, `event=nr12-new|ctx=control`, `event=nr12-release|who=control`,
`event=nr12-free|who=control|result=1` and `event=nr12-given|...`, with no `event=nr12-wait|` record, and the
base shim took the watchdog (exit 124); NR10's never-bound context was released by any thread, so its
off-owner free returned `1` instead of the refusal its Then expects, and the base shim recorded
`free-result=1`. The class predates this publication, and none of the four is evidence for it, whether as a
passing regression or an assertion red.

**Limits.** The review covers the native owner record and its context accounting only. It does not claim that
every native operation or every shim lock becomes lock-free, that the Lean `CarrierLoop.owner` mutex is
removed (it is a separate record), or that the connection delivery route changes: that route is published
separately into its own atomic cell and remains the subject of its own contract.

The ordering argument assumes a live owner thread's `uv_thread_t` is stable. Reuse of a thread identity after that owner exits is a pre-existing affinity hazard, outside this record's lifetime argument, and no live path in this tree exercises it.
