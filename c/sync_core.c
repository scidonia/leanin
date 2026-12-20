/* The native Task.Sync channel and semaphore cores.

   The channel's queue, closed bit, tombstone and parked-waiter lists live in native memory, behind
   Lean external objects. A Lean `Channel` holds one `ChanCore` shell; a Lean `Semaphore` (and a
   one-permit `Mutex`) holds one `SemCore` shell; Lean waiter steps hold `WaitNode` shells. All state
   transitions of a core happen under its one `pthread_mutex_t`; a node's phase is an atomic word
   serialized by its owner core's lock.

   A semaphore's permit count is a `uint64_t` fast word plus cold base-2^32 limbs holding everything
   above 2^64, so a permit count keeps the full width of the Lean `Nat` it came from: no narrowing on
   `new`, and increment/decrement carry across the fast word and the limbs. Allocation failure in `new`
   is a typed `IO.Error`; a later limb-growth failure is loud (`lean_internal_panic`).

   Ownership and publication:

   * A borrowed channel payload is marked multi-threaded and retained exactly once only when the send
     actually enqueues it; a refusal leaves the borrow untouched. A receive moves the ring's owned
     reference out to its caller.
   * A parked waiter is an intrusive node holding one owned reference to its immutable Lean `Waiter`
     descriptor. `attach_node` marks and stores that descriptor under the core lock only while the node
     is still `PREPARING`; otherwise it drops the handed reference once, outside the lock. Detaching a
     parked node moves the descriptor into the caller-local wake chain and clears the node field under
     the lock; the Lean `List Waiter` batch is built only after the unlock. Cancelling a parked node
     unlinks it and returns the descriptor in `Option`; cancelling a preparing node only marks it so a
     later attach or park refuses.
   * A linked node holds one counted reference to its own Lean shell (`lean_inc` on link, `lean_dec`
     outside the lock on unlink), so the shell cannot finalize while linked.
   * Every class registers a non-null empty `foreach` and every shell is marked multi-threaded at
     creation. The classes are registered with `pthread_once`, so this file needs no libuv.
   * `new` reports allocation failure as a typed `IO.Error`. A later ring-growth allocation failure is
     loud (`lean_internal_panic`) and never drops a payload silently.
   * `destroy` is idempotent: the first caller drains the ring, links and waiters once (for a semaphore,
     its waiter list and permit storage) and leaves a tombstone; the shell finalizer runs the same drain
     at quiescence and then frees the core.

   Test-only read-only probes are compiled only with `-DNATIVE_SYNC_TEST`; the production archive has
   no probe symbols. */

#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#define SYNC_NODE_PREPARING 0u
#define SYNC_NODE_PARKED    1u
#define SYNC_NODE_TAKEN     2u
#define SYNC_NODE_CANCELLED 3u
#define SYNC_NODE_DONE      4u

#define SYNC_LIST_SENDERS   1u
#define SYNC_LIST_RECEIVERS 2u
#define SYNC_LIST_WAITERS   3u

typedef struct sync_node sync_node_t;

typedef struct sync_waiter_list {
  sync_node_t *head;
  sync_node_t *tail;
  uint64_t len;
  uint8_t kind;
} sync_waiter_list_t;

struct sync_node {
  _Atomic(uint32_t) state;
  sync_node_t *prev;
  sync_node_t *next;
  sync_waiter_list_t *list;
  uint8_t list_kind;
  _Atomic(pthread_mutex_t *) owner_lock;
  uint64_t seq;
  /* The owned immutable Lean `Waiter` descriptor while attached to this node. */
  lean_object *waiter;
  /* Temporary carrier of the moved descriptor between detach and batch construction. */
  lean_object *detached_waiter;
  /* Non-owning pointer to this node's external shell; the link state owns one counted reference. */
  lean_object *shell;
};

/* A base-2^32 little-endian magnitude above the fast word: the full permit count is
   `fast + 2^64 * sum(limbs[i] * 2^(32*i))`, normalized so the top limb is non-zero when `len > 0`. */
typedef struct sync_sem {
  pthread_mutex_t lock;
  _Atomic(uint32_t) destroyed;
  uint64_t fast;
  uint32_t *limbs;
  size_t len;
  size_t cap;
  sync_waiter_list_t waiters;
} sync_sem_t;

typedef struct sync_chan {
  pthread_mutex_t lock;
  _Atomic(uint32_t) closed;
  _Atomic(uint32_t) destroyed;
  lean_object **ring;
  uint64_t head;
  uint64_t tail;
  uint64_t size;
  uint64_t ring_cap;
  uint64_t cap_low;
  uint8_t cap_unbounded;
  sync_waiter_list_t senders;
  sync_waiter_list_t receivers;
} sync_chan_t;

static lean_external_class *g_sync_chan_class = NULL;
static lean_external_class *g_sync_sem_class = NULL;
static lean_external_class *g_sync_node_class = NULL;
static pthread_once_t g_sync_classes_once = PTHREAD_ONCE_INIT;
static _Atomic(uint64_t) g_sync_node_seq = 0;

#ifdef NATIVE_SYNC_TEST
static _Atomic(uint64_t) g_test_chan_finalizers = 0;
static _Atomic(uint64_t) g_test_sem_finalizers = 0;
static _Atomic(uint64_t) g_test_node_finalizers = 0;
#endif

static void sync_chan_finalize(void *data);
static void sync_chan_foreach(void *data, b_lean_obj_arg fn);
static void sync_sem_finalize(void *data);
static void sync_sem_foreach(void *data, b_lean_obj_arg fn);
static void sync_sem_teardown(sync_sem_t *sem);
static void sync_node_finalize(void *data);
static void sync_node_foreach(void *data, b_lean_obj_arg fn);

