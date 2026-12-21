/* Link-time fixture for tests/wake-handshake-write-contract.md.
 *
 * Drives the socket shim's exported np_uv_ctx_* C ABI in one process over a real nonzero shim
 * context, a real loopback listener and connection, and a raw loopback peer fd.  Pass-through
 * link wrappers for malloc, realloc, calloc, memcpy, uv_try_write, uv_write, uv_run, uv_listen
 * and uv_accept forward every real call; they only buffer observations in fixed static arrays
 * while an observation window is open and emit them after the window closes.  No wrapper
 * substitutes a return value, suppresses a call, invents an event or changes bytes.
 *
 * Records, one line per line on stdout:
 *   WH|<selector>|event=raw|window=<w>|kind=<k>|seq=<n>|<kind-specific key=value fields>
 *   WH|<selector>|event=branch|name=<branch>|<key>=<value>|...
 * A setup failure prints one event=setup line and exits 2.  The driver completes its branches
 * and exits 0; the shell script parses records strictly and evaluates the relations.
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
#include <unistd.h>

/* Real libuv entry points and shim exports. -Wl,--wrap redirects each call site to __wrap_*. */
struct uv_loop_s;
struct uv_stream_s;
struct uv_write_s;
struct uv_handle_s;
typedef struct { char *base; size_t len; } uv_buf_t;
typedef void (*uv_write_cb)(struct uv_write_s *, int);
typedef void (*uv_connection_cb)(struct uv_stream_s *, int);

extern int uv_fileno(const struct uv_handle_s *handle, int *fd);

extern void *__real_malloc(size_t n);
extern void *__real_realloc(void *p, size_t n);
extern void *__real_calloc(size_t n, size_t elem);
extern void *__real_memcpy(void *dst, const void *src, size_t n);
extern void *__real___memcpy_chk(void *dst, const void *src, size_t n, size_t destlen);
extern int __real_uv_try_write(struct uv_stream_s *stream, const uv_buf_t bufs[],
                               unsigned int nbufs);
extern int __real_uv_write(struct uv_write_s *req, struct uv_stream_s *stream,
                           const uv_buf_t bufs[], unsigned int nbufs, uv_write_cb cb);
extern int __real_uv_run(struct uv_loop_s *loop, int mode);
extern int __real_uv_listen(struct uv_stream_s *stream, int backlog, uv_connection_cb cb);
extern int __real_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client);

extern void lean_initialize_runtime_module(void);

extern lean_object *np_uv_ctx_new(void);
extern lean_object *np_uv_ctx_bind_owner(uint64_t handle);
extern lean_object *np_uv_ctx_free(uint64_t handle);
extern lean_object *np_uv_ctx_run_nowait(uint64_t handle);
extern lean_object *np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms);
extern lean_object *np_uv_ctx_events_ticketed(uint64_t handle);
extern lean_object *np_uv_ctx_write_t(uint64_t handle, uint32_t full_id, lean_object *bytes,
                                      uint64_t ticket);
extern lean_object *np_uv_ctx_writev_t(uint64_t handle, uint32_t full_id, lean_object *chunks,
                                       uint64_t ticket);
extern lean_object *np_uv_ctx_shutdown_t(uint64_t handle, uint32_t full_id, uint64_t ticket);
extern lean_object *np_uv_ctx_start(uint64_t handle, uint32_t port);

#define EV_ACCEPT 1
#define EV_WRITE 3
#define EV_SHUTDOWN 4

static const char *g_sel = "?";

/* --- record output and setup failure ---------------------------------------------------------- */

static pthread_mutex_t g_out_mu = PTHREAD_MUTEX_INITIALIZER;

static void setup_fail(const char *what, const char *detail) {
  pthread_mutex_lock(&g_out_mu);
  printf("WH|%s|event=setup|what=%s|detail=%s\n", g_sel, what, detail == NULL ? "" : detail);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
  exit(2);
}

static void branch_record(const char *name, const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  char body[32768];
  int n = vsnprintf(body, sizeof body, fmt, ap);
  va_end(ap);
  if (n < 0 || (size_t)n >= sizeof body) setup_fail("record", "branch record too long");
  pthread_mutex_lock(&g_out_mu);
  printf("WH|%s|event=branch|name=%s|%s\n", g_sel, name, body);
  fflush(stdout);
  pthread_mutex_unlock(&g_out_mu);
}

/* --- pass-through observer and in-memory window buffer ---------------------------------------- */

enum {
  REK_ALLOC = 1,
  REK_MEMCPY,
  REK_TRY_WRITE,
  REK_UV_WRITE,
  REK_UV_RUN,
  REK_UV_LISTEN,
  REK_UV_ACCEPT
};

enum { ALLOC_MALLOC = 1, ALLOC_REALLOC, ALLOC_CALLOC };

#define MAX_RAW 2048

typedef struct {
  int kind;
  uint64_t seq;
  uint64_t a, b, c, d;
  int64_t ret;
  int op;
} raw_rec;

static pthread_mutex_t g_obs_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_win_open;
static const char *g_win_name;
static uint64_t g_obs_seq;
static raw_rec g_events[MAX_RAW];
static int g_events_n;
static int g_overflow;
static uint64_t g_last_accepted;

static raw_rec g_saved[MAX_RAW];
static int g_saved_n;

