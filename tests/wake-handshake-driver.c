/* Link-time fixture for the wake-handshake contract, tests/wake-handshake-contract.md.
 *
 * Drives the socket shim's exported `np_uv_ctx_*` C ABI in one process.  The pass-through libuv
 * observers forward every call to the real implementation and record only what the scenario needs:
 * `uv_run` modes, `uv_timer_start`/`uv_timer_stop` order on the context wheel timer,
 * `uv_async_send` targets, `uv_close` handles and listener/accept handle identities.  No observer
 * substitutes a mode, synthesizes an event or changes shim behaviour.  Parked scenarios use a
 * Condvar gate at wrapped `UV_RUN_ONCE` entry; a foreign thread performs its operation, records the
 * send count while the gate is held, and only then releases the gate.  The owner thread's
 * `np_uv_ctx_run_once_timeout` then proceeds with the real `uv_run(UV_RUN_ONCE)`.
 *
 * Records, one per line on stdout:
 *   WH|<selector>|event=raw|window=<name>|kind=<kind>|seq=<n>|...
 *   WH|<selector>|event=branch|name=<branch>|<key>=<value>|...
 * A setup failure prints one `event=setup` line and exits 2.  The driver completes every branch
 * for its selector and exits 0; the shell script parses the fields and decides the scenario's Then.
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* Real libuv entry points and shim exports. `-Wl,--wrap` redirects each call site to __wrap_*. */
struct uv_loop_s;
struct uv_async_s;
struct uv_timer_s;
struct uv_handle_s;
struct uv_stream_s;
typedef void (*uv_async_cb)(struct uv_async_s *);
typedef void (*uv_timer_cb)(struct uv_timer_s *);
typedef void (*uv_close_cb)(struct uv_handle_s *);
typedef void (*uv_connection_cb)(struct uv_stream_s *, int);

extern int __real_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async, uv_async_cb cb);
extern int __real_uv_async_send(struct uv_async_s *async);
extern int __real_uv_loop_init(struct uv_loop_s *loop);
extern int __real_uv_run(struct uv_loop_s *loop, int mode);
extern int __real_uv_timer_init(struct uv_loop_s *loop, struct uv_timer_s *timer);
extern int __real_uv_timer_start(struct uv_timer_s *timer, uv_timer_cb cb, uint64_t timeout,
                                 uint64_t repeat);
extern int __real_uv_timer_stop(struct uv_timer_s *timer);
extern void __real_uv_close(struct uv_handle_s *handle, uv_close_cb cb);
extern int __real_uv_listen(struct uv_stream_s *stream, int backlog, uv_connection_cb cb);
extern int __real_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client);

extern void lean_initialize_runtime_module(void);

extern lean_object *np_uv_ctx_new(void);
extern lean_object *np_uv_ctx_bind_owner(uint64_t handle);
extern lean_object *np_uv_ctx_free(uint64_t handle);
extern lean_object *np_uv_ctx_run_nowait(uint64_t handle);
extern lean_object *np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms);
extern lean_object *np_uv_ctx_wheel_wake(uint64_t handle);
extern lean_object *np_uv_ctx_events_ticketed(uint64_t handle);
extern lean_object *np_uv_ctx_take_t(uint64_t handle, uint32_t full_id, uint64_t count,
                                      uint64_t ticket);
extern lean_object *np_uv_ctx_read_t(uint64_t handle, uint32_t full_id, uint64_t size,
                                      uint64_t ticket);
extern lean_object *np_uv_ctx_write_t(uint64_t handle, uint32_t full_id, lean_object *bytes,
                                      uint64_t ticket);
extern lean_object *np_uv_ctx_writev_t(uint64_t handle, uint32_t full_id, lean_object *chunks,
                                       uint64_t ticket);
extern lean_object *np_uv_ctx_shutdown_t(uint64_t handle, uint32_t full_id, uint64_t ticket);
extern lean_object *np_uv_ctx_close_t(uint64_t handle, uint32_t full_id, uint64_t ticket);
extern lean_object *np_uv_ctx_stop(uint64_t handle);
extern lean_object *np_uv_ctx_stop_accepts(uint64_t handle);
extern lean_object *np_uv_ctx_stop_listener(uint64_t handle);
extern lean_object *np_uv_ctx_listener_mode(uint64_t handle);
extern lean_object *np_uv_ctx_start(uint64_t handle, uint32_t port);
extern lean_object *np_uv_ctx_start_group(uint64_t handle, uint32_t port,
                                            uint32_t force_handoff);
extern lean_object *np_uv_ctx_connect(uint64_t handle, uint32_t addr, uint32_t port,
                                       uint32_t token, uint32_t timeout_ms);
extern lean_object *np_uv_ctx_rehome(uint64_t handle, uint32_t full_id, uint64_t target,
                                     uint64_t ticket, uint64_t ticket2, uint64_t ticket3);

#define WH_EV_ACCEPT 1
#define WH_EV_READ 2
#define WH_EV_WRITE 3
#define WH_EV_SHUTDOWN 4
#define WH_EV_CONNECT 8
#define WH_EV_CLOSE 10
#define WH_EV_REHOME 16
#define WH_EV_REHOME_FINISHED 18

/* Real libuv uv_run_mode values (uv.h: DEFAULT=0, ONCE=1, NOWAIT=2). */
#define WH_UV_RUN_ONCE 1
#define WH_UV_RUN_NOWAIT 2

static const char *g_sel = "?";
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;
static pthread_mutex_t g_out_mu = PTHREAD_MUTEX_INITIALIZER;

static void setup_fail(const char *what, const char *detail) {
  pthread_mutex_lock(&g_out_mu);
  printf("WH|%s|event=setup|what=%s|detail=%s\n", g_sel, what, detail == NULL ? "" : detail);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
  exit(2);
}

static void emit_printf(const char *prefix, const char *fmt, va_list ap) {
  pthread_mutex_lock(&g_out_mu);
  fputs(prefix, stdout);
  vprintf(fmt, ap);
  fputc('\n', stdout);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
}

/* --- context registry and observer state ------------------------------------------------------- */

#define MAX_CTX 128
typedef struct ctx_info {
  char label[64];
  uint64_t handle; /* 0 for the static default context */
  uint64_t loop;
  uint64_t async;
  uint64_t async_loop;
  uint64_t wheel;
  uint64_t listener;
  uint64_t accepted;
  uint32_t conn_id;
  uint32_t idx;
  uint32_t port;
  int peer_fd;
  int listening;
  int freed;
  int async_close_total;
} ctx_info;

static ctx_info *g_ctxs[MAX_CTX];
static int g_ctx_n;
static _Thread_local ctx_info *tls_setup;
static _Thread_local int tls_in_timer_start;

#define MAX_OBS 256
typedef struct { uint64_t loop; int mode; uint64_t seq; } run_rec;
typedef struct { uint64_t target; uint64_t seq; } send_rec;
typedef struct { uint64_t timer; uint64_t timeout; uint64_t repeat; uint64_t seq; int stop; } timer_rec;
typedef struct { uint64_t handle; uint64_t seq; } close_rec;

static char g_win[64];
static uint64_t g_seq;
static run_rec g_runs[MAX_OBS];
static int g_run_n;
static send_rec g_sends[MAX_OBS];
static int g_send_n;
static timer_rec g_timers[MAX_OBS];
static int g_timer_n;
static close_rec g_closes[MAX_OBS];
static int g_close_n;

static uint64_t g_parked_loop;
static int g_parked_armed;
static int g_parked_entered;
static int g_parked_release;

static void raw_emit_locked(const char *fmt, ...) {
  if (g_win[0] == 0) return;
  va_list ap;
  va_start(ap, fmt);
  char tmp[512];
  vsnprintf(tmp, sizeof tmp, fmt, ap);
  va_end(ap);
  char prefix[160];
  snprintf(prefix, sizeof prefix, "WH|%s|event=raw|window=%s|", g_sel, g_win);
  pthread_mutex_lock(&g_out_mu);
  fputs(prefix, stdout);
  fputs(tmp, stdout);
  fputc('\n', stdout);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
}

static void obs_begin(const char *win) {
  pthread_mutex_lock(&g_mu);
  snprintf(g_win, sizeof g_win, "%s", win);
  g_seq = 0;
  g_run_n = g_send_n = g_timer_n = g_close_n = 0;
  pthread_mutex_unlock(&g_mu);
}

static void obs_end(void) {
  pthread_mutex_lock(&g_mu);
  g_win[0] = '\0';
  pthread_mutex_unlock(&g_mu);
}

static void register_ctx(ctx_info *c) {
  pthread_mutex_lock(&g_mu);
  if (g_ctx_n >= MAX_CTX) {
    pthread_mutex_unlock(&g_mu);
    setup_fail("context registry", "too many contexts in one driver run");
  }
  g_ctxs[g_ctx_n++] = c;
  pthread_mutex_unlock(&g_mu);
}

static void unregister_ctx(ctx_info *c) {
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_ctx_n; i++) {
    if (g_ctxs[i] == c) {
      g_ctxs[i] = g_ctxs[g_ctx_n - 1];
      g_ctx_n--;
      break;
    }
  }
  pthread_mutex_unlock(&g_mu);
}

static ctx_info *find_ctx_by_listener(uint64_t stream) {
  for (int i = 0; i < g_ctx_n; i++)
    if (g_ctxs[i]->listener != 0 && g_ctxs[i]->listener == stream) return g_ctxs[i];
  return NULL;
}

/* --- pass-through libuv observers -------------------------------------------------------------- */