static void init_sync_classes(void) {
  g_sync_chan_class = lean_register_external_class(sync_chan_finalize, sync_chan_foreach);
  g_sync_sem_class = lean_register_external_class(sync_sem_finalize, sync_sem_foreach);
  g_sync_node_class = lean_register_external_class(sync_node_finalize, sync_node_foreach);
}

/* The shells keep no Lean child reachable through their class: the ring and node waiters are reached
   only through the operations below, which mark each payload and descriptor before taking ownership. */
static void sync_chan_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void sync_sem_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void sync_node_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static lean_object *sync_io_error(const char *msg) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

static void sync_mark_mt(lean_object *o) {
  if (!lean_is_scalar(o)) lean_mark_mt(o);
}

static void sync_list_push_locked(sync_waiter_list_t *list, sync_node_t *node) {
  node->list = list;
  node->list_kind = list->kind;
  node->prev = list->tail;
  node->next = NULL;
  if (list->tail != NULL)
    list->tail->next = node;
  else
    list->head = node;
  list->tail = node;
  list->len++;
}

static void sync_list_unlink_locked(sync_node_t *node) {
  sync_waiter_list_t *list = node->list;
  if (list == NULL) return;
  if (node->prev != NULL)
    node->prev->next = node->next;
  else
    list->head = node->next;
  if (node->next != NULL)
    node->next->prev = node->prev;
  else
    list->tail = node->prev;
  if (list->len > 0) list->len--;
  node->prev = NULL;
  node->next = NULL;
  node->list = NULL;
  node->list_kind = 0;
}

/* Unlink every node of a list under the caller's lock, transitioning each to `new_state` and moving
   its owned descriptor into `detached_waiter`. The returned chain is in list order. */
static sync_node_t *sync_list_detach_locked(sync_waiter_list_t *list, uint32_t new_state) {
  sync_node_t *node = list->head;
  sync_node_t *head = NULL;
  sync_node_t *tail = NULL;
  list->head = NULL;
  list->tail = NULL;
  list->len = 0;
  while (node != NULL) {
    sync_node_t *next = node->next;
    node->prev = NULL;
    node->next = NULL;
    node->list = NULL;
    node->list_kind = 0;
    atomic_store_explicit(&node->owner_lock, NULL, memory_order_release);
    atomic_store_explicit(&node->state, new_state, memory_order_release);
    node->detached_waiter = node->waiter;
    node->waiter = NULL;
    if (tail != NULL)
      tail->next = node;
    else
      head = node;
    tail = node;
    node = next;
  }
  return head;
}

/* Build a Lean `List Waiter` from a detached chain outside the core lock. Nil is `lean_box(0)`; a
   cons is tag 1 with head then tail. Each node's link reference to its shell is released here. */
static lean_object *sync_nodes_to_waiter_list(sync_node_t *chain) {
  lean_object *list = lean_box(0);
  while (chain != NULL) {
    sync_node_t *next = chain->next;
    lean_object *waiter = chain->detached_waiter;
    lean_object *shell = chain->shell;
    chain->detached_waiter = NULL;
    if (waiter != NULL) {
      lean_object *cons = lean_alloc_ctor(1, 2, 0);
      lean_ctor_set(cons, 0, waiter);
      lean_ctor_set(cons, 1, list);
      list = cons;
    }
    if (shell != NULL) lean_dec(shell);
    chain = next;
  }
  return list;
}

/* Drop the residual descriptors and link references of a detached chain outside the lock. */
static void sync_nodes_drop_waiters(sync_node_t *chain) {
  while (chain != NULL) {
    sync_node_t *next = chain->next;
    lean_object *waiter = chain->detached_waiter;
    lean_object *shell = chain->shell;
    chain->detached_waiter = NULL;
    if (waiter != NULL) lean_dec(waiter);
    if (shell != NULL) lean_dec(shell);
    chain = next;
  }
}

/* Grow the physical ring by doubling up to the logical bound, preserving FIFO order. Runs under the
   core lock. A failure is fatal and loud; the caller has already marked and retained its payload before
   enqueue, and panicking here never silently drops that reference. */
static void sync_chan_grow_locked(sync_chan_t *chan) {
  uint64_t needed = chan->size + 1;
  if (needed == 0) lean_internal_panic("Sync.Channel: channel size overflow");
  uint64_t new_cap;
  if (chan->ring_cap > UINT64_MAX / 2)
    new_cap = needed;
  else
    new_cap = chan->ring_cap * 2;
  if (new_cap < needed) new_cap = needed;
  if (!chan->cap_unbounded && new_cap > chan->cap_low) new_cap = chan->cap_low;
  if (new_cap < needed) new_cap = needed;
  if (new_cap <= chan->ring_cap)
    lean_internal_panic("Sync.Channel: ring capacity cannot grow");
  if (new_cap > (uint64_t)(SIZE_MAX / sizeof(lean_object *)))
    lean_internal_panic("Sync.Channel: ring capacity exceeds addressable memory");
  lean_object **next = (lean_object **)calloc((size_t)new_cap, sizeof(lean_object *));
  if (next == NULL) lean_internal_panic("Sync.Channel: cannot grow the ring");
  if (chan->ring != NULL && chan->ring_cap > 0) {
    for (uint64_t i = 0; i < chan->size; i++)
      next[i] = chan->ring[(chan->head + i) % chan->ring_cap];
    free(chan->ring);
  }
  chan->ring = next;
  chan->ring_cap = new_cap;
  chan->head = 0;
  chan->tail = chan->size % new_cap;
}

static void sync_chan_push_locked(sync_chan_t *chan, lean_object *value) {
  if (chan->size == chan->ring_cap) sync_chan_grow_locked(chan);
  chan->ring[chan->tail] = value;
  chan->tail = (chan->tail + 1 == chan->ring_cap) ? 0 : chan->tail + 1;
  chan->size++;
}

