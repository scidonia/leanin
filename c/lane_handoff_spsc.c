/* The single-producer/single-consumer lane handoff's native ring.

   One bounded ring with one producer endpoint and one consumer endpoint. The producer publishes a borrowed payload
   by marking a non-scalar payload multi-threaded, retaining it once, writing the next slot, and release-exchanging
   the packed `tail_armed` word (`tail` in bits 0..62, the armed bit in bit 63). The consumer acquire-loads that
   word, moves the slot's owned reference out without an extra increment or decrement, clears the slot, and
   release-stores the separate 63-bit `head` counter. Occupancy is `(tail - head) mod 2^63`; full is `== capacity`,
   empty is `tail == head`, and every comparison is equality or modular masking, never signed comparison. The
   producer's packed word and the consumer's head sit on separate cache lines.

   The consumer arms with a compare-exchange `(head, unarmed) -> (head, armed)` after an empty take. The producer's
   publication exchange clears the armed bit and, only when the old bit was set, writes one kick to the ring's
   nonblocking, close-on-exec eventfd doorbell. `EAGAIN` means a kick is already pending; `EINTR` is retried
   within a fixed bound of at most three doorbell attempts, so an offer has a fixed step count. A persistent
   `EINTR` past that bound or any other genuine write failure is a sticky ring fault (`wake_failed`): the ring's
   phase is release-transitioned to `closing` so the sole consumer still drains accepted items and settles, and the
   publishing call reports `wakeFailed` instead of success. Close and cancel are producer-serialized admission cuts:
   they release-transition `phase` from open to closing, claim the armed bit preserving the tail (kicking when it
   was armed, even when the ring is empty), and refuse later offers. The consumer releases the monotone phase from
   closing to closed after it observes an empty ring under closing.

   The endpoint shell checks its owner id before touching any slot or counter; a mismatch returns a typed
   `wrongOwner` refusal and never marks, retains, or drops the caller's borrowed payload. Each endpoint shell holds
   a native reference on the shared ring. The last shell finalizer runs at quiescence, drops every residual queued
   payload exactly once, closes the doorbell descriptor, and frees the slots and ring.

   The class registers a non-NULL, empty `foreach`, so a marking traversal of a shell never walks stored payloads;
   every payload is marked multi-threaded before it enters a slot. Shells are marked multi-threaded at creation.
   Class registration uses `pthread_once`, so this shim has no libuv dependency and no mutex in the ring.
   `np_spsc_try_offer` and `np_spsc_try_take` contain no lock or wait operation in any branch; both are fixed-step
   under exclusive producer/consumer ownership (an offer performs at most one publication exchange and one bounded
   doorbell kick of at most three write attempts; a take completes in at most two loop passes).

   Result representation follows the Lean compiler's ABI. An inductive whose every constructor is nullary crosses
   as an unboxed `uint8_t` tag in declaration order: SpscOffer 0 accepted, 1 full, 2 closed, 3 wrongOwner, 4
   wakeFailed; SpscCut 0 cut, 1 alreadyCut, 2 wrongOwner, 3 wakeFailed; SpscArm 0 armed, 1 drain, 2 closed, 3
   wrongOwner, 4 wakeFailed; SpscWakeDrain 0 noWake, 1 woke, 2 wrongOwner, 3 wakeFailed; ClosePhase 0 open, 1
   closing, 2 closed. Boxed inductives carry a payload constructor at tag 0 with one field and nullary constructors
   as `lean_box(tag)`: SpscAttach tag 0 attached with the endpoint, tags 1 alreadyAttached and 2 closed; SpscTake
   tag 0 item with the moved value, tags 1 empty, 2 closed, 3 wrongOwner. `new` and the attach operations return
   Lean IO-result envelopes; the operations on an existing object use BaseIO and return the raw value. No NULL
   Lean object is returned. */

#include <lean/lean.h>

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

