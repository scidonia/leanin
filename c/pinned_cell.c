/* The private pinned lane's native cell.

   A worker's pinned deliveries are not kept in a Lean container: the queue lives in this file, and Lean holds
   only the external object whose finalizer releases it. Because the cell is an external object with a non-empty
   class but an empty `foreach`, a marking traversal that reaches the cell does not walk the payloads it queues.
   That is why every payload is marked `lean_mark_mt` before C takes the reference: the reference may later be
   released by a thread the producer never ran on (the owner's take, the explicit destroy on owner exit, or the
   external finalizer for a carrier that never reached owner teardown).

   Three lists, one mutex:

   * the **owner queue** has no lock at all. Only the worker that owns the cell appends to it and takes from it,
     so the owner's pinned re-enqueue and its owner-queue take are lock-free;
   * the **foreign inbound queue** is the cross-thread submission path. Its admission check, append, depth
     accounting and readiness release-store are one critical section of `lock`, and so are the take that detaches
     it and the teardown that empties it. A producer that is refused consumes its owned reference exactly once and
     leaves the payload unmarked and unqueued;
   * the **foreign backlog** is an owner-only list. A take that finds the readiness word set acquires `lock`,
     detaches the whole inbound list into the backlog in O(1), clears readiness in the same section and releases
     the lock, then pops one backlog node without the mutex. The backlog is plain owner state, touched only by the
     owning worker's take and by teardown after quiescence; `depth` includes it.

   The readiness word is a native atomic beside the queues: a foreign append publishes it under `lock` after the
   append, and a take clears it under `lock` when it detaches the inbound list. An owner take therefore reads one
   atomic and acquires `lock` only when a foreign submission is actually pending; later takes pop the backlog with
   no lock at all.

   Memory ordering: a producer's unlock synchronizes with the owner's later lock acquisition, so everything the
   producer stored before unlocking (including the `lean_mark_mt` marking, the append and the depth increment) is
   visible to the owner after the detach; the release store of `ready` and the owner's acquire load order the
   refill with the clear under `lock`, so a push either lands before the detach and is moved into the backlog, or
   lands after it and sets `ready` for the next take. `depth` and `taken` are relaxed diagnostic atomics; no
   `lean_dec` or finalizer runs under `lock`.

   The shell finalizer is the fallback for a carrier that never reaches owner teardown (a throwing start hook, an
   unstarted or stopped worker, a work item that throws out of the owner loop). It runs the same lock-protected,
   idempotent destroy as the owner exit: the first destroy releases the queued payloads and leaves a tombstone,
   and a later shell finalizer frees the mutex and the struct without releasing anything twice.

   **One source, two builds.** The default build is the production cell, exported under `np_pinned_cell_*`, with
   no instrumentation: it registers its own external class and its finalizer does nothing but release and free.
   The benchmark build (`-DPINNED_CELL_BENCH_ONLY`) compiles the same implementation again under
   `np_pinned_bench_cell_*`, registers its own class for that copy, samples each accepted push's `lean_is_mt`
   state between the mark and the append that transfers the reference, and adds the `np_pinned_probe_*` helpers.
   No production object names a probe or a bench cell symbol, so the production archive carries no benchmark
   entry point and the benchmark's executable is the only link that pulls the bench object. */

#include <lean/lean.h>

#include <uv.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

/* One queued reference. The item is owned by the cell from the append until a take, a destroy or the finalizer
   releases it exactly once. */
typedef struct pinned_node {
  lean_object *item;
  struct pinned_node *next;
} pinned_node;

typedef struct {
  /* The submission mutex: foreign append, inbound foreign detach, admission and teardown. The owner queue and
     the owner-only backlog never take it. */
  uv_mutex_t lock;
  /* Owner-only FIFO. Touched only by the worker that owns the cell. */
  pinned_node *owner_head;
  pinned_node *owner_tail;
  /* Foreign inbound FIFO, guarded by `lock`. */
  pinned_node *foreign_head;
  pinned_node *foreign_tail;
  /* Owner-only foreign backlog: the inbound list detached by the owner's take and drained one node per take with
     no mutex. Plain state, touched only by the owning worker's take and by teardown after quiescence. */
  pinned_node *foreign_backlog_head;
  pinned_node *foreign_backlog_tail;
  /* Release-published after a foreign append, acquire-read by a take that wants to know whether it must lock, and
     cleared under `lock` when the inbound list is detached. These three are real atomic objects rather than plain
     words: the owner path and a foreign producer touch `depth` concurrently, and a take reads `ready` without the
     mutex. */
  _Atomic(uint64_t) ready;
  /* Diagnostic counters read without the payload reader: queued depth and takes so far. */
  _Atomic(uint64_t) depth;
  _Atomic(uint64_t) taken;
  /* Owner-only alternation between the pinned lane and ordinary work, as the Lean take path expects. */
  uint64_t prefer;
  /* Admission is closed by `close`; the tombstone is set by `destroy`. `closed` is guarded by `lock`; the
     tombstone is atomic because the owner's lock-free take and push read it without that mutex. */
  uint64_t closed;
  _Atomic(uint64_t) destroyed;
} pinned_cell_t;

