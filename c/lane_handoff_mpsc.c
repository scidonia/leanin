/* The bounded MPSC lane-handoff coordinator.

   One native coordinator owns two fixed-capacity HCORE `SlotTable`s (a data ring and an independent control
   ring), their head/tail indices, admission cuts, the owner wake arm bit, in-flight accounting, and the
   tombstone lifecycle. Producer admission and publication happen under one short `pthread_mutex_t` critical
   section; the sole owner reserves a FIFO range under that mutex without advancing `head`, releases it, moves
   the reserved payloads out through HCORE and builds the result, and then reacquires the mutex once to advance
   `head`, add the batch to `in_flight`, and claim a deferred destroy drain. No critical section allocates a
   Lean object, drops a reference, invokes `lean_apply_*`, or calls HCORE `np_lane_slot_take`/`destroy`.

   A borrowed offer pre-marks a non-scalar payload multi-threaded outside the mutex. HCORE publication then
   retains that payload exactly once and hands the reference to the slot; refusals leave the caller's reference
   untouched. A take moves the slot's reference into the result list without extra counting. Explicit destroy
   and the shell finalizer release residual ready payloads exactly once outside the mutex, and a destroy that
   overlaps an active reserved take defers the HCORE tombstone drain to the take completion, so reserved items
   belong to the taking caller and every other ready slot is dropped once.

   The external shell's class registers a non-null `foreach` reporting both child `SlotTable`s, so marking a
   traversal reaches the tables; the tables' own empty traversals keep payloads out of that walk, and every
   payload is marked multi-threaded before it becomes reachable from another thread. The shell is marked
   multi-threaded at creation. No exported operation returns NULL. */

#include <lean/lean.h>

#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

/* HCORE slot support (`c/lane_handoff_common.c`). Declared extern with the exact exported prototypes. */
extern uint8_t np_lane_slot_publish(b_lean_obj_arg table_arg, uint64_t index, b_lean_obj_arg item_arg);
extern lean_object *np_lane_slot_take(b_lean_obj_arg table_arg, uint64_t index);
extern lean_object *np_lane_slot_destroy(b_lean_obj_arg table_arg);

typedef struct lane_mpsc {
  /* One short mutex protects both rings' indices/admission flags and every scalar coordinator counter below. */
  pthread_mutex_t lock;
  uint64_t data_capacity;
  uint64_t control_capacity;
  uint64_t data_head;
  uint64_t data_tail;
  uint64_t control_head;
  uint64_t control_tail;
  uint64_t data_sealed;
  uint64_t control_sealed;
  uint64_t destroyed;
  /* Set once `finish` settles the queue under both admission cuts with nothing outstanding. */
  uint64_t closed;
  uint64_t armed;
  uint64_t in_flight;
  /* A sole owner reservation per ring: `head` stays fixed until the reserved range has been moved out. */
  uint64_t data_take_active;
  uint64_t control_take_active;
  /* Set once the HCORE tombstone drain has been claimed by destroy, the finalizer, or a completing take. */
  uint64_t drain_claimed;
  /* Owned child SlotTable references, stored once at creation and released by the shell finalizer. */
  lean_object *data_slots;
  lean_object *control_slots;
} lane_mpsc_t;

/* Mark every non-scalar payload multi-threaded before it becomes reachable from another thread. Called outside
   the coordinator mutex; HCORE's repeated mark inside publication is a no-op on the already-marked object. */
static void lane_mpsc_mark_mt(lean_object *item) {
  if (!lean_is_scalar(item)) lean_mark_mt(item);
}

static lean_external_class *g_lane_mpsc_class;
static pthread_once_t g_lane_mpsc_once = PTHREAD_ONCE_INIT;

static void lane_mpsc_finalize(void *data);
static void lane_mpsc_foreach(void *data, b_lean_obj_arg fn);

