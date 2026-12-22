/* The bounded stream-job queue coordinator.

   One native coordinator owns one fixed-capacity HCORE `SlotTable`, its ring head/tail indices, accepted
   admission count, in-flight accounting, the owner wake arm bit, and the tombstone lifecycle. Producer
   admission and publication happen under one short `pthread_mutex_t` critical section; the sole owner
   reserves a FIFO range under that mutex without advancing `head`, releases it, moves the reserved payloads
   out through HCORE and builds the result list, and then reacquires the mutex once to advance `head`, charge
   the batch to `in_flight`, and claim a deferred destroy drain. No critical section allocates a Lean object,
   drops a reference, invokes `lean_apply_*`, or calls HCORE `np_lane_slot_take`/`destroy`.

   Capacity bounds accepted-but-unsettled items: `admitted` counts accepted offers that have not yet been
   settled, so a taken item keeps occupying a permit until `settle` releases it. `take_batch` moves references
   without extra counting and does not decrement `admitted`; `settle` subtracts the clamped in-flight count
   from both `in_flight` and `admitted`.

   A borrowed offer pre-marks a non-scalar payload multi-threaded outside the mutex. HCORE publication then
   retains that payload exactly once and hands the reference to the slot; refusals leave the caller's
   reference untouched. A take moves the slot's reference into the result list without extra counting.

   Explicit destroy and the shell finalizer release residual ready payloads exactly once outside the mutex,
   and a destroy that overlaps an active reserved take defers the HCORE tombstone drain to the take
   completion, so reserved items belong to the taking caller and every other ready slot is dropped once.

   The external shell's class registers a non-null `foreach` reporting the child `SlotTable`, so marking a
   traversal reaches the table; the table's own empty traversal keeps payloads out of that walk, and every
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

typedef struct stream_job {
  /* One short mutex protects the ring indices, admission flags, and every scalar coordinator counter below. */
  pthread_mutex_t lock;
  uint64_t capacity;
  uint64_t head;
  uint64_t tail;
  uint64_t admitted;
  uint64_t in_flight;
  uint64_t sealed;
  uint64_t destroyed;
  uint64_t closed;
  uint64_t armed;
  uint64_t producer_armed;
  uint64_t producer_wake_pending;
  /* A sole owner reservation: `head` stays fixed until the reserved range has been moved out. */
  uint64_t take_active;
  /* Set once the HCORE tombstone drain has been claimed by destroy, the finalizer, or a completing take. */
  uint64_t drain_claimed;
  /* Owned child SlotTable reference, stored once at creation and released by the shell finalizer. */
  lean_object *slots;
} stream_job_t;

/* Mark every non-scalar payload multi-threaded before it becomes reachable from another thread. Called outside
   the coordinator mutex; HCORE's repeated mark inside publication is a no-op on the already-marked object. */
static void stream_job_mark_mt(lean_object *item) {
  if (!lean_is_scalar(item)) lean_mark_mt(item);
}

static lean_external_class *g_stream_job_class;
static pthread_once_t g_stream_job_once = PTHREAD_ONCE_INIT;

static void stream_job_finalize(void *data);
static void stream_job_foreach(void *data, b_lean_obj_arg fn);

static void init_stream_job_class(void) {
  g_stream_job_class = lean_register_external_class(stream_job_finalize, stream_job_foreach);
}

/* Report the child SlotTable to a marking traversal. The callback consumes the reference it is handed and
   the runtime keeps its own reference to the callback, so both are incremented here; the coordinator's own
   reference is not moved. */
static void stream_job_foreach(void *data, b_lean_obj_arg fn) {
  stream_job_t *j = (stream_job_t *)data;
  if (j->slots != NULL) {
    lean_inc(j->slots);
    lean_inc(fn);
    lean_apply_1(fn, j->slots);
  }
}

/* The last Lean value naming the coordinator is gone, so no borrow is live and no operation is in flight. If
   no destroy tombstone was set, tombstone here and drain residual ready payloads exactly once outside the
   mutex; release the stored SlotTable reference, destroy the mutex, and free the coordinator. */