#define SPSC_PHASE_OPEN    0u
#define SPSC_PHASE_CLOSING 1u
#define SPSC_PHASE_CLOSED  2u

#define SPSC_TAKE_ITEM       0u
#define SPSC_TAKE_EMPTY      1u
#define SPSC_TAKE_CLOSED     2u
#define SPSC_TAKE_WRONG_OWNER 3u

#define SPSC_OFFER_ACCEPTED    0u
#define SPSC_OFFER_FULL        1u
#define SPSC_OFFER_CLOSED      2u
#define SPSC_OFFER_WRONG_OWNER 3u
#define SPSC_OFFER_WAKE_FAILED 4u

#define SPSC_CUT_CUT           0u
#define SPSC_CUT_ALREADY       1u
#define SPSC_CUT_WRONG_OWNER   2u
#define SPSC_CUT_WAKE_FAILED   3u

#define SPSC_ARM_ARMED        0u
#define SPSC_ARM_DRAIN        1u
#define SPSC_ARM_CLOSED       2u
#define SPSC_ARM_WRONG_OWNER  3u
#define SPSC_ARM_WAKE_FAILED  4u

#define SPSC_WAKE_NO_WAKE     0u
#define SPSC_WAKE_WOKE        1u
#define SPSC_WAKE_WRONG_OWNER 2u
#define SPSC_WAKE_FAILED      3u

#define SPSC_ATTACHED         0u
#define SPSC_ALREADY_ATTACHED 1u
#define SPSC_ATTACH_CLOSED    2u

#define SPSC_ARM_BIT  ((uint64_t)1 << 63)
#define SPSC_TAIL_MASK (SPSC_ARM_BIT - 1u)
#define SPSC_MAX_CAPACITY ((uint64_t)1 << 62)

/* Fixed doorbell attempt bound: one initial call plus at most two EINTR retries, shared by kick and drain read. */
#define SPSC_DOORBELL_ATTEMPTS 3u

typedef struct spsc_ring {
  uint64_t capacity;
  uint64_t mask;
  lean_object **slots;
  _Atomic(uint64_t) refs;
  int wake_fd;
  _Atomic(uint64_t) cancelled;
  _Atomic(uint64_t) wake_failed;
  _Atomic(uint64_t) producer_attached;
  _Atomic(uint64_t) consumer_attached;
  _Alignas(64) _Atomic(uint64_t) phase;
  _Alignas(64) _Atomic(uint64_t) tail_armed;
  _Alignas(64) _Atomic(uint64_t) head;
} spsc_ring_t;

typedef struct spsc_shell {
  spsc_ring_t *ring;
  uint64_t owner;
} spsc_shell_t;

static lean_external_class *g_spsc_shell_class;
static pthread_once_t g_spsc_shell_once = PTHREAD_ONCE_INIT;

static void spsc_shell_finalize(void *data);
static void spsc_shell_foreach(void *data, b_lean_obj_arg fn);

static void init_spsc_shell_class(void) {
  g_spsc_shell_class = lean_register_external_class(spsc_shell_finalize, spsc_shell_foreach);
}

/* The shell keeps no Lean child reachable through its class: stored payloads are reached only through the slots,
   and every payload is marked multi-threaded before publication. */
static void spsc_shell_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static lean_object *spsc_user_error(const char *message) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(message)));
}

static lean_object *spsc_capacity_error(const char *requirement, uint64_t capacity) {
  char buf[128];
  snprintf(buf, sizeof(buf), "LaneHandoff.Spsc: capacity must be %s (got %llu)", requirement,
           (unsigned long long)capacity);
  return spsc_user_error(buf);
}

static void spsc_ring_destroy_at_quiescence(spsc_ring_t *ring) {
  if (ring->slots != NULL) {
    for (uint64_t i = 0; i < ring->capacity; i++) {
      lean_object *item = ring->slots[i];
      if (item != NULL) {
        ring->slots[i] = NULL;
        lean_dec(item);
      }
    }
    free(ring->slots);
  }
  if (ring->wake_fd >= 0) close(ring->wake_fd);
  free(ring);
}