int __wrap_uv_loop_init(struct uv_loop_s *loop) {
  int rc = __real_uv_loop_init(loop);
  pthread_mutex_lock(&g_mu);
  if (tls_setup != NULL) tls_setup->loop = (uint64_t)(uintptr_t)loop;
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async, uv_async_cb cb) {
  int rc = __real_uv_async_init(loop, async, cb);
  pthread_mutex_lock(&g_mu);
  if (tls_setup != NULL) {
    tls_setup->async = (uint64_t)(uintptr_t)async;
    tls_setup->async_loop = (uint64_t)(uintptr_t)loop;
  }
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_timer_init(struct uv_loop_s *loop, struct uv_timer_s *timer) {
  int rc = __real_uv_timer_init(loop, timer);
  pthread_mutex_lock(&g_mu);
  if (tls_setup != NULL && tls_setup->wheel == 0)
    tls_setup->wheel = (uint64_t)(uintptr_t)timer;
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_listen(struct uv_stream_s *stream, int backlog, uv_connection_cb cb) {
  int rc = __real_uv_listen(stream, backlog, cb);
  pthread_mutex_lock(&g_mu);
  if (tls_setup != NULL) tls_setup->listener = (uint64_t)(uintptr_t)stream;
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client) {
  int rc = __real_uv_accept(server, client);
  if (rc == 0) {
    pthread_mutex_lock(&g_mu);
    ctx_info *c = find_ctx_by_listener((uint64_t)(uintptr_t)server);
    if (c != NULL) c->accepted = (uint64_t)(uintptr_t)client;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

void __wrap_uv_close(struct uv_handle_s *handle, uv_close_cb cb) {
  __real_uv_close(handle, cb);
  uint64_t h = (uint64_t)(uintptr_t)handle;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_ctx_n; i++)
    if (g_ctxs[i]->async != 0 && g_ctxs[i]->async == h) g_ctxs[i]->async_close_total++;
  if (g_win[0] != 0 && g_close_n < MAX_OBS) {
    uint64_t seq = ++g_seq;
    g_closes[g_close_n].handle = h;
    g_closes[g_close_n].seq = seq;
    g_close_n++;
    int is_async = 0;
    for (int i = 0; i < g_ctx_n; i++)
      if (g_ctxs[i]->async == h) is_async = 1;
    raw_emit_locked("kind=close|seq=%llu|handle=%llu|is_async=%d",
                    (unsigned long long)seq, (unsigned long long)h, is_async);
  }
  pthread_mutex_unlock(&g_mu);
}

int __wrap_uv_async_send(struct uv_async_s *async) {
  int rc = __real_uv_async_send(async);
  uint64_t target = (uint64_t)(uintptr_t)async;
  pthread_mutex_lock(&g_mu);
  if (g_win[0] != 0 && g_send_n < MAX_OBS) {
    uint64_t seq = ++g_seq;
    g_sends[g_send_n].target = target;
    g_sends[g_send_n].seq = seq;
    g_send_n++;
    raw_emit_locked("kind=async-send|seq=%llu|target=%llu",
                    (unsigned long long)seq, (unsigned long long)target);
  }
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_timer_start(struct uv_timer_s *timer, uv_timer_cb cb, uint64_t timeout,
                          uint64_t repeat) {
  tls_in_timer_start = 1;
  int rc = __real_uv_timer_start(timer, cb, timeout, repeat);
  tls_in_timer_start = 0;
  uint64_t t = (uint64_t)(uintptr_t)timer;
  pthread_mutex_lock(&g_mu);
  if (g_win[0] != 0 && g_timer_n < MAX_OBS) {
    uint64_t seq = ++g_seq;
    g_timers[g_timer_n].timer = t;
    g_timers[g_timer_n].timeout = timeout;
    g_timers[g_timer_n].repeat = repeat;
    g_timers[g_timer_n].seq = seq;
    g_timers[g_timer_n].stop = 0;
    g_timer_n++;
    raw_emit_locked("kind=timer-start|seq=%llu|timer=%llu|timeout=%llu|repeat=%llu",
                    (unsigned long long)seq, (unsigned long long)t,
                    (unsigned long long)timeout, (unsigned long long)repeat);
  }
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_timer_stop(struct uv_timer_s *timer) {
  int rc = __real_uv_timer_stop(timer);
  if (tls_in_timer_start) return rc;
  uint64_t t = (uint64_t)(uintptr_t)timer;
  pthread_mutex_lock(&g_mu);
  if (g_win[0] != 0 && g_timer_n < MAX_OBS) {
    uint64_t seq = ++g_seq;
    g_timers[g_timer_n].timer = t;
    g_timers[g_timer_n].timeout = 0;
    g_timers[g_timer_n].repeat = 0;
    g_timers[g_timer_n].seq = seq;
    g_timers[g_timer_n].stop = 1;
    g_timer_n++;
    raw_emit_locked("kind=timer-stop|seq=%llu|timer=%llu",
                    (unsigned long long)seq, (unsigned long long)t);
  }
  pthread_mutex_unlock(&g_mu);
  return rc;
}

int __wrap_uv_run(struct uv_loop_s *loop, int mode) {
  uint64_t lp = (uint64_t)(uintptr_t)loop;
  pthread_mutex_lock(&g_mu);
  if (g_win[0] != 0 && g_run_n < MAX_OBS) {
    uint64_t seq = ++g_seq;
    g_runs[g_run_n].loop = lp;
    g_runs[g_run_n].mode = mode;
    g_runs[g_run_n].seq = seq;
    g_run_n++;
    raw_emit_locked("kind=uv-run|seq=%llu|loop=%llu|mode=%d",
                    (unsigned long long)seq, (unsigned long long)lp, mode);
  }
  if (g_parked_armed && lp == g_parked_loop && mode == WH_UV_RUN_ONCE) {
    g_parked_entered = 1;
    pthread_cond_broadcast(&g_cv);
    while (!g_parked_release) pthread_cond_wait(&g_cv, &g_mu);
    g_parked_armed = 0;
    g_parked_entered = 0;
    g_parked_release = 0;
  }
  pthread_mutex_unlock(&g_mu);
  return __real_uv_run(loop, mode);
}

/* --- gate and snapshot helpers ---------------------------------------------------------------- */

static void gate_arm(uint64_t loop) {
  pthread_mutex_lock(&g_mu);
  g_parked_loop = loop;
  g_parked_armed = 1;
  g_parked_entered = 0;
  g_parked_release = 0;
  pthread_mutex_unlock(&g_mu);
}

static void gate_wait_entered(void) {
  pthread_mutex_lock(&g_mu);
  while (!(g_parked_armed && g_parked_entered)) pthread_cond_wait(&g_cv, &g_mu);
  pthread_mutex_unlock(&g_mu);
}

static void gate_release_from_outside(void) {
  pthread_mutex_lock(&g_mu);
  g_parked_release = 1;
  pthread_cond_broadcast(&g_cv);
  pthread_mutex_unlock(&g_mu);
}

static void gate_disarm(void) {
  pthread_mutex_lock(&g_mu);
  g_parked_armed = 0;
  g_parked_entered = 0;
  g_parked_release = 0;
  pthread_mutex_unlock(&g_mu);
}

static void snapshot_sends_locked(int start, uint64_t async, int *targeted, int *other,
                                  uint64_t *target) {
  int t = 0, o = 0;
  uint64_t first = 0;
  for (int i = start; i < g_send_n; i++) {
    if (g_sends[i].target == async) {
      if (t == 0) first = g_sends[i].target;
      t++;
    } else {
      o++;
    }
  }
  *targeted = t;
  *other = o;
  *target = first;
}

static void snapshot_sends(uint64_t async, int *targeted, int *other, uint64_t *target) {
  pthread_mutex_lock(&g_mu);
  snapshot_sends_locked(0, async, targeted, other, target);
  pthread_mutex_unlock(&g_mu);
}

static void snapshot_sends_from(int start, uint64_t async, int *targeted, int *other,
                                uint64_t *target) {
  pthread_mutex_lock(&g_mu);
  snapshot_sends_locked(start, async, targeted, other, target);
  pthread_mutex_unlock(&g_mu);
}

static int send_mark(void) {
  pthread_mutex_lock(&g_mu);
  int n = g_send_n;
  pthread_mutex_unlock(&g_mu);
  return n;
}

static void modes_for_loop(uint64_t loop, int *once, int *nowait, uint64_t *first_nowait_seq) {
  int o = 0, nw = 0;
  uint64_t first = 0;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_run_n; i++) {
    if (g_runs[i].loop != loop) continue;
    if (g_runs[i].mode == WH_UV_RUN_ONCE) o++;
    else if (g_runs[i].mode == WH_UV_RUN_NOWAIT) {
      nw++;
      if (first == 0) first = g_runs[i].seq;
    }
  }
  pthread_mutex_unlock(&g_mu);
  *once = o;
  *nowait = nw;
  if (first_nowait_seq != NULL) *first_nowait_seq = first;
}

static void timer_summary(uint64_t timer, int *starts, int *stops, uint64_t *start_seq,
                          uint64_t *stop_seq, uint64_t *timeout, uint64_t *repeat,
                          uint64_t *start_timer, uint64_t *stop_timer) {
  int sc = 0, stc = 0;
  uint64_t sseq = 0, stseq = 0, to = 0, rep = 0, stimer = 0, sttimer = 0;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_timer_n; i++) {
    if (g_timers[i].timer != timer) continue;
    if (!g_timers[i].stop) {
      sc++;
      sseq = g_timers[i].seq;
      to = g_timers[i].timeout;
      rep = g_timers[i].repeat;
      stimer = g_timers[i].timer;
    } else {
      stc++;
      stseq = g_timers[i].seq;
      sttimer = g_timers[i].timer;
    }
  }
  pthread_mutex_unlock(&g_mu);
  *starts = sc;
  *stops = stc;
  *start_seq = sseq;
  *stop_seq = stseq;
  *timeout = to;
  *repeat = rep;
  *start_timer = stimer;
  *stop_timer = sttimer;
}

static int close_count_window(uint64_t handle) {
  int n = 0;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_close_n; i++)
    if (g_closes[i].handle == handle) n++;
  pthread_mutex_unlock(&g_mu);
  return n;
}

static int async_close_total(ctx_info *c) {
  pthread_mutex_lock(&g_mu);
  int n = c->async_close_total;
  pthread_mutex_unlock(&g_mu);
  return n;
}

static void branch_record(const char *name, const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  char body[4096];
  vsnprintf(body, sizeof body, fmt, ap);
  va_end(ap);
  char prefix[160];
  snprintf(prefix, sizeof prefix, "WH|%s|event=branch|name=%s|", g_sel, name);
  pthread_mutex_lock(&g_out_mu);
  fputs(prefix, stdout);
  fputs(body, stdout);
  fputc('\n', stdout);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
}

/* --- Lean result readers ---------------------------------------------------------------------- */

typedef struct { int ok; uint32_t value; } u32_res;
typedef struct { int ok; uint64_t value; } u64_res;
typedef struct { int ok; int len; unsigned char buf[512]; } bytes_res;
typedef struct { uint32_t kind; uint32_t conn; uint32_t arg; uint64_t ticket; } evt;

static u32_res call_u32(lean_object *r) {
  u32_res out = {0, 0};
  if (lean_io_result_is_ok(r)) {
    out.ok = 1;
    out.value = lean_unbox_uint32(lean_io_result_get_value(r));
  }
  lean_dec(r);
  return out;
}

static u64_res call_u64(lean_object *r) {
  u64_res out = {0, 0};
  if (lean_io_result_is_ok(r)) {
    out.ok = 1;
    out.value = lean_unbox_uint64(lean_io_result_get_value(r));
  }
  lean_dec(r);
  return out;
}

static int call_io_unit(lean_object *r) {
  int ok = 0;
  if (lean_io_result_is_ok(r)) {
    lean_object *v = lean_io_result_get_value(r);
    ok = (v == lean_box(0)) ? 1 : 0;
  }
  lean_dec(r);
  return ok;
}

static int call_wheel_raw(uint64_t h) {
  lean_object *r = np_uv_ctx_wheel_wake(h);
  return r == lean_box(0);
}

static bytes_res call_bytes(lean_object *r) {
  bytes_res out;
  memset(&out, 0, sizeof out);
  if (lean_io_result_is_ok(r)) {
    lean_object *a = (lean_object *)lean_io_result_take_value(r);
    size_t n = lean_sarray_size(a);
    out.ok = 1;
    out.len = (int)n;
    size_t copy = n > sizeof out.buf ? sizeof out.buf : n;
    if (copy > 0) memcpy(out.buf, lean_sarray_cptr(a), copy);
    lean_dec(a);
  } else {
    lean_dec(r);
  }
  return out;
}

static int drain_events(uint64_t h, evt *out, int max) {
  lean_object *r = np_uv_ctx_events_ticketed(h);
  if (!lean_io_result_is_ok(r)) {
    lean_dec(r);
    setup_fail("drain events", "np_uv_ctx_events_ticketed returned IO.Error");
  }
  lean_object *a = (lean_object *)lean_io_result_take_value(r);
  int n = (int)lean_array_size(a);
  int m = 0;
  for (int i = 0; i + 4 < n && m < max; i += 5) {
    uint32_t kind = lean_unbox_uint32(lean_array_get_core(a, (size_t)i));
    uint32_t conn = lean_unbox_uint32(lean_array_get_core(a, (size_t)i + 1));
    uint32_t arg = lean_unbox_uint32(lean_array_get_core(a, (size_t)i + 2));
    uint64_t lo = lean_unbox_uint32(lean_array_get_core(a, (size_t)i + 3));
    uint64_t hi = lean_unbox_uint32(lean_array_get_core(a, (size_t)i + 4));
    out[m].kind = kind;
    out[m].conn = conn;
    out[m].arg = arg;
    out[m].ticket = lo | (hi << 32);
    m++;
  }
  lean_dec(a);
  return m;
}

static lean_object *sarray(const void *p, size_t n) {
  lean_object *a = lean_alloc_sarray(1, n, n);
  if (n > 0) memcpy(lean_sarray_cptr(a), p, n);
  return a;
}

static void to_hex(const unsigned char *p, int n, char *out, size_t cap) {
  static const char *digits = "0123456789abcdef";
  int maxn = (int)((cap - 1) / 2);
  if (n > maxn) n = maxn;
  for (int i = 0; i < n; i++) {
    out[i * 2] = digits[p[i] >> 4];
    out[i * 2 + 1] = digits[p[i] & 15];
  }
  out[n * 2] = '\0';
}

/* --- POSIX loopback helpers ------------------------------------------------------------------- */

static int send_all(int fd, const unsigned char *p, size_t n) {
  size_t off = 0;
  while (off < n) {
    ssize_t w = send(fd, p + off, n - off, MSG_NOSIGNAL);
    if (w > 0) off += (size_t)w;
    else if (w < 0 && errno == EINTR) continue;
    else return -1;
  }
  return 0;
}

static int peer_read_now(int fd, unsigned char *buf, int max) {
  int total = 0;
  while (total < max) {
    ssize_t n = recv(fd, buf + total, (size_t)(max - total), MSG_DONTWAIT);
    if (n > 0) {
      total += (int)n;
      continue;
    }
    if (n == 0) break;
    if (errno == EINTR) continue;
    break;
  }
  return total;
}

static int peer_eof_now(int fd) {
  unsigned char b;
  ssize_t n;
  do {
    n = recv(fd, &b, 1, MSG_DONTWAIT);
  } while (n < 0 && errno == EINTR);
  return n == 0;
}

static int posix_connect_loopback(uint16_t port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) setup_fail("loopback socket", "socket failed");
  struct sockaddr_in a;
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET;
  a.sin_port = htons(port);
  a.sin_addr.s_addr = htonl(0x7F000001u);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) {
    close(fd);
    setup_fail("loopback connect", "connect failed");
  }
  return fd;
}