#ifdef PINNED_CELL_BENCH_ONLY
/* The owner-lock probe's attempt counter. It is incremented at the cell's own submission-mutex acquisition
   point, before the block, so the holder can observe an attempted acquisition even while the owner thread is
   waiting on it. The production copy has no such counter. */
static _Atomic(uint64_t) g_probe_lock_attempts;
#define PINNED_CELL_LOCK_COUNT() \
  atomic_fetch_add_explicit(&g_probe_lock_attempts, 1, memory_order_relaxed)
#else
#define PINNED_CELL_LOCK_COUNT() ((void)0)
#endif

/* Take the submission mutex, counting the acquisition in the bench copy at this exact point. The probe's own
   holder uses `uv_mutex_lock` directly, so holding the mutex is not itself counted as a tested attempt. */
static void pinned_cell_lock(pinned_cell_t *cell) {
  PINNED_CELL_LOCK_COUNT();
  uv_mutex_lock(&cell->lock);
}

/* The two builds export the same entry points under different names, so one executable can link both without a
   collision and a production executable never resolves a bench symbol. */
#ifdef PINNED_CELL_BENCH_ONLY
#define NP_CELL_NAME_(name) np_pinned_bench_cell_##name
#else
#define NP_CELL_NAME_(name) np_pinned_cell_##name
#endif
#define NP_CELL(name) NP_CELL_NAME_(name)

/* Append a node. A failed allocation is a native out-of-memory state that no Lean caller can recover from
   here, so it fails loudly instead of dropping the reference silently. */
static void pinned_node_push(pinned_node **head, pinned_node **tail, lean_object *item) {
  pinned_node *node = (pinned_node *)malloc(sizeof(pinned_node));
  if (node == NULL) lean_internal_panic("PinnedCell: cannot allocate a queue node");
  node->item = item;
  node->next = NULL;
  if (*tail == NULL) {
    *head = node;
    *tail = node;
  } else {
    (*tail)->next = node;
    *tail = node;
  }
}

static lean_object *pinned_node_pop(pinned_node **head, pinned_node **tail) {
  pinned_node *node = *head;
  if (node == NULL) return NULL;
  *head = node->next;
  if (*head == NULL) *tail = NULL;
  lean_object *item = node->item;
  free(node);
  return item;
}

/* Detach the owner queue, the inbound foreign queue and the owner-only backlog under the caller's lock and
   return their heads. Releasing the items happens after the unlock, so no `lean_dec` runs inside the critical
   section. */
static void pinned_cell_detach_locked(pinned_cell_t *cell, pinned_node **owner, pinned_node **foreign,
                                      pinned_node **backlog) {
  *owner = cell->owner_head;
  *foreign = cell->foreign_head;
  *backlog = cell->foreign_backlog_head;
  cell->owner_head = NULL;
  cell->owner_tail = NULL;
  cell->foreign_head = NULL;
  cell->foreign_tail = NULL;
  cell->foreign_backlog_head = NULL;
  cell->foreign_backlog_tail = NULL;
  atomic_store_explicit(&cell->ready, 0, memory_order_relaxed);
  atomic_store_explicit(&cell->depth, 0, memory_order_relaxed);
}

static void pinned_cell_release_list(pinned_node *node) {
  while (node != NULL) {
    pinned_node *next = node->next;
    lean_dec(node->item);
    free(node);
    node = next;
  }
}

static void pinned_cell_teardown(pinned_cell_t *cell) {
  pinned_cell_lock(cell);
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    uv_mutex_unlock(&cell->lock);
    return;
  }
  atomic_store_explicit(&cell->destroyed, 1, memory_order_release);
  cell->closed = 1;
  pinned_node *owner = NULL;
  pinned_node *foreign = NULL;
  pinned_node *backlog = NULL;
  pinned_cell_detach_locked(cell, &owner, &foreign, &backlog);
  uv_mutex_unlock(&cell->lock);
  pinned_cell_release_list(owner);
  pinned_cell_release_list(foreign);
  pinned_cell_release_list(backlog);
}

