/* Wake-handshake measurement instrument.
 *
 * Drives the socket shim's exported `np_uv_ctx_*` ABI over a real loopback listener and accepted
 * connection. The link-wrapped libuv/allocation observers forward every call to the real
 * implementation; they only count or record calls inside the selected measurement window. No
 * observer substitutes a mode, synthesizes an event or changes shim behavior. The parked scenario
 * holds the owner's real `uv_run(UV_RUN_ONCE)` at wrapper entry with a Condvar gate until a foreign
 * thread records its send count.
 *
 * Modes:
 *   wake <iterations>   prints `whbench|c-wake|iterations=<N>|samplesNs=<comma list>`
 *   counts              prints one `whbench|counts|scenario=<name>|...` line per scenario
 * A setup failure prints `whbench|setup-error|what=<what>|detail=<detail>` and exits 2.
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* Real libuv entry points and shim exports. `-Wl,--wrap` redirects each call site to __wrap_*. */
struct uv_loop_s;
struct uv_async_s;
struct uv_timer_s;
struct uv_handle_s;
struct uv_stream_s;
struct uv_write_s;
typedef struct { char *base; size_t len; } uv_buf_t;
typedef void (*uv_async_cb)(struct uv_async_s *);
typedef void (*uv_timer_cb)(struct uv_timer_s *);
typedef void (*uv_close_cb)(struct uv_handle_s *);
typedef void (*uv_write_cb)(struct uv_write_s *, int);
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

extern void *__real_malloc(size_t n);
extern void *__real_realloc(void *p, size_t n);
extern void *__real_calloc(size_t n, size_t elem);
extern void *__real_memcpy(void *dst, const void *src, size_t n);
extern void *__real___memcpy_chk(void *dst, const void *src, size_t n, size_t destlen);
extern int __real_uv_try_write(struct uv_stream_s *stream, const uv_buf_t bufs[],
                               unsigned int nbufs);
extern int __real_uv_write(struct uv_write_s *req, struct uv_stream_s *stream,
                           const uv_buf_t bufs[], unsigned int nbufs, uv_write_cb cb);

extern void lean_initialize_runtime_module(void);

extern lean_object *np_uv_ctx_new(void);
extern lean_object *np_uv_ctx_bind_owner(uint64_t handle);
extern lean_object *np_uv_ctx_free(uint64_t handle);
extern lean_object *np_uv_ctx_run_nowait(uint64_t handle);
extern lean_object *np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms);
extern lean_object *np_uv_ctx_wheel_wake(uint64_t handle);
extern lean_object *np_uv_ctx_events_ticketed(uint64_t handle);
extern lean_object *np_uv_ctx_writev_t(uint64_t handle, uint32_t full_id, lean_object *chunks,
                                       uint64_t ticket);
extern lean_object *np_uv_ctx_start(uint64_t handle, uint32_t port);

#define EV_ACCEPT 1
#define EV_WRITE 3
#define UV_RUN_ONCE 1
#define UV_RUN_NOWAIT 2

/* --- output and setup failure ----------------------------------------------------------------- */

static pthread_mutex_t g_out_mu = PTHREAD_MUTEX_INITIALIZER;

static void setup_fail(const char *what, const char *detail) {
  pthread_mutex_lock(&g_out_mu);
  printf("whbench|setup-error|what=%s|detail=%s\n", what, detail == NULL ? "" : detail);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
  exit(2);
}

static void counts_line(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  char body[4096];
  int n = vsnprintf(body, sizeof body, fmt, ap);
  va_end(ap);
  if (n < 0 || (size_t)n >= sizeof body) setup_fail("record", "counts record too long");
  pthread_mutex_lock(&g_out_mu);
  printf("whbench|counts|%s\n", body);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
}

/* --- observer state --------------------------------------------------------------------------- */

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;

/* Nonzero in `counts` mode; `wake` mode forwards real calls without observer work. */
static int g_observe;

static uint64_t g_loop_handle;
static uint64_t g_async_handle;
static uint64_t g_wheel_handle;

static int g_send_targeted;
static int g_send_other;
static int g_run_once;
static int g_run_nowait;
static int g_run_other;
static int g_timer_starts;
static int g_timer_stops;

static uint64_t g_parked_loop;
static int g_parked_armed;
static int g_parked_entered;
static int g_parked_release;

/* --- observed allocation and write-request window --------------------------------------------- */

enum { REK_ALLOC = 1, REK_MEMCPY, REK_TRY_WRITE, REK_UV_WRITE };
enum { ALLOC_MALLOC = 1, ALLOC_REALLOC, ALLOC_CALLOC };

#define MAX_RAW 2048