static int obs_record(int kind, uint64_t a, uint64_t b, uint64_t c, uint64_t d, int64_t ret,
                      int op) {
  int idx = -1;
  pthread_mutex_lock(&g_obs_mu);
  if (g_win_open) {
    if (g_events_n < MAX_RAW) {
      idx = g_events_n++;
      raw_rec *r = &g_events[idx];
      r->kind = kind;
      r->seq = ++g_obs_seq;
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
  return idx;
}

static void obs_set_ret(int idx, int64_t ret) {
  if (idx < 0) return;
  pthread_mutex_lock(&g_obs_mu);
  g_events[idx].ret = ret;
  pthread_mutex_unlock(&g_obs_mu);
}

static void obs_begin(const char *name) {
  pthread_mutex_lock(&g_obs_mu);
  if (g_win_open) {
    pthread_mutex_unlock(&g_obs_mu);
    setup_fail("observer", "nested observation window");
  }
  g_win_name = name;
  g_win_open = 1;
  g_obs_seq = 0;
  g_events_n = 0;
  g_overflow = 0;
  pthread_mutex_unlock(&g_obs_mu);
}

static void obs_end(void) {
  pthread_mutex_lock(&g_obs_mu);
  if (!g_win_open) {
    pthread_mutex_unlock(&g_obs_mu);
    setup_fail("observer", "window is not open");
  }
  g_win_open = 0;
  const char *win = g_win_name;
  int n = g_events_n;
  int overflow = g_overflow;
  pthread_mutex_unlock(&g_obs_mu);
  if (overflow) setup_fail("observer", "raw event buffer overflow in window");
  for (int i = 0; i < n; i++) {
    const raw_rec *r = &g_events[i];
    switch (r->kind) {
      case REK_ALLOC: {
        const char *op = r->op == ALLOC_MALLOC ? "malloc"
                           : r->op == ALLOC_REALLOC ? "realloc"
                           : r->op == ALLOC_CALLOC ? "calloc"
                           : "?";
        printf("WH|%s|event=raw|window=%s|kind=alloc|seq=%llu|op=%s|ptr=%llu|size=%llu\n",
               g_sel, win, (unsigned long long)r->seq, op, (unsigned long long)r->a,
               (unsigned long long)r->b);
        break;
      }
      case REK_MEMCPY:
        printf("WH|%s|event=raw|window=%s|kind=memcpy|seq=%llu|dst=%llu|src=%llu|len=%llu\n",
               g_sel, win, (unsigned long long)r->seq, (unsigned long long)r->a,
               (unsigned long long)r->b, (unsigned long long)r->c);
        break;
      case REK_TRY_WRITE:
        printf("WH|%s|event=raw|window=%s|kind=try_write|seq=%llu|stream=%llu|base=%llu|"
               "len=%llu|ret=%lld\n",
               g_sel, win, (unsigned long long)r->seq, (unsigned long long)r->a,
               (unsigned long long)r->b, (unsigned long long)r->c, (long long)r->ret);
        break;
      case REK_UV_WRITE:
        printf("WH|%s|event=raw|window=%s|kind=uv_write|seq=%llu|req=%llu|stream=%llu|"
               "base=%llu|len=%llu|ret=%lld\n",
               g_sel, win, (unsigned long long)r->seq, (unsigned long long)r->a,
               (unsigned long long)r->b, (unsigned long long)r->c, (unsigned long long)r->d,
               (long long)r->ret);
        break;
      case REK_UV_RUN:
        printf("WH|%s|event=raw|window=%s|kind=uv_run|seq=%llu|loop=%llu|mode=%llu\n", g_sel, win,
               (unsigned long long)r->seq, (unsigned long long)r->a, (unsigned long long)r->b);
        break;
      case REK_UV_LISTEN:
        printf("WH|%s|event=raw|window=%s|kind=uv_listen|seq=%llu|stream=%llu|backlog=%llu|"
               "ret=%lld\n",
               g_sel, win, (unsigned long long)r->seq, (unsigned long long)r->a,
               (unsigned long long)r->b, (long long)r->ret);
        break;
      case REK_UV_ACCEPT:
        printf("WH|%s|event=raw|window=%s|kind=uv_accept|seq=%llu|server=%llu|client=%llu\n",
               g_sel, win, (unsigned long long)r->seq, (unsigned long long)r->a,
               (unsigned long long)r->b);
        break;
      default:
        fflush(stdout);
        setup_fail("observer", "unknown raw event kind");
        break;
    }
  }
  fflush(stdout);
}

static void save_last_window(void) {
  pthread_mutex_lock(&g_obs_mu);
  if (g_events_n > MAX_RAW) {
    pthread_mutex_unlock(&g_obs_mu);
    setup_fail("observer", "saved window overflow");
  }
  g_saved_n = g_events_n;
  pthread_mutex_unlock(&g_obs_mu);
  if (g_saved_n > 0)
    __real_memcpy(g_saved, g_events, (size_t)g_saved_n * sizeof(raw_rec));
}

void *__wrap_malloc(size_t n) {
  void *p = __real_malloc(n);
  obs_record(REK_ALLOC, (uint64_t)(uintptr_t)p, (uint64_t)n, 0, 0, 0, ALLOC_MALLOC);
  return p;
}

void *__wrap_realloc(void *ptr, size_t n) {
  void *p = __real_realloc(ptr, n);
  obs_record(REK_ALLOC, (uint64_t)(uintptr_t)p, (uint64_t)n, 0, 0, 0, ALLOC_REALLOC);
  return p;
}

void *__wrap_calloc(size_t n, size_t elem) {
  void *p = __real_calloc(n, elem);
  size_t sz = n * elem;
  obs_record(REK_ALLOC, (uint64_t)(uintptr_t)p, (uint64_t)sz, 0, 0, 0, ALLOC_CALLOC);
  return p;
}

void *__wrap_memcpy(void *dst, const void *src, size_t n) {
  obs_record(REK_MEMCPY, (uint64_t)(uintptr_t)dst, (uint64_t)(uintptr_t)src, (uint64_t)n, 0, 0, 0);
  return __real_memcpy(dst, src, n);
}

void *__wrap___memcpy_chk(void *dst, const void *src, size_t n, size_t destlen) {
  obs_record(REK_MEMCPY, (uint64_t)(uintptr_t)dst, (uint64_t)(uintptr_t)src, (uint64_t)n, 0, 0, 0);
  return __real___memcpy_chk(dst, src, n, destlen);
}

int __wrap_uv_try_write(struct uv_stream_s *stream, const uv_buf_t bufs[],
                        unsigned int nbufs) {
  uint64_t base = (bufs != NULL && nbufs > 0) ? (uint64_t)(uintptr_t)bufs[0].base : 0;
  uint64_t len = (bufs != NULL && nbufs > 0) ? (uint64_t)bufs[0].len : 0;
  int idx = obs_record(REK_TRY_WRITE, (uint64_t)(uintptr_t)stream, base, len, 0, 0, 0);
  int rc = __real_uv_try_write(stream, bufs, nbufs);
  obs_set_ret(idx, (int64_t)rc);
  return rc;
}

int __wrap_uv_write(struct uv_write_s *req, struct uv_stream_s *stream,
                    const uv_buf_t bufs[], unsigned int nbufs, uv_write_cb cb) {
  uint64_t base = (bufs != NULL && nbufs > 0) ? (uint64_t)(uintptr_t)bufs[0].base : 0;
  uint64_t len = (bufs != NULL && nbufs > 0) ? (uint64_t)bufs[0].len : 0;
  int idx = obs_record(REK_UV_WRITE, (uint64_t)(uintptr_t)req, (uint64_t)(uintptr_t)stream, base,
                       len, 0, 0);
  int rc = __real_uv_write(req, stream, bufs, nbufs, cb);
  obs_set_ret(idx, (int64_t)rc);
  return rc;
}

int __wrap_uv_run(struct uv_loop_s *loop, int mode) {
  obs_record(REK_UV_RUN, (uint64_t)(uintptr_t)loop, (uint64_t)(int64_t)mode, 0, 0, 0, 0);
  return __real_uv_run(loop, mode);
}

int __wrap_uv_listen(struct uv_stream_s *stream, int backlog, uv_connection_cb cb) {
  int idx = obs_record(REK_UV_LISTEN, (uint64_t)(uintptr_t)stream, (uint64_t)(int64_t)backlog, 0, 0,
                       0, 0);
  int rc = __real_uv_listen(stream, backlog, cb);
  obs_set_ret(idx, (int64_t)rc);
  return rc;
}

int __wrap_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client) {
  int rc = __real_uv_accept(server, client);
  if (rc == 0) {
    pthread_mutex_lock(&g_obs_mu);
    g_last_accepted = (uint64_t)(uintptr_t)client;
    pthread_mutex_unlock(&g_obs_mu);
    obs_record(REK_UV_ACCEPT, (uint64_t)(uintptr_t)server, (uint64_t)(uintptr_t)client, 0, 0, 0,
               0);
  }
  return rc;
}

/* --- window summaries ------------------------------------------------------------------------- */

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
  const raw_rec *trig = first_kind(ev, n, trigger_kind);
  *count = 0;
  *first_ptr = 0;
  *first_size = 0;
  if (trig == NULL) return;
  for (int i = 0; i < n; i++) {
    if (ev[i].kind != REK_ALLOC || ev[i].seq >= trig->seq) continue;
    if (*count == 0) {
      *first_ptr = ev[i].a;
      *first_size = ev[i].b;
    }
    (*count)++;
  }
}

