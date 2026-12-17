/* Test-only base reference cell for tests/pinned-lane/measure.sh.

   This is a mechanism replica of base revision a9b7fa7's `c/pinned_cell.c` take semantics, compiled under
   distinct `np_pinned_basecell_*` symbols so one measurement executable can link the production cell
   (`np_pinned_cell_*`) and this reference side by side. It is not a copy of the whole base revision and
   carries no executor, admission route, wake mechanism or benchmark probes: only the cell's own two-FIFO
   state and the base per-call take.

   In particular, a foreign take pops one node under the submission lock per call (freeing that node and
   clearing `ready` when the inbound list becomes empty) and the owner FIFO is consulted first without a lock.
   Readiness release/acquire, push admission, close and idempotent destroy semantics match the base cell. */

#include <lean/lean.h>

#include <uv.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct pinned_base_node {
  lean_object *item;
  struct pinned_base_node *next;
} pinned_base_node;

typedef struct {
  uv_mutex_t lock;
  pinned_base_node *owner_head;
  pinned_base_node *owner_tail;
  pinned_base_node *foreign_head;
  pinned_base_node *foreign_tail;
  _Atomic(uint64_t) ready;
  _Atomic(uint64_t) depth;
  _Atomic(uint64_t) taken;
  uint64_t prefer;
  uint64_t closed;
  _Atomic(uint64_t) destroyed;
} pinned_base_cell_t;

#define NP_BASE_CELL_NAME_(name) np_pinned_basecell_##name
#define NP_BASE_CELL(name) NP_BASE_CELL_NAME_(name)

static void pinned_base_cell_lock(pinned_base_cell_t *cell) {
  uv_mutex_lock(&cell->lock);
}

static void pinned_base_node_push(pinned_base_node **head, pinned_base_node **tail, lean_object *item) {
  pinned_base_node *node = (pinned_base_node *)malloc(sizeof(pinned_base_node));
  if (node == NULL) lean_internal_panic("PinnedLane base reference: cannot allocate a queue node");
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

static lean_object *pinned_base_node_pop(pinned_base_node **head, pinned_base_node **tail) {
  pinned_base_node *node = *head;
  if (node == NULL) return NULL;
  *head = node->next;
  if (*head == NULL) *tail = NULL;
  lean_object *item = node->item;
  free(node);
  return item;
}

static void pinned_base_cell_detach_locked(pinned_base_cell_t *cell, pinned_base_node **owner,
    pinned_base_node **foreign) {
  *owner = cell->owner_head;
  *foreign = cell->foreign_head;
  cell->owner_head = NULL;
  cell->owner_tail = NULL;
  cell->foreign_head = NULL;
  cell->foreign_tail = NULL;
  atomic_store_explicit(&cell->ready, 0, memory_order_relaxed);
  atomic_store_explicit(&cell->depth, 0, memory_order_relaxed);
}

static void pinned_base_cell_release_list(pinned_base_node *node) {
  while (node != NULL) {
    pinned_base_node *next = node->next;
    lean_dec(node->item);
    free(node);
    node = next;
  }
}

static void pinned_base_cell_teardown(pinned_base_cell_t *cell) {
  pinned_base_cell_lock(cell);
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    uv_mutex_unlock(&cell->lock);
    return;
  }
  atomic_store_explicit(&cell->destroyed, 1, memory_order_release);
  cell->closed = 1;
  pinned_base_node *owner = NULL;
  pinned_base_node *foreign = NULL;
  pinned_base_cell_detach_locked(cell, &owner, &foreign);
  uv_mutex_unlock(&cell->lock);
  pinned_base_cell_release_list(owner);
  pinned_base_cell_release_list(foreign);
}

static lean_external_class *g_pinned_base_cell_class;
static uv_once_t g_pinned_base_cell_once = UV_ONCE_INIT;

static void pinned_base_cell_finalize(void *data);
static void pinned_base_cell_foreach(void *data, b_lean_obj_arg fn);

static void init_pinned_base_cell_class(void) {
  g_pinned_base_cell_class = lean_register_external_class(pinned_base_cell_finalize, pinned_base_cell_foreach);
}

static void pinned_base_cell_finalize(void *data) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)data;
  pinned_base_cell_teardown(cell);
  uv_mutex_destroy(&cell->lock);
  free(cell);
}

static void pinned_base_cell_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static lean_object *pinned_base_cell_alloc(void) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)calloc(1, sizeof(pinned_base_cell_t));
  if (cell == NULL) return NULL;
  atomic_init(&cell->ready, 0);
  atomic_init(&cell->depth, 0);
  atomic_init(&cell->taken, 0);
  atomic_init(&cell->destroyed, 0);
  if (uv_mutex_init(&cell->lock) != 0) {
    free(cell);
    return NULL;
  }
  return lean_alloc_external(g_pinned_base_cell_class, cell);
}