static uint16_t posix_listen_loopback(int *out_fd) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) setup_fail("posix listener", "socket failed");
  int on = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
  struct sockaddr_in a;
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET;
  a.sin_port = 0;
  a.sin_addr.s_addr = htonl(0x7F000001u);
  if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0 || listen(fd, 16) != 0) {
    close(fd);
    setup_fail("posix listener", "bind/listen failed");
  }
  socklen_t len = sizeof a;
  if (getsockname(fd, (struct sockaddr *)&a, &len) != 0) {
    close(fd);
    setup_fail("posix listener", "getsockname failed");
  }
  *out_fd = fd;
  return ntohs(a.sin_port);
}

/* --- context preparation ---------------------------------------------------------------------- */

static void ctx_init_common(ctx_info *c, const char *label, uint64_t handle) {
  memset(c, 0, sizeof *c);
  snprintf(c->label, sizeof c->label, "%s", label);
  c->handle = handle;
  c->peer_fd = -1;
  register_ctx(c);
}

static void ctx_make_bound(ctx_info *c, const char *label) {
  u64_res nr = call_u64(np_uv_ctx_new());
  if (!nr.ok || nr.value == 0) setup_fail("context new", "np_uv_ctx_new returned 0/IO.Error");
  ctx_init_common(c, label, nr.value);
  u32_res bind = call_u32(np_uv_ctx_bind_owner(c->handle));
  if (!bind.ok || bind.value != 1)
    setup_fail("context bind", "np_uv_ctx_bind_owner did not return ok 1");
}

static void ctx_make_default(ctx_info *c, const char *label) {
  ctx_init_common(c, label, 0);
}

static void ctx_observe_check(ctx_info *c, int need_listener) {
  if (c->loop == 0 || c->async == 0 || c->async_loop == 0 || c->wheel == 0)
    setup_fail("observer", "context loop/async/async-loop/wheel handle was not recorded");
  if (need_listener && c->listener == 0)
    setup_fail("observer", "context listener handle was not recorded");
}

static uint32_t ctx_start_listener(ctx_info *c) {
  tls_setup = c;
  lean_object *r = np_uv_ctx_start(c->handle, 0);
  tls_setup = NULL;
  u32_res res = call_u32(r);
  if (!res.ok || res.value == 0) setup_fail("start listener", "np_uv_ctx_start returned 0/IO.Error");
  c->port = res.value;
  c->listening = 1;
  ctx_observe_check(c, 1);
  return res.value;
}

static uint32_t ctx_start_group_listener(ctx_info *c) {
  tls_setup = c;
  lean_object *r = np_uv_ctx_start_group(c->handle, 0, 1);
  tls_setup = NULL;
  u32_res res = call_u32(r);
  if (!res.ok || res.value == 0)
    setup_fail("start group listener", "np_uv_ctx_start_group returned 0/IO.Error");
  c->port = res.value;
  c->listening = 1;
  ctx_observe_check(c, 0);
  return res.value;
}

static void ctx_connect_accept(ctx_info *c) {
  c->peer_fd = posix_connect_loopback((uint16_t)c->port);
  evt found;
  int got = 0;
  for (int i = 0; i < 256 && !got; i++) {
    u32_res rr = call_u32(np_uv_ctx_run_nowait(c->handle));
    if (!rr.ok) setup_fail("accept drive", "run_nowait returned IO.Error");
    evt es[64];
    int n = drain_events(c->handle, es, 64);
    for (int j = 0; j < n; j++) {
      if (es[j].kind == WH_EV_ACCEPT && es[j].conn != 0 && !got) {
        found = es[j];
        got = 1;
        c->conn_id = es[j].conn;
        c->idx = es[j].conn & 0xFFFu;
      }
    }
  }
  if (!got) setup_fail("accept drive", "no EV_ACCEPT for the loopback peer");
  (void)found;
}

static void ctx_prepare_listener_conn(ctx_info *c, const char *label) {
  ctx_make_bound(c, label);
  ctx_start_listener(c);
  ctx_connect_accept(c);
}

static void ctx_prepare_listener_only(ctx_info *c, const char *label) {
  ctx_make_bound(c, label);
  ctx_start_listener(c);
}

static void ctx_prepare_group_listener(ctx_info *c, const char *label) {
  ctx_make_bound(c, label);
  ctx_start_group_listener(c);
  u32_res mode = call_u32(np_uv_ctx_listener_mode(c->handle));
  if (!mode.ok || mode.value != 2)
    setup_fail("group listener", "np_uv_ctx_listener_mode was not 2 before stop_listener");
}

static void ctx_prepare_loop_only(ctx_info *c, const char *label) {
  ctx_make_bound(c, label);
  tls_setup = c;
  lean_object *r = np_uv_ctx_run_nowait(c->handle);
  tls_setup = NULL;
  u32_res rr = call_u32(r);
  if (!rr.ok) setup_fail("loop init", "np_uv_ctx_run_nowait returned IO.Error");
  ctx_observe_check(c, 0);
}

static void ctx_cleanup(ctx_info *c) {
  if (c->peer_fd >= 0) {
    close(c->peer_fd);
    c->peer_fd = -1;
  }
  if (c->handle != 0 && !c->freed) {
    u32_res fr = call_u32(np_uv_ctx_free(c->handle));
    if (fr.ok && fr.value == 1) c->freed = 1;
  }
  unregister_ctx(c);
}

static void ctx_default_cleanup(ctx_info *c) {
  if (c->peer_fd >= 0) {
    close(c->peer_fd);
    c->peer_fd = -1;
  }
  if (c->handle == 0) {
    (void)call_io_unit(np_uv_ctx_stop(0));
    for (int i = 0; i < 8; i++) {
      u32_res rr = call_u32(np_uv_ctx_run_nowait(0));
      if (!rr.ok || rr.value == 2) break;
    }
  }
  unregister_ctx(c);
}

static void clear_pending_for_park(ctx_info *c) {
  (void)call_wheel_raw(c->handle);
  u32_res rr = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
  if (!rr.ok) setup_fail("park settle", "run_once_timeout returned IO.Error");
  evt tmp[64];
  (void)drain_events(c->handle, tmp, 64);
}

static void prep_sentinel(ctx_info *c) {
  unsigned char s = 'S';
  if (send_all(c->peer_fd, &s, 1) != 0) setup_fail("sentinel send", "send failed");
  u32_res sub = call_u32(np_uv_ctx_read_t(c->handle, c->conn_id, 1, 0));
  if (!sub.ok || sub.value != 1) setup_fail("sentinel read submit", "read_t did not return og 1");
  int got = 0;
  for (int i = 0; i < 128 && !got; i++) {
    u32_res rr = call_u32(np_uv_ctx_run_nowait(c->handle));
    if (!rr.ok) setup_fail("sentinel drive", "run_nowait returned IO.Error");
    evt es[64];
    int n = drain_events(c->handle, es, 64);
    for (int j = 0; j < n; j++)
      if (es[j].kind == WH_EV_READ && es[j].conn == c->conn_id && es[j].arg == 1) got = 1;
  }
  if (!got) setup_fail("sentinel drive", "no EV_READ for the first sentinel read");
  bytes_res tk = call_bytes(np_uv_ctx_take_t(c->handle, c->conn_id, 0, 0));
  if (!tk.ok || tk.len != 0)
    setup_fail("sentinel take", "np_uv_ctx_take_t(...,0) did not return an empty byte array");
}

/* --- parked foreign operation helper ---------------------------------------------------------- */

enum {
  FOP_READ_T,
  FOP_WRITE_T,
  FOP_WRITEV_T,
  FOP_SHUTDOWN_T,
  FOP_CLOSE_T,
  FOP_WHEEL_WAKE,
  FOP_STOP,
  FOP_STOP_ACCEPTS,
  FOP_STOP_LISTENER
};

typedef struct {
  int op;
  ctx_info *ctx;
  uint32_t conn_id;
  uint64_t ticket;
  lean_object *payload;
  lean_object *chunks;
  u32_res u32;
  int unit_ok;
  int raw_unit;
  int called;
  int targeted;
  int other;
  uint64_t target;
} foreign_args;