static void init_lane_mpsc_class(void) {
  g_lane_mpsc_class = lean_register_external_class(lane_mpsc_finalize, lane_mpsc_foreach);
}

/* Report both child SlotTables to a marking traversal. The callback consumes the reference it is handed and
   the runtime keeps its own reference to the callback, so both are incremented here; the coordinator's own
   references are not moved. */
static void lane_mpsc_foreach(void *data, b_lean_obj_arg fn) {
  lane_mpsc_t *m = (lane_mpsc_t *)data;
  if (m->data_slots != NULL) {
    lean_inc(m->data_slots);
    lean_inc(fn);
    lean_apply_1(fn, m->data_slots);
  }
  if (m->control_slots != NULL) {
    lean_inc(m->control_slots);
    lean_inc(fn);
    lean_apply_1(fn, m->control_slots);
  }
}

/* The last Lean value naming the coordinator is gone, so no borrow is live and no operation is in flight. If
   no destroy tombstone was set, tombstone here and drain residual ready payloads exactly once outside the
   mutex; release the two stored SlotTable references, destroy the mutex, and free the coordinator. */
static void lane_mpsc_finalize(void *data) {
  lane_mpsc_t *m = (lane_mpsc_t *)data;
  bool drain = false;
  pthread_mutex_lock(&m->lock);
  if (!m->destroyed) {
    m->destroyed = 1;
    m->data_sealed = 1;
    m->control_sealed = 1;
    m->armed = 0;
    m->data_head = m->data_tail;
    m->control_head = m->control_tail;
    if (!m->drain_claimed) {
      m->drain_claimed = 1;
      drain = true;
    }
  }
  pthread_mutex_unlock(&m->lock);
  if (drain) {
    np_lane_slot_destroy(m->data_slots);
    np_lane_slot_destroy(m->control_slots);
  }
  lean_dec(m->data_slots);
  lean_dec(m->control_slots);
  pthread_mutex_destroy(&m->lock);
  free(m);
}

/* Store the two borrowed SlotTable references as one owned reference each and return the MT-marked shell.
   An allocation failure leaves the borrows untouched. */
LEAN_EXPORT lean_object *np_lane_mpsc_new(uint64_t data_capacity, uint64_t control_capacity,
                                          b_lean_obj_arg data_slots, b_lean_obj_arg control_slots) {
  pthread_once(&g_lane_mpsc_once, init_lane_mpsc_class);
  lane_mpsc_t *m = (lane_mpsc_t *)calloc(1, sizeof(lane_mpsc_t));
  if (m == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.Mpsc: the coordinator could not be allocated")));
  if (pthread_mutex_init(&m->lock, NULL) != 0) {
    free(m);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.Mpsc: the coordinator mutex could not be initialized")));
  }
  m->data_capacity = data_capacity;
  m->control_capacity = control_capacity;
  m->data_head = 0;
  m->data_tail = 0;
  m->control_head = 0;
  m->control_tail = 0;
  m->data_sealed = 0;
  m->control_sealed = 0;
  m->destroyed = 0;
  m->closed = 0;
  m->armed = 0;
  m->in_flight = 0;
  m->data_take_active = 0;
  m->control_take_active = 0;
  m->drain_claimed = 0;
  lean_object *o = lean_alloc_external(g_lane_mpsc_class, m);
  if (o == NULL) {
    pthread_mutex_destroy(&m->lock);
    free(m);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "LaneHandoff.Mpsc: the external object could not be allocated")));
  }
  m->data_slots = (lean_object *)data_slots;
  lean_inc(m->data_slots);
  m->control_slots = (lean_object *)control_slots;
  lean_inc(m->control_slots);
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* Borrowed data offer. Pre-mark the payload outside the mutex, then under the mutex check admission/capacity
   and publish through HCORE at `tail % capacity`. Returns the unboxed bitfield: bits 0-1 OfferOutcome tag
   (0 accepted, 1 full, 2 closed), bit 2 owner wake owed (accepted with an armed bit claimed). Accepted HCORE
   retains one reference; full/closed leave the caller's reference untouched. */