typedef struct {
  int kind;
  uint64_t a, b, c, d;
  int64_t ret;
  int op;
} raw_rec;

static pthread_mutex_t g_obs_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_win_active;
static int g_obs_flag;
static raw_rec g_events[MAX_RAW];
static int g_events_n;
static int g_overflow;
static raw_rec g_saved[MAX_RAW];
static int g_saved_n;

static void obs_record(int kind, uint64_t a, uint64_t b, uint64_t c, uint64_t d, int64_t ret,
                       int op) {
  pthread_mutex_lock(&g_obs_mu);
  if (g_win_active) {
    if (g_events_n < MAX_RAW) {
      raw_rec *r = &g_events[g_events_n++];
      r->kind = kind;
      r->a = a;
      r->b = b;
      r->c = c;
      r->d = d;
      r->ret = ret;
      r->op = op;
    } else {
      g_overflow = 1;
    }
  }
  pthread_mutex_unlock(&g_obs_mu);
}

static void obs_set_ret(int idx, int64_t ret) {
  if (idx < 0) return;
  pthread_mutex_lock(&g_obs_mu);
  g_events[idx].ret = ret;
  pthread_mutex_unlock(&g_obs_mu);
}

static void obs_begin(void) {
  pthread_mutex_lock(&g_obs_mu);
  if (g_win_active) {
    pthread_mutex_unlock(&g_obs_mu);
    setup_fail("observer", "nested observation window");
  }
  g_win_active = 1;
  g_events_n = 0;
  g_overflow = 0;
  __atomic_store_n(&g_obs_flag, 1, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&g_obs_mu);
}

static void obs_end(void) {
  __atomic_store_n(&g_obs_flag, 0, __ATOMIC_RELEASE);
  pthread_mutex_lock(&g_obs_mu);
  if (!g_win_active) {
    pthread_mutex_unlock(&g_obs_mu);
    setup_fail("observer", "window is not open");
  }
  int overflow = g_overflow;
  g_win_active = 0;
  pthread_mutex_unlock(&g_obs_mu);
  if (overflow) setup_fail("observer", "raw event buffer overflow in window");
}

static void save_last_window(void) {
  pthread_mutex_lock(&g_obs_mu);
  if (g_events_n > MAX_RAW) {
    pthread_mutex_unlock(&g_obs_mu);
    setup_fail("observer", "saved window overflow");
  }
  g_saved_n = g_events_n;
  if (g_saved_n > 0) __real_memcpy(g_saved, g_events, (size_t)g_saved_n * sizeof(raw_rec));
  pthread_mutex_unlock(&g_obs_mu);
}

/* --- pass-through wrappers -------------------------------------------------------------------- */