static void *parked_foreign_thread(void *p) {
  foreign_args *a = (foreign_args *)p;
  gate_wait_entered();
  a->called = 1;
  uint64_t h = a->ctx->handle;
  switch (a->op) {
    case FOP_READ_T:
      a->u32 = call_u32(np_uv_ctx_read_t(h, a->conn_id, 1, a->ticket));
      break;
    case FOP_WRITE_T:
      a->u32 = call_u32(np_uv_ctx_write_t(h, a->conn_id, a->payload, a->ticket));
      break;
    case FOP_WRITEV_T:
      a->u32 = call_u32(np_uv_ctx_writev_t(h, a->conn_id, a->chunks, a->ticket));
      break;
    case FOP_SHUTDOWN_T:
      a->u32 = call_u32(np_uv_ctx_shutdown_t(h, a->conn_id, a->ticket));
      break;
    case FOP_CLOSE_T:
      a->u32 = call_u32(np_uv_ctx_close_t(h, a->conn_id, a->ticket));
      break;
    case FOP_WHEEL_WAKE:
      a->raw_unit = call_wheel_raw(h);
      break;
    case FOP_STOP:
      a->unit_ok = call_io_unit(np_uv_ctx_stop(h));
      break;
    case FOP_STOP_ACCEPTS:
      a->u32 = call_u32(np_uv_ctx_stop_accepts(h));
      break;
    case FOP_STOP_LISTENER:
      a->u32 = call_u32(np_uv_ctx_stop_listener(h));
      break;
    default:
      setup_fail("parked foreign", "unknown foreign operation");
      break;
  }
  pthread_mutex_lock(&g_mu);
  snapshot_sends_locked(0, a->ctx->async, &a->targeted, &a->other, &a->target);
  g_parked_release = 1;
  pthread_cond_broadcast(&g_cv);
  pthread_mutex_unlock(&g_mu);
  return NULL;
}

static void run_parked_single(ctx_info *c, const char *win, foreign_args *a, int *owner_ret) {
  obs_begin(win);
  gate_arm(c->loop);
  pthread_t th;
  if (pthread_create(&th, NULL, parked_foreign_thread, a) != 0)
    setup_fail("parked thread", "pthread_create failed");
  u32_res rr = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
  if (!rr.ok) setup_fail("parked drive", "run_once_timeout returned IO.Error");
  *owner_ret = (int)rr.value;
  pthread_join(th, NULL);
  gate_disarm();
}

/* --- WH1 --------------------------------------------------------------------------------------- */

typedef struct {
  ctx_info *c;
  lean_object *chunks;
  uint64_t ticket;
  u32_res res;
} wh1_submit_args;

static void *wh1_submit_thread(void *p) {
  wh1_submit_args *a = (wh1_submit_args *)p;
  a->res = call_u32(np_uv_ctx_writev_t(a->c->handle, a->c->conn_id, a->chunks, a->ticket));
  return NULL;
}

static void run_wh1(void) {
  obs_end();
  ctx_info c;
  ctx_prepare_listener_conn(&c, "WH1");

  const char part1[] = "WH1-";
  const char part2[] = "alpha";
  const char whole[] = "WH1-alpha";
  char expected_hex[64];
  to_hex((const unsigned char *)whole, (int)(sizeof whole - 1), expected_hex, sizeof expected_hex);

  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(part1, sizeof part1 - 1));
  chunks = lean_array_push(chunks, sarray(part2, sizeof part2 - 1));
  uint64_t ticket = 0x111;
  wh1_submit_args sa;
  memset(&sa, 0, sizeof sa);
  sa.c = &c;
  sa.chunks = chunks;
  sa.ticket = ticket;
  pthread_t sth;
  if (pthread_create(&sth, NULL, wh1_submit_thread, &sa) != 0)
    setup_fail("WH1 submit thread", "pthread_create failed");
  pthread_join(sth, NULL);
  u32_res submit = sa.res;
  lean_dec(chunks);
  if (!submit.ok) setup_fail("WH1 submit", "writev_t returned IO.Error");

  obs_begin("wh1-queued");
  u32_res run = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!run.ok) setup_fail("WH1 queued", "run_once_timeout returned IO.Error");
  int once = 0, nowait = 0;
  uint64_t nowait_seq = 0;
  modes_for_loop(c.loop, &once, &nowait, &nowait_seq);
  int wstarts = 0, wstops = 0;
  uint64_t wstart_seq = 0, wstop_seq = 0, wtimeout = 0, wrepeat = 0, wstimer = 0, wsttimer = 0;
  timer_summary(c.wheel, &wstarts, &wstops, &wstart_seq, &wstop_seq, &wtimeout, &wrepeat,
                &wstimer, &wsttimer);

  evt es[64];
  int en = drain_events(c.handle, es, 64);
  evt ev = {0, 0, 0, 0};
  int ev_found = 0;
  for (int i = 0; i < en; i++)
    if (es[i].kind == WH_EV_WRITE && es[i].conn == c.conn_id && !ev_found) {
      ev = es[i];
      ev_found = 1;
    }
  unsigned char peerbuf[128];
  int peerlen = peer_read_now(c.peer_fd, peerbuf, sizeof peerbuf);
  char peer_hex[300];
  to_hex(peerbuf, peerlen, peer_hex, sizeof peer_hex);
  branch_record("wh1-queued",
                "ctx_loop=%llu|ctx_async=%llu|ctx_async_loop=%llu|wheel=%llu|submit_ret=%u|"
                "return=%u|"
                "uv_run_once=%d|uv_run_nowait=%d|wheel_start_count=%d|wheel_stop_count=%d|"
                "wheel_start_timer=%llu|wheel_stop_timer=%llu|wheel_timeout=%llu|"
                "wheel_repeat=%llu|wheel_start_seq=%llu|nowait_seq=%llu|wheel_stop_seq=%llu|"
                "ev_kind=%u|ev_conn=%u|submitted=%u|ev_arg=%u|ev_ticket=%llu|"
                "submitted_ticket=%llu|peer_hex=%s|submitted_hex=%s|expected_hex=%s",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.async_loop, (unsigned long long)c.wheel, submit.value,
                run.value, once, nowait,
                wstarts, wstops, (unsigned long long)wstimer, (unsigned long long)wsttimer,
                (unsigned long long)wtimeout, (unsigned long long)wrepeat,
                (unsigned long long)wstart_seq, (unsigned long long)nowait_seq,
                (unsigned long long)wstop_seq, ev.kind, ev.conn, c.conn_id, ev.arg,
                (unsigned long long)ev.ticket, (unsigned long long)ticket, peer_hex,
                expected_hex, expected_hex);
  obs_end();

  /* Same-run idle control: park at ONCE and wake with a foreign wheel_wake. */
  foreign_args idle;
  memset(&idle, 0, sizeof idle);
  idle.op = FOP_WHEEL_WAKE;
  idle.ctx = &c;
  obs_begin("wh1-idle");
  gate_arm(c.loop);
  pthread_t th;
  if (pthread_create(&th, NULL, parked_foreign_thread, &idle) != 0)
    setup_fail("WH1 idle thread", "pthread_create failed");
  u32_res idle_run = call_u32(np_uv_ctx_run_once_timeout(c.handle, 0));
  if (!idle_run.ok) setup_fail("WH1 idle", "run_once_timeout returned IO.Error");
  pthread_join(th, NULL);
  gate_disarm();
  int ionce = 0, inowait = 0;
  modes_for_loop(c.loop, &ionce, &inowait, NULL);
  branch_record("wh1-idle",
                "ctx_loop=%llu|ctx_async=%llu|ctx_async_loop=%llu|wheel=%llu|return=%u|"
                "uv_run_once=%d|"
                "uv_run_nowait=%d|send_targeted=%d|send_other=%d|send_target=%llu",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.async_loop, (unsigned long long)c.wheel, idle_run.value,
                ionce, inowait,
                idle.targeted, idle.other, (unsigned long long)idle.target);
  obs_end();
  ctx_cleanup(&c);
}

/* --- WH2 --------------------------------------------------------------------------------------- */

static void wh2_one(const char *tag, ctx_info *c) {
  prep_sentinel(c);
  clear_pending_for_park(c);

  foreign_args parked;
  memset(&parked, 0, sizeof parked);
  parked.op = FOP_READ_T;
  parked.ctx = c;
  parked.conn_id = c->conn_id;
  parked.ticket = 0;
  int park_ret = 0;
  run_parked_single(c, "wh2-parked-window", &parked, &park_ret);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
  if (!next.ok) setup_fail("WH2 parked next", "run_once_timeout returned IO.Error");
  evt es[64];
  int en = drain_events(c->handle, es, 64);
  evt ev = {0, 0, 0, 0};
  int ev_found = 0;
  for (int i = 0; i < en; i++)
    if (es[i].kind == WH_EV_READ && es[i].conn == c->conn_id && !ev_found) {
      ev = es[i];
      ev_found = 1;
    }
  bytes_res taken = call_bytes(np_uv_ctx_take_t(c->handle, c->conn_id, 1, 0));
  char taken_hex[64];
  to_hex(taken.buf, taken.len, taken_hex, sizeof taken_hex);

  char bname[64];
  snprintf(bname, sizeof bname, "wh2-%s-parked", tag);
  branch_record(bname,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|park_ret=%d|next_ret=%u|ev_kind=%u|ev_conn=%u|"
                "submitted=%u|ev_arg=%u|taken_hex=%s|expected_hex=53",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, parked.u32.value, parked.targeted, parked.other,
                (unsigned long long)parked.target, park_ret, next.value, ev.kind, ev.conn,
                c->conn_id, ev.arg, taken_hex);
  obs_end();

  /* Fresh buffered sentinel for the unparked owner-submission branch. */
  prep_sentinel(c);
  obs_begin("wh2-unparked-window");
  u32_res sub = call_u32(np_uv_ctx_read_t(c->handle, c->conn_id, 1, 0));
  if (!sub.ok) setup_fail("WH2 unparked submit", "read_t returned IO.Error");
  int utargeted = 0, uother = 0;
  uint64_t utarget = 0;
  snapshot_sends(c->async, &utargeted, &uother, &utarget);
  u32_res unext = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
  if (!unext.ok) setup_fail("WH2 unparked next", "run_once_timeout returned IO.Error");
  int uonce = 0, unowait = 0;
  modes_for_loop(c->loop, &uonce, &unowait, NULL);
  en = drain_events(c->handle, es, 64);
  memset(&ev, 0, sizeof ev);
  ev_found = 0;
  for (int i = 0; i < en; i++)
    if (es[i].kind == WH_EV_READ && es[i].conn == c->conn_id && !ev_found) {
      ev = es[i];
      ev_found = 1;
    }
  bytes_res utaken = call_bytes(np_uv_ctx_take_t(c->handle, c->conn_id, 1, 0));
  char utaken_hex[64];
  to_hex(utaken.buf, utaken.len, utaken_hex, sizeof utaken_hex);
  snprintf(bname, sizeof bname, "wh2-%s-unparked", tag);
  branch_record(bname,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|uv_run_once=%d|uv_run_nowait=%d|"
                "ev_kind=%u|ev_conn=%u|submitted=%u|ev_arg=%u|taken_hex=%s|expected_hex=53",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, sub.value, utargeted, uother,
                (unsigned long long)utarget, unext.value, uonce, unowait, ev.kind, ev.conn,
                c->conn_id, ev.arg, utaken_hex);
  obs_end();
}

static void run_wh2(void) {
  obs_end();
  ctx_info nz;
  ctx_prepare_listener_conn(&nz, "WH2-nz");
  wh2_one("nonzero", &nz);
  ctx_cleanup(&nz);

  ctx_info def;
  ctx_make_default(&def, "WH2-default");
  ctx_start_listener(&def);
  ctx_connect_accept(&def);
  wh2_one("default", &def);
  ctx_default_cleanup(&def);
}

/* --- WH3 helpers ------------------------------------------------------------------------------ */

typedef struct {
  evt ev;
  int found;
  char hex[512];
  int taken_len;
} obs_event;