static void alloc_ptr_match(const raw_rec *ev, int n, uint64_t ptr, uint64_t *count,
                            uint64_t *size) {
  *count = 0;
  *size = 0;
  for (int i = 0; i < n; i++) {
    if (ev[i].kind != REK_ALLOC || ev[i].a != ptr) continue;
    if (*count == 0) *size = ev[i].b;
    (*count)++;
  }
}

static int alloc_has_ptr(const raw_rec *ev, int n, uint64_t ptr) {
  for (int i = 0; i < n; i++)
    if (ev[i].kind == REK_ALLOC && ev[i].a == ptr) return 1;
  return 0;
}

static void memcpy_in_block(const raw_rec *ev, int n, uint64_t start, uint64_t end,
                            uint64_t *count, uint64_t *bytes) {
  *count = 0;
  *bytes = 0;
  for (int i = 0; i < n; i++) {
    if (ev[i].kind != REK_MEMCPY) continue;
    uint64_t dst = ev[i].a;
    uint64_t len = ev[i].c;
    if (len == 0) continue;
    if (dst >= start && dst <= end && len <= end - dst) {
      (*count)++;
      *bytes += len;
    }
  }
}

static int memcpy_overlap_count(const raw_rec *ev, int n, uint64_t start, uint64_t end) {
  int c = 0;
  for (int i = 0; i < n; i++) {
    if (ev[i].kind != REK_MEMCPY) continue;
    uint64_t len = ev[i].c;
    if (len == 0) continue;
    uint64_t dst = ev[i].a;
    uint64_t src = ev[i].b;
    int over = (dst < end && dst + len > start) || (src < end && src + len > start);
    if (over) c++;
  }
  return c;
}

/* --- Lean result and event readers ------------------------------------------------------------ */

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
  if (n > 0) memcpy(lean_sarray_cptr(a), p, n);
  return a;
}

static void bytes_to_hex(const unsigned char *p, size_t n, char *out) {
  static const char *digits = "0123456789abcdef";
  for (size_t i = 0; i < n; i++) {
    out[i * 2] = digits[p[i] >> 4];
    out[i * 2 + 1] = digits[p[i] & 15];
  }
  out[n * 2] = '\0';
}

static uint64_t fnv1a64(const unsigned char *p, size_t n) {
  uint64_t h = 1469598103934665603ULL;
  for (size_t i = 0; i < n; i++) {
    h ^= (uint64_t)p[i];
    h *= 1099511628211ULL;
  }
  return h;
}

static void hash_hex(const unsigned char *p, size_t n, char out[17]) {
  snprintf(out, 17, "%016llx", (unsigned long long)fnv1a64(p, n));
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

static uint64_t current_accepted(void) {
  pthread_mutex_lock(&g_obs_mu);
  uint64_t v = g_last_accepted;
  pthread_mutex_unlock(&g_obs_mu);
  return v;
}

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

static int peer_eof_now(int fd) {
  unsigned char b;
  ssize_t n;
  do {
    n = recv(fd, &b, 1, MSG_DONTWAIT);
  } while (n < 0 && errno == EINTR);
  return n == 0;
}

static void ctx_prepare(ctx_t *c, int rcvbuf) {
  memset(c, 0, sizeof *c);
  c->peer_fd = -1;
  u64_res nr = call_u64(np_uv_ctx_new());
  if (!nr.ok || nr.value == 0) setup_fail("context new", "np_uv_ctx_new returned 0/IO.Error");
  c->handle = nr.value;
  u32_res bind = call_u32(np_uv_ctx_bind_owner(c->handle));
  if (!bind.ok || bind.value != 1)
    setup_fail("context bind", "np_uv_ctx_bind_owner did not return ok 1");
  u32_res sr = call_u32(np_uv_ctx_start(c->handle, 0));
  if (!sr.ok || sr.value == 0)
    setup_fail("listener start", "np_uv_ctx_start returned 0/IO.Error");
  c->port = sr.value;

  pthread_mutex_lock(&g_obs_mu);
  g_last_accepted = 0;
  pthread_mutex_unlock(&g_obs_mu);

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) setup_fail("peer socket", "socket failed");
  if (rcvbuf > 0) {
    if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof rcvbuf) != 0) {
      close(fd);
      setup_fail("peer socket", "setsockopt SO_RCVBUF failed");
    }
  }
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
  uint64_t accepted = current_accepted();
  if (accepted == 0) setup_fail("observer", "uv_accept did not record a client stream");
  if (rcvbuf > 0) {
    int fd_acc = -1;
    if (uv_fileno((const struct uv_handle_s *)(uintptr_t)accepted, &fd_acc) != 0 || fd_acc < 0)
      setup_fail("observer", "uv_fileno failed on the accepted connection stream");
    int sndbuf = rcvbuf;
    if (setsockopt(fd_acc, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof sndbuf) != 0)
      setup_fail("observer", "setsockopt SO_SNDBUF failed on the accepted connection");
  }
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

