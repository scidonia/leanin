/* Link-wrapped pass-through observer for tests/wake-handshake-lean-contract.md.
 *
 * The compiled Lean caller links this object with `-Wl,--wrap=...` for
 * `uv_async_init`, `uv_async_send`, `uv_run`, `np_uv_ctx_wheel_wake`,
 * `np_uv_ctx_run_nowait` and `np_uv_ctx_run_once_timeout`.  Every wrapper forwards the real
 * call and records only what the scenario observes: the loop and async handles created for a
 * shim context, every wheel-wake call with its context argument, every async send with its
 * target pointer, and a Condvar gate that holds `uv_run(loop, UV_RUN_ONCE)` at wrapper entry.
 * No wrapper substitutes a mode, invents an event or suppresses a real call.  Windows and the
 * gate use mutex-guarded counters and sequence numbers only; no clock or sleep participates.
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct uv_loop_s;
struct uv_async_s;
typedef void (*uv_async_cb)(struct uv_async_s *);

extern int __real_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async,
                                uv_async_cb cb);
extern int __real_uv_async_send(struct uv_async_s *async);
extern int __real_uv_run(struct uv_loop_s *loop, int mode);
extern lean_object *__real_np_uv_ctx_wheel_wake(uint64_t handle);
extern lean_object *__real_np_uv_ctx_run_nowait(uint64_t handle);
extern lean_object *__real_np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms);

#define WH_UV_RUN_ONCE 1
#define WH_UV_RUN_NOWAIT 2
#define WH_MAX_CTX 64

typedef struct {
  uint64_t handle;
  uint64_t loop;
  uint64_t async;
} ctx_map;

static ctx_map g_map[WH_MAX_CTX];
static int g_map_n;
static _Thread_local uint64_t tls_ctx;

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;

static uint64_t g_seq;
static int g_win;
static uint64_t g_target_ctx;
static uint64_t g_target_async;
static uint64_t g_wheel_count;
static uint64_t g_wheel_other;
static uint64_t g_wheel_ctx_first;
static uint64_t g_wheel_seq_first;
static uint64_t g_async_count;
static uint64_t g_async_other;
static uint64_t g_async_target_first;
static uint64_t g_async_seq_first;
static uint64_t g_run_once_count;
static uint64_t g_run_nowait_count;

static uint64_t g_gate_loop;
static int g_gate_armed;
static int g_gate_entered;
static int g_gate_mode;
static int g_gate_release;

static void observer_setup_fail(const char *what) {
  fprintf(stderr, "wake-handshake-lean-observer: SETUP ERROR: %s\n", what);
  fflush(stderr);
  exit(2);
}

static void map_ctx(uint64_t handle, uint64_t loop, uint64_t async) {
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_map_n; i++) {
    if (g_map[i].handle == handle) {
      g_map[i].loop = loop;
      g_map[i].async = async;
      pthread_mutex_unlock(&g_mu);
      return;
    }
  }
  if (g_map_n >= WH_MAX_CTX) {
    pthread_mutex_unlock(&g_mu);
    observer_setup_fail("too many loop contexts in one run");
  }
  g_map[g_map_n].handle = handle;
  g_map[g_map_n].loop = loop;
  g_map[g_map_n].async = async;
  g_map_n++;
  pthread_mutex_unlock(&g_mu);
}

static uint64_t map_loop(uint64_t handle) {
  uint64_t loop = 0;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_map_n; i++) {
    if (g_map[i].handle == handle) {
      loop = g_map[i].loop;
      break;
    }
  }
  pthread_mutex_unlock(&g_mu);
  return loop;
}

static uint64_t map_async(uint64_t handle) {
  uint64_t async = 0;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_map_n; i++) {
    if (g_map[i].handle == handle) {
      async = g_map[i].async;
      break;
    }
  }
  pthread_mutex_unlock(&g_mu);
  return async;
}

/* --- pass-through observers ------------------------------------------------------------------- */

int __wrap_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async, uv_async_cb cb) {
  int rc = __real_uv_async_init(loop, async, cb);
  uint64_t handle = tls_ctx;
  if (handle != 0)
    map_ctx(handle, (uint64_t)(uintptr_t)loop, (uint64_t)(uintptr_t)async);
  return rc;
}

