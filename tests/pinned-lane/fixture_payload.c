/* Test-only counted payload for tests/pinned-lane/measure.sh.

   A tagged, non-scalar external whose finalizer increments a counter, so the measurement driver can check that
   every pushed item was taken, the cell drained, and each payload's reference released exactly once. The
   consume entry reads the tag and releases the owned reference synchronously (after the cell's take has
   transferred ownership), making the finalizer check deterministic rather than GC-dependent. */

#include <lean/lean.h>
#include <uv.h>

#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } p125_payload_t;

static _Atomic(uint64_t) g_p125_payload_finalizers;
static lean_external_class *g_p125_payload_class;
static uv_once_t g_p125_payload_once = UV_ONCE_INIT;

static void p125_payload_finalize(void *data) {
  atomic_fetch_add_explicit(&g_p125_payload_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void p125_payload_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_p125_payload_class(void) {
  g_p125_payload_class = lean_register_external_class(p125_payload_finalize, p125_payload_foreach);
}

LEAN_EXPORT lean_object *np_p125_payload_new(uint64_t tag) {
  uv_once(&g_p125_payload_once, init_p125_payload_class);
  p125_payload_t *payload = (p125_payload_t *)malloc(sizeof(p125_payload_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "PinnedLane measure: the counted payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_p125_payload_class, payload));
}

LEAN_EXPORT uint64_t np_p125_payload_consume_tag(lean_object *payload) {
  uint64_t tag = ((p125_payload_t *)lean_get_external_data(payload))->tag;
  lean_dec(payload);
  return tag;
}

LEAN_EXPORT uint64_t np_p125_payload_finalizers(void) {
  return atomic_load_explicit(&g_p125_payload_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *np_p125_payload_reset(void) {
  atomic_store_explicit(&g_p125_payload_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