static void spsc_shell_finalize(void *data) {
  spsc_shell_t *shell = (spsc_shell_t *)data;
  spsc_ring_t *ring = shell->ring;
  if (atomic_fetch_sub_explicit(&ring->refs, 1, memory_order_acq_rel) == 1)
    spsc_ring_destroy_at_quiescence(ring);
  free(shell);
}

/* A genuine wake failure leaves the ring faulted: the sticky flag is visible to every later operation, and the
   phase is release-transitioned to closing (only while open) so the sole consumer still drains accepted items and
   observes closed. Producer operations are serialized, so this is the only writer of the open->closing phase besides
   close/cancel. */
static void spsc_fail_wake(spsc_ring_t *ring) {
  atomic_store_explicit(&ring->wake_failed, 1, memory_order_release);
  uint64_t expected = SPSC_PHASE_OPEN;
  atomic_compare_exchange_strong_explicit(&ring->phase, &expected, SPSC_PHASE_CLOSING,
                                          memory_order_seq_cst, memory_order_seq_cst);
}

/* One nonblocking binary kick on the durable doorbell. EAGAIN means a kick is already pending; EINTR is retried
   for at most SPSC_DOORBELL_ATTEMPTS total attempts so the calling offer has a fixed bound. A persistent EINTR or
   any other failure marks the sticky fault and reports false so the caller never reports success with the wake
   obligation uninstalled. */
static bool spsc_kick(spsc_ring_t *ring) {
  uint64_t one = 1;
  for (unsigned attempt = 0; attempt < SPSC_DOORBELL_ATTEMPTS; attempt++) {
    ssize_t n = write(ring->wake_fd, &one, sizeof one);
    if (n == (ssize_t)sizeof one) return true;
    if (n < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN) return true;
    }
    break;
  }
  spsc_fail_wake(ring);
  return false;
}

/* Claim the armed bit from the packed word while preserving the current tail. Only the exchange/CAS that actually
   saw the armed bit issues the kick, so one arm edge owes at most one doorbell write. This is a producer-serialized
   slow-path helper for close/cancel, not a hot-path operation: the producer is the only writer of the tail and the
   consumer only sets the armed bit without moving the tail, so under SPSC ownership the CAS succeeds within at most
   two passes (a failure caused by a consumer arm leaves the bit set for the next pass), and the kick uses the fixed
   attempt bound. */
static void spsc_claim_armed_and_kick(spsc_ring_t *ring) {
  for (;;) {
    uint64_t current = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
    uint64_t unarmed = current & SPSC_TAIL_MASK;
    uint64_t expected = current;
    if (atomic_compare_exchange_strong_explicit(&ring->tail_armed, &expected, unarmed,
                                                memory_order_seq_cst, memory_order_acquire)) {
      if ((current & SPSC_ARM_BIT) != 0) (void)spsc_kick(ring);
      return;
    }
  }
}

/* Producer-serialized admission cut. Returns the unboxed SpscCut tag: 0 cut, 1 alreadyCut, 3 wakeFailed. */
static uint8_t spsc_cut(spsc_ring_t *ring, bool cancel) {
  uint64_t expected = SPSC_PHASE_OPEN;
  if (!atomic_compare_exchange_strong_explicit(&ring->phase, &expected, SPSC_PHASE_CLOSING,
                                               memory_order_seq_cst, memory_order_seq_cst))
    return SPSC_CUT_ALREADY;
  if (cancel) atomic_store_explicit(&ring->cancelled, 1, memory_order_release);
  spsc_claim_armed_and_kick(ring);
  if (atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0) return SPSC_CUT_WAKE_FAILED;
  return SPSC_CUT_CUT;
}