static void stream_job_finalize(void *data) {
  stream_job_t *j = (stream_job_t *)data;
  bool drain = false;
  pthread_mutex_lock(&j->lock);
  if (!j->destroyed) {
    j->destroyed = 1;
    j->sealed = 1;
    j->closed = 1;
    j->armed = 0;
    j->head = j->tail;
  }
  if (!j->drain_claimed) {
    j->drain_claimed = 1;
    j->head = j->tail;
    drain = true;
  }
  pthread_mutex_unlock(&j->lock);
  if (drain) np_lane_slot_destroy(j->slots);
  lean_dec(j->slots);
  pthread_mutex_destroy(&j->lock);
  free(j);
}

/* Store the borrowed SlotTable reference as one owned reference and return the MT-marked shell. An allocation
   failure leaves the borrow untouched. */
LEAN_EXPORT lean_object *np_stream_job_new(uint64_t capacity, b_lean_obj_arg slots) {
  if (capacity == 0)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "StreamJob: capacity must be positive (got 0)")));
  pthread_once(&g_stream_job_once, init_stream_job_class);
  stream_job_t *j = (stream_job_t *)calloc(1, sizeof(stream_job_t));
  if (j == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "StreamJob: the coordinator could not be allocated")));
  if (pthread_mutex_init(&j->lock, NULL) != 0) {
    free(j);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "StreamJob: the coordinator mutex could not be initialized")));
  }
  j->capacity = capacity;
  j->head = 0;
  j->tail = 0;
  j->admitted = 0;
  j->in_flight = 0;
  j->sealed = 0;
  j->destroyed = 0;
  j->closed = 0;
  j->armed = 0;
  j->producer_armed = 0;
  j->producer_wake_pending = 0;
  j->take_active = 0;
  j->drain_claimed = 0;
  lean_object *o = lean_alloc_external(g_stream_job_class, j);
  if (o == NULL) {
    pthread_mutex_destroy(&j->lock);
    free(j);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "StreamJob: the external object could not be allocated")));
  }
  j->slots = (lean_object *)slots;
  lean_inc(j->slots);
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* Borrowed admission. Pre-mark the payload outside the mutex, then under the mutex check admission and the
   accepted-but-unsettled capacity bound and publish through HCORE at `tail % capacity`. Returns the unboxed
   bitfield: bits 0-1 PushOutcome tag (0 pushed, 1 full, 2 closed), bit 2 owner wake owed (accepted with an
   armed bit claimed). Accepted HCORE retains one reference; full/closed leave the caller's reference
   untouched. */
LEAN_EXPORT uint64_t np_stream_job_offer(b_lean_obj_arg q_arg, b_lean_obj_arg item_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  lean_object *item = (lean_object *)item_arg;
  stream_job_mark_mt(item);
  pthread_mutex_lock(&j->lock);
  uint64_t result;
  if (j->destroyed || j->sealed) {
    result = 2;
  } else if (j->admitted >= j->capacity) {
    result = 1;
  } else {
    uint64_t index = j->tail % j->capacity;
    uint8_t pub = np_lane_slot_publish(j->slots, index, item);
    if (pub == 0) {
      j->tail++;
      j->admitted++;
      uint64_t wake = 0;
      if (j->armed) {
        j->armed = 0;
        wake = 1;
      }
      result = wake << 2;
    } else {
      /* Occupied/out-of-range can only mean broken ring discipline; map conservatively to closed without
         advancing tail and without touching the caller's reference. */
      result = 2;
    }
  }
  pthread_mutex_unlock(&j->lock);
  return result;
}

/* Move one ready slot out of HCORE and hand back its owned payload, dropping the boxed SlotTake shell outside
   any coordinator mutex. Returns NULL when the slot did not yield an item (unreachable under the ring
   discipline, since a reservation covers only published slots). */