static lean_object *sync_chan_pop_locked(sync_chan_t *chan) {
  lean_object *value = chan->ring[chan->head];
  chan->ring[chan->head] = NULL;
  chan->head = (chan->head + 1 == chan->ring_cap) ? 0 : chan->head + 1;
  chan->size--;
  return value;
}

static bool sync_chan_closed(const sync_chan_t *chan) {
  return atomic_load_explicit(&chan->closed, memory_order_acquire) != 0 ||
         atomic_load_explicit(&chan->destroyed, memory_order_acquire) != 0;
}

static bool sync_chan_full(const sync_chan_t *chan) {
  return !chan->cap_unbounded && chan->size >= chan->cap_low;
}

/* The idempotent teardown shared by `destroy` and the shell finalizer. The lock-protected part
   detaches the ring and both waiter lists; all Lean decrements happen after the unlock. */
static void sync_chan_teardown(sync_chan_t *chan) {
  pthread_mutex_lock(&chan->lock);
  if (atomic_load_explicit(&chan->destroyed, memory_order_acquire) != 0) {
    pthread_mutex_unlock(&chan->lock);
    return;
  }
  atomic_store_explicit(&chan->closed, 1, memory_order_release);
  atomic_store_explicit(&chan->destroyed, 1, memory_order_release);
  lean_object **ring = chan->ring;
  uint64_t ring_cap = chan->ring_cap;
  uint64_t head = chan->head;
  uint64_t count = chan->size;
  chan->ring = NULL;
  chan->ring_cap = 0;
  chan->head = 0;
  chan->tail = 0;
  chan->size = 0;
  sync_node_t *senders = sync_list_detach_locked(&chan->senders, SYNC_NODE_DONE);
  sync_node_t *receivers = sync_list_detach_locked(&chan->receivers, SYNC_NODE_DONE);
  pthread_mutex_unlock(&chan->lock);
  if (ring != NULL) {
    if (ring_cap > 0) {
      for (uint64_t i = 0; i < count; i++) {
        lean_object *value = ring[(head + i) % ring_cap];
        if (value != NULL) lean_dec(value);
      }
    }
    free(ring);
  }
  sync_nodes_drop_waiters(senders);
  sync_nodes_drop_waiters(receivers);
}

static void sync_chan_finalize(void *data) {
  sync_chan_t *chan = (sync_chan_t *)data;
  sync_chan_teardown(chan);
  pthread_mutex_destroy(&chan->lock);
  free(chan);
#ifdef NATIVE_SYNC_TEST
  atomic_fetch_add_explicit(&g_test_chan_finalizers, 1, memory_order_relaxed);
#endif
}

/* The idempotent teardown shared by `destroy` and the shell finalizer. The lock-protected part detaches
   the waiter list and takes the permit storage; all decrements and the free happen after the unlock. */
static void sync_sem_teardown(sync_sem_t *sem) {
  pthread_mutex_lock(&sem->lock);
  if (atomic_load_explicit(&sem->destroyed, memory_order_acquire) != 0) {
    pthread_mutex_unlock(&sem->lock);
    return;
  }
  atomic_store_explicit(&sem->destroyed, 1, memory_order_release);
  sync_node_t *waiters = sync_list_detach_locked(&sem->waiters, SYNC_NODE_DONE);
  uint32_t *limbs = sem->limbs;
  sem->limbs = NULL;
  sem->len = 0;
  sem->cap = 0;
  sem->fast = 0;
  pthread_mutex_unlock(&sem->lock);
  if (limbs != NULL) free(limbs);
  sync_nodes_drop_waiters(waiters);
}

static void sync_sem_finalize(void *data) {
  sync_sem_t *sem = (sync_sem_t *)data;
  sync_sem_teardown(sem);
  pthread_mutex_destroy(&sem->lock);
  free(sem);
#ifdef NATIVE_SYNC_TEST
  atomic_fetch_add_explicit(&g_test_sem_finalizers, 1, memory_order_relaxed);
#endif
}

static void sync_node_finalize(void *data) {
  sync_node_t *node = (sync_node_t *)data;
  lean_object *waiter = node->waiter;
  lean_object *detached = node->detached_waiter;
  node->waiter = NULL;
  node->detached_waiter = NULL;
  if (waiter != NULL) lean_dec(waiter);
  if (detached != NULL) lean_dec(detached);
  free(node);
#ifdef NATIVE_SYNC_TEST
  atomic_fetch_add_explicit(&g_test_node_finalizers, 1, memory_order_relaxed);
#endif
}

/* ---------------------------------------------------------------------------------------------------
   Construction, destroy and node shells
   --------------------------------------------------------------------------------------------------- */