static evt drive_until_evt(ctx_t *c, uint32_t want_kind, uint32_t want_conn,
                           uint64_t want_ticket) {
  evt found = {0, 0, 0, 0};
  int got = 0;
  while (!got) {
    u32_res rr = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
    if (!rr.ok) setup_fail("event drive", "run_once_timeout returned IO.Error");
    evt es[32];
    int n = drain_events(c->handle, es, 32);
    for (int j = 0; j < n; j++) {
      if (es[j].kind == want_kind && es[j].conn == want_conn && es[j].ticket == want_ticket &&
          !got) {
        found = es[j];
        got = 1;
      }
    }
  }
  if (!got) setup_fail("event drive", "requested event was not produced");
  return found;
}

static void drive_collect(ctx_t *c, size_t expected_len, int want_events, evt *evs,
                          int max_events, int *ev_n, unsigned char *got, size_t cap,
                          size_t *got_len) {
  *ev_n = 0;
  *got_len = 0;
  for (;;) {
    peer_read_all_now(c->peer_fd, got, cap, got_len);
    evt tmp[32];
    int dn = drain_events(c->handle, tmp, 32);
    for (int i = 0; i < dn && *ev_n < max_events; i++) evs[(*ev_n)++] = tmp[i];
    if (*ev_n >= want_events && *got_len >= expected_len) {
      peer_read_all_now(c->peer_fd, got, cap, got_len);
      break;
    }
    u32_res rr = call_u32(np_uv_ctx_run_once_timeout(c->handle, 100));
    if (!rr.ok) setup_fail("peer drive", "run_once_timeout returned IO.Error");
  }
}

static void mutate_chunks(lean_object *chunks) {
  size_t k = lean_array_size(chunks);
  for (size_t i = 0; i < k; i++) {
    lean_object *b = lean_array_get_core(chunks, i);
    size_t n = lean_sarray_size(b);
    unsigned char *p = lean_sarray_cptr(b);
    for (size_t j = 0; j < n; j++) p[j] = 0;
  }
}

static void check_alloc(const void *p, const char *what) {
  if (p == NULL) setup_fail("allocation", what);
}

/* --- WH6 -------------------------------------------------------------------------------------- */

static void run_wh6_full(void) {
  ctx_t c;
  ctx_prepare(&c, 0);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x6101;
  const unsigned char expected[12] = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66,
                                      0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc};
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(expected, 5));
  chunks = lean_array_push(chunks, sarray(expected + 5, 7));
  char exp_hex[25];
  bytes_to_hex(expected, sizeof expected, exp_hex);

  obs_begin("wh6-full-submit");
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket));
  obs_end();
  save_last_window();

  mutate_chunks(chunks);
  int mutated = 1;

  obs_begin("wh6-full-apply");
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  unsigned char got[80];
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);
  char peer_hex[200];
  bytes_to_hex(got, got_len, peer_hex);

  const raw_rec *tr = first_kind(g_events, g_events_n, REK_TRY_WRITE);
  uint64_t try_base = tr ? tr->b : 0;
  uint64_t pre_cnt = 0, pre_ptr = 0, pre_size = 0;
  pre_alloc_info(g_events, g_events_n, REK_TRY_WRITE, &pre_cnt, &pre_ptr, &pre_size);
  uint64_t match_cnt = 0, match_size = 0;
  alloc_ptr_match(g_saved, g_saved_n, try_base, &match_cnt, &match_size);
  int64_t tr_ret = tr ? tr->ret : 0;
  uint64_t tr_mag = tr_ret < 0 ? (uint64_t)(-tr_ret) : (uint64_t)tr_ret;

  branch_record(
      "wh6-full",
      "conn=%u|ticket=%llu|submit_ret=%u|apply_ret=%u|total=12|block_ptr=%llu|"
      "subm_match_count=%llu|subm_match_size=%llu|pre_try_alloc_count=%llu|"
      "pre_try_alloc_ptr=%llu|pre_try_alloc_size=%llu|try_write_count=%d|try_stream=%llu|"
      "accepted_stream=%llu|try_base=%llu|try_len=%llu|try_ret_negative=%d|"
      "try_ret_magnitude=%llu|uv_write_count=%d|ev_count=%d|ev_kind=%u|ev_conn=%u|ev_arg=%u|"
      "ev_ticket=%llu|expected_hex=%s|peer_hex=%s|mutated=%d",
      conn, (unsigned long long)ticket, sub.value, app.value, (unsigned long long)try_base,
      (unsigned long long)match_cnt, (unsigned long long)match_size, (unsigned long long)pre_cnt,
      (unsigned long long)pre_ptr, (unsigned long long)pre_size,
      count_kind(g_events, g_events_n, REK_TRY_WRITE), (unsigned long long)(tr ? tr->a : 0),
      (unsigned long long)acc, (unsigned long long)try_base, (unsigned long long)(tr ? tr->c : 0),
      tr_ret < 0 ? 1 : 0, (unsigned long long)tr_mag,
      count_kind(g_events, g_events_n, REK_UV_WRITE), en, en > 0 ? es[0].kind : 0,
      en > 0 ? es[0].conn : 0, en > 0 ? es[0].arg : 0, (unsigned long long)(en > 0 ? es[0].ticket : 0),
      exp_hex, peer_hex, mutated);

  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_wh6_plain(void) {
  ctx_t c;
  ctx_prepare(&c, 0);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x6111;
  const unsigned char expected[9] = {0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09};
  lean_object *payload = sarray(expected, sizeof expected);
  char exp_hex[24];
  bytes_to_hex(expected, sizeof expected, exp_hex);

  obs_begin("wh6-plain-submit");
  u32_res sub = call_u32(np_uv_ctx_write_t(c.handle, conn, payload, ticket));
  obs_end();
  save_last_window();

  obs_begin("wh6-plain-apply");
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  unsigned char got[80];
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);
  char peer_hex[200];
  bytes_to_hex(got, got_len, peer_hex);

  uint64_t pre_cnt = 0, pre_ptr = 0, pre_size = 0;
  pre_alloc_info(g_events, g_events_n, REK_UV_WRITE, &pre_cnt, &pre_ptr, &pre_size);
  const raw_rec *uw = first_kind(g_events, g_events_n, REK_UV_WRITE);
  uint64_t req = uw ? uw->a : 0;
  uint64_t base = uw ? uw->c : 0;
  int from_heap = alloc_has_ptr(g_events, g_events_n, req);
  uint64_t match_cnt = 0, match_size = 0;
  alloc_ptr_match(g_saved, g_saved_n, base, &match_cnt, &match_size);

  branch_record(
      "wh6-plain",
      "conn=%u|ticket=%llu|submit_ret=%u|apply_ret=%u|accepted_stream=%llu|total=9|"
      "block_ptr=%llu|subm_match_count=%llu|subm_match_size=%llu|pre_write_alloc_count=%llu|"
      "pre_write_alloc_ptr=%llu|pre_write_alloc_size=%llu|uv_write_count=%d|uv_write_req=%llu|"
      "uv_write_req_from_heap=%d|uv_write_stream=%llu|uv_write_base=%llu|uv_write_len=%llu|"
      "ev_count=%d|ev_kind=%u|ev_conn=%u|ev_arg=%u|ev_ticket=%llu|expected_hex=%s|peer_hex=%s",
      conn, (unsigned long long)ticket, sub.value, app.value, (unsigned long long)acc,
      (unsigned long long)base, (unsigned long long)match_cnt, (unsigned long long)match_size,
      (unsigned long long)pre_cnt, (unsigned long long)pre_ptr, (unsigned long long)pre_size,
      count_kind(g_events, g_events_n, REK_UV_WRITE), (unsigned long long)req, from_heap,
      (unsigned long long)(uw ? uw->b : 0), (unsigned long long)base,
      (unsigned long long)(uw ? uw->d : 0), en, en > 0 ? es[0].kind : 0, en > 0 ? es[0].conn : 0,
      en > 0 ? es[0].arg : 0, (unsigned long long)(en > 0 ? es[0].ticket : 0), exp_hex, peer_hex);

  lean_dec(payload);
  ctx_cleanup(&c);
}