static obs_event drain_event_kind(ctx_info *c, uint32_t kind, uint32_t conn, int check_conn) {
  obs_event out;
  memset(&out, 0, sizeof out);
  evt es[64];
  int n = drain_events(c->handle, es, 64);
  for (int i = 0; i < n; i++) {
    if (es[i].kind == kind && (!check_conn || es[i].conn == conn)) {
      out.ev = es[i];
      out.found = 1;
      return out;
    }
  }
  for (int iter = 0; iter < 128 && !out.found; iter++) {
    u32_res rr = call_u32(np_uv_ctx_run_nowait(c->handle));
    if (!rr.ok) setup_fail("event drive", "run_nowait returned IO.Error");
    n = drain_events(c->handle, es, 64);
    for (int i = 0; i < n; i++) {
      if (es[i].kind == kind && (!check_conn || es[i].conn == conn)) {
        out.ev = es[i];
        out.found = 1;
        break;
      }
    }
  }
  return out;
}

static void emit_read_branch(const char *name, ctx_info *c, u32_res sub, int targeted, int other,
                             uint64_t target, u32_res next, obs_event ev, bytes_res taken) {
  char hex[128];
  to_hex(taken.buf, taken.len, hex, sizeof hex);
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|ev_kind=%u|ev_conn=%u|"
                "submitted=%u|ev_arg=%u|taken_hex=%s|expected_hex=53",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, ev.ev.kind, ev.ev.conn, c->conn_id,
                ev.ev.arg, hex);
}

static void emit_parked_read_branch(const char *name, ctx_info *c, foreign_args *fa, int park_ret,
                                    u32_res next, obs_event ev, bytes_res taken) {
  char hex[128];
  to_hex(taken.buf, taken.len, hex, sizeof hex);
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|foreign_targeted=%d|"
                "foreign_other=%d|foreign_target=%llu|park_ret=%d|next_ret=%u|ev_kind=%u|"
                "ev_conn=%u|submitted=%u|ev_arg=%u|taken_hex=%s|expected_hex=53",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, fa->u32.value, fa->targeted, fa->other,
                (unsigned long long)fa->target, park_ret, next.value, ev.ev.kind, ev.ev.conn,
                c->conn_id, ev.ev.arg, hex);
}

static void emit_write_branch(const char *name, ctx_info *c, u32_res sub, int targeted, int other,
                              uint64_t target, u32_res next, obs_event ev, const char *peer_hex,
                              const char *expected_hex) {
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|ev_kind=%u|ev_conn=%u|"
                "submitted=%u|ev_arg=%u|peer_hex=%s|expected_hex=%s",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, ev.ev.kind, ev.ev.conn, c->conn_id,
                ev.ev.arg, peer_hex, expected_hex);
}

static void emit_parked_write_branch(const char *name, ctx_info *c, foreign_args *fa,
                                     int park_ret, u32_res next, obs_event ev,
                                     const char *peer_hex, const char *expected_hex) {
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|foreign_targeted=%d|"
                "foreign_other=%d|foreign_target=%llu|park_ret=%d|next_ret=%u|ev_kind=%u|"
                "ev_conn=%u|submitted=%u|ev_arg=%u|peer_hex=%s|expected_hex=%s",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, fa->u32.value, fa->targeted, fa->other,
                (unsigned long long)fa->target, park_ret, next.value, ev.ev.kind, ev.ev.conn,
                c->conn_id, ev.ev.arg, peer_hex, expected_hex);
}

static void emit_shutdown_branch(const char *name, ctx_info *c, u32_res sub, int targeted,
                                 int other, uint64_t target, u32_res next, obs_event ev,
                                 int eof) {
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|ev_kind=%u|ev_conn=%u|"
                "submitted=%u|ev_arg=%u|peer_eof=%d",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, ev.ev.kind, ev.ev.conn, c->conn_id,
                ev.ev.arg, eof);
}

static void emit_parked_shutdown_branch(const char *name, ctx_info *c, foreign_args *fa,
                                        int park_ret, u32_res next, obs_event ev, int eof) {
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|foreign_targeted=%d|"
                "foreign_other=%d|foreign_target=%llu|park_ret=%d|next_ret=%u|ev_kind=%u|"
                "ev_conn=%u|submitted=%u|ev_arg=%u|peer_eof=%d",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, fa->u32.value, fa->targeted, fa->other,
                (unsigned long long)fa->target, park_ret, next.value, ev.ev.kind, ev.ev.conn,
                c->conn_id, ev.ev.arg, eof);
}

static void emit_close_branch(const char *name, ctx_info *c, u32_res sub, int targeted, int other,
                              uint64_t target, u32_res next, obs_event ev) {
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|ev_kind=%u|ev_conn=%u|"
                "submitted=%u|ev_arg=%u",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, ev.ev.kind, ev.ev.conn, c->conn_id,
                ev.ev.arg);
}

static void emit_parked_close_branch(const char *name, ctx_info *c, foreign_args *fa,
                                     int park_ret, u32_res next, obs_event ev) {
  branch_record(name,
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|foreign_targeted=%d|"
                "foreign_other=%d|foreign_target=%llu|park_ret=%d|next_ret=%u|ev_kind=%u|"
                "ev_conn=%u|submitted=%u|ev_arg=%u",
                (unsigned long long)c->loop, (unsigned long long)c->async,
                (unsigned long long)c->wheel, fa->u32.value, fa->targeted, fa->other,
                (unsigned long long)fa->target, park_ret, next.value, ev.ev.kind, ev.ev.conn,
                c->conn_id, ev.ev.arg);
}