int __wrap_uv_loop_init(struct uv_loop_s *loop) {
  int rc = __real_uv_loop_init(loop);
  if (__atomic_load_n(&g_observe, __ATOMIC_RELAXED)) {
    pthread_mutex_lock(&g_mu);
    g_loop_handle = (uint64_t)(uintptr_t)loop;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

int __wrap_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async, uv_async_cb cb) {
  int rc = __real_uv_async_init(loop, async, cb);
  if (__atomic_load_n(&g_observe, __ATOMIC_RELAXED)) {
    pthread_mutex_lock(&g_mu);
    g_async_handle = (uint64_t)(uintptr_t)async;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

int __wrap_uv_timer_init(struct uv_loop_s *loop, struct uv_timer_s *timer) {
  int rc = __real_uv_timer_init(loop, timer);
  if (__atomic_load_n(&g_observe, __ATOMIC_RELAXED)) {
    pthread_mutex_lock(&g_mu);
    g_wheel_handle = (uint64_t)(uintptr_t)timer;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

static _Thread_local int tls_in_timer_start;

int __wrap_uv_timer_start(struct uv_timer_s *timer, uv_timer_cb cb, uint64_t timeout,
                          uint64_t repeat) {
  int observe = __atomic_load_n(&g_observe, __ATOMIC_RELAXED);
  if (observe) tls_in_timer_start = 1;
  int rc = __real_uv_timer_start(timer, cb, timeout, repeat);
  if (observe) {
    tls_in_timer_start = 0;
    pthread_mutex_lock(&g_mu);
    g_timer_starts++;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

int __wrap_uv_timer_stop(struct uv_timer_s *timer) {
  int rc = __real_uv_timer_stop(timer);
  if (__atomic_load_n(&g_observe, __ATOMIC_RELAXED) && !tls_in_timer_start) {
    pthread_mutex_lock(&g_mu);
    g_timer_stops++;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

void __wrap_uv_close(struct uv_handle_s *handle, uv_close_cb cb) { __real_uv_close(handle, cb); }

int __wrap_uv_async_send(struct uv_async_s *async) {
  int rc = __real_uv_async_send(async);
  if (__atomic_load_n(&g_observe, __ATOMIC_RELAXED)) {
    uint64_t target = (uint64_t)(uintptr_t)async;
    pthread_mutex_lock(&g_mu);
    if (g_async_handle != 0 && target == g_async_handle)
      g_send_targeted++;
    else
      g_send_other++;
    pthread_mutex_unlock(&g_mu);
  }
  return rc;
}

int __wrap_uv_run(struct uv_loop_s *loop, int mode) {
  if (__atomic_load_n(&g_observe, __ATOMIC_RELAXED)) {
    uint64_t lp = (uint64_t)(uintptr_t)loop;
    pthread_mutex_lock(&g_mu);
    if (mode == UV_RUN_ONCE)
      g_run_once++;
    else if (mode == UV_RUN_NOWAIT)
      g_run_nowait++;
    else
      g_run_other++;
    if (g_parked_armed && lp == g_parked_loop && mode == UV_RUN_ONCE) {
      g_parked_entered = 1;
      pthread_cond_broadcast(&g_cv);
      while (!g_parked_release) pthread_cond_wait(&g_cv, &g_mu);
      g_parked_armed = 0;
      g_parked_entered = 0;
      g_parked_release = 0;
    }
    pthread_mutex_unlock(&g_mu);
  }
  return __real_uv_run(loop, mode);
}

int __wrap_uv_listen(struct uv_stream_s *stream, int backlog, uv_connection_cb cb) {
  return __real_uv_listen(stream, backlog, cb);
}

int __wrap_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client) {
  return __real_uv_accept(server, client);
}

void *__wrap_malloc(size_t n) {
  void *p = __real_malloc(n);
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED))
    obs_record(REK_ALLOC, (uint64_t)(uintptr_t)p, (uint64_t)n, 0, 0, 0, ALLOC_MALLOC);
  return p;
}

void *__wrap_realloc(void *ptr, size_t n) {
  void *p = __real_realloc(ptr, n);
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED))
    obs_record(REK_ALLOC, (uint64_t)(uintptr_t)p, (uint64_t)n, 0, 0, 0, ALLOC_REALLOC);
  return p;
}

void *__wrap_calloc(size_t n, size_t elem) {
  void *p = __real_calloc(n, elem);
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED))
    obs_record(REK_ALLOC, (uint64_t)(uintptr_t)p, (uint64_t)(n * elem), 0, 0, 0, ALLOC_CALLOC);
  return p;
}

void *__wrap_memcpy(void *dst, const void *src, size_t n) {
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED))
    obs_record(REK_MEMCPY, (uint64_t)(uintptr_t)dst, (uint64_t)(uintptr_t)src, (uint64_t)n, 0, 0,
               0);
  return __real_memcpy(dst, src, n);
}

void *__wrap___memcpy_chk(void *dst, const void *src, size_t n, size_t destlen) {
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED))
    obs_record(REK_MEMCPY, (uint64_t)(uintptr_t)dst, (uint64_t)(uintptr_t)src, (uint64_t)n, 0, 0,
               0);
  return __real___memcpy_chk(dst, src, n, destlen);
}

int __wrap_uv_try_write(struct uv_stream_s *stream, const uv_buf_t bufs[],
                        unsigned int nbufs) {
  int idx = -1;
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED)) {
    uint64_t base = (bufs != NULL && nbufs > 0) ? (uint64_t)(uintptr_t)bufs[0].base : 0;
    uint64_t len = (bufs != NULL && nbufs > 0) ? (uint64_t)bufs[0].len : 0;
    obs_record(REK_TRY_WRITE, (uint64_t)(uintptr_t)stream, base, len, 0, 0, 0);
    pthread_mutex_lock(&g_obs_mu);
    idx = g_events_n > 0 ? g_events_n - 1 : -1;
    pthread_mutex_unlock(&g_obs_mu);
  }
  int rc = __real_uv_try_write(stream, bufs, nbufs);
  obs_set_ret(idx, (int64_t)rc);
  return rc;
}

int __wrap_uv_write(struct uv_write_s *req, struct uv_stream_s *stream, const uv_buf_t bufs[],
                    unsigned int nbufs, uv_write_cb cb) {
  int idx = -1;
  if (__atomic_load_n(&g_obs_flag, __ATOMIC_RELAXED)) {
    uint64_t base = (bufs != NULL && nbufs > 0) ? (uint64_t)(uintptr_t)bufs[0].base : 0;
    uint64_t len = (bufs != NULL && nbufs > 0) ? (uint64_t)bufs[0].len : 0;
    obs_record(REK_UV_WRITE, (uint64_t)(uintptr_t)req, (uint64_t)(uintptr_t)stream, base, len, 0,
               0);
    pthread_mutex_lock(&g_obs_mu);
    idx = g_events_n > 0 ? g_events_n - 1 : -1;
    pthread_mutex_unlock(&g_obs_mu);
  }
  int rc = __real_uv_write(req, stream, bufs, nbufs, cb);
  obs_set_ret(idx, (int64_t)rc);
  return rc;
}