static void run_wh6_partial(void) {
  ctx_t c;
  ctx_prepare(&c, 4096);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket1 = 0x6121, ticket2 = 0x6122;
  size_t large_half = 524288;
  size_t large_total = 1048576;
  size_t tail_total = 12;
  size_t expected_len = large_total + tail_total;
  unsigned char *expected = malloc(expected_len);
  check_alloc(expected, "partial expected buffer");
  for (size_t i = 0; i < large_half; i++) expected[i] = 0x41;
  for (size_t i = 0; i < large_half; i++) expected[large_half + i] = 0x42;
  for (size_t i = 0; i < tail_total; i++) expected[large_total + i] = (unsigned char)(0x01 + i);

  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(expected, large_half));
  chunks = lean_array_push(chunks, sarray(expected + large_half, large_half));

  obs_begin("wh6-partial-submit");
  u32_res sub1 = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket1));
  obs_end();
  save_last_window();

  obs_begin("wh6-partial-apply");
  u32_res app1 = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  evt pre_es[8];
  int ev_before_tail = drain_events(c.handle, pre_es, 8);

  const raw_rec *tr = first_kind(g_events, g_events_n, REK_TRY_WRITE);
  const raw_rec *uw = first_kind(g_events, g_events_n, REK_UV_WRITE);
  uint64_t try_base = tr ? tr->b : 0;
  uint64_t pre_cnt = 0, pre_ptr = 0, pre_size = 0;
  pre_alloc_info(g_events, g_events_n, REK_TRY_WRITE, &pre_cnt, &pre_ptr, &pre_size);
  uint64_t req = uw ? uw->a : 0;
  int from_heap = alloc_has_ptr(g_events, g_events_n, req);
  uint64_t match_cnt = 0, match_size = 0;
  alloc_ptr_match(g_saved, g_saved_n, try_base, &match_cnt, &match_size);
  int64_t tr_ret = tr ? tr->ret : 0;
  uint64_t tr_mag = tr_ret < 0 ? (uint64_t)(-tr_ret) : (uint64_t)tr_ret;
  uint64_t p_try_stream = tr ? tr->a : 0;
  uint64_t p_try_len = tr ? tr->c : 0;
  uint64_t p_uw_stream = uw ? uw->b : 0;
  uint64_t p_uw_base = uw ? uw->c : 0;
  uint64_t p_uw_len = uw ? uw->d : 0;
  uint64_t p_uw_req = req;
  int p_req_heap = from_heap;
  int p_uvw_count = count_kind(g_events, g_events_n, REK_UV_WRITE);
  int p_try_count = count_kind(g_events, g_events_n, REK_TRY_WRITE);

  lean_object *tail_chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  tail_chunks = lean_array_push(tail_chunks, sarray(expected + large_total, 6));
  tail_chunks = lean_array_push(tail_chunks, sarray(expected + large_total + 6, 6));

  obs_begin("wh6-partial-tail-submit");
  u32_res tail_sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, tail_chunks, ticket2));
  obs_end();
  save_last_window();

  obs_begin("wh6-partial-tail-apply");
  u32_res tail_app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  uint64_t t_pre_cnt = 0, t_pre_ptr = 0, t_pre_size = 0;
  pre_alloc_info(g_events, g_events_n, REK_UV_WRITE, &t_pre_cnt, &t_pre_ptr, &t_pre_size);
  const raw_rec *tuw = first_kind(g_events, g_events_n, REK_UV_WRITE);
  uint64_t t_req = tuw ? tuw->a : 0;
  uint64_t t_base = tuw ? tuw->c : 0;
  int t_req_heap = alloc_has_ptr(g_events, g_events_n, t_req);
  uint64_t t_match_cnt = 0, t_match_size = 0;
  alloc_ptr_match(g_saved, g_saved_n, t_base, &t_match_cnt, &t_match_size);
  uint64_t t_stream = tuw ? tuw->b : 0;
  uint64_t t_len = tuw ? tuw->d : 0;
  int t_uvw_count = count_kind(g_events, g_events_n, REK_UV_WRITE);

  unsigned char *got = malloc(expected_len + 64);
  check_alloc(got, "partial peer buffer");
  evt evs[16];
  int ev_n = 0;
  size_t got_len = 0;
  drive_collect(&c, expected_len, 2, evs, 16, &ev_n, got, expected_len + 64, &got_len);

  int peer_exact = (got_len == expected_len) && bytes_equal(got, expected, expected_len);
  char peer_hash[17], expected_hash[17];
  hash_hex(got, got_len, peer_hash);
  hash_hex(expected, expected_len, expected_hash);
  char tail_exp_hex[25], tail_peer_hex[25];
  bytes_to_hex(expected + large_total, tail_total, tail_exp_hex);
  unsigned char tail_peer[12];
  memset(tail_peer, 0, sizeof tail_peer);
  if (got_len >= tail_total)
    for (size_t i = 0; i < tail_total; i++) tail_peer[i] = got[got_len - tail_total + i];
  bytes_to_hex(tail_peer, tail_total, tail_peer_hex);

  branch_record(
      "wh6-partial",
      "conn=%u|ticket1=%llu|ticket2=%llu|submit1_ret=%u|apply1_ret=%u|accepted_stream=%llu|"
      "total=%llu|block_ptr=%llu|subm_match_count=%llu|subm_match_size=%llu|"
      "pre_try_alloc_count=%llu|pre_try_alloc_ptr=%llu|pre_try_alloc_size=%llu|"
      "try_write_count=%d|try_stream=%llu|try_base=%llu|try_len=%llu|try_ret_negative=%d|"
      "try_ret_magnitude=%llu|uv_write_count=%d|uv_write_req=%llu|uv_write_req_from_heap=%d|"
      "uv_write_stream=%llu|uv_write_base=%llu|uv_write_len=%llu|ev_before_tail=%d|"
      "tail_submit_ret=%u|tail_apply_ret=%u|tail_total=%llu|tail_block_ptr=%llu|"
      "tail_subm_match_count=%llu|tail_subm_match_size=%llu|tail_pre_write_alloc_count=%llu|"
      "tail_pre_write_alloc_ptr=%llu|tail_pre_write_alloc_size=%llu|tail_uv_write_count=%d|"
      "tail_uv_write_req=%llu|tail_uv_write_req_from_heap=%d|tail_uv_write_stream=%llu|"
      "tail_uv_write_base=%llu|tail_uv_write_len=%llu|ev_count=%d|ev1_kind=%u|ev1_conn=%u|"
      "ev1_arg=%u|ev1_ticket=%llu|ev2_kind=%u|ev2_conn=%u|ev2_arg=%u|ev2_ticket=%llu|"
      "peer_len=%llu|expected_len=%llu|peer_hash=%s|expected_hash=%s|peer_exact=%d|"
      "tail_expected_hex=%s|tail_peer_hex=%s",
      conn, (unsigned long long)ticket1, (unsigned long long)ticket2, sub1.value, app1.value,
      (unsigned long long)acc, (unsigned long long)large_total, (unsigned long long)try_base,
      (unsigned long long)match_cnt, (unsigned long long)match_size, (unsigned long long)pre_cnt,
      (unsigned long long)pre_ptr, (unsigned long long)pre_size, p_try_count,
      (unsigned long long)p_try_stream, (unsigned long long)try_base,
      (unsigned long long)p_try_len, tr_ret < 0 ? 1 : 0, (unsigned long long)tr_mag, p_uvw_count,
      (unsigned long long)p_uw_req, p_req_heap, (unsigned long long)p_uw_stream,
      (unsigned long long)p_uw_base, (unsigned long long)p_uw_len, ev_before_tail,
      tail_sub.value, tail_app.value, (unsigned long long)tail_total, (unsigned long long)t_base,
      (unsigned long long)t_match_cnt, (unsigned long long)t_match_size,
      (unsigned long long)t_pre_cnt, (unsigned long long)t_pre_ptr,
      (unsigned long long)t_pre_size, t_uvw_count, (unsigned long long)t_req, t_req_heap,
      (unsigned long long)t_stream, (unsigned long long)t_base, (unsigned long long)t_len, ev_n,
      ev_n > 0 ? evs[0].kind : 0,
      ev_n > 0 ? evs[0].conn : 0, ev_n > 0 ? evs[0].arg : 0,
      (unsigned long long)(ev_n > 0 ? evs[0].ticket : 0), ev_n > 1 ? evs[1].kind : 0,
      ev_n > 1 ? evs[1].conn : 0, ev_n > 1 ? evs[1].arg : 0,
      (unsigned long long)(ev_n > 1 ? evs[1].ticket : 0), (unsigned long long)got_len,
      (unsigned long long)expected_len, peer_hash, expected_hash, peer_exact, tail_exp_hex,
      tail_peer_hex);

  lean_dec(chunks);
  lean_dec(tail_chunks);
  free(expected);
  free(got);
  ctx_cleanup(&c);
}