static lean_external_class *g_pinned_cell_class;
static uv_once_t g_pinned_cell_once = UV_ONCE_INIT;

#ifdef PINNED_CELL_BENCH_ONLY
/* The bench copy's shell-finalizer count. The bench build's cell class is the one the benchmark's own
   `BenchCell`s belong to, so an increment in the finalizer below counts exactly those shells. The production
   build compiles neither the counter nor a reader for it. */
static _Atomic(uint64_t) g_probe_cell_finalizers;
#endif

static void pinned_cell_finalize(void *data);
static void pinned_cell_foreach(void *data, b_lean_obj_arg fn);

static void init_pinned_cell_class(void) {
  g_pinned_cell_class = lean_register_external_class(pinned_cell_finalize, pinned_cell_foreach);
}

/* The last Lean value naming the cell is gone, so no borrow can be live and no thread can be inside an
   operation. Release whatever the owner never drained and the struct itself. */
static void pinned_cell_finalize(void *data) {
  pinned_cell_t *cell = (pinned_cell_t *)data;
  pinned_cell_teardown(cell);
  uv_mutex_destroy(&cell->lock);
  free(cell);
#ifdef PINNED_CELL_BENCH_ONLY
  atomic_fetch_add_explicit(&g_probe_cell_finalizers, 1, memory_order_relaxed);
#endif
}

/* The cell keeps no Lean child reachable through its class: the queued payloads are reached only through the
   cell's own operations, which mark each one before taking ownership. An empty traversal is therefore what
   keeps marking the shell from walking the queue. */
static void pinned_cell_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

#ifdef PINNED_CELL_BENCH_ONLY
/* The benchmark's sample schedule: the MT bit of the payload immediately after the `lean_mark_mt` call that sets
   it and before the append that hands the reference to the cell. The reader in the probe section below is what
   the marking and lifecycle records print; production never compiles this sample. */
static _Atomic(uint64_t) g_probe_push_mt_sample;

static void pinned_cell_sample_push_mt(lean_object *item) {
  atomic_store_explicit(&g_probe_push_mt_sample, lean_is_mt(item) ? 1 : 0, memory_order_relaxed);
}

#define NP_CELL_SAMPLE_PUSH(item) pinned_cell_sample_push_mt(item)
#else
#define NP_CELL_SAMPLE_PUSH(item) ((void)0)
#endif

static lean_object *pinned_cell_alloc(void) {
  pinned_cell_t *cell = (pinned_cell_t *)calloc(1, sizeof(pinned_cell_t));
  if (cell == NULL) return NULL;
  atomic_init(&cell->ready, 0);
  atomic_init(&cell->depth, 0);
  atomic_init(&cell->taken, 0);
  atomic_init(&cell->destroyed, 0);
  if (uv_mutex_init(&cell->lock) != 0) {
    free(cell);
    return NULL;
  }
  return lean_alloc_external(g_pinned_cell_class, cell);
}

LEAN_EXPORT lean_object *NP_CELL(new)(void) {
  uv_once(&g_pinned_cell_once, init_pinned_cell_class);
  lean_object *o = pinned_cell_alloc();
  if (o == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "Runtime.PinnedCell: the cell could not be allocated")));
  /* The shell is handed to other carriers, so its own count is adjusted from more than one thread. */
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* The owner's private append: no mutex, and the payload is marked on the owner's own thread immediately before
   it is queued. Published as `BaseIO`, so the caller receives the raw `Unit` object. */
LEAN_EXPORT lean_object *NP_CELL(push_owner)(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  /* Refused by drop on a tombstone, matching `try_push_foreign`'s refusal: `destroy` ends the cell's
     serving lifetime and leaves a tombstone that makes every later take return none, and it releases every
     queued reference once, so an item appended now could never be served. Consume the item's owned
     reference exactly once and append nothing: no marking, no bench sample, no queue, counter or readiness
     mutation. A late push onto a tombstone is the race the destroy contract defines, not a swallowed error. */
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    lean_dec(item);
    return lean_box(0);
  }
  lean_mark_mt(item);
  NP_CELL_SAMPLE_PUSH(item);
  pinned_node_push(&cell->owner_head, &cell->owner_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  return lean_box(0);
}