LEAN_EXPORT uint64_t np_lane_mpsc_offer_data(b_lean_obj_arg q_arg, b_lean_obj_arg item_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  lean_object *item = (lean_object *)item_arg;
  lane_mpsc_mark_mt(item);
  pthread_mutex_lock(&m->lock);
  uint64_t result;
  if (m->destroyed || m->data_sealed) {
    result = 2;
  } else if (m->data_tail - m->data_head >= m->data_capacity) {
    result = 1;
  } else {
    uint64_t index = m->data_tail % m->data_capacity;
    uint8_t pub = np_lane_slot_publish(m->data_slots, index, item);
    if (pub == 0) {
      m->data_tail++;
      uint64_t wake = 0;
      if (m->armed) {
        m->armed = 0;
        wake = 1;
      }
      result = wake << 2;
    } else {
      /* Occupied/out-of-range can only mean broken ring discipline; map conservatively to closed without
         advancing tail and without touching the caller's reference. */
      result = 2;
    }
  }
  pthread_mutex_unlock(&m->lock);
  return result;
}

/* Borrowed control offer against the independent control ring. Same encoding and ownership as the data offer. */
LEAN_EXPORT uint64_t np_lane_mpsc_offer_control(b_lean_obj_arg q_arg, b_lean_obj_arg item_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  lean_object *item = (lean_object *)item_arg;
  lane_mpsc_mark_mt(item);
  pthread_mutex_lock(&m->lock);
  uint64_t result;
  if (m->destroyed || m->control_sealed) {
    result = 2;
  } else if (m->control_tail - m->control_head >= m->control_capacity) {
    result = 1;
  } else {
    uint64_t index = m->control_tail % m->control_capacity;
    uint8_t pub = np_lane_slot_publish(m->control_slots, index, item);
    if (pub == 0) {
      m->control_tail++;
      uint64_t wake = 0;
      if (m->armed) {
        m->armed = 0;
        wake = 1;
      }
      result = wake << 2;
    } else {
      result = 2;
    }
  }
  pthread_mutex_unlock(&m->lock);
  return result;
}

/* Move one ready slot out of HCORE and hand back its owned payload, dropping the boxed SlotTake shell outside
   any coordinator mutex. Returns NULL when the slot did not yield an item (unreachable under the ring
   discipline, since a reservation covers only published slots). */
static lean_object *lane_mpsc_take_slot(lean_object *slots, uint64_t index) {
  lean_object *taken = np_lane_slot_take(slots, index);
  if (!lean_is_scalar(taken) && lean_obj_tag(taken) == 0) {
    lean_object *item = lean_ctor_get(taken, 0);
    lean_inc(item);
    lean_dec(taken);
    return item;
  }
  lean_dec(taken);
  return NULL;
}

/* Owner data take. Under the mutex it checks destroyed/sealed/empty, snapshots `head`, computes the reserved
   count, and sets `data_take_active` without advancing `head`; after unlocking it moves each reserved slot out
   and builds the FIFO List; it then reacquires once to advance `head`, add the moved items to `in_flight`, clear the
   active flag, and claim a deferred destroy drain. All Lean allocation and decrement happens outside the mutex.
   Boxed BatchOutcome: tag 0 batch(field 0 non-empty FIFO List), tag 1 scalar empty, tag 2 scalar closed. */