LEAN_EXPORT lean_object *np_spsc_new(uint64_t capacity) {
  if (capacity == 0)
    return spsc_user_error("LaneHandoff.Spsc: capacity must be positive (got 0)");
  if (capacity >= SPSC_MAX_CAPACITY)
    return spsc_capacity_error("less than 2^62", capacity);
  if ((capacity & (capacity - 1)) != 0)
    return spsc_capacity_error("a power of two", capacity);
  if (capacity > (uint64_t)(SIZE_MAX / sizeof(lean_object *)))
    return spsc_user_error("LaneHandoff.Spsc: the slot array could not be allocated");

  size_t ring_size = sizeof(spsc_ring_t);
  if (ring_size % 64u != 0) ring_size += 64u - (ring_size % 64u);
  spsc_ring_t *ring = (spsc_ring_t *)aligned_alloc(64, ring_size);
  if (ring == NULL)
    return spsc_user_error("LaneHandoff.Spsc: the ring could not be allocated");
  memset(ring, 0, sizeof(spsc_ring_t));

  lean_object **slots = (lean_object **)calloc((size_t)capacity, sizeof(lean_object *));
  if (slots == NULL) {
    free(ring);
    return spsc_user_error("LaneHandoff.Spsc: the slot array could not be allocated");
  }

  int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  if (fd < 0) {
    free(slots);
    free(ring);
    return spsc_user_error("LaneHandoff.Spsc: the wake doorbell could not be created");
  }

  ring->capacity = capacity;
  ring->mask = capacity - 1;
  ring->slots = slots;
  ring->wake_fd = fd;
  atomic_init(&ring->refs, 1);
  atomic_init(&ring->cancelled, 0);
  atomic_init(&ring->wake_failed, 0);
  atomic_init(&ring->producer_attached, 0);
  atomic_init(&ring->consumer_attached, 0);
  atomic_init(&ring->phase, SPSC_PHASE_OPEN);
  atomic_init(&ring->tail_armed, 0);
  atomic_init(&ring->head, 0);

  spsc_shell_t *shell = (spsc_shell_t *)calloc(1, sizeof(spsc_shell_t));
  if (shell == NULL) {
    close(fd);
    free(slots);
    free(ring);
    return spsc_user_error("LaneHandoff.Spsc: the ring could not be allocated");
  }
  shell->ring = ring;
  shell->owner = 0;
  pthread_once(&g_spsc_shell_once, init_spsc_shell_class);
  lean_object *o = lean_alloc_external(g_spsc_shell_class, shell);
  if (o == NULL) {
    free(shell);
    close(fd);
    free(slots);
    free(ring);
    return spsc_user_error("LaneHandoff.Spsc: the ring could not be allocated");
  }
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

static lean_object *spsc_attach(b_lean_obj_arg ring_arg, uint64_t owner, bool producer) {
  spsc_shell_t *ring_shell = (spsc_shell_t *)lean_get_external_data(ring_arg);
  spsc_ring_t *ring = ring_shell->ring;
  _Atomic(uint64_t) *attached = producer ? &ring->producer_attached : &ring->consumer_attached;

  for (;;) {
    if (atomic_load_explicit(&ring->phase, memory_order_seq_cst) != SPSC_PHASE_OPEN)
      return lean_io_result_mk_ok(lean_box(SPSC_ATTACH_CLOSED));
    uint64_t expected = 0;
    if (atomic_compare_exchange_strong_explicit(attached, &expected, 1, memory_order_acq_rel,
                                                memory_order_acquire))
      break;
    if (atomic_load_explicit(&ring->phase, memory_order_seq_cst) != SPSC_PHASE_OPEN)
      return lean_io_result_mk_ok(lean_box(SPSC_ATTACH_CLOSED));
    return lean_io_result_mk_ok(lean_box(SPSC_ALREADY_ATTACHED));
  }
  if (atomic_load_explicit(&ring->phase, memory_order_seq_cst) != SPSC_PHASE_OPEN) {
    atomic_store_explicit(attached, 0, memory_order_release);
    return lean_io_result_mk_ok(lean_box(SPSC_ATTACH_CLOSED));
  }

  spsc_shell_t *shell = (spsc_shell_t *)calloc(1, sizeof(spsc_shell_t));
  if (shell == NULL) {
    atomic_store_explicit(attached, 0, memory_order_release);
    return spsc_user_error("LaneHandoff.Spsc: the endpoint could not be allocated");
  }
  shell->ring = ring;
  shell->owner = owner;
  pthread_once(&g_spsc_shell_once, init_spsc_shell_class);
  lean_object *ep = lean_alloc_external(g_spsc_shell_class, shell);
  if (ep == NULL) {
    free(shell);
    atomic_store_explicit(attached, 0, memory_order_release);
    return spsc_user_error("LaneHandoff.Spsc: the endpoint could not be allocated");
  }
  atomic_fetch_add_explicit(&ring->refs, 1, memory_order_relaxed);
  lean_mark_mt(ep);
  lean_object *res = lean_alloc_ctor(SPSC_ATTACHED, 1, 0);
  lean_ctor_set(res, 0, ep);
  return lean_io_result_mk_ok(res);
}

LEAN_EXPORT lean_object *np_spsc_attach_producer(b_lean_obj_arg ring_arg, uint64_t owner) {
  return spsc_attach(ring_arg, owner, true);
}

LEAN_EXPORT lean_object *np_spsc_attach_consumer(b_lean_obj_arg ring_arg, uint64_t owner) {
  return spsc_attach(ring_arg, owner, false);
}

LEAN_EXPORT uint8_t np_spsc_phase(b_lean_obj_arg ring_arg) {
  spsc_ring_t *ring = ((spsc_shell_t *)lean_get_external_data(ring_arg))->ring;
  return (uint8_t)atomic_load_explicit(&ring->phase, memory_order_acquire);
}

LEAN_EXPORT uint64_t np_spsc_queued(b_lean_obj_arg ring_arg) {
  spsc_ring_t *ring = ((spsc_shell_t *)lean_get_external_data(ring_arg))->ring;
  uint64_t tail = atomic_load_explicit(&ring->tail_armed, memory_order_acquire) & SPSC_TAIL_MASK;
  uint64_t head = atomic_load_explicit(&ring->head, memory_order_acquire) & SPSC_TAIL_MASK;
  return (tail - head) & SPSC_TAIL_MASK;
}

LEAN_EXPORT uint8_t np_spsc_cancelled(b_lean_obj_arg ring_arg) {
  spsc_ring_t *ring = ((spsc_shell_t *)lean_get_external_data(ring_arg))->ring;
  return atomic_load_explicit(&ring->cancelled, memory_order_acquire) != 0 ? 1u : 0u;
}

LEAN_EXPORT uint8_t np_spsc_wake_failed(b_lean_obj_arg ring_arg) {
  spsc_ring_t *ring = ((spsc_shell_t *)lean_get_external_data(ring_arg))->ring;
  return atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0 ? 1u : 0u;
}

/* Borrowed offer: `item_arg` is a borrow. Success marks a non-scalar payload multi-threaded, retains it once, writes
   the slot, and release-exchanges the advanced tail into the packed word with the armed bit cleared; the old arm
   bit is the unique wake obligation. Every pre-publication refusal (full, closed, wrongOwner) leaves the borrow
   untouched. wakeFailed is post-publication only for the publication that itself fails its claimed doorbell kick:
   the payload was marked, retained once, stored, and published into the ring (the ring owns that reference) and the
   ring phase is set to closing; the caller must not retry that offer as refused. A later offer on an already-faulted
   ring returns wakeFailed before publication with the borrow untouched (no mark, retain, or drop). Returns the
   unboxed SpscOffer tag: 0 accepted, 1 full, 2 closed, 3 wrongOwner, 4 wakeFailed. No lock or wait in any branch;
   fixed steps under exclusive producer ownership, with one publication exchange and at most three doorbell write
   attempts. */
LEAN_EXPORT uint8_t np_spsc_try_offer(b_lean_obj_arg producer_arg, uint64_t owner,
                                      b_lean_obj_arg item_arg) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(producer_arg);
  if (owner != shell->owner) return SPSC_OFFER_WRONG_OWNER;
  spsc_ring_t *ring = shell->ring;
  if (atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0)
    return SPSC_OFFER_WAKE_FAILED;
  if (atomic_load_explicit(&ring->phase, memory_order_acquire) != SPSC_PHASE_OPEN)
    return SPSC_OFFER_CLOSED;

  uint64_t head = atomic_load_explicit(&ring->head, memory_order_acquire) & SPSC_TAIL_MASK;
  uint64_t word = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
  uint64_t tail = word & SPSC_TAIL_MASK;
  uint64_t occupancy = (tail - head) & SPSC_TAIL_MASK;
  if (occupancy == ring->capacity) return SPSC_OFFER_FULL;

  lean_object *item = (lean_object *)item_arg;
  if (!lean_is_scalar(item)) lean_mark_mt(item);
  lean_inc(item);
  ring->slots[tail & ring->mask] = item;
  uint64_t next = (tail + 1) & SPSC_TAIL_MASK;
  uint64_t old = atomic_exchange_explicit(&ring->tail_armed, next, memory_order_acq_rel);
  if ((old & SPSC_ARM_BIT) != 0) {
    if (!spsc_kick(ring)) return SPSC_OFFER_WAKE_FAILED;
  }
  return SPSC_OFFER_ACCEPTED;
}