/* The foreign admission sequence, exactly in this order: take `lock`, read admission, refuse with one
   decrement and no marking, or mark the payload under the lock, append it, publish readiness and unlock. */
LEAN_EXPORT uint64_t NP_CELL(try_push_foreign)(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_cell_lock(cell);
  if (cell->closed || atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    uv_mutex_unlock(&cell->lock);
    lean_dec(item);
    return 0;
  }
  lean_mark_mt(item);
  NP_CELL_SAMPLE_PUSH(item);
  pinned_node_push(&cell->foreign_head, &cell->foreign_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  atomic_store_explicit(&cell->ready, 1, memory_order_release);
  uv_mutex_unlock(&cell->lock);
  return 1;
}

/* A close-path settlement: the caller has already decided the item is accepted (the stop section holds the
   registration arbitration), so this appends under the same `lock` and publishes readiness, without consulting
   admission. */
LEAN_EXPORT lean_object *NP_CELL(push_after_close)(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_cell_lock(cell);
  /* Refused by drop on a tombstone, in `try_push_foreign`'s refusal order: unlock first, then consume the
     item's owned reference exactly once, appending and mutating nothing. The arbitration's acceptance
     presumes a live cell whose owner's drain will serve the settlement; `destroy` ends that drain and
     leaves a tombstone the lane can never serve from again, so the premise is void and the drop is the
     disposition the destroy contract defines. */
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    uv_mutex_unlock(&cell->lock);
    lean_dec(item);
    return lean_box(0);
  }
  lean_mark_mt(item);
  pinned_node_push(&cell->foreign_head, &cell->foreign_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  atomic_store_explicit(&cell->ready, 1, memory_order_release);
  uv_mutex_unlock(&cell->lock);
  return lean_box(0);
}

/* The owner take: the owner FIFO first with no lock, then the owner-only foreign backlog with no lock, then one
   readiness read. `lock` is taken only when an inbound foreign submission is published: the whole inbound list
   is detached into the backlog in O(1), the readiness word is cleared in the same section, and one backlog node
   is popped after the unlock. One item per call; detach changes neither `depth` nor `taken`. */
LEAN_EXPORT lean_object *NP_CELL(take)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  lean_object *item;
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) return lean_box(0);
  item = pinned_node_pop(&cell->owner_head, &cell->owner_tail);
  if (item == NULL)
    item = pinned_node_pop(&cell->foreign_backlog_head, &cell->foreign_backlog_tail);
  if (item == NULL) {
    if (atomic_load_explicit(&cell->ready, memory_order_acquire) == 0)
      return lean_box(0);
    pinned_cell_lock(cell);
    /* The backlog is empty here (its pop just returned NULL), so the inbound list becomes the backlog whole:
       no node is walked or freed under the lock. A stale readiness word with an empty inbound list leaves the
       backlog empty and returns none below. */
    cell->foreign_backlog_head = cell->foreign_head;
    cell->foreign_backlog_tail = cell->foreign_tail;
    cell->foreign_head = NULL;
    cell->foreign_tail = NULL;
    atomic_store_explicit(&cell->ready, 0, memory_order_relaxed);
    uv_mutex_unlock(&cell->lock);
    item = pinned_node_pop(&cell->foreign_backlog_head, &cell->foreign_backlog_tail);
    if (item == NULL) return lean_box(0);
  }
  atomic_fetch_sub_explicit(&cell->depth, 1, memory_order_relaxed);
  atomic_fetch_add_explicit(&cell->taken, 1, memory_order_relaxed);
  cell->prefer = 0;
  lean_object *some = lean_alloc_ctor(1, 1, 0);
  lean_ctor_set(some, 0, item);
  return some;
}

LEAN_EXPORT uint64_t NP_CELL(depth)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->depth, memory_order_relaxed);
}

LEAN_EXPORT uint64_t NP_CELL(taken)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->taken, memory_order_relaxed);
}

LEAN_EXPORT uint64_t NP_CELL(ready)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->ready, memory_order_acquire);
}

LEAN_EXPORT uint64_t NP_CELL(prefer)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return cell->prefer;
}

LEAN_EXPORT lean_object *NP_CELL(set_prefer)(b_lean_obj_arg cell_arg, uint64_t value) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  cell->prefer = value;
  return lean_box(0);
}

LEAN_EXPORT lean_object *NP_CELL(close)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_cell_lock(cell);
  cell->closed = 1;
  uv_mutex_unlock(&cell->lock);
  return lean_box(0);
}