LEAN_EXPORT lean_object *np_lane_mpsc_take_data_batch(b_lean_obj_arg q_arg, uint64_t max) {
  if (max == 0) return lean_box(1);
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  if (m->destroyed) {
    pthread_mutex_unlock(&m->lock);
    return lean_box(2);
  }
  if (m->data_take_active) {
    uint8_t sealed = m->data_sealed != 0;
    pthread_mutex_unlock(&m->lock);
    return lean_box(sealed ? 2 : 1);
  }
  if (m->data_tail == m->data_head) {
    uint8_t sealed = m->data_sealed != 0;
    pthread_mutex_unlock(&m->lock);
    return lean_box(sealed ? 2 : 1);
  }
  uint64_t start = m->data_head;
  uint64_t available = m->data_tail - m->data_head;
  uint64_t count = max < available ? max : available;
  m->data_take_active = 1;
  pthread_mutex_unlock(&m->lock);

  lean_object *list = lean_box(0);
  uint64_t moved = 0;
  for (uint64_t i = count; i > 0; i--) {
    uint64_t index = (start + (i - 1)) % m->data_capacity;
    lean_object *item = lane_mpsc_take_slot(m->data_slots, index);
    if (item == NULL) continue;
    lean_object *cons = lean_alloc_ctor(1, 2, 0);
    lean_ctor_set(cons, 0, item);
    lean_ctor_set(cons, 1, list);
    list = cons;
    moved++;
  }

  pthread_mutex_lock(&m->lock);
  if (m->destroyed) m->data_head = m->data_tail;
  else m->data_head = start + count;
  m->in_flight += moved;
  m->data_take_active = 0;
  bool closedNow = m->destroyed || m->data_sealed;
  bool drain = false;
  if (m->destroyed && !m->drain_claimed && !m->data_take_active && !m->control_take_active) {
    m->drain_claimed = 1;
    m->data_head = m->data_tail;
    m->control_head = m->control_tail;
    drain = true;
  }
  pthread_mutex_unlock(&m->lock);
  if (drain) {
    np_lane_slot_destroy(m->data_slots);
    np_lane_slot_destroy(m->control_slots);
  }
  /* The reserved range is consumed from the ring even if a slot unexpectedly yielded no item; `moved`
     charges exactly the items actually handed to the owner, and a batch constructor is only built non-empty. */
  if (moved == 0) return lean_box(closedNow ? 2 : 1);
  lean_object *result = lean_alloc_ctor(0, 1, 0);
  lean_ctor_set(result, 0, list);
  return result;
}

/* Owner control take: move one ready control slot out through the same two-phase reservation as the data
   batch. Under the mutex it checks destroyed/sealed/empty and reserves `head` by setting `control_take_active`
   without advancing `head`; after unlocking it moves the payload out and builds the boxed `TakeOutcome`
   (tag 0 item with the owned payload, tag 1 scalar empty, tag 2 scalar closed); it then reacquires once to
   advance `head`, add the moved item to `in_flight`, clear the active flag, and claim a deferred destroy drain.
   All Lean allocation and decrement happens outside the mutex. */
LEAN_EXPORT lean_object *np_lane_mpsc_take_control(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  if (m->destroyed) {
    pthread_mutex_unlock(&m->lock);
    return lean_box(2);
  }
  if (m->control_take_active) {
    uint8_t sealed = m->control_sealed != 0;
    pthread_mutex_unlock(&m->lock);
    return lean_box(sealed ? 2 : 1);
  }
  if (m->control_tail == m->control_head) {
    uint8_t sealed = m->control_sealed != 0;
    pthread_mutex_unlock(&m->lock);
    return lean_box(sealed ? 2 : 1);
  }
  uint64_t start = m->control_head;
  m->control_take_active = 1;
  pthread_mutex_unlock(&m->lock);

  lean_object *item = lane_mpsc_take_slot(m->control_slots, start % m->control_capacity);

  pthread_mutex_lock(&m->lock);
  if (m->destroyed) m->control_head = m->control_tail;
  else m->control_head = start + 1;
  if (item != NULL) m->in_flight += 1;
  m->control_take_active = 0;
  bool closedNow = m->destroyed || m->control_sealed;
  bool drain = false;
  if (m->destroyed && !m->drain_claimed && !m->data_take_active && !m->control_take_active) {
    m->drain_claimed = 1;
    m->data_head = m->data_tail;
    m->control_head = m->control_tail;
    drain = true;
  }
  pthread_mutex_unlock(&m->lock);
  if (drain) {
    np_lane_slot_destroy(m->data_slots);
    np_lane_slot_destroy(m->control_slots);
  }
  if (item == NULL) return lean_box(closedNow ? 2 : 1);
  lean_object *result = lean_alloc_ctor(0, 1, 0);
  lean_ctor_set(result, 0, item);
  return result;
}