int __wrap_uv_async_send(struct uv_async_s *async) {
  int rc = __real_uv_async_send(async);
  uint64_t target = (uint64_t)(uintptr_t)async;
  pthread_mutex_lock(&g_mu);
  if (g_win != 0) {
    uint64_t seq = ++g_seq;
    g_async_count++;
    if (g_async_target_first == 0) {
      g_async_target_first = target;
      g_async_seq_first = seq;
    }
    if (target != g_target_async) g_async_other++;
  }
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_run(struct uv_loop_s *loop, int mode) {
  uint64_t lp = (uint64_t)(uintptr_t)loop;
  pthread_mutex_lock(&g_mu);
  if (g_win != 0) {
    if (mode == WH_UV_RUN_ONCE)
      g_run_once_count++;
    else if (mode == WH_UV_RUN_NOWAIT)
      g_run_nowait_count++;
  }
  if (g_gate_armed && lp == g_gate_loop && mode == WH_UV_RUN_ONCE) {
    g_gate_entered = 1;
    g_gate_mode = mode;
    pthread_cond_broadcast(&g_cv);
    while (!g_gate_release) pthread_cond_wait(&g_cv, &g_mu);
    g_gate_armed = 0;
    g_gate_entered = 0;
    g_gate_mode = 0;
    g_gate_release = 0;
  }
  pthread_mutex_unlock(&g_mu);
  return __real_uv_run(loop, mode);
}

lean_object *__wrap_np_uv_ctx_wheel_wake(uint64_t handle) {
  lean_object *result = __real_np_uv_ctx_wheel_wake(handle);
  pthread_mutex_lock(&g_mu);
  if (g_win != 0) {
    uint64_t seq = ++g_seq;
    g_wheel_count++;
    if (g_wheel_ctx_first == 0) {
      g_wheel_ctx_first = handle;
      g_wheel_seq_first = seq;
    }
    if (handle != g_target_ctx) g_wheel_other++;
  }
  pthread_mutex_unlock(&g_mu);
  return result;
}

lean_object *__wrap_np_uv_ctx_run_nowait(uint64_t handle) {
  uint64_t prev = tls_ctx;
  tls_ctx = handle;
  lean_object *result = __real_np_uv_ctx_run_nowait(handle);
  tls_ctx = prev;
  return result;
}

lean_object *__wrap_np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms) {
  uint64_t prev = tls_ctx;
  tls_ctx = handle;
  lean_object *result = __real_np_uv_ctx_run_once_timeout(handle, timeout_ms);
  tls_ctx = prev;
  return result;
}

/* --- caller-facing fixture controls ----------------------------------------------------------- */

LEAN_EXPORT lean_object *wh4_ctx_async(uint64_t handle) {
  return lean_io_result_mk_ok(lean_box_uint64(map_async(handle)));
}

LEAN_EXPORT lean_object *wh4_ctx_loop(uint64_t handle) {
  return lean_io_result_mk_ok(lean_box_uint64(map_loop(handle)));
}

LEAN_EXPORT lean_object *wh4_obs_begin(uint32_t win, uint64_t target_ctx, uint64_t target_async) {
  pthread_mutex_lock(&g_mu);
  g_win = (int)win;
  g_target_ctx = target_ctx;
  g_target_async = target_async;
  g_wheel_count = 0;
  g_wheel_other = 0;
  g_wheel_ctx_first = 0;
  g_wheel_seq_first = 0;
  g_async_count = 0;
  g_async_other = 0;
  g_async_target_first = 0;
  g_async_seq_first = 0;
  g_run_once_count = 0;
  g_run_nowait_count = 0;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_object *wh4_obs_end(void) {
  pthread_mutex_lock(&g_mu);
  g_win = 0;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_object *wh4_obs_wheel_count(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t v = g_wheel_count;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_obs_wheel_ctx(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t v = g_wheel_ctx_first;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_obs_wheel_other(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t v = g_wheel_other;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_obs_async_count(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t v = g_async_count;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_obs_async_target(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t v = g_async_target_first;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_obs_async_other(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t v = g_async_other;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_obs_wake_seq(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t a = g_wheel_seq_first;
  uint64_t b = g_async_seq_first;
  uint64_t v = 0;
  if (a != 0 && b != 0)
    v = a < b ? a : b;
  else if (a != 0)
    v = a;
  else
    v = b;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(v));
}

LEAN_EXPORT lean_object *wh4_gate_arm(uint64_t handle) {
  uint64_t loop = map_loop(handle);
  if (loop == 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  pthread_mutex_lock(&g_mu);
  g_gate_loop = loop;
  g_gate_armed = 1;
  g_gate_entered = 0;
  g_gate_mode = 0;
  g_gate_release = 0;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *wh4_gate_armed(void) {
  pthread_mutex_lock(&g_mu);
  uint32_t v = g_gate_armed ? 1u : 0u;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint32(v));
}

LEAN_EXPORT lean_object *wh4_gate_wait_entered(void) {
  pthread_mutex_lock(&g_mu);
  while (!(g_gate_armed && g_gate_entered)) pthread_cond_wait(&g_cv, &g_mu);
  uint32_t v = g_gate_entered ? 1u : 0u;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint32(v));
}

LEAN_EXPORT lean_object *wh4_gate_entered(void) {
  pthread_mutex_lock(&g_mu);
  uint32_t v = g_gate_entered ? 1u : 0u;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint32(v));
}

LEAN_EXPORT lean_object *wh4_gate_mode(void) {
  pthread_mutex_lock(&g_mu);
  uint32_t v = (uint32_t)g_gate_mode;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint32(v));
}

LEAN_EXPORT lean_object *wh4_gate_release(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t seq = ++g_seq;
  g_gate_release = 1;
  pthread_cond_broadcast(&g_cv);
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(seq));
}

LEAN_EXPORT lean_object *wh4_mark(void) {
  pthread_mutex_lock(&g_mu);
  uint64_t seq = ++g_seq;
  pthread_mutex_unlock(&g_mu);
  return lean_io_result_mk_ok(lean_box_uint64(seq));
}
