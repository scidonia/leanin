module

public import Std


public section
/-!
# One shared 64-bit word

A value that more than one carrier reads and writes without a lock: a readiness bit, a count, a phase a thread
publishes to the others. `AtomicUInt64` is one such word, and this module is the whole of its interface — an
`opaque` type with four operations, backed by `c/netuv.c`'s cell.

**The value is native, and Lean owns it.** `new` allocates the cell as a Lean external object; every Lean value
naming that object refers to one word, and the object's finalizer frees the word when the last of those values
is gone. The type is therefore safe to store in a structure, hand to another thread, or keep for the life of an
executor: nothing here needs an explicit free, and nothing here refuses a cell whose Lean reference was dropped
while a borrow was live, because a borrow (`@&`) is only valid while the caller's own naming value is alive.

**FFI representation.** The generated Lean signatures use native, unboxed `uint64_t` for every `UInt64`
parameter and result; a borrowed `@& AtomicUInt64` argument is a Lean object pointer. `BaseIO Unit` returns a
raw Lean `Unit` object (`lean_box(0)`), while `new : IO AtomicUInt64` alone uses Lean's IO-result envelope.
These representations are part of the API contract and are not interchangeable.

**Ordering is the caller's choice, and this is the whole vocabulary.** `storeRelease` and `loadAcquire` form a
publication pair only when the acquire load reads the value written by the release store or a value in its
release sequence. The C side cites the exact rules: N1570 7.17.3p2-p4 defines the relaxed, release and acquire
orders; 5.1.2.4p10-p11 defines release sequences and the conditional synchronizes-with edge. `fetchAddRelaxed`
is an atomic prior-value counter only: it creates no synchronizes-with or publication edge and must not carry
data. Data visibility requires a separate release/acquire protocol on some location, or a future
release/acquire-ordered RMW variant. N1570 7.17.7.5p3-p4 specifies the fetch-add prior-value result; no
sequential-consistency operation is exposed here.

The operations are `BaseIO` because the scheduler's push and park verbs are; `new` stays in `IO`, where an
allocation failure can be reported as the exception it is.
-/

namespace LeanIn.Runtime

/-- **One shared 64-bit word.** A native cell behind a Lean external object: opaque, so no caller can read or
write the word without the operations below, and owned by Lean, so the last value naming it frees it. -/
opaque AtomicUInt64 : Type

namespace AtomicUInt64

/-- A cell holding `initial`. The cell is created marked multi-threaded, because its owner is expected to hand
it to other carriers. Fails loudly if the native cell cannot be allocated. -/
@[extern "np_atomic_u64_new"] opaque new (initial : UInt64) : IO AtomicUInt64

/-- Read the word with acquire semantics: a reader that observes a value written by `storeRelease` also observes
every ordinary write that store was ordered after. -/
@[extern "np_atomic_u64_load_acquire"] opaque loadAcquire (cell : @& AtomicUInt64) : BaseIO UInt64

/-- Write the word with release semantics: everything this thread wrote before the call is visible to a thread
whose acquire load reads this value. -/
@[extern "np_atomic_u64_store_release"] opaque storeRelease (cell : @& AtomicUInt64) (value : UInt64) :
  BaseIO Unit

/-- Add `delta` and return the value the cell held **before** the addition, with relaxed semantics. It is an
atomic counter only: it creates no synchronizes-with or publication edge and must not carry data. Data
visibility requires a separate release/acquire protocol on some location, or a future ordered RMW variant. -/
@[extern "np_atomic_u64_fetch_add_relaxed"] opaque fetchAddRelaxed (cell : @& AtomicUInt64) (delta : UInt64) :
  BaseIO UInt64

end AtomicUInt64

end LeanIn.Runtime