LEAN_EXPORT lean_object *np_sync_chan_new(lean_obj_arg capacity_nat) {
  if (lean_nat_eq(capacity_nat, lean_box(0))) {
    lean_dec(capacity_nat);
    return sync_io_error(
      "Sync.Channel.new: capacity 0 leaves no room for a value, so a sender could never be served; "
      "a rendezvous needs a different shape than a buffer");
  }
  lean_object *max_nat = lean_uint64_to_nat(UINT64_MAX);
  bool unbounded = lean_nat_lt(max_nat, capacity_nat);
  lean_dec(max_nat);
  uint64_t cap_low = 0;
  if (!unbounded) cap_low = lean_uint64_of_nat(capacity_nat);
  lean_dec(capacity_nat);
  if (!unbounded && cap_low == 0) {
    return sync_io_error(
      "Sync.Channel.new: capacity 0 leaves no room for a value, so a sender could never be served; "
      "a rendezvous needs a different shape than a buffer");
  }
  sync_chan_t *chan = (sync_chan_t *)calloc(1, sizeof(sync_chan_t));
  if (chan == NULL)
    return sync_io_error("Sync.Channel: the channel core could not be allocated");
  if (pthread_mutex_init(&chan->lock, NULL) != 0) {
    free(chan);
    return sync_io_error("Sync.Channel: the channel mutex could not be initialized");
  }
  uint64_t initial = unbounded ? 8 : (cap_low < 8 ? cap_low : 8);
  if (initial == 0) initial = 1;
  if (initial > (uint64_t)(SIZE_MAX / sizeof(lean_object *))) {
    pthread_mutex_destroy(&chan->lock);
    free(chan);
    return sync_io_error("Sync.Channel: the channel ring could not be allocated");
  }
  lean_object **ring = (lean_object **)calloc((size_t)initial, sizeof(lean_object *));
  if (ring == NULL) {
    pthread_mutex_destroy(&chan->lock);
    free(chan);
    return sync_io_error("Sync.Channel: the channel ring could not be allocated");
  }
  chan->ring = ring;
  chan->ring_cap = initial;
  chan->cap_low = unbounded ? 0 : cap_low;
  chan->cap_unbounded = unbounded ? 1 : 0;
  chan->senders.kind = SYNC_LIST_SENDERS;
  chan->receivers.kind = SYNC_LIST_RECEIVERS;
  atomic_init(&chan->closed, 0);
  atomic_init(&chan->destroyed, 0);
  pthread_once(&g_sync_classes_once, init_sync_classes);
  lean_object *shell = lean_alloc_external(g_sync_chan_class, chan);
  if (shell == NULL) {
    free(ring);
    pthread_mutex_destroy(&chan->lock);
    free(chan);
    return sync_io_error("Sync.Channel: the external channel object could not be allocated");
  }
  lean_mark_mt(shell);
  return lean_io_result_mk_ok(shell);
}

LEAN_EXPORT lean_object *np_sync_chan_destroy(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  sync_chan_teardown(chan);
  return lean_box(0);
}

LEAN_EXPORT lean_object *np_sync_node_new(void) {
  pthread_once(&g_sync_classes_once, init_sync_classes);
  sync_node_t *node = (sync_node_t *)calloc(1, sizeof(sync_node_t));
  if (node == NULL)
    return sync_io_error("Sync.WaitNode: the node could not be allocated");
  atomic_init(&node->state, SYNC_NODE_PREPARING);
  atomic_init(&node->owner_lock, NULL);
  node->seq = atomic_fetch_add_explicit(&g_sync_node_seq, 1, memory_order_relaxed);
  lean_object *shell = lean_alloc_external(g_sync_node_class, node);
  if (shell == NULL) {
    free(node);
    return sync_io_error("Sync.WaitNode: the external node object could not be allocated");
  }
  node->shell = shell;
  lean_mark_mt(shell);
  return lean_io_result_mk_ok(shell);
}

LEAN_EXPORT lean_object *np_sync_node_destroy(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  pthread_mutex_t *lock = atomic_load_explicit(&node->owner_lock, memory_order_acquire);
  if (lock != NULL) pthread_mutex_lock(lock);
  uint32_t state = atomic_load_explicit(&node->state, memory_order_acquire);
  lean_object *waiter = NULL;
  lean_object *shell_ref = NULL;
  if (state == SYNC_NODE_PREPARING || state == SYNC_NODE_CANCELLED) {
    atomic_store_explicit(&node->state, SYNC_NODE_DONE, memory_order_release);
    waiter = node->waiter;
    node->waiter = NULL;
  } else if (state == SYNC_NODE_PARKED) {
    sync_list_unlink_locked(node);
    atomic_store_explicit(&node->state, SYNC_NODE_DONE, memory_order_release);
    waiter = node->waiter;
    node->waiter = NULL;
    shell_ref = node->shell;
  }
  /* TAKEN and DONE are terminal observations: the detached batch or earlier destroy owns the waiter. */
  atomic_store_explicit(&node->owner_lock, NULL, memory_order_release);
  if (lock != NULL) pthread_mutex_unlock(lock);
  if (waiter != NULL) lean_dec(waiter);
  if (shell_ref != NULL) lean_dec(shell_ref);
  return lean_box(0);
}

/* ---------------------------------------------------------------------------------------------------
   Fast one-call operations
   --------------------------------------------------------------------------------------------------- */

LEAN_EXPORT lean_object *np_sync_chan_try_send(b_lean_obj_arg chan_arg, b_lean_obj_arg value_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  lean_object *value = (lean_object *)value_arg;
  pthread_mutex_lock(&chan->lock);
  if (sync_chan_closed(chan)) {
    pthread_mutex_unlock(&chan->lock);
    return lean_box(0); /* ChanSendFast.closed */
  }
  if (sync_chan_full(chan)) {
    pthread_mutex_unlock(&chan->lock);
    return lean_box(2); /* ChanSendFast.full */
  }
  sync_mark_mt(value);
  lean_inc(value);
  sync_chan_push_locked(chan, value);
  sync_node_t *detached = sync_list_detach_locked(&chan->receivers, SYNC_NODE_TAKEN);
  pthread_mutex_unlock(&chan->lock);
  lean_object *wakees = sync_nodes_to_waiter_list(detached);
  if (wakees == lean_box(0)) return lean_box(1); /* sentNoWake */
  lean_object *result = lean_alloc_ctor(3, 1, 0); /* sentWake wakees */
  lean_ctor_set(result, 0, wakees);
  return result;
}