static void run_wh6_error(void) {
  ctx_t c;
  ctx_prepare(&c, 0);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket_s = 0x6131;
  uint64_t ticket_err = 0x6132;
  const unsigned char expected[12] = {0x71, 0x72, 0x73, 0x74, 0x75, 0x76,
                                      0x77, 0x78, 0x79, 0x7a, 0x7b, 0x7c};
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(expected, 5));
  chunks = lean_array_push(chunks, sarray(expected + 5, 7));

  u32_res sret = call_u32(np_uv_ctx_shutdown_t(c.handle, conn, ticket_s));
  evt sev = drive_until_evt(&c, EV_SHUTDOWN, conn, ticket_s);
  int eof_before = peer_eof_now(c.peer_fd);

  obs_begin("wh6-error-submit");
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket_err));
  obs_end();
  save_last_window();

  obs_begin("wh6-error-apply");
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  unsigned char tmpbuf[64];
  size_t peer_bytes = 0;
  peer_read_all_now(c.peer_fd, tmpbuf, sizeof tmpbuf, &peer_bytes);
  int eof_after = peer_eof_now(c.peer_fd);

  const raw_rec *tr = first_kind(g_events, g_events_n, REK_TRY_WRITE);
  uint64_t pre_cnt = 0, pre_ptr = 0, pre_size = 0;
  pre_alloc_info(g_events, g_events_n, REK_TRY_WRITE, &pre_cnt, &pre_ptr, &pre_size);
  int64_t tr_ret = tr ? tr->ret : 0;
  uint64_t tr_mag = tr_ret < 0 ? (uint64_t)(-tr_ret) : (uint64_t)tr_ret;
  int is_eagain = (tr_ret == -11) ? 1 : 0;

  branch_record(
      "wh6-error",
      "conn=%u|ticket_shutdown=%llu|ticket_err=%llu|shutdown_ev_kind=%u|"
      "shutdown_ev_conn=%u|shutdown_ev_arg=%u|shutdown_ev_ticket=%llu|submit_ret=%u|"
      "apply_ret=%u|accepted_stream=%llu|total=12|try_write_count=%d|try_stream=%llu|"
      "try_len=%llu|try_ret_negative=%d|try_ret_is_eagain=%d|try_ret_magnitude=%llu|"
      "pre_try_alloc_count=%llu|pre_try_alloc_ptr=%llu|pre_try_alloc_size=%llu|"
      "uv_write_count=%d|ev_count=%d|ev_kind=%u|ev_conn=%u|ev_arg=%u|ev_ticket=%llu|"
      "peer_eof_before=%d|peer_eof=%d|peer_bytes=%llu",
      conn, (unsigned long long)ticket_s, (unsigned long long)ticket_err, sev.kind, sev.conn,
      sev.arg, (unsigned long long)sev.ticket, sret.value, sub.value, (unsigned long long)acc,
      count_kind(g_events, g_events_n, REK_TRY_WRITE), (unsigned long long)(tr ? tr->a : 0),
      (unsigned long long)(tr ? tr->c : 0), tr_ret < 0 ? 1 : 0, is_eagain,
      (unsigned long long)tr_mag, (unsigned long long)pre_cnt, (unsigned long long)pre_ptr,
      (unsigned long long)pre_size, count_kind(g_events, g_events_n, REK_UV_WRITE), en,
      en > 0 ? es[0].kind : 0, en > 0 ? es[0].conn : 0, en > 0 ? es[0].arg : 0,
      (unsigned long long)(en > 0 ? es[0].ticket : 0), eof_before, eof_after,
      (unsigned long long)peer_bytes);

  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_wh6(void) {
  run_wh6_full();
  run_wh6_plain();
  run_wh6_partial();
  run_wh6_error();
}