LEAN_EXPORT lean_object *NP_BASE_CELL(new)(void) {
  uv_once(&g_pinned_base_cell_once, init_pinned_base_cell_class);
  lean_object *o = pinned_base_cell_alloc();
  if (o == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "PinnedLane base reference: the cell could not be allocated")));
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

LEAN_EXPORT lean_object *NP_BASE_CELL(push_owner)(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    lean_dec(item);
    return lean_box(0);
  }
  lean_mark_mt(item);
  pinned_base_node_push(&cell->owner_head, &cell->owner_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  return lean_box(0);
}

LEAN_EXPORT uint64_t NP_BASE_CELL(try_push_foreign)(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  pinned_base_cell_lock(cell);
  if (cell->closed || atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    uv_mutex_unlock(&cell->lock);
    lean_dec(item);
    return 0;
  }
  lean_mark_mt(item);
  pinned_base_node_push(&cell->foreign_head, &cell->foreign_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  atomic_store_explicit(&cell->ready, 1, memory_order_release);
  uv_mutex_unlock(&cell->lock);
  return 1;
}

LEAN_EXPORT lean_object *NP_BASE_CELL(push_after_close)(b_lean_obj_arg cell_arg, lean_object *item) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  pinned_base_cell_lock(cell);
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) {
    uv_mutex_unlock(&cell->lock);
    lean_dec(item);
    return lean_box(0);
  }
  lean_mark_mt(item);
  pinned_base_node_push(&cell->foreign_head, &cell->foreign_tail, item);
  atomic_fetch_add_explicit(&cell->depth, 1, memory_order_relaxed);
  atomic_store_explicit(&cell->ready, 1, memory_order_release);
  uv_mutex_unlock(&cell->lock);
  return lean_box(0);
}

/* Base take: the owner FIFO first with no lock; then one readiness read; then one foreign node popped under
   the submission lock per call, freeing that node inside the critical section. */
LEAN_EXPORT lean_object *NP_BASE_CELL(take)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  lean_object *item;
  if (atomic_load_explicit(&cell->destroyed, memory_order_acquire)) return lean_box(0);
  item = pinned_base_node_pop(&cell->owner_head, &cell->owner_tail);
  if (item != NULL) {
    atomic_fetch_sub_explicit(&cell->depth, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&cell->taken, 1, memory_order_relaxed);
    cell->prefer = 0;
    lean_object *some = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(some, 0, item);
    return some;
  }
  if (atomic_load_explicit(&cell->ready, memory_order_acquire) == 0)
    return lean_box(0);
  pinned_base_cell_lock(cell);
  item = pinned_base_node_pop(&cell->foreign_head, &cell->foreign_tail);
  if (item == NULL) {
    atomic_store_explicit(&cell->ready, 0, memory_order_relaxed);
    uv_mutex_unlock(&cell->lock);
    return lean_box(0);
  }
  atomic_fetch_sub_explicit(&cell->depth, 1, memory_order_relaxed);
  atomic_fetch_add_explicit(&cell->taken, 1, memory_order_relaxed);
  if (cell->foreign_head == NULL)
    atomic_store_explicit(&cell->ready, 0, memory_order_relaxed);
  uv_mutex_unlock(&cell->lock);
  cell->prefer = 0;
  lean_object *some = lean_alloc_ctor(1, 1, 0);
  lean_ctor_set(some, 0, item);
  return some;
}

LEAN_EXPORT uint64_t NP_BASE_CELL(depth)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->depth, memory_order_relaxed);
}

LEAN_EXPORT uint64_t NP_BASE_CELL(taken)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->taken, memory_order_relaxed);
}

LEAN_EXPORT uint64_t NP_BASE_CELL(ready)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  return atomic_load_explicit(&cell->ready, memory_order_acquire);
}

LEAN_EXPORT uint64_t NP_BASE_CELL(prefer)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  return cell->prefer;
}

LEAN_EXPORT lean_object *NP_BASE_CELL(set_prefer)(b_lean_obj_arg cell_arg, uint64_t value) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  cell->prefer = value;
  return lean_box(0);
}

LEAN_EXPORT lean_object *NP_BASE_CELL(close)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  pinned_base_cell_lock(cell);
  cell->closed = 1;
  uv_mutex_unlock(&cell->lock);
  return lean_box(0);
}

LEAN_EXPORT lean_object *NP_BASE_CELL(destroy)(b_lean_obj_arg cell_arg) {
  pinned_base_cell_t *cell = (pinned_base_cell_t *)lean_get_external_data(cell_arg);
  pinned_base_cell_teardown(cell);
  return lean_box(0);
}