LEAN_EXPORT lean_object *np_sync_chan_try_recv(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  pthread_mutex_lock(&chan->lock);
  if (chan->size > 0) {
    lean_object *value = sync_chan_pop_locked(chan);
    sync_node_t *detached = sync_list_detach_locked(&chan->senders, SYNC_NODE_TAKEN);
    pthread_mutex_unlock(&chan->lock);
    lean_object *wakees = sync_nodes_to_waiter_list(detached);
    lean_object *result;
    if (wakees == lean_box(0)) {
      result = lean_alloc_ctor(0, 1, 0); /* valueNoWake value */
      lean_ctor_set(result, 0, value);
    } else {
      result = lean_alloc_ctor(1, 2, 0); /* valueWake value wakees */
      lean_ctor_set(result, 0, value);
      lean_ctor_set(result, 1, wakees);
    }
    return result;
  }
  bool closed = sync_chan_closed(chan);
  pthread_mutex_unlock(&chan->lock);
  return lean_box(closed ? 3 : 2); /* closed / empty */
}

LEAN_EXPORT lean_object *np_sync_chan_close(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  pthread_mutex_lock(&chan->lock);
  if (sync_chan_closed(chan)) {
    pthread_mutex_unlock(&chan->lock);
    return lean_box(0);
  }
  atomic_store_explicit(&chan->closed, 1, memory_order_release);
  sync_node_t *senders = sync_list_detach_locked(&chan->senders, SYNC_NODE_TAKEN);
  sync_node_t *receivers = sync_list_detach_locked(&chan->receivers, SYNC_NODE_TAKEN);
  sync_node_t *chain = senders;
  if (senders != NULL) {
    sync_node_t *tail = senders;
    while (tail->next != NULL) tail = tail->next;
    tail->next = receivers;
  } else {
    chain = receivers;
  }
  pthread_mutex_unlock(&chan->lock);
  return sync_nodes_to_waiter_list(chain);
}

/* ---------------------------------------------------------------------------------------------------
   Slow cancellation/park path: the caller holds the core lock across its locked calls
   --------------------------------------------------------------------------------------------------- */

LEAN_EXPORT lean_object *np_sync_chan_lock(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  if (pthread_mutex_lock(&chan->lock) != 0)
    lean_internal_panic("Sync.Channel: mutex lock failed");
  return lean_box(0);
}

LEAN_EXPORT lean_object *np_sync_chan_unlock(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  if (pthread_mutex_unlock(&chan->lock) != 0)
    lean_internal_panic("Sync.Channel: mutex unlock failed");
  return lean_box(0);
}

LEAN_EXPORT uint8_t np_sync_chan_send_ready_locked(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  if (sync_chan_closed(chan)) return 1;
  if (sync_chan_full(chan)) return 0;
  return 2;
}

LEAN_EXPORT uint8_t np_sync_chan_recv_ready_locked(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  if (chan->size > 0) return 2;
  if (sync_chan_closed(chan)) return 1;
  return 0;
}

LEAN_EXPORT uint8_t np_sync_chan_park_send_locked(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  if (atomic_load_explicit(&chan->destroyed, memory_order_acquire) != 0) return 1;
  if (atomic_load_explicit(&node->state, memory_order_acquire) != SYNC_NODE_PREPARING) return 1;
  if (atomic_load_explicit(&chan->closed, memory_order_acquire) != 0) return 2;
  sync_list_push_locked(&chan->senders, node);
  atomic_store_explicit(&node->owner_lock, &chan->lock, memory_order_release);
  lean_inc(node->shell);
  atomic_store_explicit(&node->state, SYNC_NODE_PARKED, memory_order_release);
  return 0;
}

LEAN_EXPORT uint8_t np_sync_chan_park_recv_locked(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  if (atomic_load_explicit(&chan->destroyed, memory_order_acquire) != 0) return 1;
  if (atomic_load_explicit(&node->state, memory_order_acquire) != SYNC_NODE_PREPARING) return 1;
  if (atomic_load_explicit(&chan->closed, memory_order_acquire) != 0) return 2;
  sync_list_push_locked(&chan->receivers, node);
  atomic_store_explicit(&node->owner_lock, &chan->lock, memory_order_release);
  lean_inc(node->shell);
  atomic_store_explicit(&node->state, SYNC_NODE_PARKED, memory_order_release);
  return 0;
}

/* Consume the owned `waiter` descriptor on every branch: store it under the lock only while the node
   is still `PREPARING`, otherwise drop it once after the unlock and report `0`. */
LEAN_EXPORT uint8_t np_sync_chan_attach_node(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg,
                                             lean_object *waiter) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  pthread_mutex_lock(&chan->lock);
  uint32_t state = atomic_load_explicit(&node->state, memory_order_acquire);
  if (state == SYNC_NODE_PREPARING && node->waiter == NULL) {
    sync_mark_mt(waiter);
    node->waiter = waiter;
    atomic_store_explicit(&node->owner_lock, &chan->lock, memory_order_release);
    pthread_mutex_unlock(&chan->lock);
    return 1;
  }
  pthread_mutex_unlock(&chan->lock);
  lean_dec(waiter);
  return 0;
}

/* Option Waiter: none is `lean_box(0)`; some is tag 1 with the moved descriptor. PREPARING becomes
   CANCELLED with no transfer; PARKED unlinks once and transfers its descriptor; TAKEN/DONE no-op. */
LEAN_EXPORT lean_object *np_sync_chan_cancel_node(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  pthread_mutex_lock(&chan->lock);
  uint32_t state = atomic_load_explicit(&node->state, memory_order_acquire);
  lean_object *waiter_out = NULL;
  lean_object *shell_ref = NULL;
  if (state == SYNC_NODE_PREPARING) {
    atomic_store_explicit(&node->state, SYNC_NODE_CANCELLED, memory_order_release);
  } else if (state == SYNC_NODE_PARKED) {
    sync_list_unlink_locked(node);
    atomic_store_explicit(&node->owner_lock, NULL, memory_order_release);
    atomic_store_explicit(&node->state, SYNC_NODE_CANCELLED, memory_order_release);
    waiter_out = node->waiter;
    node->waiter = NULL;
    shell_ref = node->shell;
  }
  pthread_mutex_unlock(&chan->lock);
  lean_object *result = lean_box(0);
  if (waiter_out != NULL) {
    result = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(result, 0, waiter_out);
  }
  if (shell_ref != NULL) lean_dec(shell_ref);
  return result;
}