/* --- WH7 -------------------------------------------------------------------------------------- */

static void run_wh7_shape_a(void) {
  ctx_t c;
  ctx_prepare(&c, 0);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x7101;
  size_t total = 4040;
  const size_t sizes[4] = {17, 23, 0, 4000};
  const size_t offsets[4] = {0, 17, 40, 40};
  unsigned char *expected = malloc(total);
  check_alloc(expected, "shape a expected buffer");
  for (size_t i = 0; i < total; i++) expected[i] = (unsigned char)((i * 7 + 11) & 0xff);
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  for (int i = 0; i < 4; i++)
    chunks = lean_array_push(chunks, sarray(expected + offsets[i], sizes[i]));

  obs_begin("wh7-shape-a-submit");
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket));
  obs_end();
  save_last_window();

  mutate_chunks(chunks);
  int mutated = 1;

  obs_begin("wh7-shape-a-apply");
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  unsigned char *got = malloc(total + 64);
  check_alloc(got, "shape a peer buffer");
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, total + 64, &got_len);

  const raw_rec *tr = first_kind(g_events, g_events_n, REK_TRY_WRITE);
  uint64_t try_base = tr ? tr->b : 0;
  uint64_t match_cnt = 0, match_size = 0;
  alloc_ptr_match(g_saved, g_saved_n, try_base, &match_cnt, &match_size);
  uint64_t subm_memcpy_cnt = 0, subm_memcpy_bytes = 0;
  memcpy_in_block(g_saved, g_saved_n, try_base, try_base + total, &subm_memcpy_cnt,
                  &subm_memcpy_bytes);
  int apply_overlap = memcpy_overlap_count(g_events, g_events_n, try_base, try_base + total);
  int64_t tr_ret = tr ? tr->ret : 0;
  uint64_t tr_mag = tr_ret < 0 ? (uint64_t)(-tr_ret) : (uint64_t)tr_ret;
  char *exp_hex = malloc(total * 2 + 1);
  char *peer_hex = malloc((total + 64) * 2 + 1);
  check_alloc(exp_hex, "shape a expected hex");
  check_alloc(peer_hex, "shape a peer hex");
  bytes_to_hex(expected, total, exp_hex);
  bytes_to_hex(got, got_len, peer_hex);

  branch_record(
      "wh7-shape-a",
      "conn=%u|ticket=%llu|submit_ret=%u|apply_ret=%u|accepted_stream=%llu|total=%llu|"
      "block_ptr=%llu|block_size=%llu|subm_match_count=%llu|subm_match_size=%llu|"
      "subm_memcpy_count=%llu|subm_memcpy_bytes=%llu|apply_block_memcpy_count=%d|"
      "try_write_count=%d|try_stream=%llu|try_base=%llu|try_len=%llu|try_ret_negative=%d|"
      "try_ret_magnitude=%llu|uv_write_count=%d|ev_count=%d|ev_kind=%u|ev_conn=%u|ev_arg=%u|"
      "ev_ticket=%llu|expected_hex=%s|peer_hex=%s|peer_len=%llu|expected_len=%llu|mutated=%d",
      conn, (unsigned long long)ticket, sub.value, app.value, (unsigned long long)acc,
      (unsigned long long)total, (unsigned long long)try_base,
      (unsigned long long)(match_cnt == 1 ? match_size : 0), (unsigned long long)match_cnt,
      (unsigned long long)match_size, (unsigned long long)subm_memcpy_cnt,
      (unsigned long long)subm_memcpy_bytes, apply_overlap,
      count_kind(g_events, g_events_n, REK_TRY_WRITE), (unsigned long long)(tr ? tr->a : 0),
      (unsigned long long)try_base, (unsigned long long)(tr ? tr->c : 0), tr_ret < 0 ? 1 : 0,
      (unsigned long long)tr_mag, count_kind(g_events, g_events_n, REK_UV_WRITE), en,
      en > 0 ? es[0].kind : 0, en > 0 ? es[0].conn : 0, en > 0 ? es[0].arg : 0,
      (unsigned long long)(en > 0 ? es[0].ticket : 0), exp_hex, peer_hex,
      (unsigned long long)got_len, (unsigned long long)total, mutated);

  free(exp_hex);
  free(peer_hex);
  free(got);
  free(expected);
  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_wh7_shape_b(void) {
  ctx_t c;
  ctx_prepare(&c, 0);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x7102;
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(NULL, 0));
  chunks = lean_array_push(chunks, sarray(NULL, 0));

  obs_begin("wh7-shape-b-submit");
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket));
  obs_end();
  save_last_window();

  obs_begin("wh7-shape-b-apply");
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  evt es[8];
  int en = drain_events(c.handle, es, 8);
  unsigned char got[64];
  size_t got_len = 0;
  peer_read_all_now(c.peer_fd, got, sizeof got, &got_len);

  branch_record(
      "wh7-shape-b",
      "conn=%u|ticket=%llu|submit_ret=%u|apply_ret=%u|accepted_stream=%llu|total=0|"
      "block_ptr=0|block_size=0|subm_block_memcpy_count=0|apply_try_write_count=%d|"
      "apply_uv_write_count=%d|ev_count=%d|ev_kind=%u|ev_conn=%u|ev_arg=%u|ev_ticket=%llu|"
      "peer_len=%llu|peer_empty=%d",
      conn, (unsigned long long)ticket, sub.value, app.value, (unsigned long long)acc,
      count_kind(g_events, g_events_n, REK_TRY_WRITE),
      count_kind(g_events, g_events_n, REK_UV_WRITE), en, en > 0 ? es[0].kind : 0,
      en > 0 ? es[0].conn : 0, en > 0 ? es[0].arg : 0,
      (unsigned long long)(en > 0 ? es[0].ticket : 0), (unsigned long long)got_len,
      got_len == 0 ? 1 : 0);

  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_wh7_shape_c(void) {
  ctx_t c;
  ctx_prepare(&c, 4096);
  uint64_t acc = current_accepted();
  uint32_t conn = c.conn_id;
  uint64_t ticket = 0x7103;
  size_t half = 524288;
  size_t total = 1048576;
  unsigned char *expected = malloc(total);
  check_alloc(expected, "shape c expected buffer");
  for (size_t i = 0; i < half; i++) expected[i] = 0x43;
  for (size_t i = 0; i < half; i++) expected[half + i] = 0x44;
  lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(0));
  chunks = lean_array_push(chunks, sarray(expected, half));
  chunks = lean_array_push(chunks, sarray(expected + half, half));

  obs_begin("wh7-shape-c-submit");
  u32_res sub = call_u32(np_uv_ctx_writev_t(c.handle, conn, chunks, ticket));
  obs_end();
  save_last_window();

  obs_begin("wh7-shape-c-apply");
  u32_res app = call_u32(np_uv_ctx_run_once_timeout(c.handle, 100));
  obs_end();

  const raw_rec *tr = first_kind(g_events, g_events_n, REK_TRY_WRITE);
  const raw_rec *uw = first_kind(g_events, g_events_n, REK_UV_WRITE);
  uint64_t try_base = tr ? tr->b : 0;
  uint64_t match_cnt = 0, match_size = 0;
  alloc_ptr_match(g_saved, g_saved_n, try_base, &match_cnt, &match_size);
  uint64_t subm_memcpy_cnt = 0, subm_memcpy_bytes = 0;
  memcpy_in_block(g_saved, g_saved_n, try_base, try_base + total, &subm_memcpy_cnt,
                  &subm_memcpy_bytes);
  int apply_overlap = memcpy_overlap_count(g_events, g_events_n, try_base, try_base + total);
  int64_t tr_ret = tr ? tr->ret : 0;
  uint64_t tr_mag = tr_ret < 0 ? (uint64_t)(-tr_ret) : (uint64_t)tr_ret;
  int try_count = count_kind(g_events, g_events_n, REK_TRY_WRITE);
  int uvw_count = count_kind(g_events, g_events_n, REK_UV_WRITE);
  uint64_t try_stream = tr ? tr->a : 0;
  uint64_t try_len = tr ? tr->c : 0;
  uint64_t uvw_stream = uw ? uw->b : 0;
  uint64_t uvw_base = uw ? uw->c : 0;
  uint64_t uvw_len = uw ? uw->d : 0;

  unsigned char *got = malloc(total + 64);
  check_alloc(got, "shape c peer buffer");
  evt evs[16];
  int ev_n = 0;
  size_t got_len = 0;
  drive_collect(&c, total, 1, evs, 16, &ev_n, got, total + 64, &got_len);

  int peer_exact = (got_len == total) && bytes_equal(got, expected, total);
  char peer_hash[17], expected_hash[17];
  hash_hex(got, got_len, peer_hash);
  hash_hex(expected, total, expected_hash);

  branch_record(
      "wh7-shape-c",
      "conn=%u|ticket=%llu|submit_ret=%u|apply_ret=%u|accepted_stream=%llu|total=%llu|"
      "block_ptr=%llu|block_size=%llu|subm_match_count=%llu|subm_match_size=%llu|"
      "subm_memcpy_count=%llu|subm_memcpy_bytes=%llu|apply_block_memcpy_count=%d|"
      "try_write_count=%d|try_stream=%llu|try_base=%llu|try_len=%llu|try_ret_negative=%d|"
      "try_ret_magnitude=%llu|uv_write_count=%d|uv_write_stream=%llu|uv_write_base=%llu|"
      "uv_write_len=%llu|ev_count=%d|ev_kind=%u|ev_conn=%u|ev_arg=%u|ev_ticket=%llu|"
      "peer_len=%llu|expected_len=%llu|peer_hash=%s|expected_hash=%s|peer_exact=%d",
      conn, (unsigned long long)ticket, sub.value, app.value, (unsigned long long)acc,
      (unsigned long long)total, (unsigned long long)try_base,
      (unsigned long long)(match_cnt == 1 ? match_size : 0), (unsigned long long)match_cnt,
      (unsigned long long)match_size, (unsigned long long)subm_memcpy_cnt,
      (unsigned long long)subm_memcpy_bytes, apply_overlap, try_count,
      (unsigned long long)try_stream, (unsigned long long)try_base,
      (unsigned long long)try_len, tr_ret < 0 ? 1 : 0, (unsigned long long)tr_mag, uvw_count,
      (unsigned long long)uvw_stream, (unsigned long long)uvw_base,
      (unsigned long long)uvw_len, ev_n, ev_n > 0 ? evs[0].kind : 0,
      ev_n > 0 ? evs[0].conn : 0, ev_n > 0 ? evs[0].arg : 0,
      (unsigned long long)(ev_n > 0 ? evs[0].ticket : 0), (unsigned long long)got_len,
      (unsigned long long)total, peer_hash, expected_hash, peer_exact);

  free(got);
  free(expected);
  lean_dec(chunks);
  ctx_cleanup(&c);
}

static void run_wh7(void) {
  run_wh7_shape_a();
  run_wh7_shape_b();
  run_wh7_shape_c();
  branch_record("wh7-decision",
                "decision=keep-copy-reject-borrow|no_timing_threshold=1|shape_a_total=4040|"
                "shape_b_total=0|shape_c_total=1048576");
}

int main(int argc, char **argv) {
  if (argc != 2) {
    g_sel = "?";
    setup_fail("usage", "driver expects one selector: WH6 or WH7");
  }
  g_sel = argv[1];
  signal(SIGPIPE, SIG_IGN);
  lean_initialize_runtime_module();
  if (strcmp(g_sel, "WH6") == 0)
    run_wh6();
  else if (strcmp(g_sel, "WH7") == 0)
    run_wh7();
  else
    setup_fail("selector", "unknown selector");
  return 0;
}