/* The one destroy: idempotent, lock-protected, releasing every queued reference outside the lock and leaving a
   tombstone so the shell finalizer releases no further queued reference; the finalizer still destroys the mutex
   and frees the shell. A second call and a later finalizer release nothing further. */
LEAN_EXPORT lean_object *NP_CELL(destroy)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_cell_teardown(cell);
  return lean_box(0);
}

#ifdef PINNED_CELL_BENCH_ONLY
/* The tombstone witness the lifecycle probe reads. Bench-only: production has no `isDestroyed` entry point.
   The read takes the submission mutex so it cannot observe a torn lifecycle transition. */
LEAN_EXPORT uint64_t NP_CELL(is_destroyed)(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  uv_mutex_lock(&cell->lock);
  uint64_t destroyed = atomic_load_explicit(&cell->destroyed, memory_order_acquire);
  uv_mutex_unlock(&cell->lock);
  return destroyed;
}
#endif

#ifdef PINNED_CELL_BENCH_ONLY

/* ---------------------------------------------------------------------------------------------------------
   Benchmark instrumentation, compiled only into the bench object (`-DPINNED_CELL_BENCH_ONLY`), which also
   carries the bench copy of the cell above. This section defines every `np_pinned_probe_*` entry; the
   production archive defines none of them and names no bench symbol.

   These entries exist for `LeanIn/Exe/PinnedPrivateBench.lean` and the contract selectors `--native-marking`,
   `--native-lifecycle`, `--native-lifecycle-fallback`, `--owner-lock`, `--stress` and `--measure`. They observe
   the cell and provide the counted payload the lifecycle and stress records need; none of them is called by the
   cell's own operations, and the library does not import the benchmark.
   --------------------------------------------------------------------------------------------------------- */

static _Atomic(uint64_t) g_probe_payload_finalizers;
static _Atomic(uint64_t) g_probe_visit_count;

typedef struct { uint64_t tag; } probe_payload_t;

static lean_external_class *g_probe_payload_class;
static uv_once_t g_probe_payload_once = UV_ONCE_INIT;