/* ---------------------------------------------------------------------------------------------------
   Native semaphore core (also the core of a one-permit `Mutex`)
   --------------------------------------------------------------------------------------------------- */

static bool sync_sem_permits_zero_locked(const sync_sem_t *sem) {
  return sem->fast == 0 && sem->len == 0;
}

static void sync_sem_limbs_ensure_locked(sync_sem_t *sem) {
  if (sem->len < sem->cap) return;
  if (sem->cap > SIZE_MAX / 2)
    lean_internal_panic("Sync.Semaphore: permit count storage capacity overflow");
  size_t new_cap = sem->cap == 0 ? 4 : sem->cap * 2;
  if (new_cap > SIZE_MAX / sizeof(uint32_t))
    lean_internal_panic("Sync.Semaphore: permit count storage capacity overflow");
  uint32_t *next = (uint32_t *)realloc(sem->limbs, new_cap * sizeof(uint32_t));
  if (next == NULL)
    lean_internal_panic("Sync.Semaphore: cannot grow permit count storage");
  sem->limbs = next;
  sem->cap = new_cap;
}

/* Add one to the cold magnitude: base-2^32 carry propagation, with the carry out appending a limb. */
static void sync_sem_cold_inc_locked(sync_sem_t *sem) {
  size_t i = 0;
  uint64_t carry = 1;
  while (carry != 0 && i < sem->len) {
    uint64_t v = (uint64_t)sem->limbs[i] + carry;
    sem->limbs[i] = (uint32_t)v;
    carry = v >> 32;
    i++;
  }
  if (carry != 0) {
    sync_sem_limbs_ensure_locked(sem);
    sem->limbs[sem->len++] = (uint32_t)carry;
  }
}

/* Subtract one from a non-zero cold magnitude: base-2^32 borrow propagation, then normalize. */
static void sync_sem_cold_dec_locked(sync_sem_t *sem) {
  uint64_t borrow = 1;
  size_t i = 0;
  while (borrow != 0 && i < sem->len) {
    uint64_t v = (uint64_t)sem->limbs[i];
    if (v >= borrow) {
      sem->limbs[i] = (uint32_t)(v - borrow);
      borrow = 0;
    } else {
      sem->limbs[i] = (uint32_t)(((uint64_t)1 << 32) + v - borrow);
      borrow = 1;
    }
    i++;
  }
  while (sem->len > 0 && sem->limbs[sem->len - 1] == 0) sem->len--;
}

/* Permit count + 1, carrying out of the fast word into the cold limbs when the fast word wraps. */
static void sync_sem_permits_inc_locked(sync_sem_t *sem) {
  if (sem->fast != UINT64_MAX) {
    sem->fast++;
    return;
  }
  sem->fast = 0;
  sync_sem_cold_inc_locked(sem);
}

/* Permit count - 1, borrowing from the cold limbs when the fast word is zero. Precondition: non-zero. */
static void sync_sem_permits_dec_locked(sync_sem_t *sem) {
  if (sem->fast != 0) {
    sem->fast--;
    return;
  }
  sync_sem_cold_dec_locked(sem);
  sem->fast = UINT64_MAX;
}

/* Convert the Lean `Nat` permit count to the fast word plus cold base-2^32 limbs, without narrowing.
   Consumes `n` on every branch. Returns false when the limb storage cannot be allocated. */
static bool sync_sem_permits_from_nat(lean_obj_arg n, uint64_t *fast_out, uint32_t **limbs_out,
                                      size_t *len_out, size_t *cap_out) {
  lean_object *mask32 = lean_uint64_to_nat(UINT32_MAX);
  lean_object *cur = n;
  uint64_t fast = 0;
  uint32_t *limbs = NULL;
  size_t len = 0;
  size_t cap = 0;
  size_t index = 0;
  bool ok = true;
  while (ok && !lean_nat_eq(cur, lean_box(0))) {
    lean_object *limb_nat = lean_nat_land(cur, mask32);
    uint64_t limb64 = lean_uint64_of_nat(limb_nat);
    lean_dec(limb_nat);
    uint32_t limb = (uint32_t)limb64;
    if (index == 0) {
      fast |= (uint64_t)limb;
    } else if (index == 1) {
      fast |= (uint64_t)limb << 32;
    } else {
      if (len == cap) {
        if (cap > SIZE_MAX / 2) {
          ok = false;
          break;
        }
        size_t new_cap = cap == 0 ? 4 : cap * 2;
        if (new_cap > SIZE_MAX / sizeof(uint32_t)) {
          ok = false;
          break;
        }
        uint32_t *next = (uint32_t *)realloc(limbs, new_cap * sizeof(uint32_t));
        if (next == NULL) {
          ok = false;
          break;
        }
        limbs = next;
        cap = new_cap;
      }
      limbs[len++] = limb;
    }
    index++;
    lean_object *shifted = lean_nat_shiftr(cur, lean_uint64_to_nat(32));
    lean_dec(cur);
    cur = shifted;
  }
  lean_dec(cur);
  lean_dec(mask32);
  if (!ok) {
    free(limbs);
    return false;
  }
  while (len > 0 && limbs[len - 1] == 0) len--;
  *fast_out = fast;
  *limbs_out = limbs;
  *len_out = len;
  *cap_out = cap;
  return true;
}