/* WH3-a: unparked submissions. */
static void wh3_a_read(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "A-read");
  prep_sentinel(&c);
  obs_begin("wh3-a-read");
  u32_res sub = call_u32(np_uv_ctx_read_t(c.handle, c.conn_id, 1, 0));
  if (!sub.ok) setup_fail("WH3-a read submit", "read_t returned IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a read next", "run_once_timeout returned IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_READ, c.conn_id, 1);
  bytes_res taken = call_bytes(np_uv_ctx_take_t(c.handle, c.conn_id, 1, 0));
  emit_read_branch("wh3-a-read", &c, sub, targeted, other, target, next, ev, taken);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_a_write(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "A-write");
  const char bytes[] = "W3a-write";
  char expected[64];
  to_hex((const unsigned char *)bytes, (int)(sizeof bytes - 1), expected, sizeof expected);
  obs_begin("wh3-a-write");
  lean_object *payload = sarray(bytes, sizeof bytes - 1);
  u32_res sub = call_u32(np_uv_ctx_write_t(c.handle, c.conn_id, payload, 0));
  lean_dec(payload);
  if (!sub.ok) setup_fail("WH3-a write submit", "write_t returned IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a write next", "run_once_timeout returned IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_WRITE, c.conn_id, 1);
  unsigned char pbuf[128];
  int plen = peer_read_now(c.peer_fd, pbuf, sizeof pbuf);
  char peer[300];
  to_hex(pbuf, plen, peer, sizeof peer);
  emit_write_branch("wh3-a-write", &c, sub, targeted, other, target, next, ev, peer, expected);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_a_writev(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "A-writev");
  const char p1[] = "W3a-";
  const char p2[] = "vec";
  const char whole[] = "W3a-vec";
  char expected[64];
  to_hex((const unsigned char *)whole, (int)(sizeof whole - 1), expected, sizeof expected);
  obs_begin("wh3-a-writev");
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(p1, sizeof p1 - 1));
  chunks = lean_array_push(chunks, sarray(p2, sizeof p2 - 1));
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, c.conn_id, chunks, 0));
  lean_dec(chunks);
  if (!sub.ok) setup_fail("WH3-a writev submit", "writev_t returned IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a writev next", "run_once_timeout returned IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_WRITE, c.conn_id, 1);
  unsigned char pbuf[128];
  int plen = peer_read_now(c.peer_fd, pbuf, sizeof pbuf);
  char peer[300];
  to_hex(pbuf, plen, peer, sizeof peer);
  emit_write_branch("wh3-a-writev", &c, sub, targeted, other, target, next, ev, peer, expected);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_a_shutdown(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "A-shutdown");
  obs_begin("wh3-a-shutdown");
  u32_res sub = call_u32(np_uv_ctx_shutdown_t(c.handle, c.conn_id, 0));
  if (!sub.ok) setup_fail("WH3-a shutdown submit", "shutdown_t returned IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a shutdown next", "run_once_timeout returned IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_SHUTDOWN, c.conn_id, 1);
  int eof = peer_eof_now(c.peer_fd);
  emit_shutdown_branch("wh3-a-shutdown", &c, sub, targeted, other, target, next, ev, eof);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_a_close(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "A-close");
  obs_begin("wh3-a-close");
  u32_res sub = call_u32(np_uv_ctx_close_t(c.handle, c.conn_id, 0));
  if (!sub.ok) setup_fail("WH3-a close submit", "close_t returned IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a close next", "run_once_timeout returned IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_CLOSE, c.conn_id, 1);
  emit_close_branch("wh3-a-close", &c, sub, targeted, other, target, next, ev);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_a_stop_listener(void) {
  ctx_info c;
  ctx_prepare_group_listener(&c, "A-stoplistener");
  u32_res before = call_u32(np_uv_ctx_listener_mode(c.handle));
  if (!before.ok) setup_fail("WH3-a mode before", "listener_mode IO.Error");
  obs_begin("wh3-a-stop_listener");
  u32_res sub = call_u32(np_uv_ctx_stop_listener(c.handle));
  if (!sub.ok) setup_fail("WH3-a stop_listener submit", "stop_listener IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a stop_listener next", "run_once_timeout IO.Error");
  u32_res after = call_u32(np_uv_ctx_listener_mode(c.handle));
  if (!after.ok) setup_fail("WH3-a mode after", "listener_mode IO.Error");
  branch_record("wh3-a-stop_listener",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|mode_before=%u|mode_after=%u",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, before.value, after.value);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_a_connect(void) {
  ctx_info c;
  ctx_prepare_loop_only(&c, "A-connect");
  int lfd = -1;
  uint16_t port = posix_listen_loopback(&lfd);
  uint32_t token = 0x3A01;
  obs_begin("wh3-a-connect");
  u32_res sub = call_u32(np_uv_ctx_connect(c.handle, 0x7F000001u, port, token, 0));
  if (!sub.ok) setup_fail("WH3-a connect submit", "connect IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-a connect next", "run_once_timeout IO.Error");
  evt ev = {0, 0, 0, 0};
  int found = 0;
  for (int i = 0; i < 64 && !found; i++) {
    if (i > 0) {
      u32_res rr = call_u32(np_uv_ctx_run_nowait(c.handle));
      if (!rr.ok) setup_fail("WH3-a connect drive", "run_nowait IO.Error");
    }
    evt es[64];
    int n = drain_events(c.handle, es, 64);
    for (int j = 0; j < n; j++)
      if (es[j].kind == WH_EV_CONNECT && es[j].arg == token && !found) {
        ev = es[j];
        found = 1;
      }
  }
  branch_record("wh3-a-connect",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|ev_kind=%u|ev_conn=%u|"
                "ev_arg=%u|token=%u",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, ev.kind, ev.conn, ev.arg, token);
  obs_end();
  close(lfd);
  ctx_cleanup(&c);
}

/* WH3-b: pending-before-park */
static void wh3_b_wheel_wake(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "B-wheel");
  obs_begin("wh3-b-wheel_wake");
  int raw = call_wheel_raw(c.handle);
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-b wheel next", "run_once_timeout IO.Error");
  int once = 0, nowait = 0;
  modes_for_loop(c.loop, &once, &nowait, NULL);
  branch_record("wh3-b-wheel_wake",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|raw_unit=%d|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|uv_run_once=%d|uv_run_nowait=%d",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, raw, targeted, other, (unsigned long long)target,
                next.value, once, nowait);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_b_stop_accepts(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "B-stopacc");
  obs_begin("wh3-b-stop_accepts");
  u32_res sub = call_u32(np_uv_ctx_stop_accepts(c.handle));
  if (!sub.ok) setup_fail("WH3-b stop_accepts", "stop_accepts IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-b stop_accepts next", "run_once_timeout IO.Error");
  int once = 0, nowait = 0;
  modes_for_loop(c.loop, &once, &nowait, NULL);
  branch_record("wh3-b-stop_accepts",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|uv_run_once=%d|uv_run_nowait=%d",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, once, nowait);
  obs_end();
  ctx_cleanup(&c);
}

/* WH3-c: parked foreign submissions */
static void wh3_c_read(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "C-read");
  prep_sentinel(&c);
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_READ_T;
  fa.ctx = &c;
  fa.conn_id = c.conn_id;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-read", &fa, &park_ret);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-c read next", "run_once_timeout IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_READ, c.conn_id, 1);
  bytes_res taken = call_bytes(np_uv_ctx_take_t(c.handle, c.conn_id, 1, 0));
  emit_parked_read_branch("wh3-c-read", &c, &fa, park_ret, next, ev, taken);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_c_write(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "C-write");
  clear_pending_for_park(&c);
  const char bytes[] = "W3c-write";
  char expected[64];
  to_hex((const unsigned char *)bytes, (int)(sizeof bytes - 1), expected, sizeof expected);
  lean_object *payload = sarray(bytes, sizeof bytes - 1);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_WRITE_T;
  fa.ctx = &c;
  fa.conn_id = c.conn_id;
  fa.payload = payload;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-write", &fa, &park_ret);
  lean_dec(payload);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-c write next", "run_once_timeout IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_WRITE, c.conn_id, 1);
  unsigned char pbuf[128];
  int plen = peer_read_now(c.peer_fd, pbuf, sizeof pbuf);
  char peer[300];
  to_hex(pbuf, plen, peer, sizeof peer);
  emit_parked_write_branch("wh3-c-write", &c, &fa, park_ret, next, ev, peer, expected);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_c_writev(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "C-writev");
  clear_pending_for_park(&c);
  const char p1[] = "C3-";
  const char p2[] = "vec";
  const char whole[] = "C3-vec";
  char expected[64];
  to_hex((const unsigned char *)whole, (int)(sizeof whole - 1), expected, sizeof expected);
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(p1, sizeof p1 - 1));
  chunks = lean_array_push(chunks, sarray(p2, sizeof p2 - 1));
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_WRITEV_T;
  fa.ctx = &c;
  fa.conn_id = c.conn_id;
  fa.chunks = chunks;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-writev", &fa, &park_ret);
  lean_dec(chunks);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-c writev next", "run_once_timeout IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_WRITE, c.conn_id, 1);
  unsigned char pbuf[128];
  int plen = peer_read_now(c.peer_fd, pbuf, sizeof pbuf);
  char peer[300];
  to_hex(pbuf, plen, peer, sizeof peer);
  emit_parked_write_branch("wh3-c-writev", &c, &fa, park_ret, next, ev, peer, expected);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_c_shutdown(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "C-shutdown");
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_SHUTDOWN_T;
  fa.ctx = &c;
  fa.conn_id = c.conn_id;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-shutdown", &fa, &park_ret);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-c shutdown next", "run_once_timeout IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_SHUTDOWN, c.conn_id, 1);
  int eof = peer_eof_now(c.peer_fd);
  emit_parked_shutdown_branch("wh3-c-shutdown", &c, &fa, park_ret, next, ev, eof);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_c_close(void) {
  ctx_info c;
  ctx_prepare_listener_conn(&c, "C-close");
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_CLOSE_T;
  fa.ctx = &c;
  fa.conn_id = c.conn_id;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-close", &fa, &park_ret);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-c close next", "run_once_timeout IO.Error");
  obs_event ev = drain_event_kind(&c, WH_EV_CLOSE, c.conn_id, 1);
  emit_parked_close_branch("wh3-c-close", &c, &fa, park_ret, next, ev);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_c_wheel_wake(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "C-wheel");
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_WHEEL_WAKE;
  fa.ctx = &c;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-wheel_wake", &fa, &park_ret);
  branch_record("wh3-c-wheel_wake",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_raw_unit=%d|"
                "foreign_targeted=%d|foreign_other=%d|foreign_target=%llu|park_ret=%d",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, fa.raw_unit, fa.targeted, fa.other,
                (unsigned long long)fa.target, park_ret);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_c_stop_listener(void) {
  ctx_info c;
  ctx_prepare_group_listener(&c, "C-stoplistener");
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_STOP_LISTENER;
  fa.ctx = &c;
  int park_ret = 0;
  run_parked_single(&c, "wh3-c-stop_listener", &fa, &park_ret);
  u32_res next = call_u32(np_uv_ctx_run_nowait(c.handle));
  if (!next.ok) setup_fail("WH3-c stop_listener next", "run_nowait IO.Error");
  u32_res after = call_u32(np_uv_ctx_listener_mode(c.handle));
  if (!after.ok) setup_fail("WH3-c stop_listener mode", "listener_mode IO.Error");
  branch_record("wh3-c-stop_listener",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|"
                "foreign_targeted=%d|foreign_other=%d|foreign_target=%llu|park_ret=%d|"
                "next_ret=%u|mode_before=2|mode_after=%u",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, fa.u32.value, fa.targeted, fa.other,
                (unsigned long long)fa.target, park_ret, next.value, after.value);
  obs_end();
  ctx_cleanup(&c);
}

/* WH3-d: parked stop, and the context kept for WH3-j. */
static void wh3_d_stop(ctx_info *dctx) {
  ctx_prepare_listener_conn(dctx, "D-stop");
  clear_pending_for_park(dctx);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_STOP;
  fa.ctx = dctx;
  int first_ret = 0;
  run_parked_single(dctx, "wh3-d-stop", &fa, &first_ret);
  u32_res second = call_u32(np_uv_ctx_run_once_timeout(dctx->handle, 100));
  if (!second.ok) setup_fail("WH3-d stop second", "run_once_timeout IO.Error");
  int async_closed = close_count_window(dctx->async);
  int listener_closed = close_count_window(dctx->listener);
  int async_total = async_close_total(dctx);
  branch_record("wh3-d-stop",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|listener=%llu|stop_ok=%d|"
                "foreign_targeted=%d|foreign_other=%d|foreign_target=%llu|first_ret=%d|"
                "second_ret=%u|async_closed=%d|listener_closed=%d|async_close_count=%d",
                (unsigned long long)dctx->loop, (unsigned long long)dctx->async,
                (unsigned long long)dctx->wheel, (unsigned long long)dctx->listener, fa.unit_ok,
                fa.targeted, fa.other, (unsigned long long)fa.target, first_ret, second.value,
                async_closed, listener_closed, async_total);
  obs_end();
}

/* WH3-e: unparked stop. */
static void wh3_e_stop(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "E-stop");
  obs_begin("wh3-e-stop");
  int stop_ok = call_io_unit(np_uv_ctx_stop(c.handle));
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-e stop next", "run_once_timeout IO.Error");
  branch_record("wh3-e-stop",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|stop_ok=%d|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, stop_ok, targeted, other,
                (unsigned long long)target, next.value);
  obs_end();
  ctx_cleanup(&c);
}

/* WH3-f: stop_accepts unparked and parked. */
static void wh3_f_unparked(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "F-unparked");
  obs_begin("wh3-f-stop_accepts-unparked");
  u32_res sub = call_u32(np_uv_ctx_stop_accepts(c.handle));
  if (!sub.ok) setup_fail("WH3-f unparked", "stop_accepts IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("WH3-f unparked next", "run_once_timeout IO.Error");
  int once = 0, nowait = 0;
  modes_for_loop(c.loop, &once, &nowait, NULL);
  branch_record("wh3-f-stop_accepts-unparked",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|uv_run_once=%d|uv_run_nowait=%d",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, once, nowait);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_f_parked(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "F-parked");
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_STOP_ACCEPTS;
  fa.ctx = &c;
  int park_ret = 0;
  run_parked_single(&c, "wh3-f-stop_accepts-parked", &fa, &park_ret);
  branch_record("wh3-f-stop_accepts-parked",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|"
                "foreign_targeted=%d|foreign_other=%d|foreign_target=%llu|park_ret=%d",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, fa.u32.value, fa.targeted, fa.other,
                (unsigned long long)fa.target, park_ret);
  obs_end();
  ctx_cleanup(&c);
}

/* WH3-g: stop_listener unparked and parked. */
static void wh3_g_unparked(void) {
  ctx_info c;
  ctx_prepare_group_listener(&c, "G-unparked");
  u32_res before = call_u32(np_uv_ctx_listener_mode(c.handle));
  if (!before.ok) setup_fail("WH3-g before", "listener_mode IO.Error");
  obs_begin("wh3-g-stop_listener-unparked");
  u32_res sub = call_u32(np_uv_ctx_stop_listener(c.handle));
  if (!sub.ok) setup_fail("WH3-g unparked submit", "stop_listener IO.Error");
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  u32_res next = call_u32(np_uv_ctx_run_nowait(c.handle));
  if (!next.ok) setup_fail("WH3-g unparked next", "run_nowait IO.Error");
  u32_res after = call_u32(np_uv_ctx_listener_mode(c.handle));
  if (!after.ok) setup_fail("WH3-g unparked mode", "listener_mode IO.Error");
  branch_record("wh3-g-stop_listener-unparked",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|sub_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|next_ret=%u|mode_before=%u|mode_after=%u",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, sub.value, targeted, other,
                (unsigned long long)target, next.value, before.value, after.value);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_g_parked(void) {
  ctx_info c;
  ctx_prepare_group_listener(&c, "G-parked");
  clear_pending_for_park(&c);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.op = FOP_STOP_LISTENER;
  fa.ctx = &c;
  int park_ret = 0;
  run_parked_single(&c, "wh3-g-stop_listener-parked", &fa, &park_ret);
  u32_res next = call_u32(np_uv_ctx_run_nowait(c.handle));
  if (!next.ok) setup_fail("WH3-g parked next", "run_nowait IO.Error");
  u32_res after = call_u32(np_uv_ctx_listener_mode(c.handle));
  if (!after.ok) setup_fail("WH3-g parked mode", "listener_mode IO.Error");
  branch_record("wh3-g-stop_listener-parked",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|foreign_ret=%u|"
                "foreign_targeted=%d|foreign_other=%d|foreign_target=%llu|park_ret=%d|"
                "next_ret=%u|mode_before=2|mode_after=%u",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, fa.u32.value, fa.targeted, fa.other,
                (unsigned long long)fa.target, park_ret, next.value, after.value);
  obs_end();
  ctx_cleanup(&c);
}

/* WH3-i: free/teardown. */
static void wh3_i_free_live(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "I-free-live");
  obs_begin("wh3-i-free-live");
  u32_res fr = call_u32(np_uv_ctx_free(c.handle));
  if (fr.ok && fr.value == 1) c.freed = 1;
  int free_targeted = 0, free_other = 0;
  uint64_t free_target = 0;
  snapshot_sends(c.async, &free_targeted, &free_other, &free_target);
  int closed_by_free = close_count_window(c.async);
  int mark = send_mark();
  int post_wheel_raw = call_wheel_raw(c.handle);
  int post_stop_ok = call_io_unit(np_uv_ctx_stop(c.handle));
  u32_res post_acc = call_u32(np_uv_ctx_stop_accepts(c.handle));
  u32_res post_list = call_u32(np_uv_ctx_stop_listener(c.handle));
  lean_object *payload = sarray("x", 1);
  u32_res post_write = call_u32(np_uv_ctx_write_t(c.handle, 1, payload, 0));
  lean_dec(payload);
  int post_targeted = 0, post_other = 0;
  uint64_t post_target = 0;
  snapshot_sends_from(mark, c.async, &post_targeted, &post_other, &post_target);
  branch_record("wh3-i-free-live",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|free_ret=%u|send_targeted=%d|"
                "send_other=%d|send_target=%llu|async_closed_by_free=%d|"
                "post_wheel_raw=%d|post_stop_ok=%d|post_stop_accepts_ret=%u|"
                "post_stop_listener_ret=%u|post_write_ret=%u|post_send_targeted=%d|"
                "post_send_other=%d|post_send_target=%llu",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, fr.value, free_targeted, free_other,
                (unsigned long long)free_target, closed_by_free, post_wheel_raw, post_stop_ok,
                post_acc.value, post_list.value, post_write.value, post_targeted, post_other,
                (unsigned long long)post_target);
  obs_end();
  ctx_cleanup(&c);
}

static void wh3_i_free_stopped(void) {
  ctx_info c;
  ctx_prepare_listener_only(&c, "I-free-stopped");
  (void)call_io_unit(np_uv_ctx_stop(c.handle));
  u32_res stop_run = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!stop_run.ok || stop_run.value != 2)
    setup_fail("WH3-i stopped control", "stop did not drain to loop gone (2)");
  int closed_before = async_close_total(&c);
  obs_begin("wh3-i-free-stopped");
  u32_res fr = call_u32(np_uv_ctx_free(c.handle));
  if (fr.ok && fr.value == 1) c.freed = 1;
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(c.async, &targeted, &other, &target);
  branch_record("wh3-i-free-stopped",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|stop_ret=%u|free_ret=%u|"
                "async_closed_before=%d|send_targeted=%d|send_other=%d|send_target=%llu",
                (unsigned long long)c.loop, (unsigned long long)c.async,
                (unsigned long long)c.wheel, stop_run.value, fr.value, closed_before,
                targeted, other, (unsigned long long)target);
  obs_end();
  ctx_cleanup(&c);
}