LEAN_EXPORT uint8_t np_spsc_close(b_lean_obj_arg producer_arg, uint64_t owner) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(producer_arg);
  if (owner != shell->owner) return SPSC_CUT_WRONG_OWNER;
  spsc_ring_t *ring = shell->ring;
  if (atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0)
    return SPSC_CUT_WAKE_FAILED;
  return spsc_cut(ring, false);
}

LEAN_EXPORT uint8_t np_spsc_cancel(b_lean_obj_arg producer_arg, uint64_t owner) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(producer_arg);
  if (owner != shell->owner) return SPSC_CUT_WRONG_OWNER;
  spsc_ring_t *ring = shell->ring;
  if (atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0)
    return SPSC_CUT_WAKE_FAILED;
  return spsc_cut(ring, true);
}

/* Move the next ready slot's owned reference out with no extra increment or decrement. The slot is cleared before
   the head release store, and the consumer releases the phase to closed once it observes closing with an empty
   ring. Boxed SpscTake: tag 0 item with value, tags 1 empty, 2 closed, 3 wrongOwner. Under exclusive consumer
   ownership the loop makes at most two passes: it repeats only when the producer moved the tail between the two
   tail loads, and the next pass sees a nonempty ring and takes an item (the bounded capacity keeps the tail from
   lapping the fixed head). No lock or wait in any branch. */