LEAN_EXPORT lean_object *np_sync_sem_new(lean_obj_arg permits_nat) {
  uint64_t fast = 0;
  uint32_t *limbs = NULL;
  size_t len = 0;
  size_t cap = 0;
  if (!sync_sem_permits_from_nat(permits_nat, &fast, &limbs, &len, &cap))
    return sync_io_error("Sync.Semaphore: the permit count storage could not be allocated");
  sync_sem_t *sem = (sync_sem_t *)calloc(1, sizeof(sync_sem_t));
  if (sem == NULL) {
    free(limbs);
    return sync_io_error("Sync.Semaphore: the semaphore core could not be allocated");
  }
  if (pthread_mutex_init(&sem->lock, NULL) != 0) {
    free(limbs);
    free(sem);
    return sync_io_error("Sync.Semaphore: the semaphore mutex could not be initialized");
  }
  sem->fast = fast;
  sem->limbs = limbs;
  sem->len = len;
  sem->cap = cap;
  sem->waiters.kind = SYNC_LIST_WAITERS;
  atomic_init(&sem->destroyed, 0);
  pthread_once(&g_sync_classes_once, init_sync_classes);
  lean_object *shell = lean_alloc_external(g_sync_sem_class, sem);
  if (shell == NULL) {
    free(limbs);
    pthread_mutex_destroy(&sem->lock);
    free(sem);
    return sync_io_error("Sync.Semaphore: the external semaphore object could not be allocated");
  }
  lean_mark_mt(shell);
  return lean_io_result_mk_ok(shell);
}

LEAN_EXPORT lean_object *np_sync_sem_destroy(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  sync_sem_teardown(sem);
  return lean_box(0);
}

/* One native try-acquire under the core lock: 1 acquired, 0 none/destroyed. */
LEAN_EXPORT uint8_t np_sync_sem_try_acquire(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  pthread_mutex_lock(&sem->lock);
  if (atomic_load_explicit(&sem->destroyed, memory_order_acquire) != 0 ||
      sync_sem_permits_zero_locked(sem)) {
    pthread_mutex_unlock(&sem->lock);
    return 0;
  }
  sync_sem_permits_dec_locked(sem);
  pthread_mutex_unlock(&sem->lock);
  return 1;
}

/* Return a permit and detach the whole waiter list into this call's own batch; the list is built only
   after the unlock, and every detached node shell is released there too. */
LEAN_EXPORT lean_object *np_sync_sem_release(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  pthread_mutex_lock(&sem->lock);
  if (atomic_load_explicit(&sem->destroyed, memory_order_acquire) != 0) {
    pthread_mutex_unlock(&sem->lock);
    return lean_box(0);
  }
  sync_sem_permits_inc_locked(sem);
  sync_node_t *detached = sync_list_detach_locked(&sem->waiters, SYNC_NODE_TAKEN);
  pthread_mutex_unlock(&sem->lock);
  return sync_nodes_to_waiter_list(detached);
}

/* Slow cancellation/park path: the caller holds the core lock across its locked calls. */

LEAN_EXPORT lean_object *np_sync_sem_lock(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  if (pthread_mutex_lock(&sem->lock) != 0)
    lean_internal_panic("Sync.Semaphore: mutex lock failed");
  return lean_box(0);
}

LEAN_EXPORT lean_object *np_sync_sem_unlock(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  if (pthread_mutex_unlock(&sem->lock) != 0)
    lean_internal_panic("Sync.Semaphore: mutex unlock failed");
  return lean_box(0);
}

LEAN_EXPORT uint8_t np_sync_sem_try_acquire_locked(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  if (atomic_load_explicit(&sem->destroyed, memory_order_acquire) != 0 ||
      sync_sem_permits_zero_locked(sem))
    return 0;
  sync_sem_permits_dec_locked(sem);
  return 1;
}

/* Under the caller's core lock: refuse a cancelled/destroyed node, serve a permit when one is available
   (2, count -1), otherwise link the node as PARKED (0). */
LEAN_EXPORT uint8_t np_sync_sem_park_locked(b_lean_obj_arg sem_arg, b_lean_obj_arg node_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  if (atomic_load_explicit(&sem->destroyed, memory_order_acquire) != 0) return 1;
  if (atomic_load_explicit(&node->state, memory_order_acquire) != SYNC_NODE_PREPARING) return 1;
  if (!sync_sem_permits_zero_locked(sem)) {
    sync_sem_permits_dec_locked(sem);
    return 2;
  }
  sync_list_push_locked(&sem->waiters, node);
  atomic_store_explicit(&node->owner_lock, &sem->lock, memory_order_release);
  lean_inc(node->shell);
  atomic_store_explicit(&node->state, SYNC_NODE_PARKED, memory_order_release);
  return 0;
}

/* Consume the owned `waiter` descriptor on every branch: store it under the lock only while the core is
   live and the node is still `PREPARING`; otherwise drop it once after the unlock and report `0`. */
LEAN_EXPORT uint8_t np_sync_sem_attach_node(b_lean_obj_arg sem_arg, b_lean_obj_arg node_arg,
                                            lean_object *waiter) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  pthread_mutex_lock(&sem->lock);
  uint32_t state = atomic_load_explicit(&node->state, memory_order_acquire);
  if (atomic_load_explicit(&sem->destroyed, memory_order_acquire) == 0 &&
      state == SYNC_NODE_PREPARING && node->waiter == NULL) {
    sync_mark_mt(waiter);
    node->waiter = waiter;
    atomic_store_explicit(&node->owner_lock, &sem->lock, memory_order_release);
    pthread_mutex_unlock(&sem->lock);
    return 1;
  }
  pthread_mutex_unlock(&sem->lock);
  lean_dec(waiter);
  return 0;
}

/* Option Waiter: none is `lean_box(0)`; some is tag 1 with the moved descriptor. PREPARING becomes
   CANCELLED with no transfer; PARKED unlinks once and transfers its descriptor; TAKEN/DONE no-op. */