/* WH3-j: no send after async close, using the stopped WH3-d context. */
static void wh3_j_after_close(ctx_info *dctx) {
  int closed_before = async_close_total(dctx);
  obs_begin("wh3-j-no-send-after-close");
  int wheel_raw = call_wheel_raw(dctx->handle);
  int stop_ok = call_io_unit(np_uv_ctx_stop(dctx->handle));
  u32_res acc = call_u32(np_uv_ctx_stop_accepts(dctx->handle));
  u32_res list = call_u32(np_uv_ctx_stop_listener(dctx->handle));
  lean_object *payload = sarray("j", 1);
  u32_res wr = call_u32(np_uv_ctx_write_t(dctx->handle, dctx->conn_id, payload, 0));
  lean_dec(payload);
  int targeted = 0, other = 0;
  uint64_t target = 0;
  snapshot_sends(dctx->async, &targeted, &other, &target);
  branch_record("wh3-j-no-send-after-close",
                "ctx_loop=%llu|ctx_async=%llu|wheel=%llu|async_closed_before=%d|"
                "wheel_raw=%d|stop_ok=%d|stop_accepts_ret=%u|stop_listener_ret=%u|"
                "write_ret=%u|send_targeted=%d|send_other=%d|send_target=%llu",
                (unsigned long long)dctx->loop, (unsigned long long)dctx->async,
                (unsigned long long)dctx->wheel, closed_before, wheel_raw, stop_ok, acc.value,
                list.value, wr.value, targeted, other, (unsigned long long)target);
  obs_end();
  ctx_cleanup(dctx);
}

/* --- WH3-h: rehome source/target/commit wake ------------------------------------------------ */

typedef struct {
  pthread_mutex_t mu;
  pthread_cond_t cv;
  ctx_info tctx;
  int t_ready;
  int cmd;
  int done;
  int first_ret;
  int t_drive_ret;
  int new_id;
  uint32_t ev_kind;
  uint32_t ev_conn;
  uint32_t ev_arg;
  uint64_t ev_ticket;
  uint64_t s_async;
  int s_parked_targeted;
  int s_parked_other;
  uint64_t s_parked_target;
  // roundtrip
  int write_done;
  int reply_go;
  int write_ev_kind;
  uint32_t write_ev_conn;
  uint32_t write_ev_arg;
  int reply_ev_kind;
  uint32_t reply_ev_conn;
  uint32_t reply_ev_arg;
  char reply_hex[256];
  uint32_t reply_len;
  int t_free_ret;
} h_share;

static void h_lock(h_share *h) { pthread_mutex_lock(&h->mu); }
static void h_unlock(h_share *h) { pthread_mutex_unlock(&h->mu); }

static void h_signal_done_locked(h_share *h) {
  h->done = 1;
  pthread_cond_broadcast(&h->cv);
}

static void h_send_cmd(h_share *h, int cmd) {
  h_lock(h);
  h->done = 0;
  h->cmd = cmd;
  pthread_cond_broadcast(&h->cv);
  h_unlock(h);
}

static void h_wait_done(h_share *h) {
  h_lock(h);
  while (!h->done) pthread_cond_wait(&h->cv, &h->mu);
  h_unlock(h);
}

static void h_target_setup(h_share *h) {
  ctx_prepare_listener_only(&h->tctx, "H-T");
  h_lock(h);
  h->t_ready = 1;
  pthread_cond_broadcast(&h->cv);
  h_unlock(h);
}

static void h_target_drive_roundtrip(h_share *h) {
  uint64_t hh = h->tctx.handle;
  uint32_t nid = h->new_id;
  const char payload[] = "H-MOVED";
  lean_object *p = sarray(payload, sizeof payload - 1);
  u32_res sub = call_u32(np_uv_ctx_write_t(hh, nid, p, 0));
  lean_dec(p);
  if (!sub.ok) setup_fail("H roundtrip write", "write_t IO.Error");
  evt ev = {0, 0, 0, 0};
  int found = 0;
  for (int i = 0; i < 128 && !found; i++) {
    u32_res rr = call_u32(np_uv_ctx_run_nowait(hh));
    if (!rr.ok) setup_fail("H roundtrip write drive", "run_nowait IO.Error");
    evt es[64];
    int n = drain_events(hh, es, 64);
    for (int j = 0; j < n; j++)
      if (es[j].kind == WH_EV_WRITE && es[j].conn == nid && !found) {
        ev = es[j];
        found = 1;
      }
  }
  uint32_t wkind = found ? ev.kind : 0;
  uint32_t wconn = found ? ev.conn : 0;
  uint32_t warg = found ? ev.arg : 0;
  h_lock(h);
  h->write_ev_kind = (int)wkind;
  h->write_ev_conn = wconn;
  h->write_ev_arg = warg;
  h->write_done = 1;
  pthread_cond_broadcast(&h->cv);
  while (!h->reply_go) pthread_cond_wait(&h->cv, &h->mu);
  uint32_t rlen = h->reply_len;
  h_unlock(h);

  u32_res rsub = call_u32(np_uv_ctx_read_t(hh, nid, rlen, 0));
  if (!rsub.ok) setup_fail("H roundtrip read", "read_t IO.Error");
  evt rev = {0, 0, 0, 0};
  int rfound = 0;
  for (int i = 0; i < 128 && !rfound; i++) {
    u32_res rr = call_u32(np_uv_ctx_run_nowait(hh));
    if (!rr.ok) setup_fail("H roundtrip read drive", "run_nowait IO.Error");
    evt es[64];
    int n = drain_events(hh, es, 64);
    for (int j = 0; j < n; j++)
      if (es[j].kind == WH_EV_READ && es[j].conn == nid && !rfound) {
        rev = es[j];
        rfound = 1;
      }
  }
  bytes_res tk = call_bytes(np_uv_ctx_take_t(hh, nid, rlen, 0));
  char hex[256];
  to_hex(tk.buf, tk.len, hex, sizeof hex);
  h_lock(h);
  h->reply_ev_kind = rfound ? (int)rev.kind : 0;
  h->reply_ev_conn = rfound ? rev.conn : 0;
  h->reply_ev_arg = rfound ? rev.arg : 0;
  snprintf(h->reply_hex, sizeof h->reply_hex, "%s", hex);
  h_signal_done_locked(h);
  h_unlock(h);
}

static void *h_target_thread(void *p) {
  h_share *h = (h_share *)p;
  h_target_setup(h);
  for (;;) {
    h_lock(h);
    while (h->cmd == 0) pthread_cond_wait(&h->cv, &h->mu);
    int cmd = h->cmd;
    h->cmd = 0;
    h_unlock(h);
    if (cmd == 1) {
      u32_res rr = call_u32(np_uv_ctx_run_once_timeout(h->tctx.handle, 100));
      if (!rr.ok) setup_fail("H target park", "run_once_timeout IO.Error");
      h_lock(h);
      h->first_ret = (int)rr.value;
      h_signal_done_locked(h);
      h_unlock(h);
    } else if (cmd == 2) {
      gate_wait_entered();
      u32_res rr = call_u32(np_uv_ctx_run_once_timeout(h->tctx.handle, 100));
      if (!rr.ok) setup_fail("H target drive", "run_once_timeout IO.Error");
      pthread_mutex_lock(&g_mu);
      int st = 0, so = 0;
      uint64_t sfirst = 0;
      snapshot_sends_locked(0, h->s_async, &st, &so, &sfirst);
      g_parked_release = 1;
      pthread_cond_broadcast(&g_cv);
      pthread_mutex_unlock(&g_mu);
      h_lock(h);
      h->t_drive_ret = (int)rr.value;
      h->s_parked_targeted = st;
      h->s_parked_other = so;
      h->s_parked_target = sfirst;
      h_unlock(h);
      evt es[64];
      int en = drain_events(h->tctx.handle, es, 64);
      evt ev = {0, 0, 0, 0};
      int found = 0;
      for (int i = 0; i < en; i++)
        if (es[i].kind == WH_EV_REHOME && !found) {
          ev = es[i];
          found = 1;
        }
      h_lock(h);
      h->ev_kind = found ? ev.kind : 0;
      h->ev_conn = found ? ev.conn : 0;
      h->ev_arg = found ? ev.arg : 0;
      h->ev_ticket = found ? ev.ticket : 0;
      h->new_id = found ? (int)ev.conn : 0;
      h_signal_done_locked(h);
      h_unlock(h);
    } else if (cmd == 3) {
      h_target_drive_roundtrip(h);
    } else if (cmd == 4) {
      u32_res fr = call_u32(np_uv_ctx_free(h->tctx.handle));
      if (fr.ok && fr.value == 1) h->tctx.freed = 1;
      h_lock(h);
      h->t_free_ret = fr.value;
      h_signal_done_locked(h);
      h_unlock(h);
    } else if (cmd == 99) {
      break;
    }
  }
  return NULL;
}

