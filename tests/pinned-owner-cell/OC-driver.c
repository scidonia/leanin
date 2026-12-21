/* Temporary native driver for tests/pinned-owner-cell-contract.sh.
 *
 * It is compiled into scratch and linked with the temporary Lean caller and the production `pinned_cell`
 * archive. It owns the counted external payload class, its probes and its finalizer counter, the two shell
 * probes used by the `IO.Ref` control, the freshly spawned pthread release helpers, and the direct native
 * caller for the OC1 lifecycle. It includes only <lean/lean.h> and standard C/POSIX headers, calls only the
 * public `np_owner_lane_cell_*` exports and public runtime functions, and reads no cell internals.
 */
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

/* The production exports called directly by OC1's native path. */
extern lean_object *np_owner_lane_cell_new(lean_object *initial);
extern lean_object *np_owner_lane_cell_get(b_lean_obj_arg cell_arg);
extern lean_object *np_owner_lane_cell_set(b_lean_obj_arg cell_arg, lean_object *value);
extern lean_object *np_owner_lane_cell_swap(b_lean_obj_arg cell_arg, lean_object *value);
extern lean_object *np_owner_lane_cell_mark_on_publish(b_lean_obj_arg cell_arg);
extern lean_object *np_owner_lane_cell_destroy(b_lean_obj_arg cell_arg);

typedef struct {
  uint64_t tag;
} oc_payload_t;

static _Atomic(uint64_t) g_oc_finalizers;
static lean_external_class *g_oc_payload_class;
static pthread_once_t g_oc_payload_once = PTHREAD_ONCE_INIT;

static void oc_payload_finalize(void *data) {
  atomic_fetch_add_explicit(&g_oc_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void oc_payload_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_oc_payload_class(void) {
  g_oc_payload_class = lean_register_external_class(oc_payload_finalize, oc_payload_foreach);
}

static lean_object *oc_payload_alloc(uint64_t tag) {
  pthread_once(&g_oc_payload_once, init_oc_payload_class);
  oc_payload_t *payload = (oc_payload_t *)malloc(sizeof(oc_payload_t));
  if (payload == NULL) return NULL;
  payload->tag = tag;
  return lean_alloc_external(g_oc_payload_class, payload);
}

static lean_object *oc_io_error(const char *message) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(message)));
}

LEAN_EXPORT lean_object *oc_payload_new(uint64_t tag) {
  lean_object *payload = oc_payload_alloc(tag);
  if (payload == NULL) return oc_io_error("owner-cell driver: payload allocation failed");
  return lean_io_result_mk_ok(payload);
}