LEAN_EXPORT lean_object *np_spsc_try_take(b_lean_obj_arg consumer_arg, uint64_t owner) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(consumer_arg);
  if (owner != shell->owner) return lean_box(SPSC_TAKE_WRONG_OWNER);
  spsc_ring_t *ring = shell->ring;
  for (;;) {
    uint64_t head = atomic_load_explicit(&ring->head, memory_order_relaxed) & SPSC_TAIL_MASK;
    uint64_t word = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
    if ((word & SPSC_TAIL_MASK) != head) {
      lean_object *item = ring->slots[head & ring->mask];
      ring->slots[head & ring->mask] = NULL;
      atomic_store_explicit(&ring->head, (head + 1) & SPSC_TAIL_MASK, memory_order_release);
      lean_object *res = lean_alloc_ctor(SPSC_TAKE_ITEM, 1, 0);
      lean_ctor_set(res, 0, item);
      return res;
    }
    uint64_t phase = atomic_load_explicit(&ring->phase, memory_order_seq_cst);
    uint64_t word2 = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
    if ((word2 & SPSC_TAIL_MASK) != head) continue;
    if (phase == SPSC_PHASE_OPEN) return lean_box(SPSC_TAKE_EMPTY);
    if (phase == SPSC_PHASE_CLOSING) {
      uint64_t expected = SPSC_PHASE_CLOSING;
      atomic_compare_exchange_strong_explicit(&ring->phase, &expected, SPSC_PHASE_CLOSED,
                                              memory_order_seq_cst, memory_order_seq_cst);
    }
    return lean_box(SPSC_TAKE_CLOSED);
  }
}