LEAN_EXPORT lean_object *np_sync_sem_cancel_node(b_lean_obj_arg sem_arg, b_lean_obj_arg node_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  pthread_mutex_lock(&sem->lock);
  uint32_t state = atomic_load_explicit(&node->state, memory_order_acquire);
  lean_object *waiter_out = NULL;
  lean_object *shell_ref = NULL;
  if (state == SYNC_NODE_PREPARING) {
    atomic_store_explicit(&node->state, SYNC_NODE_CANCELLED, memory_order_release);
  } else if (state == SYNC_NODE_PARKED) {
    sync_list_unlink_locked(node);
    atomic_store_explicit(&node->owner_lock, NULL, memory_order_release);
    atomic_store_explicit(&node->state, SYNC_NODE_CANCELLED, memory_order_release);
    waiter_out = node->waiter;
    node->waiter = NULL;
    shell_ref = node->shell;
  }
  pthread_mutex_unlock(&sem->lock);
  lean_object *result = lean_box(0);
  if (waiter_out != NULL) {
    result = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(result, 0, waiter_out);
  }
  if (shell_ref != NULL) lean_dec(shell_ref);
  return result;
}

/* ---------------------------------------------------------------------------------------------------
   Test-only read-only probes (`-DNATIVE_SYNC_TEST` only; absent from the production archive)
   --------------------------------------------------------------------------------------------------- */

#ifdef NATIVE_SYNC_TEST

LEAN_EXPORT uint64_t np_sync_test_is_mt(b_lean_obj_arg o) {
  return lean_is_mt(o) ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_chan_class_ready(void) {
  pthread_once(&g_sync_classes_once, init_sync_classes);
  return g_sync_chan_class != NULL ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_node_class_ready(void) {
  pthread_once(&g_sync_classes_once, init_sync_classes);
  return g_sync_node_class != NULL ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_sem_class_ready(void) {
  pthread_once(&g_sync_classes_once, init_sync_classes);
  return g_sync_sem_class != NULL ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_sem_finalizers(void) {
  return atomic_load_explicit(&g_test_sem_finalizers, memory_order_relaxed);
}

LEAN_EXPORT uint64_t np_sync_test_sem_destroyed(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  return atomic_load_explicit(&sem->destroyed, memory_order_acquire) ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_sem_waiters(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  return sem->waiters.len;
}

LEAN_EXPORT uint64_t np_sync_test_sem_permits_low(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  return sem->fast;
}

LEAN_EXPORT uint64_t np_sync_test_sem_permits_zero(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  return sync_sem_permits_zero_locked(sem) ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_sem_permits_limbs(b_lean_obj_arg sem_arg) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  return (uint64_t)sem->len;
}

LEAN_EXPORT uint64_t np_sync_test_sem_permits_limb(b_lean_obj_arg sem_arg, uint64_t index) {
  sync_sem_t *sem = (sync_sem_t *)lean_get_external_data(sem_arg);
  if (index >= (uint64_t)sem->len) return 0;
  return (uint64_t)sem->limbs[index];
}

LEAN_EXPORT uint64_t np_sync_test_chan_finalizers(void) {
  return atomic_load_explicit(&g_test_chan_finalizers, memory_order_relaxed);
}

LEAN_EXPORT uint64_t np_sync_test_node_finalizers(void) {
  return atomic_load_explicit(&g_test_node_finalizers, memory_order_relaxed);
}

LEAN_EXPORT uint64_t np_sync_test_chan_cap_low(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->cap_low;
}

LEAN_EXPORT uint64_t np_sync_test_chan_cap_unbounded(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->cap_unbounded ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_chan_ring_cap(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->ring_cap;
}

LEAN_EXPORT uint64_t np_sync_test_chan_size(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->size;
}

LEAN_EXPORT uint64_t np_sync_test_chan_head(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->head;
}

LEAN_EXPORT uint64_t np_sync_test_chan_tail(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->tail;
}

LEAN_EXPORT uint64_t np_sync_test_chan_closed(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return atomic_load_explicit(&chan->closed, memory_order_acquire) ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_chan_destroyed(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return atomic_load_explicit(&chan->destroyed, memory_order_acquire) ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_chan_senders(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->senders.len;
}

LEAN_EXPORT uint64_t np_sync_test_chan_receivers(b_lean_obj_arg chan_arg) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  return chan->receivers.len;
}

LEAN_EXPORT uint64_t np_sync_test_node_state(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  return (uint64_t)atomic_load_explicit(&node->state, memory_order_acquire);
}

LEAN_EXPORT uint64_t np_sync_test_node_has_waiter(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  return node->waiter != NULL ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_node_list_kind(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  return (uint64_t)node->list_kind;
}

LEAN_EXPORT uint64_t np_sync_test_node_linked(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  return node->list != NULL ? 1 : 0;
}

LEAN_EXPORT uint64_t np_sync_test_node_seq(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  return node->seq;
}

/* Borrowed ring payload at logical head-to-tail position `index`, or NULL when out of range. */
LEAN_EXPORT lean_object *np_sync_test_chan_buffer_at(b_lean_obj_arg chan_arg, uint64_t index) {
  sync_chan_t *chan = (sync_chan_t *)lean_get_external_data(chan_arg);
  if (chan->ring == NULL || chan->ring_cap == 0 || index >= chan->size) return NULL;
  return chan->ring[(chan->head + index) % chan->ring_cap];
}

/* Borrowed stored waiter descriptor on a node, or NULL when none is attached. */
LEAN_EXPORT lean_object *np_sync_test_node_waiter(b_lean_obj_arg node_arg) {
  sync_node_t *node = (sync_node_t *)lean_get_external_data(node_arg);
  return node->waiter;
}

#endif /* NATIVE_SYNC_TEST */
