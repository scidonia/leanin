/* The lane-handoff common core's native slot support.

   A fixed-capacity array of slots that can hold one Lean payload each, behind a Lean external object. This file
   supplies the shared ownership and publication primitives for lane-handoff implementations; it contains no queue
   policy: no head/tail indices, no sequence numbers, no ring wrap, no producer lanes, no wake bits, and no
   arm/publish protocol. Callers own those.

   Each slot is a small state machine:

     0 = empty    (no payload; `item` is NULL)
     1 = claimed  (a publisher is writing, or a taker/clear/destroy is moving the payload out)
     2 = ready    (`item` holds an owned reference to a marked payload)

   A publisher claims an empty slot (0 -> 1), rechecks admission, marks the payload multi-threaded, records the
   pointer, and publishes the ready state (1 -> 2) with a release store. Because the payload's initialization and
   multi-threaded conversion happen before that release store, a taker that claims the ready state with an acquire
   operation observes them together. A taker, clear, or destroy moves the payload out (2 -> 1), takes the pointer,
   resets the slot to empty (1 -> 0, release), and only then either returns the moved reference or releases it
   outside the transition.

   Borrowed publication (`tryPublish`) receives a borrowed payload pointer: on success it marks a non-scalar
   payload multi-threaded and retains it exactly once (`lean_inc`) before publishing it; on every refusal it neither
   retains, marks, nor drops the borrow. Owned publication (`tryPublishOwned`) consumes its owned argument: on
   success it marks a non-scalar payload multi-threaded and stores that same reference without an extra increment;
   on every refusal it marks nothing and hands the same reference back in the refusal constructor without dropping
   it.

   The class registers a non-NULL, empty `foreach`, so marking the shell never traverses stored payloads; every
   payload is therefore marked multi-threaded when it enters a slot. The shell is marked multi-threaded at creation.
   `destroy` tombstones the table with an atomic exchange so only its first caller drains the ready slots and drops
   each residual reference exactly once; the shell finalizer runs the same drop pass at quiescence when no destroy
   tombstone was set, then frees the slot array and the table. Class registration uses `pthread_once`, so this
   shim has no libuv dependency. */

#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#define LANE_SLOT_EMPTY   0u
#define LANE_SLOT_CLAIMED 1u
#define LANE_SLOT_READY   2u

typedef struct lane_slot {
  _Atomic(uint64_t) state;
  lean_object *item;
} lane_slot;

typedef struct lane_slot_table {
  uint64_t capacity;
  lane_slot *slots;
  _Atomic(uint64_t) closed;
  _Atomic(uint64_t) destroyed;
} lane_slot_table_t;

/* Result representation follows the Lean compiler's ABI. An inductive whose every constructor is nullary
   (`PublishOutcome`, `ClearOutcome`) is an unboxed `uint8_t` tag across the FFI, with fields in declaration
   order: PublishOutcome 0..3 = published, occupied, closed, outOfRange; ClearOutcome 0..2 = cleared, empty,
   outOfRange. An inductive with at least one payload constructor is a boxed object: its nullary constructor is
   the scalar `lean_box(tag)` and its payload constructor is a constructor object with tag and field in
   declaration order (OwnedPublish tag 0 published, tags 1..3 occupied/closed/outOfRange with the value field;
   SlotTake tag 0 item with the value field, tags 1..3 empty/closed/outOfRange). No NULL Lean object is returned. */
static lean_object *lane_ctor1(unsigned tag, lean_object *field) {
  lean_object *o = lean_alloc_ctor(tag, 1, 0);
  lean_ctor_set(o, 0, field);
  return o;
}

/* Stored payloads are reached only through slots, and the class's empty `foreach` keeps a marking traversal of
   the shell from walking them. Mark every non-scalar payload multi-threaded before it becomes reachable from
   another thread. */
static void lane_payload_mark_mt(lean_object *item) {
  if (!lean_is_scalar(item)) lean_mark_mt(item);
}

static bool lane_table_unavailable(const lane_slot_table_t *table) {
  return atomic_load_explicit(&table->closed, memory_order_acquire) != 0 ||
         atomic_load_explicit(&table->destroyed, memory_order_acquire) != 0;
}

/* Move a ready slot's payload out: claim 2 -> 1 with acquire, read and clear the pointer, then release the empty
   state 0. Returns true when a payload was moved out. If `wait_claimed` is true, a concurrent transition that
   holds the slot claimed is awaited; otherwise a claimed or empty slot reports false immediately. */