/* --- counter snapshots and gates -------------------------------------------------------------- */

static void obs_reset_handles(void) {
  pthread_mutex_lock(&g_mu);
  g_loop_handle = 0;
  g_async_handle = 0;
  g_wheel_handle = 0;
  pthread_mutex_unlock(&g_mu);
}

static void obs_reset_counters(void) {
  pthread_mutex_lock(&g_mu);
  g_send_targeted = g_send_other = 0;
  g_run_once = g_run_nowait = g_run_other = 0;
  g_timer_starts = g_timer_stops = 0;
  pthread_mutex_unlock(&g_mu);
}

static void obs_reset_runs_timers(void) {
  pthread_mutex_lock(&g_mu);
  g_run_once = g_run_nowait = g_run_other = 0;
  g_timer_starts = g_timer_stops = 0;
  pthread_mutex_unlock(&g_mu);
}

static void snapshot_sends(int *targeted, int *other) {
  pthread_mutex_lock(&g_mu);
  *targeted = g_send_targeted;
  *other = g_send_other;
  pthread_mutex_unlock(&g_mu);
}

static void snapshot_runs_timers(int *once, int *nowait, int *starts, int *stops) {
  pthread_mutex_lock(&g_mu);
  *once = g_run_once;
  *nowait = g_run_nowait;
  *starts = g_timer_starts;
  *stops = g_timer_stops;
  pthread_mutex_unlock(&g_mu);
}

static void gate_arm(uint64_t loop) {
  pthread_mutex_lock(&g_mu);
  g_parked_loop = loop;
  g_parked_armed = 1;
  g_parked_entered = 0;
  g_parked_release = 0;
  pthread_mutex_unlock(&g_mu);
}

static void gate_disarm(void) {
  pthread_mutex_lock(&g_mu);
  g_parked_armed = 0;
  g_parked_entered = 0;
  g_parked_release = 0;
  pthread_mutex_unlock(&g_mu);
}

/* --- Lean results, events and byte helpers ---------------------------------------------------- */

typedef struct { int ok; uint32_t value; } u32_res;
typedef struct { int ok; uint64_t value; } u64_res;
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

static int call_wheel_raw(uint64_t h) {
  lean_object *r = np_uv_ctx_wheel_wake(h);
  return r == lean_box(0);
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

static lean_object *sarray(const unsigned char *p, size_t n) {
  lean_object *a = lean_alloc_sarray(1, n, n);
  if (n > 0) __real_memcpy(lean_sarray_cptr(a), p, n);
  return a;
}

static int bytes_equal(const unsigned char *a, const unsigned char *b, size_t n) {
  for (size_t i = 0; i < n; i++)
    if (a[i] != b[i]) return 0;
  return 1;
}

/* --- loopback context and peer helpers -------------------------------------------------------- */

typedef struct {
  uint64_t handle;
  uint32_t conn_id;
  uint32_t port;
  int peer_fd;
} ctx_t;

static void peer_read_all_now(int fd, unsigned char *buf, size_t cap, size_t *len) {
  while (*len < cap) {
    ssize_t n = recv(fd, buf + *len, cap - *len, MSG_DONTWAIT);
    if (n > 0) {
      *len += (size_t)n;
      continue;
    }
    if (n == 0) break;
    if (errno == EINTR) continue;
    break;
  }
}

static void ctx_prepare(ctx_t *c) {
  memset(c, 0, sizeof *c);
  c->peer_fd = -1;
  u64_res nr = call_u64(np_uv_ctx_new());
  if (!nr.ok || nr.value == 0) setup_fail("context new", "np_uv_ctx_new returned 0 or IO.Error");
  c->handle = nr.value;
  u32_res bind = call_u32(np_uv_ctx_bind_owner(c->handle));
  if (!bind.ok || bind.value != 1)
    setup_fail("context bind", "np_uv_ctx_bind_owner did not return 1");
  u32_res sr = call_u32(np_uv_ctx_start(c->handle, 0));
  if (!sr.ok || sr.value == 0)
    setup_fail("listener start", "np_uv_ctx_start returned 0 or IO.Error");
  c->port = sr.value;

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) setup_fail("peer socket", "socket failed");
  struct sockaddr_in a;
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET;
  a.sin_port = htons((uint16_t)c->port);
  a.sin_addr.s_addr = htonl(0x7F000001u);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) {
    close(fd);
    setup_fail("peer connect", "connect failed");
  }
  c->peer_fd = fd;

  int got = 0;
  for (int i = 0; i < 256 && !got; i++) {
    u32_res rr = call_u32(np_uv_ctx_run_nowait(c->handle));
    if (!rr.ok) setup_fail("accept drive", "run_nowait returned IO.Error");
    evt es[64];
    int n = drain_events(c->handle, es, 64);
    for (int j = 0; j < n; j++) {
      if (es[j].kind == EV_ACCEPT && es[j].conn != 0 && !got) {
        c->conn_id = es[j].conn;
        got = 1;
      }
    }
  }
  if (!got) setup_fail("accept drive", "no EV_ACCEPT for the loopback peer");
}