/* Arm the sole consumer. The CAS reserves exactly `(head, unarmed) -> (head, armed)`; a moved tail or a failed CAS
   loops back to the drain answer, and a successful arm rechecks the tail and the phase before reporting `.armed`, so
   a publication or admission cut racing the CAS returns `.drain` or `.closed` instead of a lost wake. Unboxed
   SpscArm: 0 armed, 1 drain, 2 closed, 3 wrongOwner, 4 wakeFailed. */
LEAN_EXPORT uint8_t np_spsc_arm(b_lean_obj_arg consumer_arg, uint64_t owner) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(consumer_arg);
  if (owner != shell->owner) return SPSC_ARM_WRONG_OWNER;
  spsc_ring_t *ring = shell->ring;
  if (atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0)
    return SPSC_ARM_WAKE_FAILED;
  for (;;) {
    uint64_t head = atomic_load_explicit(&ring->head, memory_order_relaxed) & SPSC_TAIL_MASK;
    uint64_t word = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
    if ((word & SPSC_TAIL_MASK) != head) return SPSC_ARM_DRAIN;
    uint64_t phase = atomic_load_explicit(&ring->phase, memory_order_seq_cst);
    word = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
    if ((word & SPSC_TAIL_MASK) != head) return SPSC_ARM_DRAIN;
    if (phase != SPSC_PHASE_OPEN) {
      if (phase == SPSC_PHASE_CLOSING) {
        uint64_t expected = SPSC_PHASE_CLOSING;
        atomic_compare_exchange_strong_explicit(&ring->phase, &expected, SPSC_PHASE_CLOSED,
                                                memory_order_seq_cst, memory_order_seq_cst);
      }
      return SPSC_ARM_CLOSED;
    }
    if ((word & SPSC_ARM_BIT) != 0) return SPSC_ARM_ARMED;

    uint64_t expected = word;
    uint64_t desired = word | SPSC_ARM_BIT;
    if (!atomic_compare_exchange_strong_explicit(&ring->tail_armed, &expected, desired,
                                                 memory_order_seq_cst, memory_order_seq_cst))
      continue;
    uint64_t after = atomic_load_explicit(&ring->tail_armed, memory_order_acquire);
    if ((after & SPSC_TAIL_MASK) != head) return SPSC_ARM_DRAIN;
    uint64_t phase2 = atomic_load_explicit(&ring->phase, memory_order_seq_cst);
    if (phase2 != SPSC_PHASE_OPEN) {
      if (phase2 == SPSC_PHASE_CLOSING) {
        uint64_t exp = SPSC_PHASE_CLOSING;
        atomic_compare_exchange_strong_explicit(&ring->phase, &exp, SPSC_PHASE_CLOSED,
                                                memory_order_seq_cst, memory_order_seq_cst);
      }
      return SPSC_ARM_CLOSED;
    }
    return SPSC_ARM_ARMED;
  }
}