LEAN_EXPORT uint64_t oc_payload_tag(b_lean_obj_arg payload) {
  return ((oc_payload_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t oc_payload_is_mt(b_lean_obj_arg payload) {
  return lean_is_mt(payload) ? 1 : 0;
}

LEAN_EXPORT uint64_t oc_payload_rc(b_lean_obj_arg payload) {
  int rc = lean_internal_get_rc(payload);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t oc_payload_finalizers(void) {
  return atomic_load_explicit(&g_oc_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *oc_payload_reset(void) {
  atomic_store_explicit(&g_oc_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}

LEAN_EXPORT lean_object *oc_payload_drop(lean_object *payload) {
  lean_dec(payload);
  return lean_box(0);
}

/* The OC2 IO.Ref affirmative-control probes: one borrowed shell pointer, no cell internals. */
LEAN_EXPORT lean_object *oc_mark_shell_mt(b_lean_obj_arg obj) {
  lean_mark_mt(obj);
  return lean_box(0);
}

LEAN_EXPORT uint64_t oc_is_mt_obj(b_lean_obj_arg obj) {
  return lean_is_mt(obj) ? 1 : 0;
}

typedef struct {
  lean_object *obj;
} oc_worker_arg_t;

static void *oc_worker_dec(void *arg) {
  oc_worker_arg_t *w = (oc_worker_arg_t *)arg;
  lean_object *obj = w->obj;
  lean_dec(obj);
  return NULL;
}

/* One freshly spawned worker performs exactly one `lean_dec` and is joined. The result is the different-thread
   bit, or 2 when the host could not create the worker (the record loader rejects a non-bit value). */
static uint64_t oc_worker_release(lean_object *obj) {
  oc_worker_arg_t arg;
  pthread_t worker;
  pthread_t self = pthread_self();
  arg.obj = obj;
  if (pthread_create(&worker, NULL, oc_worker_dec, &arg) != 0) {
    fprintf(stderr, "owner-cell driver: pthread_create failed\n");
    lean_dec(obj);
    return 2;
  }
  (void)pthread_join(worker, NULL);
  return pthread_equal(worker, self) ? 0 : 1;
}

LEAN_EXPORT uint64_t oc_worker_release_payload(lean_object *payload) {
  return oc_worker_release(payload);
}

LEAN_EXPORT uint64_t oc_worker_release_cell(lean_object *cell) {
  return oc_worker_release(cell);
}

LEAN_EXPORT uint64_t oc_drop_owner_cell(lean_object *cell) {
  lean_dec(cell);
  return atomic_load_explicit(&g_oc_finalizers, memory_order_relaxed);
}

/* The OC1 direct native lifecycle fields, read by the caller's nullary getters. */
static uint64_t g_native_get_tag;
static uint64_t g_native_get_mt;
static uint64_t g_native_get_rc;
static uint64_t g_native_stored_rc_after_alias_drop;
static uint64_t g_native_set_tag;
static uint64_t g_native_set_finalized;
static uint64_t g_native_swap_old_tag;
static uint64_t g_native_swap_old_rc;
static uint64_t g_native_swap_old_mt;
static uint64_t g_native_swap_finalized;
static uint64_t g_native_destroy_finalized;
static uint64_t g_native_repeat_destroy_finalized;
static uint64_t g_native_shell_after_destroy_finalized;
static uint64_t g_native_literal_shell_before;
static uint64_t g_native_literal_shell_after;

static lean_object *oc_cell_from_new(lean_object *initial) {
  lean_object *r = np_owner_lane_cell_new(initial);
  if (!lean_io_result_is_ok(r)) {
    lean_dec(r);
    return NULL;
  }
  return lean_io_result_take_value(r);
}

LEAN_EXPORT lean_object *oc1_native_run(void) {
  g_native_get_tag = 0;
  g_native_get_mt = 0;
  g_native_get_rc = 0;
  g_native_stored_rc_after_alias_drop = 0;
  g_native_set_tag = 0;
  g_native_set_finalized = 0;
  g_native_swap_old_tag = 0;
  g_native_swap_old_rc = 0;
  g_native_swap_old_mt = 0;
  g_native_swap_finalized = 0;
  g_native_destroy_finalized = 0;
  g_native_repeat_destroy_finalized = 0;
  g_native_shell_after_destroy_finalized = 0;
  g_native_literal_shell_before = 0;
  g_native_literal_shell_after = 0;

  lean_object *p100 = oc_payload_alloc(100);
  if (p100 == NULL) return oc_io_error("owner-cell driver: payload 100 allocation failed");
  lean_object *cell = oc_cell_from_new(p100);
  if (cell == NULL) return oc_io_error("owner-cell driver: first native cell allocation failed");

  /* An owned alias of the stored payload 100; its rc is stored + alias = 2. After the alias is released the
     cell still owns the payload, so the raw pointer from creation names the live stored value with rc 1. */
  lean_object *alias = np_owner_lane_cell_get(cell);
  g_native_get_tag = oc_payload_tag(alias);
  g_native_get_mt = oc_payload_is_mt(alias);
  g_native_get_rc = oc_payload_rc(alias);
  lean_dec(alias);
  g_native_stored_rc_after_alias_drop = oc_payload_rc(p100);

  lean_object *p101 = oc_payload_alloc(101);
  if (p101 == NULL) return oc_io_error("owner-cell driver: payload 101 allocation failed");
  (void)np_owner_lane_cell_set(cell, p101);
  g_native_set_finalized = oc_payload_finalizers();
  lean_object *set_alias = np_owner_lane_cell_get(cell);
  g_native_set_tag = oc_payload_tag(set_alias);
  lean_dec(set_alias);

  lean_object *p102 = oc_payload_alloc(102);
  if (p102 == NULL) return oc_io_error("owner-cell driver: payload 102 allocation failed");
  lean_object *old = np_owner_lane_cell_swap(cell, p102);
  g_native_swap_old_tag = oc_payload_tag(old);
  g_native_swap_old_rc = oc_payload_rc(old);
  g_native_swap_old_mt = oc_payload_is_mt(old);
  lean_dec(old);
  g_native_swap_finalized = oc_payload_finalizers();

  (void)np_owner_lane_cell_destroy(cell);
  g_native_destroy_finalized = oc_payload_finalizers();
  (void)np_owner_lane_cell_destroy(cell);
  g_native_repeat_destroy_finalized = oc_payload_finalizers();
  lean_dec(cell);
  g_native_shell_after_destroy_finalized = oc_payload_finalizers();

  /* A second native cell dropped without an explicit destroy: the shell finalizer releases the stored 202. */
  lean_object *p200 = oc_payload_alloc(200);
  if (p200 == NULL) return oc_io_error("owner-cell driver: payload 200 allocation failed");
  lean_object *cell2 = oc_cell_from_new(p200);
  if (cell2 == NULL) return oc_io_error("owner-cell driver: second native cell allocation failed");
  lean_object *p201 = oc_payload_alloc(201);
  if (p201 == NULL) return oc_io_error("owner-cell driver: payload 201 allocation failed");
  (void)np_owner_lane_cell_set(cell2, p201);
  lean_object *p202 = oc_payload_alloc(202);
  if (p202 == NULL) return oc_io_error("owner-cell driver: payload 202 allocation failed");
  lean_object *old2 = np_owner_lane_cell_swap(cell2, p202);
  lean_dec(old2);
  g_native_literal_shell_before = oc_payload_finalizers();
  lean_dec(cell2);
  g_native_literal_shell_after = oc_payload_finalizers();

  return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT uint64_t oc1_native_get_tag(void) { return g_native_get_tag; }
LEAN_EXPORT uint64_t oc1_native_get_mt(void) { return g_native_get_mt; }
LEAN_EXPORT uint64_t oc1_native_get_rc(void) { return g_native_get_rc; }
LEAN_EXPORT uint64_t oc1_native_stored_rc_after_alias_drop(void) {
  return g_native_stored_rc_after_alias_drop;
}
LEAN_EXPORT uint64_t oc1_native_set_tag(void) { return g_native_set_tag; }
LEAN_EXPORT uint64_t oc1_native_set_finalized(void) { return g_native_set_finalized; }
LEAN_EXPORT uint64_t oc1_native_swap_old_tag(void) { return g_native_swap_old_tag; }
LEAN_EXPORT uint64_t oc1_native_swap_old_rc(void) { return g_native_swap_old_rc; }
LEAN_EXPORT uint64_t oc1_native_swap_old_mt(void) { return g_native_swap_old_mt; }
LEAN_EXPORT uint64_t oc1_native_swap_finalized(void) { return g_native_swap_finalized; }
LEAN_EXPORT uint64_t oc1_native_destroy_finalized(void) { return g_native_destroy_finalized; }
LEAN_EXPORT uint64_t oc1_native_repeat_destroy_finalized(void) {
  return g_native_repeat_destroy_finalized;
}
LEAN_EXPORT uint64_t oc1_native_shell_after_destroy_finalized(void) {
  return g_native_shell_after_destroy_finalized;
}
LEAN_EXPORT uint64_t oc1_native_literal_shell_before(void) { return g_native_literal_shell_before; }
LEAN_EXPORT uint64_t oc1_native_literal_shell_after(void) { return g_native_literal_shell_after; }