static void ctx_cleanup(ctx_t *c) {
  if (c->peer_fd >= 0) {
    close(c->peer_fd);
    c->peer_fd = -1;
  }
  if (c->handle != 0) {
    u32_res fr = call_u32(np_uv_ctx_free(c->handle));
    if (!fr.ok || fr.value != 1)
      setup_fail("context free", "np_uv_ctx_free did not return 1");
    c->handle = 0;
  }
}

static void clear_pending_for_park(ctx_t *c) {
  (void)call_wheel_raw(c->handle);
  u32_res rr = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
  if (!rr.ok) setup_fail("park settle", "run_once_timeout returned IO.Error");
  evt tmp[64];
  (void)drain_events(c->handle, tmp, 64);
}

static void require_handles(void) {
  pthread_mutex_lock(&g_mu);
  int ok = (g_loop_handle != 0 && g_async_handle != 0 && g_wheel_handle != 0);
  pthread_mutex_unlock(&g_mu);
  if (!ok) setup_fail("observer", "loop/async/wheel handle was not recorded");
}

/* --- window queries --------------------------------------------------------------------------- */

static const raw_rec *first_kind(const raw_rec *ev, int n, int kind) {
  for (int i = 0; i < n; i++)
    if (ev[i].kind == kind) return &ev[i];
  return NULL;
}

static int count_kind(const raw_rec *ev, int n, int kind) {
  int c = 0;
  for (int i = 0; i < n; i++)
    if (ev[i].kind == kind) c++;
  return c;
}

static void pre_alloc_info(const raw_rec *ev, int n, int trigger_kind, uint64_t *count,
                           uint64_t *first_ptr, uint64_t *first_size) {
  *count = 0;
  *first_ptr = 0;
  *first_size = 0;
  const raw_rec *trig = first_kind(ev, n, trigger_kind);
  if (trig == NULL) return;
  for (int i = 0; i < n; i++) {
    if (i >= (int)(trig - ev)) break;
    if (ev[i].kind != REK_ALLOC) continue;
    if (*count == 0) {
      *first_ptr = ev[i].a;
      *first_size = ev[i].b;
    }
    (*count)++;
  }
}

static void size_alloc_summary(const raw_rec *ev, int n, uint64_t size, uint64_t *count,
                               uint64_t *first_size) {
  *count = 0;
  *first_size = 0;
  for (int i = 0; i < n; i++) {
    if (ev[i].kind != REK_ALLOC || ev[i].b != size) continue;
    if (*count == 0) *first_size = ev[i].b;
    (*count)++;
  }
}

static void memcpy_summary(const raw_rec *ev, int n, uint64_t *count, uint64_t *bytes) {
  *count = 0;
  *bytes = 0;
  for (int i = 0; i < n; i++) {
    if (ev[i].kind != REK_MEMCPY) continue;
    (*count)++;
    *bytes += ev[i].c;
  }
}

/* --- c-wake measurement mode ------------------------------------------------------------------ */