static bool lane_slot_drain_ready(lane_slot *slot, bool wait_claimed, lean_object **out) {
  for (;;) {
    uint64_t expected = LANE_SLOT_READY;
    if (atomic_compare_exchange_weak_explicit(&slot->state, &expected, LANE_SLOT_CLAIMED,
                                              memory_order_acquire, memory_order_acquire)) {
      *out = slot->item;
      slot->item = NULL;
      atomic_store_explicit(&slot->state, LANE_SLOT_EMPTY, memory_order_release);
      return true;
    }
    if (expected == LANE_SLOT_READY) continue;
    if (expected == LANE_SLOT_CLAIMED && wait_claimed) continue;
    return false;
  }
}

/* Shared publication claim: 0 = claimed (slot in `*out`), 1 = occupied, 2 = closed. Admission is checked before
   the 0 -> 1 claim and again after it; a claim that loses the recheck is released back to empty. */
static int lane_slot_claim_for_publish(lane_slot_table_t *table, uint64_t index, lane_slot **out) {
  if (lane_table_unavailable(table)) return 2;
  lane_slot *slot = &table->slots[index];
  uint64_t expected = LANE_SLOT_EMPTY;
  if (!atomic_compare_exchange_strong_explicit(&slot->state, &expected, LANE_SLOT_CLAIMED,
                                               memory_order_acquire, memory_order_acquire))
    return 1;
  if (lane_table_unavailable(table)) {
    atomic_store_explicit(&slot->state, LANE_SLOT_EMPTY, memory_order_release);
    return 2;
  }
  *out = slot;
  return 0;
}

/* The published value is visible only after the mark and the pointer write, both ordered before this release
   store. */
static void lane_slot_publish_ready(lane_slot *slot, lean_object *item) {
  slot->item = item;
  atomic_store_explicit(&slot->state, LANE_SLOT_READY, memory_order_release);
}

static lean_external_class *g_lane_slot_table_class;
static pthread_once_t g_lane_slot_table_once = PTHREAD_ONCE_INIT;

static void lane_slot_table_finalize(void *data);
static void lane_slot_table_foreach(void *data, b_lean_obj_arg fn);

static void init_lane_slot_table_class(void) {
  g_lane_slot_table_class = lean_register_external_class(lane_slot_table_finalize, lane_slot_table_foreach);
}

/* The shell keeps no Lean child reachable through its class: stored payloads are reached only by the operations
   above, which mark each payload before taking ownership. */
static void lane_slot_table_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

/* Move every ready payload out of the table and release it outside the slot transition. Used by destroy and by
   the shell finalizer. */
static void lane_slot_table_drop_ready(lane_slot_table_t *table) {
  for (uint64_t i = 0; i < table->capacity; i++) {
    lean_object *item = NULL;
    if (lane_slot_drain_ready(&table->slots[i], true, &item) && item != NULL)
      lean_dec(item);
  }
}

/* The last Lean value naming the table is gone, so no borrow can be live and no operation is in flight. Unless
   destroy already tombstoned and drained the table, release every residual ready payload once, then free the slot
   array and the table itself. */
static void lane_slot_table_finalize(void *data) {
  lane_slot_table_t *table = (lane_slot_table_t *)data;
  if (atomic_load_explicit(&table->destroyed, memory_order_acquire) == 0)
    lane_slot_table_drop_ready(table);
  free(table->slots);
  free(table);
}