/* Settle owner processing: subtract min(count, in_flight) under the mutex and return the remaining count.
   Never drops a payload; a batch's items belong to the owner. */
LEAN_EXPORT uint64_t np_lane_mpsc_settle_in_flight(b_lean_obj_arg q_arg, uint64_t count) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t settled = count < m->in_flight ? count : m->in_flight;
  m->in_flight -= settled;
  uint64_t remaining = m->in_flight;
  pthread_mutex_unlock(&m->lock);
  return remaining;
}

/* Idempotent destroy tombstone. Under the mutex sets destroyed and both seals and clears armed, reporting 1
   when an arm bit was consumed (an owner wake is owed, so a parked owner is released rather than stranded) and
   0 otherwise. If neither ring has an active reserved take, it claims the drain and advances both heads to their
   tails; it then calls HCORE destroy on both SlotTables outside the mutex. If a take is active, it defers: the
   completing take observes the tombstone under the mutex and claims the drain when both rings are inactive.
   Repeated calls drop nothing and report 0. */
LEAN_EXPORT uint64_t np_lane_mpsc_destroy(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  bool drain = false;
  uint64_t wake = 0;
  pthread_mutex_lock(&m->lock);
  if (!m->destroyed) {
    m->destroyed = 1;
    m->data_sealed = 1;
    m->control_sealed = 1;
    if (m->armed) {
      m->armed = 0;
      wake = 1;
    }
    if (!m->data_take_active && !m->control_take_active) {
      m->data_head = m->data_tail;
      m->control_head = m->control_tail;
      if (!m->drain_claimed) {
        m->drain_claimed = 1;
        drain = true;
      }
    }
  }
  pthread_mutex_unlock(&m->lock);
  if (drain) {
    np_lane_slot_destroy(m->data_slots);
    np_lane_slot_destroy(m->control_slots);
  }
  return wake;
}

/* Arm the owner wake bit: 1 ready (work/seal/closed visible, do not arm), 2 already armed, 0 armed now. */
LEAN_EXPORT uint64_t np_lane_mpsc_arm(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t result;
  if (m->destroyed || m->data_sealed || m->control_sealed ||
      m->data_tail != m->data_head || m->control_tail != m->control_head) {
    result = 1;
  } else if (m->armed) {
    result = 2;
  } else {
    m->armed = 1;
    result = 0;
  }
  pthread_mutex_unlock(&m->lock);
  return result;
}

LEAN_EXPORT lean_object *np_lane_mpsc_disarm(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  m->armed = 0;
  pthread_mutex_unlock(&m->lock);
  return lean_box(0);
}

LEAN_EXPORT uint64_t np_lane_mpsc_data_count(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t count = m->data_tail - m->data_head;
  pthread_mutex_unlock(&m->lock);
  return count;
}

LEAN_EXPORT uint64_t np_lane_mpsc_control_count(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t count = m->control_tail - m->control_head;
  pthread_mutex_unlock(&m->lock);
  return count;
}

LEAN_EXPORT uint64_t np_lane_mpsc_in_flight(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t count = m->in_flight;
  pthread_mutex_unlock(&m->lock);
  return count;
}

/* Read-only data admission/capacity probe: 0 closed/destroyed, 1 full, 2 open with room. Under the same
   coordinator mutex as publication so a producer's final admission check under its waiter-list lock cannot
   miss a concurrent take or destroy. No allocation, decrement, or HCORE call. */