static void run_wake(int iterations) {
  ctx_t c;
  ctx_prepare(&c);
  const unsigned char payload[16] = {0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
                                     0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f};
  uint64_t *samples = malloc((size_t)iterations * sizeof(uint64_t));
  if (samples == NULL) setup_fail("allocation", "sample array");

  for (int i = 0; i < iterations; i++) {
    uint64_t ticket = 0x510000ULL + (uint64_t)i;
    lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
    chunks = lean_array_push(chunks, sarray(payload, sizeof payload));
    u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, c.conn_id, chunks, ticket));
    if (!sub.ok || sub.value != 1)
      setup_fail("wake submit", "np_uv_ctx_writev_t did not return 1");
    u32_res setup = call_u32(np_uv_ctx_run_once_timeout(c.handle, 0));
    if (!setup.ok) setup_fail("wake setup", "run_once_timeout(0) returned IO.Error");

    struct timespec t0, t1;
    if (clock_gettime(CLOCK_MONOTONIC, &t0) != 0)
      setup_fail("clock", "clock_gettime start failed");
    u32_res meas = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
    if (clock_gettime(CLOCK_MONOTONIC, &t1) != 0)
      setup_fail("clock", "clock_gettime end failed");
    if (!meas.ok) setup_fail("wake measure", "run_once_timeout(100) returned IO.Error");
    int64_t ns = (int64_t)(t1.tv_sec - t0.tv_sec) * 1000000000LL +
                 (int64_t)(t1.tv_nsec - t0.tv_nsec);
    if (ns < 0) ns = 0;

    evt es[8];
    int en = drain_events(c.handle, es, 8);
    if (en != 1 || es[0].kind != EV_WRITE || es[0].conn != c.conn_id || es[0].arg != 0 ||
        es[0].ticket != ticket)
      setup_fail("wake event", "delivery was not exactly one EV_WRITE for the submission ticket");
    unsigned char got[64];
    size_t got_len = 0;
    peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);
    if (got_len != sizeof payload || !bytes_equal(got, payload, sizeof payload))
      setup_fail("wake peer", "peer did not receive the exact 16-byte payload");
    samples[i] = (uint64_t)ns;
    lean_dec(chunks);
  }

  printf("whbench|c-wake|iterations=%d|samplesNs=", iterations);
  for (int i = 0; i < iterations; i++) {
    if (i) putchar(',');
    printf("%llu", (unsigned long long)samples[i]);
  }
  putchar('\n');
  fflush(stdout);
  free(samples);
  ctx_cleanup(&c);
}

/* --- deterministic counts scenarios ----------------------------------------------------------- */

static void run_counts_owner_unparked_writev(void) {
  obs_reset_handles();
  ctx_t c;
  ctx_prepare(&c);
  require_handles();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x8101;
  const unsigned char payload[16] = {0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
                                     0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, 0x50};
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(payload, sizeof payload));

  obs_reset_counters();
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket));
  if (!sub.ok || sub.value != 1) setup_fail("counts submit", "writev_t did not return 1");
  int send_targeted = 0, send_other = 0;
  snapshot_sends(&send_targeted, &send_other);

  obs_reset_runs_timers();
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!app.ok) setup_fail("counts apply", "run_once_timeout returned IO.Error");
  int run_once = 0, run_nowait = 0, timer_starts = 0, timer_stops = 0;
  snapshot_runs_timers(&run_once, &run_nowait, &timer_starts, &timer_stops);

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  if (en != 1 || es[0].kind != EV_WRITE || es[0].conn != conn || es[0].arg != 0 ||
      es[0].ticket != ticket)
    setup_fail("counts event", "delivery was not exactly one EV_WRITE for the submission ticket");
  unsigned char got[64];
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);
  if (got_len != sizeof payload || !bytes_equal(got, payload, sizeof payload))
    setup_fail("counts peer", "peer did not receive the exact 16-byte payload");

  counts_line(
      "scenario=owner-unparked-writev|ctxHandle=%llu|conn=%u|ticket=%llu|submitRet=%u|"
      "applyRet=%u|sendTargeted=%d|sendOther=%d|uvRunOnce=%d|uvRunNowait=%d|wheelStartCount=%d|"
      "wheelStopCount=%d|evCount=%d|evKind=%u|evConn=%u|evArg=%u|evTicket=%llu|peerLen=%llu|"
      "expectedLen=16|peerExact=1",
      (unsigned long long)c.handle, conn, (unsigned long long)ticket, sub.value, app.value,
      send_targeted, send_other, run_once, run_nowait, timer_starts, timer_stops, en, es[0].kind,
      es[0].conn, es[0].arg, (unsigned long long)es[0].ticket, (unsigned long long)got_len);
  lean_dec(chunks);
  ctx_cleanup(&c);
}

typedef struct {
  ctx_t *c;
  uint32_t conn;
  uint64_t ticket;
  lean_object *chunks;
  u32_res res;
  int send_targeted;
  int send_other;
} foreign_args;

static void *parked_foreign_thread(void *p) {
  foreign_args *a = (foreign_args *)p;
  pthread_mutex_lock(&g_mu);
  while (!(g_parked_armed && g_parked_entered)) pthread_cond_wait(&g_cv, &g_mu);
  g_send_targeted = 0;
  g_send_other = 0;
  pthread_mutex_unlock(&g_mu);
  a->res = call_u32(np_uv_ctx_writev_t(a->c->handle, a->conn, a->chunks, a->ticket));
  pthread_mutex_lock(&g_mu);
  a->send_targeted = g_send_targeted;
  a->send_other = g_send_other;
  g_parked_release = 1;
  pthread_cond_broadcast(&g_cv);
  pthread_mutex_unlock(&g_mu);
  return NULL;
}