LEAN_EXPORT lean_object *np_lane_slot_new(uint64_t capacity) {
  if (capacity == 0)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.SlotTable: capacity must be positive (got 0)")));
  lane_slot_table_t *table = (lane_slot_table_t *)calloc(1, sizeof(lane_slot_table_t));
  if (table == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.SlotTable: the table could not be allocated")));
  lane_slot *slots = (lane_slot *)calloc((size_t)capacity, sizeof(lane_slot));
  if (slots == NULL) {
    free(table);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.SlotTable: the slot array could not be allocated")));
  }
  table->capacity = capacity;
  table->slots = slots;
  for (uint64_t i = 0; i < capacity; i++) {
    atomic_init(&slots[i].state, LANE_SLOT_EMPTY);
    slots[i].item = NULL;
  }
  atomic_init(&table->closed, 0);
  atomic_init(&table->destroyed, 0);
  pthread_once(&g_lane_slot_table_once, init_lane_slot_table_class);
  lean_object *o = lean_alloc_external(g_lane_slot_table_class, table);
  if (o == NULL) {
    free(slots);
    free(table);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.SlotTable: the external object could not be allocated")));
  }
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

LEAN_EXPORT uint64_t np_lane_slot_capacity(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  return table->capacity;
}

/* Borrowed publication: `item` is a borrowed pointer. Success retains it once and marks it multi-threaded before
   the ready release-store; every refusal leaves the borrow exactly as the caller holds it. Returns the
   unboxed PublishOutcome tag: 0 published, 1 occupied, 2 closed, 3 outOfRange. */
LEAN_EXPORT uint8_t np_lane_slot_publish(b_lean_obj_arg table_arg, uint64_t index,
                                         b_lean_obj_arg item_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  if (index >= table->capacity) return 3;
  lane_slot *slot = NULL;
  int claim = lane_slot_claim_for_publish(table, index, &slot);
  if (claim == 1) return 1;
  if (claim == 2) return 2;
  lean_object *item = (lean_object *)item_arg;
  lane_payload_mark_mt(item);
  lean_inc(item);
  lane_slot_publish_ready(slot, item);
  return 0;
}

/* Owned publication: `item` is an owned reference moved into C on every branch. Success marks and stores it
   without an extra increment and reports the nullary `.published`; refusals return it unmarked and undecremented
   in the matching payload constructor. */
LEAN_EXPORT lean_object *np_lane_slot_publish_owned(b_lean_obj_arg table_arg, uint64_t index,
                                                    lean_object *item) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  if (index >= table->capacity) return lane_ctor1(3, item);
  lane_slot *slot = NULL;
  int claim = lane_slot_claim_for_publish(table, index, &slot);
  if (claim == 1) return lane_ctor1(1, item);
  if (claim == 2) return lane_ctor1(2, item);
  lane_payload_mark_mt(item);
  lane_slot_publish_ready(slot, item);
  return lean_box(0);
}

/* Move a ready payload out. The moved reference transfers to the caller; no extra increment or decrement is
   performed. `.item` is tag 0 with the value field; the nullary results are tags 1 empty, 2 closed, 3
   outOfRange. */
LEAN_EXPORT lean_object *np_lane_slot_take(b_lean_obj_arg table_arg, uint64_t index) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  if (index >= table->capacity) return lean_box(3);
  lean_object *item = NULL;
  if (lane_slot_drain_ready(&table->slots[index], true, &item) && item != NULL)
    return lane_ctor1(0, item);
  if (lane_table_unavailable(table)) return lean_box(2);
  return lean_box(1);
}

/* Drop a ready payload once. Allowed while closed or destroyed; empty and transiently claimed slots report
   empty. The release of the slot state happens before the payload's decrement. Returns the unboxed ClearOutcome
   tag: 0 cleared, 1 empty, 2 outOfRange. */
LEAN_EXPORT uint8_t np_lane_slot_clear(b_lean_obj_arg table_arg, uint64_t index) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  if (index >= table->capacity) return 2;
  lean_object *item = NULL;
  if (!lane_slot_drain_ready(&table->slots[index], false, &item))
    return 1;
  if (item != NULL) lean_dec(item);
  return 0;
}

LEAN_EXPORT lean_object *np_lane_slot_close(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  atomic_store_explicit(&table->closed, 1, memory_order_release);
  return lean_box(0);
}

/* The idempotent tombstone: close admission, atomically claim the one destruction, then drain and release every
   residual ready payload exactly once. A second call and a later shell finalizer release nothing further. */
LEAN_EXPORT lean_object *np_lane_slot_destroy(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  atomic_store_explicit(&table->closed, 1, memory_order_release);
  if (atomic_exchange_explicit(&table->destroyed, 1, memory_order_acq_rel) != 0)
    return lean_box(0);
  lane_slot_table_drop_ready(table);
  return lean_box(0);
}

static uint64_t lane_slot_count_state(const lane_slot_table_t *table, uint64_t state) {
  uint64_t count = 0;
  for (uint64_t i = 0; i < table->capacity; i++) {
    if (atomic_load_explicit(&table->slots[i].state, memory_order_acquire) == state)
      count++;
  }
  return count;
}

LEAN_EXPORT uint64_t np_lane_slot_ready(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  return lane_slot_count_state(table, LANE_SLOT_READY);
}

LEAN_EXPORT uint64_t np_lane_slot_empty(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  return lane_slot_count_state(table, LANE_SLOT_EMPTY);
}

LEAN_EXPORT uint64_t np_lane_slot_closed(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  if (atomic_load_explicit(&table->closed, memory_order_acquire) != 0) return 1;
  return atomic_load_explicit(&table->destroyed, memory_order_acquire) != 0 ? 1 : 0;
}

LEAN_EXPORT uint64_t np_lane_slot_destroyed(b_lean_obj_arg table_arg) {
  lane_slot_table_t *table = (lane_slot_table_t *)lean_get_external_data(table_arg);
  return atomic_load_explicit(&table->destroyed, memory_order_acquire) != 0 ? 1 : 0;
}