/* Drain the durable doorbell nonblockingly. EINTR is retried within the same fixed attempt bound as the kick; a
   persistent EINTR or any other read failure sets the sticky fault and reports .wakeFailed. A pending kick is
   consumed and reported .woke even when the ring is faulted; otherwise a sticky fault reports .wakeFailed and no
   pending kick reports .noWake. Unboxed SpscWakeDrain: 0 noWake, 1 woke, 2 wrongOwner, 3 wakeFailed. */
LEAN_EXPORT uint8_t np_spsc_try_drain_wake(b_lean_obj_arg consumer_arg, uint64_t owner) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(consumer_arg);
  if (owner != shell->owner) return SPSC_WAKE_WRONG_OWNER;
  spsc_ring_t *ring = shell->ring;
  bool no_pending = false;
  for (unsigned attempt = 0; attempt < SPSC_DOORBELL_ATTEMPTS; attempt++) {
    uint64_t value = 0;
    ssize_t n = read(ring->wake_fd, &value, sizeof value);
    if (n == (ssize_t)sizeof value) return SPSC_WAKE_WOKE;
    if (n < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN) {
        no_pending = true;
        break;
      }
    }
    spsc_fail_wake(ring);
    return SPSC_WAKE_FAILED;
  }
  if (!no_pending) {
    spsc_fail_wake(ring);
    return SPSC_WAKE_FAILED;
  }
  if (atomic_load_explicit(&ring->wake_failed, memory_order_acquire) != 0) return SPSC_WAKE_FAILED;
  return SPSC_WAKE_NO_WAKE;
}

#ifdef NATIVE_SYNC_TEST

LEAN_EXPORT uint64_t np_spsc_test_capacity(b_lean_obj_arg ring_arg) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(ring_arg);
  spsc_ring_t *ring = shell != NULL ? shell->ring : NULL;
  return ring != NULL ? ring->capacity : 0;
}

LEAN_EXPORT uint64_t np_spsc_test_head(b_lean_obj_arg ring_arg) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(ring_arg);
  spsc_ring_t *ring = shell != NULL ? shell->ring : NULL;
  if (ring == NULL) return 0;
  return atomic_load_explicit(&ring->head, memory_order_acquire) & SPSC_TAIL_MASK;
}

LEAN_EXPORT uint64_t np_spsc_test_tail(b_lean_obj_arg ring_arg) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(ring_arg);
  spsc_ring_t *ring = shell != NULL ? shell->ring : NULL;
  if (ring == NULL) return 0;
  return atomic_load_explicit(&ring->tail_armed, memory_order_acquire) & SPSC_TAIL_MASK;
}

LEAN_EXPORT uint64_t np_spsc_test_armed(b_lean_obj_arg ring_arg) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(ring_arg);
  spsc_ring_t *ring = shell != NULL ? shell->ring : NULL;
  if (ring == NULL) return 0;
  return (atomic_load_explicit(&ring->tail_armed, memory_order_acquire) & SPSC_ARM_BIT) != 0
    ? 1u : 0u;
}

LEAN_EXPORT lean_object *np_spsc_test_slot_at(b_lean_obj_arg ring_arg,
                                              uint64_t logical_index) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(ring_arg);
  spsc_ring_t *ring = shell != NULL ? shell->ring : NULL;
  if (ring == NULL || ring->slots == NULL) return NULL;
  uint64_t head = atomic_load_explicit(&ring->head, memory_order_acquire) & SPSC_TAIL_MASK;
  uint64_t tail = atomic_load_explicit(&ring->tail_armed, memory_order_acquire) & SPSC_TAIL_MASK;
  uint64_t queued = (tail - head) & SPSC_TAIL_MASK;
  if (logical_index >= queued) return NULL;
  return ring->slots[(head + logical_index) & ring->mask];
}

LEAN_EXPORT uint64_t np_spsc_test_ep_owner(b_lean_obj_arg ep_arg) {
  spsc_shell_t *shell = (spsc_shell_t *)lean_get_external_data(ep_arg);
  return shell != NULL ? shell->owner : 0;
}

#endif /* NATIVE_SYNC_TEST */