static void run_counts_parked_foreign_writev(void) {
  obs_reset_handles();
  ctx_t c;
  ctx_prepare(&c);
  require_handles();
  clear_pending_for_park(&c);
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x8201;
  const unsigned char payload[16] = {0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
                                     0x59, 0x5a, 0x5b, 0x5c, 0x5d, 0x5e, 0x5f, 0x60};
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(payload, sizeof payload));

  uint64_t loop_handle = 0;
  pthread_mutex_lock(&g_mu);
  loop_handle = g_loop_handle;
  pthread_mutex_unlock(&g_mu);
  if (loop_handle == 0) setup_fail("observer", "loop handle was not recorded");

  obs_reset_counters();
  gate_arm(loop_handle);
  foreign_args fa;
  memset(&fa, 0, sizeof fa);
  fa.c = &c;
  fa.conn = conn;
  fa.ticket = ticket;
  fa.chunks = chunks;
  pthread_t th;
  if (pthread_create(&th, NULL, parked_foreign_thread, &fa) != 0)
    setup_fail("parked thread", "pthread_create failed");
  u32_res park = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!park.ok) setup_fail("parked drive", "run_once_timeout returned IO.Error");
  pthread_join(th, NULL);
  gate_disarm();
  if (!fa.res.ok || fa.res.value != 1)
    setup_fail("parked foreign", "foreign writev_t did not return 1");

  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("parked next", "run_once_timeout returned IO.Error");
  evt es[8];
  int en = drain_events(c.handle, es, 8);
  if (en != 1 || es[0].kind != EV_WRITE || es[0].conn != conn || es[0].arg != 0 ||
      es[0].ticket != ticket)
    setup_fail("parked event", "delivery was not exactly one EV_WRITE for the submission ticket");
  unsigned char got[64];
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);
  if (got_len != sizeof payload || !bytes_equal(got, payload, sizeof payload))
    setup_fail("parked peer", "peer did not receive the exact 16-byte payload");

  counts_line(
      "scenario=parked-foreign-writev|ctxHandle=%llu|conn=%u|ticket=%llu|foreignRet=%u|"
      "sendTargeted=%d|sendOther=%d|parkedGateEntered=1|parkRet=%u|nextRet=%u|evCount=%d|"
      "evKind=%u|evConn=%u|evArg=%u|evTicket=%llu|peerLen=%llu|expectedLen=16|peerExact=1",
      (unsigned long long)c.handle, conn, (unsigned long long)ticket, fa.res.value,
      fa.send_targeted, fa.send_other, park.value, next.value, en, es[0].kind, es[0].conn,
      es[0].arg, (unsigned long long)es[0].ticket, (unsigned long long)got_len);
  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_counts_owner_unparked_wheel_wake(void) {
  obs_reset_handles();
  ctx_t c;
  ctx_prepare(&c);
  require_handles();

  obs_reset_counters();
  int wake_unit = call_wheel_raw(c.handle);
  int send_targeted = 0, send_other = 0;
  snapshot_sends(&send_targeted, &send_other);

  obs_reset_runs_timers();
  u32_res next = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  if (!next.ok) setup_fail("wheel wake next", "run_once_timeout returned IO.Error");
  int run_once = 0, run_nowait = 0, timer_starts = 0, timer_stops = 0;
  snapshot_runs_timers(&run_once, &run_nowait, &timer_starts, &timer_stops);

  counts_line(
      "scenario=owner-unparked-wheel-wake|ctxHandle=%llu|wheelWakeUnit=%d|sendTargeted=%d|"
      "sendOther=%d|nextOk=1|nextRet=%u|uvRunOnce=%d|uvRunNowait=%d|wheelStartCount=%d|"
      "wheelStopCount=%d",
      (unsigned long long)c.handle, wake_unit, send_targeted, send_other, next.value, run_once,
      run_nowait, timer_starts, timer_stops);
  ctx_cleanup(&c);
}