static void probe_payload_finalize(void *data) {
  atomic_fetch_add_explicit(&g_probe_payload_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void probe_payload_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_probe_payload_class(void) {
  g_probe_payload_class = lean_register_external_class(probe_payload_finalize, probe_payload_foreach);
}

/* A counted, non-scalar payload: its release is what the lifecycle and stress records count. */
LEAN_EXPORT lean_object *np_pinned_probe_payload_new(uint64_t tag) {
  uv_once(&g_probe_payload_once, init_probe_payload_class);
  probe_payload_t *payload = (probe_payload_t *)malloc(sizeof(probe_payload_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "PinnedCell benchmark: the counted payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_probe_payload_class, payload));
}

LEAN_EXPORT uint64_t np_pinned_probe_payload_tag(b_lean_obj_arg payload) {
  return ((probe_payload_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t np_pinned_probe_payload_finalizers(void) {
  return atomic_load_explicit(&g_probe_payload_finalizers, memory_order_relaxed);
}

/* The bench copy's shell finalizer count: one per `BenchCell` the external finalizer reclaimed. A direct count of
   the finalizer the cell class runs, not a payload-derived alias. */
LEAN_EXPORT uint64_t np_pinned_probe_cell_finalizers(void) {
  return atomic_load_explicit(&g_probe_cell_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *np_pinned_probe_reset(void) {
  atomic_store_explicit(&g_probe_payload_finalizers, 0, memory_order_relaxed);
  atomic_store_explicit(&g_probe_cell_finalizers, 0, memory_order_relaxed);
  atomic_store_explicit(&g_probe_visit_count, 0, memory_order_relaxed);
  atomic_store_explicit(&g_probe_push_mt_sample, 0, memory_order_relaxed);
  atomic_store_explicit(&g_probe_lock_attempts, 0, memory_order_relaxed);
  return lean_box(0);
}

/* The MT bit sampled by the bench cell's owner and admitted-foreign pushes between the mark and the append. */
LEAN_EXPORT uint64_t np_pinned_probe_push_mt_sample(void) {
  return atomic_load_explicit(&g_probe_push_mt_sample, memory_order_relaxed);
}

/* The cell-mutex acquisitions counted since the last reset, for the owner-lock probe. */
LEAN_EXPORT uint64_t np_pinned_probe_lock_attempts(void) {
  return atomic_load_explicit(&g_probe_lock_attempts, memory_order_relaxed);
}

LEAN_EXPORT lean_object *np_pinned_probe_reset_lock_attempts(void) {
  atomic_store_explicit(&g_probe_lock_attempts, 0, memory_order_relaxed);
  return lean_box(0);
}

LEAN_EXPORT uint64_t np_pinned_probe_is_mt(b_lean_obj_arg o) {
  return lean_is_mt(o) ? 1 : 0;
}

LEAN_EXPORT uint64_t np_pinned_probe_rc(b_lean_obj_arg o) {
  int rc = lean_internal_get_rc(o);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

/* The marking-traversal control: an external whose `foreach` counts visits. `lean_mark_persistent` traverses the
   object it is given, so the control's own count is one, and a later mark of an object that reaches this payload
   would make it two. The bench cell's constructor marks its shell multi-threaded at creation, so marking that
   shell is a no-op; the negative half therefore uses the separate test-only, deliberately single-threaded shell
   below, whose mark really traverses the bench class's non-NULL empty `foreach`. */
typedef struct { uint64_t marker; } probe_visit_t;

static lean_external_class *g_probe_visit_class;
static uv_once_t g_probe_visit_once = UV_ONCE_INIT;

static void probe_visit_finalize(void *data) {
  free(data);
}

static void probe_visit_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
  atomic_fetch_add_explicit(&g_probe_visit_count, 1, memory_order_relaxed);
}

static void init_probe_visit_class(void) {
  g_probe_visit_class = lean_register_external_class(probe_visit_finalize, probe_visit_foreach);
}

LEAN_EXPORT lean_object *np_pinned_probe_visit_new(void) {
  uv_once(&g_probe_visit_once, init_probe_visit_class);
  probe_visit_t *visit = (probe_visit_t *)malloc(sizeof(probe_visit_t));
  if (visit == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "PinnedCell benchmark: the marking control could not be allocated")));
  visit->marker = 0;
  return lean_io_result_mk_ok(lean_alloc_external(g_probe_visit_class, visit));
}

LEAN_EXPORT lean_object *np_pinned_probe_mark_persistent(lean_object *o) {
  lean_mark_persistent(o);
  return lean_box(0);
}

/* A test-only shell of the bench cell's class that is deliberately left single-threaded, so a later
   `lean_mark_mt` actually traverses the class's `foreach` instead of short-circuiting on an already-marked
   shell. Its queued item is appended by `np_pinned_probe_queue_unmarked` without marking, so a class traversal
   that forwarded it would visit it; the cell class reports nothing, so it must not. Only the traversal control
   uses this shell; no runtime path allocates it. */
LEAN_EXPORT lean_object *np_pinned_probe_unmarked_shell_new(void) {
  uv_once(&g_pinned_cell_once, init_pinned_cell_class);
  lean_object *o = pinned_cell_alloc();
  if (o == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "PinnedCell benchmark: the traversal shell could not be allocated")));
  return lean_io_result_mk_ok(o);
}

/* Append one unmarked item to the test-only shell's owner FIFO. Precondition: `cell_arg` is a shell from
   `np_pinned_probe_unmarked_shell_new` (never a production cell). This is the control's way to queue a
   single-threaded payload; the cell push always marks before it appends. */
LEAN_EXPORT lean_object *np_pinned_probe_queue_unmarked(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_node_push(&cell->owner_head, &cell->owner_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  return lean_box(0);
}

/* A test-only multi-threaded mark, for traversing the deliberately single-threaded shell. */
LEAN_EXPORT lean_object *np_pinned_probe_mark_mt(b_lean_obj_arg o) {
  lean_mark_mt(o);
  return lean_box(0);
}

LEAN_EXPORT uint64_t np_pinned_probe_visits(void) {
  return atomic_load_explicit(&g_probe_visit_count, memory_order_relaxed);
}

/* Hold the real submission mutex for the owner-lock probe: the holder thread calls this, the owner-thread
   operation runs while it is held, and the holder releases it on the probe's signal. */
LEAN_EXPORT lean_object *np_pinned_probe_hold_submission(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  uv_mutex_lock(&cell->lock);
  return lean_box(0);
}

LEAN_EXPORT lean_object *np_pinned_probe_release_submission(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  uv_mutex_unlock(&cell->lock);
  return lean_box(0);
}

#endif /* PINNED_CELL_BENCH_ONLY */

#ifdef PINNED_CELL_TEST

/* Test-only read-only probes for the serialized trace driver. Compiled only with
   -DPINNED_CELL_TEST; the production archive and the bench build define none of them. Each
   takes a borrowed cell, allocates nothing, mutates nothing, takes no submission lock and runs
   on the single-threaded test driver's thread. The `_at` probes return the borrowed payload
   pointer at logical head-to-tail index or NULL when out of range; the caller must not retain,
   mark or release it. */
LEAN_EXPORT uint64_t np_pinned_test_closed(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return cell->closed != 0 ? 1 : 0;
}

LEAN_EXPORT uint64_t np_pinned_test_destroyed(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->destroyed, memory_order_acquire) != 0 ? 1 : 0;
}

static uint64_t pinned_cell_test_list_len(pinned_node *node) {
  uint64_t n = 0;
  while (node != NULL) {
    n++;
    node = node->next;
  }
  return n;
}

static pinned_node *pinned_cell_test_list_at(pinned_node *node, uint64_t index) {
  while (node != NULL && index > 0) {
    node = node->next;
    index--;
  }
  return node;
}

LEAN_EXPORT uint64_t np_pinned_test_owner_len(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return pinned_cell_test_list_len(cell->owner_head);
}

LEAN_EXPORT uint64_t np_pinned_test_foreign_len(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return pinned_cell_test_list_len(cell->foreign_head);
}

LEAN_EXPORT uint64_t np_pinned_test_backlog_len(b_lean_obj_arg cell_arg) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  return pinned_cell_test_list_len(cell->foreign_backlog_head);
}

LEAN_EXPORT lean_object *np_pinned_test_owner_at(b_lean_obj_arg cell_arg, uint64_t index) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_node *node = pinned_cell_test_list_at(cell->owner_head, index);
  return node == NULL ? NULL : node->item;
}

LEAN_EXPORT lean_object *np_pinned_test_foreign_at(b_lean_obj_arg cell_arg, uint64_t index) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_node *node = pinned_cell_test_list_at(cell->foreign_head, index);
  return node == NULL ? NULL : node->item;
}

LEAN_EXPORT lean_object *np_pinned_test_backlog_at(b_lean_obj_arg cell_arg, uint64_t index) {
  pinned_cell_t *cell = (pinned_cell_t *)lean_get_external_data(cell_arg);
  pinned_node *node = pinned_cell_test_list_at(cell->foreign_backlog_head, index);
  return node == NULL ? NULL : node->item;
}

#endif /* PINNED_CELL_TEST */

#ifndef PINNED_CELL_BENCH_ONLY

/* ---------------------------------------------------------------------------------------------------------
   The owner-lane non-multi-threaded mutable cell, exported under `np_owner_lane_cell_*`.

   A single value slot for state that stays on one owner thread. The class's `foreach` is empty, so marking a
   shell that reaches this cell never walks or marks the stored value; the shell itself is marked multi-threaded
   at creation so a published cell and its finalizer may cross threads.

   Mode and ownership:

   * `new` stores the caller's owned initial value unmarked with `published = 0`. Every `set`/`swap` in
     unpublished mode stores the new owned value without calling `lean_mark_mt`, so an unpublished cell holds a
     value that is not safe to release on another thread.
   * `mark_on_publish` marks the stored value with `lean_mark_mt` when non-NULL and sets `published = 1`;
     repeated calls after publication do nothing. Once published, every later `set`/`swap` marks its new owned
     value with `lean_mark_mt` before storing it, so the value may be released cross-thread (by `set`, `destroy`
     or the shell finalizer).
   * `set` releases the replaced owned value on the calling thread after storing the new one; an unchanged
     stored value is valid because the cell owns one reference and the caller transfers another. `swap` returns
     the replaced owned reference to the caller instead of releasing it.
   * `destroy` is an idempotent tombstone: it detaches the stored value, sets `destroyed = 1` and releases the
     value once. The shell finalizer calls the same release helper, so a prior destroy plus a later finalizer
     (or repeated destroy) releases nothing twice, and frees the struct. A `set`/`swap` on a destroyed cell
     consumes its new owned reference and reports `lean_box(0)`; `get` and `swap` on a destroyed cell also
     return `lean_box(0)`.

   The cell takes no mutex and reads or writes no atomic field: all operations are the owner thread's except
   the finalizer of a published cell and cross-thread release of a published value. There is no foreign-thread
   guard and no ordering or weak-memory promise; callers keep unpublished state on its owner thread.
   --------------------------------------------------------------------------------------------------------- */

typedef struct {
  /* The cell's owned value, marked multi-threaded only when `published` is set or in published mode. */
  lean_object *value;
  /* 0 until `mark_on_publish` switches the cell to published mode, then 1. */
  uint64_t published;
  /* Set once by `destroy` (or the shell finalizer's release helper) so the value is released exactly once. */
  uint64_t destroyed;
} owner_lane_cell_t;

static lean_external_class *g_owner_lane_cell_class;
static uv_once_t g_owner_lane_cell_once = UV_ONCE_INIT;

static void owner_lane_cell_finalize(void *data);
static void owner_lane_cell_foreach(void *data, b_lean_obj_arg fn);

static void init_owner_lane_cell_class(void) {
  g_owner_lane_cell_class = lean_register_external_class(owner_lane_cell_finalize, owner_lane_cell_foreach);
}

/* The one release: detach the stored value, leave the tombstone and release the value once. A second call and
   a later shell finalizer release nothing further. */
static void owner_lane_cell_release(owner_lane_cell_t *cell) {
  if (cell->destroyed) return;
  lean_object *value = cell->value;
  cell->value = NULL;
  cell->destroyed = 1;
  if (value != NULL) lean_dec(value);
}

static void owner_lane_cell_finalize(void *data) {
  owner_lane_cell_t *cell = (owner_lane_cell_t *)data;
  owner_lane_cell_release(cell);
  free(cell);
}

/* No Lean child is reachable through the class: the stored value is reached only by the cell's own operations,
   and a marking traversal of the shell must not mark or walk it. */
static void owner_lane_cell_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

LEAN_EXPORT lean_object *np_owner_lane_cell_new(lean_object *initial) {
  uv_once(&g_owner_lane_cell_once, init_owner_lane_cell_class);
  owner_lane_cell_t *cell = (owner_lane_cell_t *)calloc(1, sizeof(owner_lane_cell_t));
  if (cell == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "Runtime.OwnerLaneCell: the cell could not be allocated")));
  cell->value = initial;
  cell->published = 0;
  cell->destroyed = 0;
  lean_object *o = lean_alloc_external(g_owner_lane_cell_class, cell);
  /* The shell may cross threads once the cell is published, so its own reference is multi-threaded. Its empty
     `foreach` keeps this mark from traversing the unmarked stored value. */
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

LEAN_EXPORT lean_object *np_owner_lane_cell_get(b_lean_obj_arg cell_arg) {
  owner_lane_cell_t *cell = (owner_lane_cell_t *)lean_get_external_data(cell_arg);
  if (cell->destroyed || cell->value == NULL) return lean_box(0);
  lean_inc(cell->value);
  return cell->value;
}

LEAN_EXPORT lean_object *np_owner_lane_cell_set(b_lean_obj_arg cell_arg, lean_object *value) {
  owner_lane_cell_t *cell = (owner_lane_cell_t *)lean_get_external_data(cell_arg);
  if (cell->destroyed) {
    lean_dec(value);
    return lean_box(0);
  }
  if (cell->published != 0) lean_mark_mt(value);
  lean_object *old = cell->value;
  cell->value = value;
  if (old != NULL) lean_dec(old);
  return lean_box(0);
}

LEAN_EXPORT lean_object *np_owner_lane_cell_swap(b_lean_obj_arg cell_arg, lean_object *value) {
  owner_lane_cell_t *cell = (owner_lane_cell_t *)lean_get_external_data(cell_arg);
  if (cell->destroyed) {
    lean_dec(value);
    return lean_box(0);
  }
  if (cell->published != 0) lean_mark_mt(value);
  lean_object *old = cell->value;
  cell->value = value;
  return old == NULL ? lean_box(0) : old;
}

LEAN_EXPORT lean_object *np_owner_lane_cell_mark_on_publish(b_lean_obj_arg cell_arg) {
  owner_lane_cell_t *cell = (owner_lane_cell_t *)lean_get_external_data(cell_arg);
  if (cell->published == 0) {
    if (cell->value != NULL) lean_mark_mt(cell->value);
    cell->published = 1;
  }
  return lean_box(0);
}

LEAN_EXPORT lean_object *np_owner_lane_cell_destroy(b_lean_obj_arg cell_arg) {
  owner_lane_cell_t *cell = (owner_lane_cell_t *)lean_get_external_data(cell_arg);
  owner_lane_cell_release(cell);
  return lean_box(0);
}

#endif /* PINNED_CELL_BENCH_ONLY */