static lean_object *stream_job_take_slot(lean_object *slots, uint64_t index) {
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

/* Owner batch take. Under the mutex it checks destroyed/sealed/empty, snapshots `head`, computes the reserved
   count, and sets `take_active` without advancing `head`; after unlocking it moves each reserved slot out and
   builds the FIFO List; it then reacquires once to advance `head`, charge the moved items to `in_flight`,
   clear `take_active`, and claim a deferred destroy drain. All Lean allocation and decrement happens outside
   the mutex. Boxed BatchOutcome: tag 0 batch(field 0 non-empty FIFO List), tag 1 scalar empty, tag 2 scalar
   closed. */
LEAN_EXPORT lean_object *np_stream_job_take_batch(b_lean_obj_arg q_arg, uint64_t max) {
  if (max == 0) return lean_box(1);
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  if (j->destroyed) {
    pthread_mutex_unlock(&j->lock);
    return lean_box(2);
  }
  if (j->take_active) {
    uint8_t closed = j->closed != 0;
    pthread_mutex_unlock(&j->lock);
    return lean_box(closed ? 2 : 1);
  }
  if (j->head == j->tail) {
    uint8_t closed = (j->sealed || j->closed) != 0;
    pthread_mutex_unlock(&j->lock);
    return lean_box(closed ? 2 : 1);
  }
  uint64_t start = j->head;
  uint64_t available = j->tail - j->head;
  uint64_t count = max < available ? max : available;
  j->take_active = 1;
  pthread_mutex_unlock(&j->lock);

  lean_object *list = lean_box(0);
  uint64_t moved = 0;
  for (uint64_t i = count; i > 0; i--) {
    uint64_t index = (start + (i - 1)) % j->capacity;
    lean_object *item = stream_job_take_slot(j->slots, index);
    if (item == NULL) continue;
    lean_object *cons = lean_alloc_ctor(1, 2, 0);
    lean_ctor_set(cons, 0, item);
    lean_ctor_set(cons, 1, list);
    list = cons;
    moved++;
  }

  pthread_mutex_lock(&j->lock);
  if (j->destroyed) {
    j->head = j->tail;
    j->closed = 1;
  } else {
    j->head = start + count;
    if (j->sealed && j->head == j->tail) j->closed = 1;
  }
  j->in_flight += moved;
  j->take_active = 0;
  bool closedNow = (j->destroyed || j->closed) != 0;
  bool drain = false;
  if (j->destroyed && !j->drain_claimed) {
    j->drain_claimed = 1;
    j->head = j->tail;
    drain = true;
  }
  pthread_mutex_unlock(&j->lock);
  if (drain) np_lane_slot_destroy(j->slots);
  /* The reserved range is consumed from the ring even if a slot unexpectedly yielded no item; `moved`
     charges exactly the items actually handed to the owner, and a batch constructor is only built non-empty. */
  if (moved == 0) return lean_box(closedNow ? 2 : 1);
  lean_object *result = lean_alloc_ctor(0, 1, 0);
  lean_ctor_set(result, 0, list);
  return result;
}

/* Settle owner processing: subtract min(count, in_flight) from both in_flight and admitted under the mutex
   and return the remaining in_flight. Never drops a payload; a taken batch belongs to the owner. */
LEAN_EXPORT uint64_t np_stream_job_settle(b_lean_obj_arg q_arg, uint64_t count) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t settled = count < j->in_flight ? count : j->in_flight;
  j->in_flight -= settled;
  j->admitted -= settled;
  if (settled > 0 && j->producer_armed) {
    j->producer_armed = 0;
    j->producer_wake_pending = 1;
  }
  uint64_t remaining = j->in_flight;
  pthread_mutex_unlock(&j->lock);
  return remaining;
}

/* Arm the owner wake bit: 0 armed now, 1 ready (work/seal/closed visible, do not arm), 2 already armed. */
LEAN_EXPORT uint64_t np_stream_job_arm(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t result;
  if (j->destroyed || j->sealed || j->head != j->tail) {
    result = 1;
  } else if (j->armed) {
    result = 2;
  } else {
    j->armed = 1;
    result = 0;
  }
  pthread_mutex_unlock(&j->lock);
  return result;
}