LEAN_EXPORT uint64_t np_lane_mpsc_data_offer_probe(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t result;
  if (m->destroyed || m->data_sealed) {
    result = 0;
  } else if (m->data_tail - m->data_head >= m->data_capacity) {
    result = 1;
  } else {
    result = 2;
  }
  pthread_mutex_unlock(&m->lock);
  return result;
}

LEAN_EXPORT uint64_t np_lane_mpsc_destroyed(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t destroyed = m->destroyed ? 1 : 0;
  pthread_mutex_unlock(&m->lock);
  return destroyed;
}

LEAN_EXPORT uint64_t np_lane_mpsc_armed(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t armed = m->armed ? 1 : 0;
  pthread_mutex_unlock(&m->lock);
  return armed;
}

/* Read-only control admission/capacity probe: 0 closed/destroyed, 1 full, 2 open with room. */
LEAN_EXPORT uint64_t np_lane_mpsc_control_offer_probe(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t result;
  if (m->destroyed || m->control_sealed) {
    result = 0;
  } else if (m->control_tail - m->control_head >= m->control_capacity) {
    result = 1;
  } else {
    result = 2;
  }
  pthread_mutex_unlock(&m->lock);
  return result;
}

/* Seal data admission: idempotent under the mutex; returns 1 when an armed owner wake bit was consumed (an
   owner wake is owed), 0 otherwise. Accepted data remains takeable. */
LEAN_EXPORT uint64_t np_lane_mpsc_seal_data(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  m->data_sealed = 1;
  uint64_t wake = 0;
  if (m->armed) {
    m->armed = 0;
    wake = 1;
  }
  pthread_mutex_unlock(&m->lock);
  return wake;
}

/* Seal control admission: same idempotent cut and wake-owed bit as the data seal. */
LEAN_EXPORT uint64_t np_lane_mpsc_seal_control(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  m->control_sealed = 1;
  uint64_t wake = 0;
  if (m->armed) {
    m->armed = 0;
    wake = 1;
  }
  pthread_mutex_unlock(&m->lock);
  return wake;
}

/* Finish: already finished closed -> settled (0); notSealed (1) when a cut is still open; settled (0) and set
   closed when both cuts are sealed with data count, control count, and in_flight all zero; blocked (2)
   otherwise. Destroy sets both cuts and drains ready slots, but an outstanding in-flight count still blocks
   until settled. */
LEAN_EXPORT uint8_t np_lane_mpsc_finish(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint8_t result;
  if (m->closed) {
    result = 0;
  } else if (!m->data_sealed || !m->control_sealed) {
    result = 1;
  } else if (m->data_tail == m->data_head && m->control_tail == m->control_head &&
             m->in_flight == 0) {
    m->closed = 1;
    result = 0;
  } else {
    result = 2;
  }
  pthread_mutex_unlock(&m->lock);
  return result;
}

/* 1 iff both admission cuts are sealed and data, control, and in_flight are all zero; 0 otherwise. */
LEAN_EXPORT uint64_t np_lane_mpsc_drain_settled(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t settled = m->data_sealed && m->control_sealed &&
                     m->data_tail == m->data_head &&
                     m->control_tail == m->control_head &&
                     m->in_flight == 0;
  pthread_mutex_unlock(&m->lock);
  return settled;
}

/* Close phase: 0 open, 1 closing (either cut sealed and not finished), 2 closed (settled finish or destroy). */
LEAN_EXPORT uint64_t np_lane_mpsc_phase(b_lean_obj_arg q_arg) {
  lane_mpsc_t *m = (lane_mpsc_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&m->lock);
  uint64_t phase;
  if (m->closed || m->destroyed) {
    phase = 2;
  } else if (m->data_sealed || m->control_sealed) {
    phase = 1;
  } else {
    phase = 0;
  }
  pthread_mutex_unlock(&m->lock);
  return phase;
}