static void wh3_h_rehome(void) {
  ctx_info s;
  ctx_prepare_listener_conn(&s, "H-S");
  uint64_t src_id = s.conn_id;
  uint64_t s_handle = s.handle;
  uint64_t accepted_handle = s.accepted;
  if (accepted_handle == 0) setup_fail("H source", "uv_accept observer did not record source handle");

  h_share h;
  memset(&h, 0, sizeof h);
  pthread_mutex_init(&h.mu, NULL);
  pthread_cond_init(&h.cv, NULL);
  pthread_t tth;
  if (pthread_create(&tth, NULL, h_target_thread, &h) != 0)
    setup_fail("H target thread", "pthread_create failed");
  h_lock(&h);
  while (!h.t_ready) pthread_cond_wait(&h.cv, &h.mu);
  uint64_t t_handle = h.tctx.handle;
  uint64_t t_loop = h.tctx.loop;
  uint64_t t_async = h.tctx.async;
  h_unlock(&h);
  uint64_t ticket = 0x7101, ticket2 = 0x7102, ticket3 = 0x7103;

  /* Phase 1: park T, submit source rehome and apply it on S. */
  gate_arm(t_loop);
  h_send_cmd(&h, 1);
  gate_wait_entered();
  obs_begin("wh3-h-source-submit");
  u32_res reh = call_u32(np_uv_ctx_rehome(s_handle, (uint32_t)src_id, t_handle, ticket,
                                          ticket2, ticket3));
  if (!reh.ok) setup_fail("H rehome submit", "rehome IO.Error");
  int s_sub_targeted = 0, s_sub_other = 0;
  uint64_t s_sub_target = 0;
  snapshot_sends(s.async, &s_sub_targeted, &s_sub_other, &s_sub_target);
  obs_begin("wh3-h-source");
  u32_res s_next = call_u32(np_uv_ctx_run_once_timeout(s_handle, 100));
  if (!s_next.ok) setup_fail("H source drive", "run_once_timeout IO.Error");
  int s_once = 0, s_nowait = 0;
  modes_for_loop(s.loop, &s_once, &s_nowait, NULL);
  int t_parked_targeted = 0, t_parked_other = 0;
  uint64_t t_parked_target = 0;
  snapshot_sends(t_async, &t_parked_targeted, &t_parked_other, &t_parked_target);
  gate_release_from_outside();
  h_wait_done(&h);
  int t_first_ret = 0;
  h_lock(&h);
  t_first_ret = h.first_ret;
  h_unlock(&h);
  branch_record("wh3-h-source",
                "s_async=%llu|s_loop=%llu|t_async=%llu|src_id=%llu|s_sub_ret=%u|"
                "s_sub_targeted=%d|s_sub_other=%d|s_sub_target=%llu|s_next_ret=%u|"
                "s_next_once=%d|s_next_nowait=%d|t_parked_targeted=%d|t_parked_other=%d|"
                "t_parked_target=%llu|t_first_ret=%d",
                (unsigned long long)s.async, (unsigned long long)s.loop,
                (unsigned long long)t_async, (unsigned long long)src_id, reh.value,
                s_sub_targeted, s_sub_other, (unsigned long long)s_sub_target, s_next.value,
                s_once, s_nowait, t_parked_targeted, t_parked_other,
                (unsigned long long)t_parked_target, t_first_ret);
  obs_end();

  /* Phase 2: park S, let T apply SUB_REHOME_FD; T's commit wakes S exactly once. */
  h_lock(&h);
  h.s_async = s.async;
  h_unlock(&h);
  gate_arm(s.loop);
  obs_begin("wh3-h-adopt");
  h_send_cmd(&h, 2);
  u32_res s_park = call_u32(np_uv_ctx_run_once_timeout(s_handle, 100));
  if (!s_park.ok) setup_fail("H S park", "run_once_timeout IO.Error");
  h_wait_done(&h);
  int adopt_kind = 0, adopt_conn = 0, adopt_arg = 0;
  uint64_t adopt_ticket = 0;
  int s_parked_targeted = 0, s_parked_other = 0;
  uint64_t s_parked_target = 0;
  h_lock(&h);
  adopt_kind = h.ev_kind;
  adopt_conn = (int)h.ev_conn;
  adopt_arg = (int)h.ev_arg;
  adopt_ticket = h.ev_ticket;
  s_parked_targeted = h.s_parked_targeted;
  s_parked_other = h.s_parked_other;
  s_parked_target = h.s_parked_target;
  h_unlock(&h);
  branch_record("wh3-h-adopt",
                "s_async=%llu|t_async=%llu|s_park_ret=%u|s_parked_targeted=%d|"
                "s_parked_other=%d|s_parked_target=%llu|ev_kind=%d|ev_conn=%d|ev_arg=%d|"
                "ev_ticket=%llu|expected_ticket=%llu|src_id=%llu",
                (unsigned long long)s.async, (unsigned long long)t_async, s_park.value,
                s_parked_targeted, s_parked_other, (unsigned long long)s_parked_target,
                adopt_kind, adopt_conn, adopt_arg, (unsigned long long)adopt_ticket,
                (unsigned long long)ticket2, (unsigned long long)src_id);
  obs_end();

  /* Phase 3: S applies SUB_REHOME_COMMIT, closes old source handle, drains EV_REHOME_FINISHED. */
  obs_begin("wh3-h-commit");
  u32_res s_commit = call_u32(np_uv_ctx_run_nowait(s_handle));
  if (!s_commit.ok) setup_fail("H S commit", "run_nowait IO.Error");
  evt es[64];
  int en = drain_events(s_handle, es, 64);
  evt fin = {0, 0, 0, 0};
  int fin_found = 0;
  for (int i = 0; i < en; i++)
    if (es[i].kind == WH_EV_REHOME_FINISHED && !fin_found) {
      fin = es[i];
      fin_found = 1;
    }
  int source_closed = close_count_window(accepted_handle);
  branch_record("wh3-h-commit",
                "s_async=%llu|src_id=%llu|s_commit_ret=%u|ev_kind=%u|ev_conn=%u|"
                "ev_arg=%u|ev_ticket=%llu|expected_ticket=%llu|accepted_handle=%llu|"
                "source_closed=%d",
                (unsigned long long)s.async, (unsigned long long)src_id, s_commit.value,
                fin.kind, fin.conn, fin.arg, (unsigned long long)fin.ticket,
                (unsigned long long)ticket3, (unsigned long long)accepted_handle, source_closed);
  obs_end();

  /* Phase 4: round trip on the moved connection. */
  const char peer_payload[] = "H-MOVED";
  const char reply[] = "H-REPLY";
  char peer_expected[64], reply_expected[64];
  to_hex((const unsigned char *)peer_payload, (int)(sizeof peer_payload - 1), peer_expected,
         sizeof peer_expected);
  to_hex((const unsigned char *)reply, (int)(sizeof reply - 1), reply_expected,
         sizeof reply_expected);
  h_lock(&h);
  h.write_done = 0;
  h.reply_go = 0;
  h.reply_len = sizeof reply - 1;
  h_unlock(&h);
  h_send_cmd(&h, 3);
  h_lock(&h);
  while (!h.write_done) pthread_cond_wait(&h.cv, &h.mu);
  h_unlock(&h);
  unsigned char pbuf[128];
  int plen = peer_read_now(s.peer_fd, pbuf, sizeof pbuf);
  char peer_hex[300];
  to_hex(pbuf, plen, peer_hex, sizeof peer_hex);
  if (send_all(s.peer_fd, (const unsigned char *)reply, sizeof reply - 1) != 0)
    setup_fail("H reply send", "send failed");
  h_lock(&h);
  h.reply_go = 1;
  pthread_cond_broadcast(&h.cv);
  while (!h.done) pthread_cond_wait(&h.cv, &h.mu);
  int new_id = h.new_id;
  int wkind = h.write_ev_kind;
  uint32_t wconn = h.write_ev_conn;
  uint32_t warg = h.write_ev_arg;
  int rkind = h.reply_ev_kind;
  uint32_t rconn = h.reply_ev_conn;
  uint32_t rarg = h.reply_ev_arg;
  char reply_hex[256];
  snprintf(reply_hex, sizeof reply_hex, "%s", h.reply_hex);
  h_unlock(&h);
  branch_record("wh3-h-roundtrip",
                "new_id=%d|write_ev_kind=%d|write_ev_conn=%u|write_ev_arg=%u|"
                "peer_hex=%s|expected_peer_hex=%s|read_ev_kind=%d|read_ev_conn=%u|"
                "read_ev_arg=%u|taken_hex=%s|expected_reply_hex=%s|submitted_peer_hex=%s",
                new_id, wkind, wconn, warg, peer_hex, peer_expected, rkind, rconn, rarg,
                reply_hex, reply_expected, peer_expected);

  /* Phase 5: free both contexts. */
  h_send_cmd(&h, 4);
  h_wait_done(&h);
  int t_free_ret = 0;
  h_lock(&h);
  t_free_ret = h.t_free_ret;
  h_unlock(&h);
  u32_res s_free = call_u32(np_uv_ctx_free(s_handle));
  if (s_free.ok && s_free.value == 1) s.freed = 1;
  branch_record("wh3-h-free",
                "s_free_ret=%u|t_free_ret=%d",
                s_free.value, t_free_ret);
  obs_end();
  h_send_cmd(&h, 99);
  pthread_join(tth, NULL);
  unregister_ctx(&h.tctx);
  unregister_ctx(&s);
  if (s.peer_fd >= 0) {
    close(s.peer_fd);
    s.peer_fd = -1;
  }
  (void)accepted_handle;
}

static void run_wh3(void) {
  obs_end();
  wh3_a_read();
  wh3_a_write();
  wh3_a_writev();
  wh3_a_shutdown();
  wh3_a_close();
  wh3_a_stop_listener();
  wh3_a_connect();
  wh3_b_wheel_wake();
  wh3_b_stop_accepts();
  wh3_c_read();
  wh3_c_write();
  wh3_c_writev();
  wh3_c_shutdown();
  wh3_c_close();
  wh3_c_wheel_wake();
  wh3_c_stop_listener();
  ctx_info dctx;
  memset(&dctx, 0, sizeof dctx);
  wh3_d_stop(&dctx);
  wh3_j_after_close(&dctx);
  wh3_e_stop();
  wh3_f_unparked();
  wh3_f_parked();
  wh3_g_unparked();
  wh3_g_parked();
  wh3_h_rehome();
  wh3_i_free_live();
  wh3_i_free_stopped();
}

int main(int argc, char **argv) {
  if (argc != 2) {
    g_sel = "?";
    setup_fail("usage", "driver expects one selector: WH1, WH2 or WH3");
  }
  g_sel = argv[1];
  signal(SIGPIPE, SIG_IGN);
  lean_initialize_runtime_module();
  if (strcmp(g_sel, "WH1") == 0) run_wh1();
  else if (strcmp(g_sel, "WH2") == 0) run_wh2();
  else if (strcmp(g_sel, "WH3") == 0) run_wh3();
  else setup_fail("selector", "unknown selector");
  return 0;
}