LEAN_EXPORT lean_object *np_stream_job_disarm(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  j->armed = 0;
  pthread_mutex_unlock(&j->lock);
  return lean_box(0);
}

/* Graceful seal: idempotent admission cut. Consumes the armed owner wake bit and reports whether an owner
   wake is owed; accepted queued items remain takeable and drainable. A close after destroy is a no-op. */
LEAN_EXPORT uint64_t np_stream_job_seal(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t wake = 0;
  if (!j->destroyed) {
    j->sealed = 1;
    if (j->head == j->tail) j->closed = 1;
    if (j->producer_armed) {
      j->producer_armed = 0;
      j->producer_wake_pending = 1;
    }
    if (j->armed) {
      j->armed = 0;
      wake = 1;
    }
  }
  pthread_mutex_unlock(&j->lock);
  return wake;
}

/* Idempotent abrupt tombstone. The first call seals admission, marks destroyed/closed, consumes the armed
   owner wake bit (reporting whether a wake is owed), and claims the HCORE destroy drain unless an owner take
   is active, in which case the completing take claims it. Repeated calls drop nothing and report 0. */
LEAN_EXPORT uint64_t np_stream_job_destroy(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  bool drain = false;
  uint64_t wake = 0;
  pthread_mutex_lock(&j->lock);
  if (!j->destroyed) {
    j->destroyed = 1;
    j->sealed = 1;
    j->closed = 1;
    if (j->producer_armed) {
      j->producer_armed = 0;
      j->producer_wake_pending = 1;
    }
    if (j->armed) {
      j->armed = 0;
      wake = 1;
    }
    if (!j->take_active && !j->drain_claimed) {
      j->head = j->tail;
      j->drain_claimed = 1;
      drain = true;
    }
  }
  pthread_mutex_unlock(&j->lock);
  if (drain) np_lane_slot_destroy(j->slots);
  return wake;
}

/* Arm the producer wake bit: 0 armed now, 1 ready (room or a close/seal is visible, so the caller retries),
   2 already armed. Arms only while the queue is open and full by the accepted-but-unsettled count. */
LEAN_EXPORT uint64_t np_stream_job_producer_arm(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t result;
  if (j->destroyed || j->sealed || j->admitted < j->capacity) {
    result = 1;
  } else if (j->producer_armed) {
    result = 2;
  } else {
    j->producer_armed = 1;
    result = 0;
  }
  pthread_mutex_unlock(&j->lock);
  return result;
}

/* Clear the producer wake bit when a parked producer is removed without a wake (cancelled or stopped). */
LEAN_EXPORT lean_object *np_stream_job_producer_disarm(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  j->producer_armed = 0;
  pthread_mutex_unlock(&j->lock);
  return lean_box(0);
}

/* Take the pending producer wake flag: 1 when a wake was claimed by a settle/seal/destroy and has not yet
   been delivered to the Lean waiter, 0 otherwise. One wake per claim. */
LEAN_EXPORT uint64_t np_stream_job_take_producer_wake(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t wake = 0;
  if (j->producer_wake_pending) {
    j->producer_wake_pending = 0;
    wake = 1;
  }
  pthread_mutex_unlock(&j->lock);
  return wake;
}

/* Close phase: 0 open, 1 gracefully sealed (not destroyed), 2 destroyed/closed. */
LEAN_EXPORT uint64_t np_stream_job_phase(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t phase;
  if (j->destroyed) {
    phase = 2;
  } else if (j->sealed) {
    phase = 1;
  } else {
    phase = 0;
  }
  pthread_mutex_unlock(&j->lock);
  return phase;
}

/* Number of queued items not yet taken: an observational snapshot, never a payload read. */
LEAN_EXPORT uint64_t np_stream_job_count(b_lean_obj_arg q_arg) {
  stream_job_t *j = (stream_job_t *)lean_get_external_data(q_arg);
  pthread_mutex_lock(&j->lock);
  uint64_t count = j->tail - j->head;
  pthread_mutex_unlock(&j->lock);
  return count;
}