static void run_counts_writev_full_trywrite_alloc(void) {
  obs_reset_handles();
  ctx_t c;
  ctx_prepare(&c);
  require_handles();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x8401;
  const size_t first_len = 17;
  const size_t second_len = 23;
  const size_t total = first_len + second_len;
  unsigned char expected[40];
  for (size_t i = 0; i < total; i++) expected[i] = (unsigned char)((i * 5 + 9) & 0xff);
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(expected, first_len));
  chunks = lean_array_push(chunks, sarray(expected + first_len, second_len));

  obs_reset_counters();
  obs_begin();
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket));
  obs_end();
  save_last_window();
  if (!sub.ok || sub.value != 1) setup_fail("writev submit", "writev_t did not return 1");

  obs_begin();
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();
  if (!app.ok) setup_fail("writev apply", "run_once_timeout returned IO.Error");

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  if (en != 1 || es[0].kind != EV_WRITE || es[0].conn != conn || es[0].arg != 0 ||
      es[0].ticket != ticket)
    setup_fail("writev event", "delivery was not exactly one EV_WRITE for the submission ticket");
  unsigned char got[128];
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);
  if (got_len != total || !bytes_equal(got, expected, total))
    setup_fail("writev peer", "peer did not receive the exact 40-byte payload");

  uint64_t block_count = 0, block_size = 0;
  size_alloc_summary(g_saved, g_saved_n, (uint64_t)total, &block_count, &block_size);
  uint64_t sub_memcpy_count = 0, sub_memcpy_bytes = 0;
  memcpy_summary(g_saved, g_saved_n, &sub_memcpy_count, &sub_memcpy_bytes);

  uint64_t pre_alloc_count = 0, pre_alloc_ptr = 0, pre_alloc_size = 0;
  pre_alloc_info(g_events, g_events_n, REK_TRY_WRITE, &pre_alloc_count, &pre_alloc_ptr,
                 &pre_alloc_size);
  const raw_rec *tr = first_kind(g_events, g_events_n, REK_TRY_WRITE);
  const raw_rec *uw = first_kind(g_events, g_events_n, REK_UV_WRITE);
  (void)uw;
  int try_count = count_kind(g_events, g_events_n, REK_TRY_WRITE);
  int uv_write_count = count_kind(g_events, g_events_n, REK_UV_WRITE);
  uint64_t try_len = tr ? tr->c : 0;
  int64_t try_ret = tr ? tr->ret : 0;

  counts_line(
      "scenario=writev-full-trywrite-alloc|ctxHandle=%llu|conn=%u|ticket=%llu|subSizes=17+23|"
      "total=40|submitRet=%u|applyRet=%u|blockAllocCount=%llu|blockAllocSize=%llu|"
      "submitMemcpyCount=%llu|submitMemcpyBytes=%llu|preTryAllocCount=%llu|preTryAllocSize=%llu|"
      "tryWriteCount=%d|tryWriteLen=%llu|tryWriteRet=%lld|uvWriteCount=%d|evCount=%d|evKind=%u|"
      "evConn=%u|evArg=%u|evTicket=%llu|peerLen=%llu|expectedLen=40|peerExact=1",
      (unsigned long long)c.handle, conn, (unsigned long long)ticket, sub.value, app.value,
      (unsigned long long)block_count, (unsigned long long)block_size,
      (unsigned long long)sub_memcpy_count, (unsigned long long)sub_memcpy_bytes,
      (unsigned long long)pre_alloc_count, (unsigned long long)pre_alloc_size, try_count,
      (unsigned long long)try_len, (long long)try_ret, uv_write_count, en, es[0].kind, es[0].conn,
      es[0].arg, (unsigned long long)es[0].ticket, (unsigned long long)got_len);
  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_counts(void) {
  __atomic_store_n(&g_observe, 1, __ATOMIC_RELEASE);
  run_counts_owner_unparked_writev();
  run_counts_parked_foreign_writev();
  run_counts_owner_unparked_wheel_wake();
  run_counts_writev_full_trywrite_alloc();
  __atomic_store_n(&g_observe, 0, __ATOMIC_RELEASE);
}

int main(int argc, char **argv) {
  signal(SIGPIPE, SIG_IGN);
  lean_initialize_runtime_module();
  if (argc == 3 && strcmp(argv[1], "wake") == 0) {
    const char *p = argv[2];
    long n = 0;
    if (*p == '\0') setup_fail("usage", "wake expects an iteration count in 1..100000");
    for (; *p != '\0'; p++) {
      if (*p < '0' || *p > '9')
        setup_fail("usage", "wake expects an iteration count in 1..100000");
      n = n * 10 + (long)(*p - '0');
      if (n > 100000) setup_fail("usage", "wake expects an iteration count in 1..100000");
    }
    if (n < 1) setup_fail("usage", "wake expects an iteration count in 1..100000");
    run_wake((int)n);
    return 0;
  }
  if (argc == 2 && strcmp(argv[1], "counts") == 0) {
    run_counts();
    return 0;
  }
  setup_fail("usage", "usage: wake <iterations> | counts");
  return 2;
}
