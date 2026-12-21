/* Link-time fixture for the native registration and stale-handle contract,
 * tests/native-registration-contract.md.
 *
 * The fixture drives the shim's exported `np_uv_ctx_*` / `np_ctx_raw_*` C ABI from a temporary,
 * Lean-generated client. Every stale-handle scenario creates a context A, releases it through the
 * real `np_uv_ctx_free`, creates a successor B in the same retained backing slot, and then performs
 * the one external action the scenario names; the post-stop submission selectors (NR24–NR26) instead
 * use one live bound context with no same-slot successor. An allocator wrapper diverts only the
 * context's own allocation into the retained slot; every unrelated allocation and free is forwarded.
 * The pass-through observers (`uv_async_init`, `uv_async_send`, `uv_signal_start`, `uv_accept`,
 * `uv_getaddrinfo`, `uv_cancel`, `uv_run`) record and forward; none replaces shim behaviour and
 * none synthesizes a registration, a completion, or a failure. For NR30 and NR31 only, the
 * `uv_signal_init`/`uv_signal_start` fakes replace the setup call. NR31's fakes return one
 * configured status; the positive control forwards the real init and invokes the callback the shim
 * registered. NR30's init fake injects the status only for the target signal watch after the real
 * init, and its start fake forwards the real call without injecting a start error. NR30 also
 * brackets `uv_loop_init` so the child watcher libuv installs during loop initialization is
 * forwarded and counted separately from the target signal watch.
 *
 * Records, one per line on stdout: `NR|<selector>|<event>|<key>=<value>|...`.
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include <sched.h>

/* Real allocator, libuv and shim entry points. `-Wl,--wrap` turns each call site into __wrap_*. */
extern void *__real_malloc(size_t n);
extern void *__real_calloc(size_t n, size_t elem);
extern void __real_free(void *p);
extern int __real_dup(int fd);
extern lean_object *__real_np_uv_ctx_take(uint64_t handle, uint32_t idx, uint64_t count);
extern lean_object *lean_io_error_to_string(lean_object *e);
struct uv_loop_s;
struct uv_async_s;
struct uv_signal_s;
struct uv_stream_s;
struct uv_getaddrinfo_s;
struct addrinfo;
typedef void (*uv_async_cb)(struct uv_async_s *);
typedef void (*uv_signal_cb)(struct uv_signal_s *, int);
typedef void (*uv_getaddrinfo_cb)(struct uv_getaddrinfo_s *, int, struct addrinfo *);
extern int __real_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async, uv_async_cb cb);
extern int __real_uv_async_send(struct uv_async_s *async);
extern int __real_uv_loop_init(struct uv_loop_s *loop);
extern int __real_uv_signal_init(struct uv_loop_s *loop, struct uv_signal_s *handle);
extern int __real_uv_signal_start(struct uv_signal_s *handle, uv_signal_cb cb, int signum);
struct uv_handle_s;
typedef void (*uv_close_cb)(struct uv_handle_s *);
extern void uv_close(struct uv_handle_s *handle, uv_close_cb cb);
extern int __real_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client);
extern int __real_uv_run(struct uv_loop_s *loop, int mode);
extern void __real_uv_mutex_unlock(void *mutex);

extern lean_object *np_uv_ctx_new(void);
extern lean_object *np_uv_ctx_bind_owner(uint64_t handle);
extern lean_object *np_uv_ctx_free(uint64_t handle);
extern lean_object *np_uv_ctx_run_nowait(uint64_t handle);
extern lean_object *np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms);
extern lean_object *np_uv_ctx_wheel_wake(uint64_t handle);
extern lean_object *np_uv_ctx_signal_watch(uint64_t handle, uint32_t signum, uint32_t repeating);
extern lean_object *np_uv_ctx_stop(uint64_t handle);
extern lean_object *np_uv_ctx_events(uint64_t handle);
extern lean_object *np_uv_ctx_start(uint64_t handle, uint32_t port);
extern lean_object *np_uv_ctx_start_addr(uint64_t handle, uint32_t family, lean_object *addr,
                                          uint32_t port, uint32_t clear_ipv6_only);
extern lean_object *np_uv_ctx_start_group(uint64_t handle, uint32_t port, uint32_t force_handoff);
extern lean_object *np_uv_ctx_listener_mode(uint64_t handle);
extern lean_object *np_uv_ctx_add_accept_target(uint64_t acceptor, uint64_t target);
extern lean_object *np_uv_ctx_arm_accept(uint64_t handle);
extern lean_object *np_uv_ctx_stop_accepts(uint64_t handle);
extern lean_object *np_uv_ctx_stop_listener(uint64_t handle);
extern lean_object *np_uv_ctx_connect(uint64_t handle, uint32_t addr, uint32_t port, uint32_t token,
                                       uint32_t timeout_ms);
extern lean_object *np_uv_ctx_connect6(uint64_t handle, lean_object *addr, uint32_t port,
                                        uint32_t token, uint32_t timeout_ms);
extern lean_object *np_uv_ctx_take(uint64_t handle, uint32_t idx, uint64_t count);
extern lean_object *np_uv_ctx_read(uint64_t handle, uint32_t idx, uint64_t size);
extern lean_object *np_uv_ctx_write(uint64_t handle, uint32_t idx, lean_object *bytes);
extern lean_object *np_uv_ctx_writev(uint64_t handle, uint32_t idx, lean_object *chunks);
extern lean_object *np_uv_ctx_shutdown(uint64_t handle, uint32_t idx);
extern lean_object *np_uv_ctx_close(uint64_t handle, uint32_t idx);
extern lean_object *np_uv_ctx_peer_family(uint64_t handle, uint32_t idx);
extern lean_object *np_uv_ctx_peer_ipv4(uint64_t handle, uint32_t idx);
extern lean_object *np_uv_ctx_peer_ipv6(uint64_t handle, uint32_t idx);
extern lean_object *np_uv_ctx_peer_port(uint64_t handle, uint32_t idx);
extern lean_object *np_uv_ctx_resolve(uint64_t handle, lean_object *host, uint32_t token);
extern lean_object *np_uv_ctx_resolve_cancel(uint64_t handle, uint32_t token);
extern lean_object *np_uv_ctx_resolved(uint64_t handle, uint32_t token);
extern lean_object *np_uv_ctx_resolve_started(uint64_t handle);
extern lean_object *np_uv_ctx_resolve_live(uint64_t handle);
extern lean_object *np_uv_ctx_resolve_late(uint64_t handle);
extern lean_object *np_ctx_raw_register(uint64_t handle, uint32_t idx, uint32_t op, lean_object *k);
extern lean_object *np_ctx_raw_register_t(uint64_t handle, uint32_t conn, uint32_t op, uint64_t ticket,
                                          lean_object *k);
extern lean_object *np_ctx_raw_count(uint64_t handle);
extern lean_object *np_ctx_raw_take(uint64_t handle, uint32_t idx, uint32_t op);
extern lean_object *np_ctx_raw_take_t(uint64_t handle, uint32_t conn, uint32_t op, uint64_t ticket);
extern lean_object *np_ctx_raw_live(uint64_t handle);
extern int __real_pthread_cond_wait(pthread_cond_t *cond, pthread_mutex_t *mutex);
extern void __real_uv_cond_wait(void *cond, void *mutex);

#define EV_ACCEPT 1
#define EV_ACCEPT_FAIL 13
#define EV_READ 2
#define EV_WRITE 3
#define EV_SHUTDOWN 4
#define EV_SIGNAL 7
#define EV_CONNECT 8
#define EV_CONNECT_FAIL 9
#define EV_CLOSE 10
#define EV_RESOLVE 11
#define EV_RESOLVE_FAIL 12
#define OP_READ 1
#define OP_WRITE 2

#define NR_UV_ECANCELED (-125)
#define NR_UV_ENOMEM (-ENOMEM)
/* The position of `IO.Error.userError` among the `IO.Error` constructors; a user error has one
 * string field, while the other constructors carry numeric or optional-file details. */
#define NR_IO_ERROR_USER_ERROR 18

static char g_sel_buf[64] = "?";
static const char *g_sel = g_sel_buf;
static int g_failed = 0;

static void recv_part(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vprintf(fmt, ap);
  va_end(ap);
}

static void rec(const char *fmt, ...) {
  va_list ap;
  printf("NR|%s|", g_sel);
  va_start(ap, fmt);
  vprintf(fmt, ap);
  va_end(ap);
  printf("\n");
  fflush(stdout);
}

static int setup_fail(const char *what, const char *detail) {
  printf("NR|%s|setup|what=%s|detail=%s\n", g_sel, what, detail == NULL ? "" : detail);
  fflush(stdout);
  return 2;
}

/* --- allocator diversion: one retained backing slot ---------------------------------------------- */

static _Thread_local int g_armed;
static _Thread_local const char *g_pending_label = "?";
static void *g_slot;
static size_t g_slot_size;
static int g_slot_live;
static const char *g_slot_label = "?";
static const char *g_release_label = "?";
static int g_lend_recorded;

static void *lend_slot(size_t n, size_t elem) {
  size_t want = n * elem;
  if (want == 0) { g_armed = 0; return NULL; }
  if (g_slot == NULL) {
    g_slot = __real_malloc(want);
    if (g_slot == NULL) { g_armed = 0; return NULL; }
    g_slot_size = want;
  } else if (want > g_slot_size) {
    g_armed = 0;
    rec("event=lend-error|ctx=%s|reason=slot-too-small|want=%llu|capacity=%llu", g_pending_label,
        (unsigned long long)want, (unsigned long long)g_slot_size);
    return NULL;
  } else {
    memset(g_slot, 0, want);
  }
  g_slot_live = 1;
  g_slot_label = g_pending_label;
  g_lend_recorded = 1;
  g_armed = 0;
  return g_slot;
}

/* --- NR12 allocator-observed storage identity and release counter -------------------------------- */
static int g_nr12_record;            /* 0 none, 1 target, 2 control */
static void *g_nr12_store[2];
static int g_nr12_released[2];
static int g_nr12_release_count[2];

void *__wrap_malloc(size_t n) {
  if (g_armed) return lend_slot(n, 1);
  void *p = __real_malloc(n);
  if (p != NULL && g_nr12_record != 0) {
    g_nr12_store[g_nr12_record - 1] = p;
    g_nr12_record = 0;
  }
  return p;
}

void *__wrap_calloc(size_t n, size_t elem) {
  if (g_armed) {
    void *p = lend_slot(n, elem);
    if (p != NULL) memset(p, 0, n * elem);
    return p;
  }
  return __real_calloc(n, elem);
}

void __wrap_free(void *p) {
  if (p != NULL && g_nr12_released[0] == 0 && g_nr12_store[0] != NULL && p == g_nr12_store[0]) {
    g_nr12_released[0] = 1;
    g_nr12_release_count[0]++;
    rec("event=nr12-release|who=target|addr=%llu", (unsigned long long)(uintptr_t)p);
    __real_free(p);
    return;
  }
  if (p != NULL && g_nr12_released[1] == 0 && g_nr12_store[1] != NULL && p == g_nr12_store[1]) {
    g_nr12_released[1] = 1;
    g_nr12_release_count[1]++;
    rec("event=nr12-release|who=control|addr=%llu", (unsigned long long)(uintptr_t)p);
    __real_free(p);
    return;
  }
  if (p != NULL && p == g_slot && g_slot_live) {
    rec("event=release|ctx=%s|slot=%llu", g_release_label,
        (unsigned long long)(uintptr_t)p);
    g_slot_live = 0;
    return;
  }
  __real_free(p);
}

/* --- IO result readers --------------------------------------------------------------------------- */

static uint64_t ok_u64(lean_object *r) {
  uint64_t v = 0;
  if (lean_io_result_is_ok(r)) v = lean_unbox_uint64(lean_io_result_get_value(r));
  else rec("event=io-error|op=u64");
  lean_dec(r);
  return v;
}

static uint32_t ok_u32(lean_object *r) {
  uint32_t v = 0;
  if (lean_io_result_is_ok(r)) v = lean_unbox_uint32(lean_io_result_get_value(r));
  else rec("event=io-error|op=u32");
  lean_dec(r);
  return v;
}

static int ok_bool(lean_object *r) {
  int v = 0;
  if (lean_io_result_is_ok(r)) v = lean_unbox(lean_io_result_get_value(r)) != 0;
  else rec("event=io-error|op=bool");
  lean_dec(r);
  return v;
}

typedef struct { int ok; uint32_t value; } u32_result;

/* Read both the result kind and the numeric value, so an IO.Error is never mistaken for 0. */
static u32_result read_u32(lean_object *r) {
  u32_result out = {0, 0};
  if (lean_io_result_is_ok(r)) {
    out.ok = 1;
    out.value = lean_unbox_uint32(lean_io_result_get_value(r));
  }
  lean_dec(r);
  return out;
}

/* Read a result's kind, numeric value and, when it is an error, both the constructor class and the
 * message `IO.Error.toString` renders. The constructor check separates `userError` from the other
 * constructors, whose rendered form carries a description and code. */
typedef struct {
  int ok;
  uint32_t value;
  int user_error;
  char message[256];
} result_reader;

static void read_result(lean_object *r, result_reader *out) {
  memset(out, 0, sizeof(*out));
  if (lean_io_result_is_ok(r)) {
    out->ok = 1;
    out->value = lean_unbox_uint32(lean_io_result_get_value(r));
  } else {
    lean_object *e = lean_io_result_get_error(r);
    lean_inc(e);
    lean_object *s = lean_io_error_to_string(e);
    snprintf(out->message, sizeof(out->message), "%s", lean_string_cstr(s));
    lean_dec(s);
    out->user_error = !lean_is_scalar(e) && lean_obj_tag(e) == NR_IO_ERROR_USER_ERROR;
  }
  lean_dec(r);
}

/* Copy an owned array of UInt32 into `out`; returns the count. */
static int take_u32_array(lean_object *r, uint32_t *out, int max) {
  int n = 0;
  if (!lean_io_result_is_ok(r)) { lean_dec(r); return -1; }
  lean_object *a = (lean_object *)lean_io_result_take_value(r);
  n = (int)lean_array_size(a);
  if (n > max) n = max;
  for (int i = 0; i < n; i++) out[i] = lean_unbox_uint32(lean_array_get_core(a, (size_t)i));
  lean_dec(a);
  return n;
}

/* Copy an owned byte array into `out`; returns the length, -1 on error. */
static int take_bytes(lean_object *r, unsigned char *out, int max) {
  if (!lean_io_result_is_ok(r)) { lean_dec(r); return -1; }
  lean_object *a = (lean_object *)lean_io_result_take_value(r);
  int n = (int)lean_sarray_size(a);
  if (n > max) n = max;
  if (n > 0) memcpy(out, lean_sarray_cptr(a), (size_t)n);
  lean_dec(a);
  return n;
}

static lean_object *sarray(const void *p, size_t n) {
  lean_object *a = lean_alloc_sarray(1, n, n);
  if (n > 0) memcpy(lean_sarray_cptr(a), p, n);
  return a;
}

/* --- contexts ------------------------------------------------------------------------------------ */

static lean_object *raw_new_armed(const char *label) {
  uint64_t h;
  lean_object *r;
  g_pending_label = label;
  g_lend_recorded = 0;
  g_armed = 1;
  r = np_uv_ctx_new();
  g_armed = 0;
  if (!lean_io_result_is_ok(r)) return r;
  h = lean_unbox_uint64(lean_io_result_get_value(r));
  if (g_lend_recorded) {
    rec("event=lend|ctx=%s|slot=%llu|size=%llu|handle=%llu", label,
        (unsigned long long)(uintptr_t)g_slot, (unsigned long long)g_slot_size,
        (unsigned long long)h);
  } else {
    rec("event=lend-miss|ctx=%s", label);
  }
  return r;
}

static uint64_t new_armed(const char *label) {
  lean_object *r = raw_new_armed(label);
  return ok_u64(r);
}

static uint64_t new_plain(const char *label) {
  uint64_t h = ok_u64(np_uv_ctx_new());
  rec("event=new|ctx=%s|handle=%llu", label, (unsigned long long)h);
  return h;
}

static uint32_t free_ctx(const char *label, uint64_t h) {
  uint32_t v;
  g_release_label = label;
  v = ok_u32(np_uv_ctx_free(h));
  g_release_label = "?";
  rec("event=free-result|ctx=%s|handle=%llu|value=%u", label, (unsigned long long)h, v);
  return v;
}

/* Bind a nonzero context's owner to the calling thread; loop-affine calls require ok 1 first. */
static int bind_owner_ctx(const char *what, uint64_t h) {
  u32_result r = read_u32(np_uv_ctx_bind_owner(h));
  if (!r.ok || r.value != 1) return setup_fail(what, "np_uv_ctx_bind_owner did not return ok 1");
  return 0;
}

/* Create A in the retained slot, release it, create B there. Prints A's and B's slot. */
static int slot_ab(uint64_t *a, uint64_t *b) {
  uint32_t freed;
  *a = new_armed("A");
  if (*a == 0) return setup_fail("context A", "np_uv_ctx_new returned 0");
  freed = free_ctx("A", *a);
  if (freed != 1) return setup_fail("context A release", "np_uv_ctx_free did not complete");
  *b = new_armed("B");
  if (*b == 0) return setup_fail("context B", "np_uv_ctx_new returned 0");
  if (!g_lend_recorded || !g_slot_live) return setup_fail("context B lend", "no retained slot lend");
  rec("event=slot-pair|slot=%llu", (unsigned long long)(uintptr_t)g_slot);
  return 0;
}

/* --- events -------------------------------------------------------------------------------------- */

typedef struct { uint32_t kind, conn, arg; } evt;

static int drain_events(uint64_t h, evt *out, int max) {
  uint32_t flat[3 * 256];
  int n = take_u32_array(np_uv_ctx_events(h), flat, 3 * 256);
  int m = 0;
  if (n < 0) return -1;
  for (int i = 0; i + 2 < n; i += 3) {
    if (m < max) out[m++] = (evt){flat[i], flat[i + 1], flat[i + 2]};
  }
  return m;
}

static int count_events(uint64_t h, uint32_t kind, uint32_t conn) {
  evt es[256];
  int n = drain_events(h, es, 256);
  int c = 0;
  for (int i = 0; i < n; i++)
    if (es[i].kind == kind && (conn == 0 || es[i].conn == conn)) c++;
  return c;
}

/* Drive one context non-blockingly until `kind` arrives, up to `fuel` iterations. The found event is
 * returned; other events are consumed. */
static int drive_until(uint64_t h, uint32_t kind, evt *found, int fuel) {
  for (int i = 0; i < fuel; i++) {
    evt es[256];
    int n;
    (void)np_uv_ctx_run_nowait(h);
    n = drain_events(h, es, 256);
    for (int j = 0; j < n; j++) {
      if (es[j].kind == kind) { if (found) *found = es[j]; return 1; }
    }
  }
  return 0;
}

/* --- POSIX peers and listeners ------------------------------------------------------------------- */

static int posix_listen(int family, uint16_t *port) {
  int fd = socket(family, SOCK_STREAM, 0);
  int on = 1;
  if (fd < 0) return -1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
  if (family == AF_INET) {
    struct sockaddr_in a;
    socklen_t len = sizeof(a);
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(fd, 16) != 0) { close(fd); return -1; }
    if (getsockname(fd, (struct sockaddr *)&a, &len) != 0) { close(fd); return -1; }
    *port = ntohs(a.sin_port);
  } else {
    struct sockaddr_in6 a;
    socklen_t len = sizeof(a);
    memset(&a, 0, sizeof(a));
    a.sin6_family = AF_INET6;
    a.sin6_addr = in6addr_loopback;
    a.sin6_port = 0;
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(fd, 16) != 0) { close(fd); return -1; }
    if (getsockname(fd, (struct sockaddr *)&a, &len) != 0) { close(fd); return -1; }
    *port = ntohs(a.sin6_port);
  }
  return fd;
}

static int accept_bounded(int lfd, int ms) {
  struct pollfd p = {.fd = lfd, .events = POLLIN};
  if (poll(&p, 1, ms) <= 0) return -1;
  return accept(lfd, NULL, NULL);
}

static int probe_read(int fd, unsigned char *buf, int max) {
  ssize_t n;
  do {
    n = recv(fd, buf, (size_t)max, MSG_DONTWAIT);
  } while (n < 0 && errno == EINTR);
  if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
  return (int)n;
}

static int probe_eof(int fd) {
  unsigned char b;
  ssize_t n = recv(fd, &b, 1, MSG_DONTWAIT);
  if (n == 0) return 1;
  return 0;
}

static int peer_write(int fd, const void *p, size_t n) {
  return (int)send(fd, p, n, MSG_NOSIGNAL);
}

/* Submit an outbound connect on `h` to loopback, drive until the connect completes, and accept the
 * peer. Returns the connection index, or -1. */
static int connect_ctx(uint64_t h, int family, uint16_t port, int lfd, int *peer_fd, uint32_t token) {
  evt e;
  (void)np_uv_ctx_run_nowait(h); /* create the loop; connect refuses a context that has none */
  if (family == 4) {
    uint32_t sub = ok_u32(np_uv_ctx_connect(h, 0x7F000001u, port, token, 0));
    if (sub != 1) { rec("event=connect-step|step=submit|value=%u", sub); return -1; }
  } else {
    unsigned char addr[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
    lean_object *a = sarray(addr, 16);
    uint32_t r = ok_u32(np_uv_ctx_connect6(h, a, port, token, 0));
    if (r != 1) { rec("event=connect-step|step=submit6|value=%u", r); return -1; }
  }
  if (!drive_until(h, EV_CONNECT, &e, 4000)) { rec("event=connect-step|step=drive"); return -1; }
  if (peer_fd) *peer_fd = accept_bounded(lfd, 1000);
  if (peer_fd && *peer_fd < 0) rec("event=connect-step|step=accept");
  return (int)(e.conn & 0xFFFu);
}

/* --- pass-through libuv observers ---------------------------------------------------------------- */

static char g_window[16] = "off";
static int g_win_on;
static uint64_t g_b_async;
static int g_b_async_seen;
static long g_send_count;
static uint64_t g_last_send_target;
static long g_signal_count;
static int g_last_signal;

int __wrap_uv_async_init(struct uv_loop_s *loop, struct uv_async_s *async, uv_async_cb cb) {
  int rc = __real_uv_async_init(loop, async, cb);
  if (g_slot_live && (char *)async >= (char *)g_slot &&
      (char *)async < (char *)g_slot + g_slot_size) {
    g_b_async = (uint64_t)(uintptr_t)async;
    g_b_async_seen = 1;
    rec("event=async-init|ctx=%s|handle=%llu|rc=%d", g_slot_label,
        (unsigned long long)g_b_async, rc);
  }
  return rc;
}

/* --- NR12: an admitted resolver use held after the queue-admission unlock, and the drain-wait observer - */

static int g_nr12_send_armed;
static int g_nr12_wake_seen;
static uint64_t g_nr12_wake_target;
static long g_nr12_unlock_tid;
static int g_nr12_unlock_armed;
static int g_nr12_unlock_held;
static int g_nr12_unlock_released;
static int g_nr12_unlock_open;
static pthread_mutex_t g_nr12_send_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_nr12_send_cv = PTHREAD_COND_INITIALIZER;

static int g_nr12_cw_armed;
static long g_nr12_tagged_tid;
static pthread_mutex_t *g_nr12_wait_mu;
static int g_nr12_obs_ready;
static pthread_mutex_t g_nr12_obs_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_nr12_obs_cv = PTHREAD_COND_INITIALIZER;

static void nr12_note_cond_wait(pthread_mutex_t *m) {
  if (__atomic_load_n(&g_nr12_cw_armed, __ATOMIC_ACQUIRE) &&
      (long)syscall(SYS_gettid) == __atomic_load_n(&g_nr12_tagged_tid, __ATOMIC_RELAXED)) {
    __atomic_store_n(&g_nr12_cw_armed, 0, __ATOMIC_RELAXED);
    pthread_mutex_lock(&g_nr12_obs_mu);
    g_nr12_wait_mu = m;
    g_nr12_obs_ready = 1;
    pthread_cond_broadcast(&g_nr12_obs_cv);
    pthread_mutex_unlock(&g_nr12_obs_mu);
  }
}

int __wrap_pthread_cond_wait(pthread_cond_t *cond, pthread_mutex_t *mutex) {
  nr12_note_cond_wait(mutex);
  return __real_pthread_cond_wait(cond, mutex);
}

void __wrap_uv_cond_wait(void *cond, void *mutex) {
  nr12_note_cond_wait((pthread_mutex_t *)mutex);
  __real_uv_cond_wait(cond, mutex);
}

/* NR12's post-unlock hold: the next `uv_mutex_unlock` by the resolver thread releases the real
 * queue-admission lock first, then parks that thread while it still holds its context use reference. */
void __wrap_uv_mutex_unlock(void *mutex) {
  long tid = (long)syscall(SYS_gettid);
  if (__atomic_load_n(&g_nr12_unlock_armed, __ATOMIC_ACQUIRE) &&
      tid == __atomic_load_n(&g_nr12_unlock_tid, __ATOMIC_RELAXED)) {
    int expected = 1;
    if (__atomic_compare_exchange_n(&g_nr12_unlock_armed, &expected, 0, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
      __real_uv_mutex_unlock(mutex);
      pthread_mutex_lock(&g_nr12_send_mu);
      g_nr12_unlock_held = 1;
      g_nr12_unlock_released = 0;
      pthread_cond_broadcast(&g_nr12_send_cv);
      while (!g_nr12_unlock_open) pthread_cond_wait(&g_nr12_send_cv, &g_nr12_send_mu);
      g_nr12_unlock_held = 0;
      g_nr12_unlock_released = 1;
      pthread_cond_broadcast(&g_nr12_send_cv);
      pthread_mutex_unlock(&g_nr12_send_mu);
      return;
    }
  }
  __real_uv_mutex_unlock(mutex);
}

int __wrap_uv_async_send(struct uv_async_s *async) {
  int nr12_wake = __atomic_exchange_n(&g_nr12_send_armed, 0, __ATOMIC_ACQ_REL);
  int rc = __real_uv_async_send(async);
  if (nr12_wake) {
    g_nr12_wake_seen = 1;
    g_nr12_wake_target = (uint64_t)(uintptr_t)async;
    __atomic_store_n(&g_nr12_unlock_tid, (long)syscall(SYS_gettid), __ATOMIC_RELAXED);
    __atomic_store_n(&g_nr12_unlock_armed, 1, __ATOMIC_RELEASE);
    rec("event=nr12-wake|target=%llu|rc=%d", (unsigned long long)g_nr12_wake_target, rc);
  }
  if (g_win_on) {
    g_send_count++;
    g_last_send_target = (uint64_t)(uintptr_t)async;
    rec("event=send|window=%s|target=%llu|rc=%d", g_window,
        (unsigned long long)g_last_send_target, rc);
  }
  return rc;
}

/* --- NR30/NR31 signal setup fakes --------------------------------------------------------------- */

/* Modes: 0 forward; 1 init failure; 2 start failure; 3 positive control. A failure mode returns the
   one configured status and never sends an OS signal. The control forwards the real init and then
   invokes the callback the shim registered, so the observed success travels the registered
   callback and the public waiter. Mode 1 also brackets the target loop initialization: the child
   watcher libuv installs there is forwarded and counted separately, and only the first target
   signal watch outside that bracket receives the configured init failure. */
static int g_sig_mode;
static int g_sig_status = -22;
static int g_sig_init_calls;
static int g_sig_start_calls;
static int g_sig_init_real;
static int g_sig_loop_init_calls;
static int g_sig_loop_init_real;
static int g_sig_loop_child_init_calls;
static int g_sig_loop_child_init_real;
static int g_sig_unexpected_init_calls;
static int g_sig_runtime_owns;
static _Thread_local int g_sig_loop_init_depth;
static struct uv_signal_s *g_sig_handle;
static struct uv_loop_s *g_sig_loop;
static pthread_mutex_t g_sig_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_sig_cv = PTHREAD_COND_INITIALIZER;
static int g_sig_close_done;

/* The five 3-bit fields packed above the legacy init/start byte fields top out at seven, the
   largest value each field can hold. The compare-and-swap loop makes the cap hold under concurrent
   incrementers, so a repeated call can neither wrap a field nor carry into the field above it. */
static void nr_sig_inc7(int *counter) {
  int v = __atomic_load_n(counter, __ATOMIC_RELAXED);
  while (v < 7) {
    if (__atomic_compare_exchange_n(counter, &v, v + 1, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED))
      return;
  }
}

static void nr_sig_note_call(void) {
  pthread_mutex_lock(&g_sig_mu);
  pthread_cond_broadcast(&g_sig_cv);
  pthread_mutex_unlock(&g_sig_mu);
}

/* Only the NR30 target mode counts and brackets the loop it will initialize. Every other mode and
   selector forwards the real loop init untouched. */
int __wrap_uv_loop_init(struct uv_loop_s *loop) {
  int mode = __atomic_load_n(&g_sig_mode, __ATOMIC_ACQUIRE);
  if (mode != 1 || strcmp(g_sel, "NR30") != 0) return __real_uv_loop_init(loop);
  nr_sig_inc7(&g_sig_loop_init_calls);
  if (g_sig_loop == NULL) g_sig_loop = loop;
  g_sig_loop_init_depth++;
  int rc = __real_uv_loop_init(loop);
  g_sig_loop_init_depth--;
  if (rc == 0) nr_sig_inc7(&g_sig_loop_init_real);
  return rc;
}

int __wrap_uv_signal_init(struct uv_loop_s *loop, struct uv_signal_s *handle) {
  int mode = __atomic_load_n(&g_sig_mode, __ATOMIC_ACQUIRE);
  if (mode == 0) return __real_uv_signal_init(loop, handle);
  if (mode == 1) {
    /* The child watcher initialized inside uv_loop_init is forwarded unchanged: it is not the
       target watch and must neither consume the configured failure nor become the target handle. */
    if (g_sig_loop_init_depth != 0) {
      int rc = __real_uv_signal_init(loop, handle);
      if (rc == 0) nr_sig_inc7(&g_sig_loop_child_init_real);
      nr_sig_inc7(&g_sig_loop_child_init_calls);
      return rc;
    }
    /* After the bracket, the first init on the captured loop is the target signal watch. Call the
       real init first, record the target call, its real success and the handle it initialized, then
       inject the configured failure. */
    if (loop == g_sig_loop && g_sig_handle == NULL) {
      int rc = __real_uv_signal_init(loop, handle);
      __atomic_fetch_add(&g_sig_init_calls, 1, __ATOMIC_RELAXED);
      if (rc == 0) {
        __atomic_add_fetch(&g_sig_init_real, 1, __ATOMIC_RELAXED);
        g_sig_handle = handle;
      }
      nr_sig_note_call();
      return g_sig_status;
    }
    /* Any other target-mode init is forwarded unchanged and never claimed as the target. */
    nr_sig_inc7(&g_sig_unexpected_init_calls);
    return __real_uv_signal_init(loop, handle);
  }
  int rc = __real_uv_signal_init(loop, handle);
  if (rc == 0) __atomic_add_fetch(&g_sig_init_real, 1, __ATOMIC_RELAXED);
  __atomic_fetch_add(&g_sig_init_calls, 1, __ATOMIC_RELAXED);
  g_sig_handle = handle;
  g_sig_loop = loop;
  nr_sig_note_call();
  return rc;
}

int __wrap_uv_signal_start(struct uv_signal_s *handle, uv_signal_cb cb, int signum) {
  int mode = __atomic_load_n(&g_sig_mode, __ATOMIC_ACQUIRE);
  if (mode == 0) {
    int rc = __real_uv_signal_start(handle, cb, signum);
    if (g_win_on) {
      g_signal_count++;
      g_last_signal = signum;
      rec("event=signal-start|window=%s|signum=%d|rc=%d", g_window, signum, rc);
    }
    return rc;
  }
  if (mode == 1) {
    if (g_sig_handle != NULL && handle == g_sig_handle)
      __atomic_store_n(&g_sig_runtime_owns, 1, __ATOMIC_RELEASE);
    __atomic_fetch_add(&g_sig_start_calls, 1, __ATOMIC_RELAXED);
    nr_sig_note_call();
    return __real_uv_signal_start(handle, cb, signum);
  }
  __atomic_fetch_add(&g_sig_start_calls, 1, __ATOMIC_RELAXED);
  g_sig_handle = handle;
  nr_sig_note_call();
  if (mode == 3) {
    cb(handle, signum);
    return 0;
  }
  return g_sig_status;
}

static void nr_sig_reset(void) {
  __atomic_store_n(&g_sig_init_calls, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_start_calls, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_init_real, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_loop_init_calls, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_loop_init_real, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_loop_child_init_calls, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_loop_child_init_real, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_unexpected_init_calls, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_runtime_owns, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&g_sig_close_done, 0, __ATOMIC_RELAXED);
  g_sig_loop_init_depth = 0;
  g_sig_handle = NULL;
  g_sig_loop = NULL;
}

LEAN_EXPORT lean_object *nr_sig_arm_control(void) {
  __atomic_store_n(&g_sig_mode, 3, __ATOMIC_RELEASE);
  nr_sig_reset();
  rec("event=signal-arm|mode=control");
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *nr_sig_arm_target(void) {
  int mode = strcmp(g_sel, "NR30") == 0 ? 1 : 2;
  __atomic_store_n(&g_sig_mode, mode, __ATOMIC_RELEASE);
  nr_sig_reset();
  rec("event=signal-arm|mode=%d", mode);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)mode));
}

static uint32_t nr_sat3(int v) {
  if (v <= 0) return 0;
  return v > 7 ? 7u : (uint32_t)v;
}

LEAN_EXPORT lean_object *nr_sig_state(void) {
  uint32_t v = ((uint32_t)__atomic_load_n(&g_sig_init_calls, __ATOMIC_RELAXED) & 0xFFu) |
               (((uint32_t)__atomic_load_n(&g_sig_start_calls, __ATOMIC_RELAXED) & 0xFFu) << 8) |
               ((__atomic_load_n(&g_sig_init_real, __ATOMIC_RELAXED) != 0 ? 1u : 0u) << 16) |
               (nr_sat3(__atomic_load_n(&g_sig_loop_init_calls, __ATOMIC_RELAXED)) << 17) |
               (nr_sat3(__atomic_load_n(&g_sig_loop_init_real, __ATOMIC_RELAXED)) << 20) |
               (nr_sat3(__atomic_load_n(&g_sig_loop_child_init_calls, __ATOMIC_RELAXED)) << 23) |
               (nr_sat3(__atomic_load_n(&g_sig_loop_child_init_real, __ATOMIC_RELAXED)) << 26) |
               (nr_sat3(__atomic_load_n(&g_sig_unexpected_init_calls, __ATOMIC_RELAXED)) << 29);
  return lean_io_result_mk_ok(lean_box_uint32(v));
}

/* The fixture-owned close is complete only once libuv has invoked this callback; the cleanup
   status reports that observation rather than the close request. */
static void nr_sig_close_complete(struct uv_handle_s *h) {
  (void)h;
  __atomic_store_n(&g_sig_close_done, 1, __ATOMIC_RELEASE);
}

/* The init-failure fixture owns the target handle its fake initialized unless the runtime already
   reached the target start, in which case the runtime's close reaches it during the same-owner
   shutdown and the fixture must not close it. The child watcher is never this handle. A missing
   target mode, initialized state, handle or loop is a fixture failure rather than a no-op success.
   NR31 reports its runtime teardown through shutdownAndFree separately and has nothing to release
   here. */
LEAN_EXPORT lean_object *nr_sig_cleanup(void) {
  if (strcmp(g_sel, "NR30") != 0)
    return lean_io_result_mk_ok(lean_box_uint32(1));
  int mode = __atomic_load_n(&g_sig_mode, __ATOMIC_ACQUIRE);
  int init_real = __atomic_load_n(&g_sig_init_real, __ATOMIC_RELAXED);
  if (mode != 1 || init_real != 1 || g_sig_handle == NULL || g_sig_loop == NULL)
    return lean_io_result_mk_ok(lean_box_uint32(0));
  if (__atomic_load_n(&g_sig_runtime_owns, __ATOMIC_ACQUIRE) != 0) {
    /* The runtime reached the target start, so the same-owner shutdown closes this handle. Report
       the delegation without closing it here. */
    g_sig_handle = NULL;
    return lean_io_result_mk_ok(lean_box_uint32(1));
  }
  __atomic_store_n(&g_sig_close_done, 0, __ATOMIC_RELEASE);
  uv_close((struct uv_handle_s *)g_sig_handle, nr_sig_close_complete);
  for (int i = 0; i < 16 && __atomic_load_n(&g_sig_close_done, __ATOMIC_ACQUIRE) == 0; i++)
    __real_uv_run(g_sig_loop, 2); /* UV_RUN_NOWAIT: process the close without blocking. */
  int closed = __atomic_load_n(&g_sig_close_done, __ATOMIC_ACQUIRE);
  g_sig_handle = NULL;
  return lean_io_result_mk_ok(lean_box_uint32(closed != 0 ? 1u : 0u));
}

/* --- NR30/NR31 synchronous signal peer ---------------------------------------------------------- */

/* One signal-specific listener with no accept thread: the read-registration callback accepts the
   client's expected connection and sends the one-byte dispatch payload on the caller's thread, so
   the write does not race a background accept loop. The result is 1 only for a complete send. */
static int g_sig_peer_lfd = -1;
static uint16_t g_sig_peer_port;

/* Signal-peer accept that keeps the cause: accept_bounded collapses a poll timeout and an accept
   failure into -1 without preserving errno, so NR30/NR31 cannot record which happened. A zero-result
   poll is reported as ETIMEDOUT; a poll or accept failure keeps its own errno. */
static int nr_sig_accept_bounded(int lfd, int ms) {
  struct pollfd p = {.fd = lfd, .events = POLLIN};
  int rc = poll(&p, 1, ms);
  if (rc == 0) {
    errno = ETIMEDOUT;
    return -1;
  }
  if (rc < 0) return -1;
  return accept(lfd, NULL, NULL);
}

LEAN_EXPORT lean_object *nr_sig_peer_start(void) {
  g_sig_peer_lfd = posix_listen(AF_INET, &g_sig_peer_port);
  if (g_sig_peer_lfd < 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  rec("event=sig-peer-start|port=%u", (unsigned)g_sig_peer_port);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)g_sig_peer_port));
}

LEAN_EXPORT lean_object *nr_sig_peer_write(uint32_t pair, lean_object *s) {
  const char *p = lean_string_cstr(s);
  size_t n = strlen(p);
  int fd = -1;
  int err = 0;
  ssize_t sent = -1;
  if (g_sig_peer_lfd < 0) {
    err = EBADF;
  } else {
    fd = nr_sig_accept_bounded(g_sig_peer_lfd, 1000);
    if (fd < 0) {
      err = errno;
    } else {
      sent = send(fd, p, n, MSG_NOSIGNAL);
      if (sent < 0) err = errno;
      close(fd);
    }
  }
  rec("event=sig-peer-write|pair=%u|len=%zu|accepted=%d|sent=%zd|errno=%d", pair, n,
      fd >= 0 ? 1 : 0, sent, err);
  lean_dec(s);
  return lean_io_result_mk_ok(
      lean_box_uint32((fd >= 0 && sent >= 0 && (size_t)sent == n) ? 1u : 0u));
}

/* The uv_accept barrier for NR15h: while armed, the accept call records that it reached the seam and
 * waits until the fixture opens the gate, then forwards exactly one real accept. */
static int g_accept_armed, g_accept_entered, g_accept_open;
static pthread_mutex_t g_gate_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_gate_cv = PTHREAD_COND_INITIALIZER;

/* Successful accept and descriptor-duplication calls, counted at the one dispatch site that performs
 * the fallback handoff. A scenario snapshots both and requires exactly one of each for its client. */
static uint32_t g_accept_ok;
static uint32_t g_dup_ok;

int __wrap_uv_accept(struct uv_stream_s *server, struct uv_stream_s *client) {
  int rc;
  if (g_accept_armed) {
    pthread_mutex_lock(&g_gate_mu);
    g_accept_entered = 1;
    pthread_cond_broadcast(&g_gate_cv);
    while (!g_accept_open) pthread_cond_wait(&g_gate_cv, &g_gate_mu);
    pthread_mutex_unlock(&g_gate_mu);
    g_accept_armed = 0;
  }
  rc = __real_uv_accept(server, client);
  if (rc == 0) g_accept_ok++;
  return rc;
}

int __wrap_dup(int fd) {
  int out = __real_dup(fd);
  if (out >= 0) g_dup_ok++;
  return out;
}

/* --- deterministic resolver fake ----------------------------------------------------------------- */

typedef struct fake_req {
  struct uv_getaddrinfo_s *req;
  uv_getaddrinfo_cb cb;
  char *host;
  int canceled;
  struct addrinfo *res;
  struct fake_req *next;
} fake_req;

static fake_req *g_fakes;
static int g_fake_deliver;

static struct addrinfo *fake_ai(void) {
  struct addrinfo *ai = __real_calloc(1, sizeof(struct addrinfo));
  struct sockaddr_in *sa = __real_calloc(1, sizeof(struct sockaddr_in));
  sa->sin_family = AF_INET;
  sa->sin_addr.s_addr = htonl(0xCB007107u); /* 203.0.113.7 */
  sa->sin_port = 0;
  ai->ai_family = AF_INET;
  ai->ai_socktype = SOCK_STREAM;
  ai->ai_addr = (struct sockaddr *)sa;
  ai->ai_addrlen = sizeof(*sa);
  ai->ai_next = NULL;
  return ai;
}

int __wrap_uv_getaddrinfo(struct uv_loop_s *loop, struct uv_getaddrinfo_s *req,
                          uv_getaddrinfo_cb cb, const char *node, const char *service,
                          const struct addrinfo *hints) {
  (void)loop; (void)service; (void)hints;
  fake_req *f = __real_calloc(1, sizeof(fake_req));
  f->req = req;
  f->cb = cb;
  f->host = node == NULL ? NULL : strdup(node);
  f->res = fake_ai();
  f->next = g_fakes;
  g_fakes = f;
  if (g_win_on) rec("event=res-start|host=%s", f->host == NULL ? "" : f->host);
  return 0;
}

int __wrap_uv_cancel(void *req) {
  for (fake_req *f = g_fakes; f != NULL; f = f->next) {
    if ((void *)f->req == req) { f->canceled = 1; return 0; }
  }
  return 0;
}

void __wrap_uv_freeaddrinfo(struct addrinfo *res) {
  if (res == NULL) return;
  if (res->ai_addr != NULL) __real_free(res->ai_addr);
  __real_free(res);
}

static pthread_mutex_t g_run_gate_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_run_gate_cv = PTHREAD_COND_INITIALIZER;
static int g_run_gate_armed;
static int g_run_gate_entered;
static int g_run_gate_open;

static void run_gate_arm(void) {
  pthread_mutex_lock(&g_run_gate_mu);
  g_run_gate_armed = 1;
  g_run_gate_entered = 0;
  g_run_gate_open = 0;
  pthread_mutex_unlock(&g_run_gate_mu);
}

static void run_gate_wait_entered(void) {
  pthread_mutex_lock(&g_run_gate_mu);
  while (!g_run_gate_entered) pthread_cond_wait(&g_run_gate_cv, &g_run_gate_mu);
  pthread_mutex_unlock(&g_run_gate_mu);
}

static void run_gate_open(void) {
  pthread_mutex_lock(&g_run_gate_mu);
  g_run_gate_open = 1;
  pthread_cond_broadcast(&g_run_gate_cv);
  pthread_mutex_unlock(&g_run_gate_mu);
}

int __wrap_uv_run(struct uv_loop_s *loop, int mode) {
  if (g_fake_deliver) {
    for (fake_req *f = g_fakes; f != NULL; f = f->next) {
      if (f->req != NULL) {
        struct uv_getaddrinfo_s *req = f->req;
        struct addrinfo *res = f->canceled ? NULL : f->res;
        f->req = NULL;
        f->cb(req, f->canceled ? NR_UV_ECANCELED : 0, res);
      }
    }
  }
  if (mode == 1 /* UV_RUN_ONCE */ &&
      (strcmp(g_sel, "NR12") == 0 || strcmp(g_sel, "NR14c") == 0)) {
    pthread_mutex_lock(&g_run_gate_mu);
    if (g_run_gate_armed) {
      g_run_gate_armed = 0;
      g_run_gate_entered = 1;
      pthread_cond_broadcast(&g_run_gate_cv);
      while (!g_run_gate_open) pthread_cond_wait(&g_run_gate_cv, &g_run_gate_mu);
    }
    pthread_mutex_unlock(&g_run_gate_mu);
  }
  return __real_uv_run(loop, mode);
}

/* --- raw callback markers ------------------------------------------------------------------------ */

static lean_object *mk_cb(void *fun) { return lean_alloc_closure(fun, 1, 0); }

static void take_info(lean_object *r, uint32_t *some, long *fun);

static lean_object *cb_m1(lean_object *a) { (void)a; return lean_box(0); }
static lean_object *cb_m2(lean_object *a) { (void)a; return lean_box(0); }
static lean_object *cb_m3(lean_object *a) { (void)a; return lean_box(0); }
static lean_object *cb_m4(lean_object *a) { (void)a; return lean_box(0); }
static lean_object *cb_m5(lean_object *a) { (void)a; return lean_box(0); }

/* The one multi-threaded predicate NR32 uses for every before/after reading: the included Lean header's
 * `lean_is_mt`, which reports the negative reference-count mark `lean_mark_mt` sets on a shared object. */
static int mt_of(lean_object *k) {
  if (k == NULL || lean_is_scalar(k)) return 0;
  return lean_is_mt(k) ? 1 : 0;
}

typedef struct { uint32_t ok; uint32_t some; long fun; int mt; } mt_take_info;

/* Observe a raw-take result while its returned closure is still live: presence, function pointer and MT
 * mark, read with the same predicate as the Given controls. */
static mt_take_info observe_mt_take(lean_object *r) {
  mt_take_info out = {0, 0, -1, 0};
  if (!lean_io_result_is_ok(r)) { lean_dec(r); return out; }
  lean_object *v = (lean_object *)lean_io_result_take_value(r);
  out.ok = 1;
  if (!lean_is_scalar(v) && lean_ptr_tag(v) == 1) {
    lean_object *k = (lean_object *)lean_ctor_get(v, 0);
    out.some = 1;
    if (lean_is_closure(k)) out.fun = (long)(uintptr_t)lean_closure_fun(k);
    out.mt = mt_of(k);
  }
  lean_dec(v);
  return out;
}

/* The raw-take result's optional closure function pointer; -1 when empty. */
static long take_fun(lean_object *r) {
  lean_object *v;
  long fun = -1;
  if (!lean_io_result_is_ok(r)) { lean_dec(r); return -1; }
  v = (lean_object *)lean_io_result_get_value(r);
  if (!lean_is_scalar(v) && lean_ptr_tag(v) == 1) {
    lean_object *k = (lean_object *)lean_ctor_get(v, 0);
    if (lean_is_closure(k)) fun = (long)(uintptr_t)lean_closure_fun(k);
  }
  lean_dec(r);
  return fun;
}

static int take_some(lean_object *r) {
  lean_object *v;
  int some = 0;
  if (!lean_io_result_is_ok(r)) { lean_dec(r); return -1; }
  v = (lean_object *)lean_io_result_get_value(r);
  some = !lean_is_scalar(v) && lean_ptr_tag(v) == 1;
  lean_dec(r);
  return some;
}

static uint32_t raw_count(uint64_t h) { return ok_u32(np_ctx_raw_count(h)); }

static void raw_register(uint64_t h, uint32_t idx, uint32_t op, lean_object *k) {
  uint32_t v = ok_u32(np_ctx_raw_register(h, idx, op, k));
  rec("event=raw-register|handle=%llu|idx=%u|op=%u|value=%u", (unsigned long long)h, idx, op, v);
}

/* --- raw registration and identity scenarios ------------------------------------------------------ */

static int sel_nr2(void) {
  uint64_t a = new_plain("A");
  uint64_t c = new_plain("C");
  long f10 = (long)(uintptr_t)cb_m1, f04 = (long)(uintptr_t)cb_m2, fc = (long)(uintptr_t)cb_m3;
  long got10, got04, gotc;
  raw_register(a, 1, 0, mk_cb((void *)cb_m1));
  rec("event=register|ctx=A|idx=1|op=0|fun=%ld", f10);
  /* The sole When: one registration for the distinct key pair (0, 4). */
  raw_register(a, 0, 4, mk_cb((void *)cb_m2));
  rec("event=register|ctx=A|idx=0|op=4|fun=%ld", f04);
  got10 = take_fun(np_ctx_raw_take(a, 1, 0));
  got04 = take_fun(np_ctx_raw_take(a, 0, 4));
  rec("event=take|ctx=A|idx=1|op=0|fun=%ld", got10);
  rec("event=take|ctx=A|idx=0|op=4|fun=%ld", got04);
  raw_register(c, 2, 0, mk_cb((void *)cb_m3));
  gotc = take_fun(np_ctx_raw_take(c, 2, 0));
  rec("event=take|ctx=C|idx=2|op=0|fun=%ld", gotc);
  rec("event=expect|first-fun=%ld|second-fun=%ld|control-fun=%ld", f10, f04, fc);
  free_ctx("A", a);
  free_ctx("C", c);
  return 0;
}

static int sel_nr3(void) {
  uint64_t a = new_armed("A");
  uint32_t freed;
  uint64_t b, a_slot, b_slot;
  if (a == 0) return setup_fail("context A", "creation failed");
  a_slot = (uint64_t)(uintptr_t)g_slot;
  freed = free_ctx("A", a);
  b = new_armed("B");
  if (b == 0) return setup_fail("context B", "creation failed");
  b_slot = (uint64_t)(uintptr_t)g_slot;
  rec("event=ids|a-handle=%llu|b-handle=%llu|a-slot=%llu|b-slot=%llu|free=%u",
      (unsigned long long)a, (unsigned long long)b,
      (unsigned long long)a_slot, (unsigned long long)b_slot, freed);
  free_ctx("B", b);
  return 0;
}

static int sel_nr4a(void) {
  uint64_t a = 0, b = 0, c;
  long f_orig = (long)(uintptr_t)cb_m1, f_sent = (long)(uintptr_t)cb_m2, f_ctl = (long)(uintptr_t)cb_m3;
  uint32_t ctl_reg, ctl_take_some;
  long ctl_take_fun;
  uint32_t b_count_after, b_take_some;
  long b_take_fun;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  raw_register(b, 1, 0, mk_cb((void *)cb_m1));
  rec("event=b-original|idx=1|op=0|fun=%ld", f_orig);
  /* Positive control: the same export on a disposable live context registers (2,0). */
  c = new_plain("control");
  ctl_reg = ok_u32(np_ctx_raw_register(c, 2, 0, mk_cb((void *)cb_m3)));
  take_info(np_ctx_raw_take(c, 2, 0), &ctl_take_some, &ctl_take_fun);
  rec("event=control|register=%u|take-some=%u|take-fun=%ld|fun=%ld", ctl_reg, ctl_take_some,
      ctl_take_fun, f_ctl);
  /* The sole When. */
  raw_register(a, 2, 0, mk_cb((void *)cb_m2));
  b_count_after = raw_count(b);
  take_info(np_ctx_raw_take(b, 2, 0), &b_take_some, &b_take_fun);
  rec("event=b-after|count=%u|take-some=%u|take-fun=%ld|sentinel-fun=%ld", b_count_after,
      b_take_some, b_take_fun, f_sent);
  free_ctx("B", b);
  free_ctx("control", c);
  return 0;
}

static int sel_nr4b(void) {
  uint64_t a = 0, b = 0, c;
  uint32_t b_count, ctl_count, stale;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  raw_register(b, 3, 0, mk_cb((void *)cb_m1));
  b_count = raw_count(b);
  c = new_plain("control");
  raw_register(c, 1, 0, mk_cb((void *)cb_m3));
  ctl_count = raw_count(c);
  /* The sole When. */
  stale = raw_count(a);
  rec("event=counts|b=%u|control=%u|stale=%u", b_count, ctl_count, stale);
  free_ctx("B", b);
  free_ctx("control", c);
  return 0;
}

static int sel_nr4c(void) {
  uint64_t a = 0, b = 0, c;
  long f_b = (long)(uintptr_t)cb_m1, f_ctl = (long)(uintptr_t)cb_m3;
  uint32_t ctl_some;
  long ctl_fun;
  uint32_t stale_some;
  long stale_fun;
  uint32_t b_after_some;
  long b_after_fun;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  raw_register(b, 1, 0, mk_cb((void *)cb_m1));
  rec("event=b-original|idx=1|op=0|fun=%ld", f_b);
  c = new_plain("control");
  raw_register(c, 2, 0, mk_cb((void *)cb_m3));
  take_info(np_ctx_raw_take(c, 2, 0), &ctl_some, &ctl_fun);
  rec("event=control|take-some=%u|take-fun=%ld|fun=%ld", ctl_some, ctl_fun, f_ctl);
  /* The sole When. */
  take_info(np_ctx_raw_take(a, 1, 0), &stale_some, &stale_fun);
  take_info(np_ctx_raw_take(b, 1, 0), &b_after_some, &b_after_fun);
  rec("event=b-after|some=%u|fun=%ld|stale-some=%u|stale-fun=%ld", b_after_some, b_after_fun,
      stale_some, stale_fun);
  free_ctx("B", b);
  free_ctx("control", c);
  return 0;
}

static int sel_nr4d(void) {
  uint64_t a = 0, b = 0, c;
  uint32_t b_live, ctl_live, stale_live;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  raw_register(b, 2, 0, mk_cb((void *)cb_m1));
  b_live = (uint32_t)ok_bool(np_ctx_raw_live(b));
  c = new_plain("control");
  raw_register(c, 2, 0, mk_cb((void *)cb_m3));
  ctl_live = (uint32_t)ok_bool(np_ctx_raw_live(c));
  /* The sole When. */
  stale_live = (uint32_t)ok_bool(np_ctx_raw_live(a));
  rec("event=live|b=%u|control=%u|stale=%u", b_live, ctl_live, stale_live);
  free_ctx("B", b);
  free_ctx("control", c);
  return 0;
}

/* --- first-driver refusal ------------------------------------------------------------------------ */

struct nr10_args { uint64_t h; long tid; uint32_t result; };

static void *nr10_free_thread(void *p) {
  struct nr10_args *a = (struct nr10_args *)p;
  a->tid = (long)syscall(SYS_gettid);
  a->result = ok_u32(np_uv_ctx_free(a->h));
  return NULL;
}

static int sel_nr10(void) {
  uint64_t h = new_plain("A");
  struct nr10_args args = {0};
  pthread_t th;
  uint32_t drive;
  u32_result bind;
  args.h = h;
  bind = read_u32(np_uv_ctx_bind_owner(h));
  if (!bind.ok || bind.value != 1)
    return setup_fail("NR10 owner bind", "np_uv_ctx_bind_owner failed");
  (void)np_uv_ctx_run_nowait(h);
  drive = ok_u32(np_uv_ctx_run_nowait(h));
  args.tid = 0;
  if (pthread_create(&th, NULL, nr10_free_thread, &args) != 0)
    return setup_fail("nr10 thread", "pthread_create failed");
  pthread_join(th, NULL);
  rec("event=nr10|owner-tid=%ld|free-tid=%ld|free-result=%u|second-drive=%u",
      (long)syscall(SYS_gettid), args.tid, args.result, drive);
  /* The bound context refuses the off-owner free, which is this selector's Then; the selector ends
     without releasing the handle. */
  return 0;
}


/* One raw take, reported both ways: present/absent and the callback's function pointer. */
static void take_info(lean_object *r, uint32_t *some, long *fun) {
  lean_object *v;
  *some = 0;
  *fun = -1;
  if (!lean_io_result_is_ok(r)) { lean_dec(r); return; }
  v = (lean_object *)lean_io_result_take_value(r);
  if (!lean_is_scalar(v) && lean_ptr_tag(v) == 1) {
    lean_object *k = (lean_object *)lean_ctor_get(v, 0);
    *some = 1;
    if (lean_is_closure(k)) *fun = (long)(uintptr_t)lean_closure_fun(k);
  }
  lean_dec(v);
}

static int connect_client4(uint16_t port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in a;
  if (fd < 0) return -1;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  a.sin_port = htons(port);
  if (connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return -1; }
  return fd;
}

/* Drive both the acceptor and the target until the target records an EV_ACCEPT. */
static int accept_delivery(uint64_t acc, uint64_t target, evt *found, int fuel) {
  for (int i = 0; i < fuel; i++) {
    evt es[64];
    (void)np_uv_ctx_run_nowait(acc);
    (void)np_uv_ctx_run_nowait(target);
    int n = drain_events(target, es, 64);
    for (int j = 0; j < n; j++)
      if (es[j].kind == EV_ACCEPT) { if (found) *found = es[j]; return 1; }
  }
  return 0;
}

static int sel_nr13(void) {
  uint64_t acc = new_plain("ACC");
  uint64_t b, c;
  uint32_t port, add, arm, freed, ctl_delivery, sentinel_delivery;
  uint16_t client_port;
  int cfd1, cfd2, lfd = -1;
  (void)lfd;
  if (bind_owner_ctx("nr13 acceptor bind", acc) != 0) return 2;
  port = ok_u32(np_uv_ctx_start_group(acc, 0, 1));
  if (port == 0) return setup_fail("nr13 acceptor", "start_group returned 0");
  client_port = (uint16_t)port;
  b = new_armed("B");
  if (b == 0) return setup_fail("nr13 target B", "creation failed");
  uint64_t b_slot = (uint64_t)(uintptr_t)g_slot;
  if (bind_owner_ctx("nr13 target B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  add = ok_u32(np_uv_ctx_add_accept_target(acc, b));
  arm = ok_u32(np_uv_ctx_arm_accept(acc));
  rec("event=setup|acceptor-port=%u|add=%u|arm=%u", port, add, arm);
  if (add != 1 || arm != 1) return setup_fail("nr13 registration", "acceptor did not register B");
  cfd1 = connect_client4(client_port);
  if (cfd1 < 0) return setup_fail("nr13 control client", "connect failed");
  ctl_delivery = (uint32_t)accept_delivery(acc, b, NULL, 2000);
  rec("event=control-delivery|evaccept=%u", ctl_delivery);
  close(cfd1);
  /* B's owner frees it; C is created at the same exact backing slot. */
  freed = free_ctx("B", b);
  c = new_armed("C");
  if (c == 0) return setup_fail("nr13 successor C", "creation failed");
  uint64_t c_slot = (uint64_t)(uintptr_t)g_slot;
  if (bind_owner_ctx("nr13 successor C bind", c) != 0) return 2;
  (void)np_uv_ctx_run_nowait(c);
  rec("event=successor|b-slot=%llu|c-slot=%llu|free=%u",
      (unsigned long long)b_slot, (unsigned long long)c_slot, freed);
  cfd2 = connect_client4(client_port);
  if (cfd2 < 0) return setup_fail("nr13 sentinel client", "connect failed");
  sentinel_delivery = (uint32_t)accept_delivery(acc, c, NULL, 2000);
  rec("event=sentinel|evaccept=%u", sentinel_delivery);
  close(cfd2);
  free_ctx("C", c);
  free_ctx("ACC", acc);
  return 0;
}

/* --- loop-operation stale-handle scenarios ------------------------------------------------------- */

/* Arm a uniquely identified read callback on `h`: one sentinel byte is buffered and a read submission
 * is queued (not yet applied). The queued submission is the callback the detector counts. */
static int prepare_sentinel_read(uint64_t h, uint32_t *idx_out, int *peer_out) {
  uint16_t port;
  int lfd = posix_listen(AF_INET, &port);
  evt e;
  int idx, peer = -1, n;
  if (lfd < 0) return -1;
  idx = connect_ctx(h, 4, port, lfd, &peer, 0xC0DEu);
  if (idx < 0) { close(lfd); return -1; }
  if (peer_write(peer, "S", 1) != 1) { close(lfd); close(peer); return -1; }
  if (ok_u32(np_uv_ctx_read(h, (uint32_t)idx, 1)) != 1) { close(lfd); close(peer); return -1; }
  if (!drive_until(h, EV_READ, &e, 4000)) { close(lfd); close(peer); return -1; }
  /* Leave the buffered byte in place; the empty take only releases nothing. */
  {
    unsigned char b[8];
    n = take_bytes(np_uv_ctx_take(h, (uint32_t)idx, 0), b, 8);
    (void)n;
  }
  if (ok_u32(np_uv_ctx_read(h, (uint32_t)idx, 1)) != 1) { close(lfd); close(peer); return -1; }
  *idx_out = (uint32_t)idx;
  if (peer_out) *peer_out = peer;
  close(lfd);
  return 1;
}

static int sel_nr14a(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t idx = 0, ctrl_idx = 0, ctrl_events, stale_events, run;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr14a B bind", b) != 0) return 2;
  if (prepare_sentinel_read(b, &idx, NULL) != 1) return setup_fail("nr14a B sentinel", "read setup failed");
  ctl = new_plain("control");
  if (bind_owner_ctx("nr14a control bind", ctl) != 0) return 2;
  if (prepare_sentinel_read(ctl, &ctrl_idx, NULL) != 1)
    return setup_fail("nr14a control sentinel", "read setup failed");
  (void)np_uv_ctx_run_once_timeout(ctl, 0);
  ctrl_events = (uint32_t)count_events(ctl, EV_READ, 0);
  rec("event=control|read-events=%u", ctrl_events);
  /* The sole When. */
  run = ok_u32(np_uv_ctx_run_once_timeout(a, 0));
  stale_events = (uint32_t)count_events(b, EV_READ, 0);
  rec("event=stale|run=%u|b-read-events=%u|b-conn=%u", run, stale_events, idx);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr14b(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t idx = 0, ctrl_idx = 0, ctrl_events, stale_events, run;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr14b B bind", b) != 0) return 2;
  if (prepare_sentinel_read(b, &idx, NULL) != 1) return setup_fail("nr14b B sentinel", "read setup failed");
  ctl = new_plain("control");
  if (bind_owner_ctx("nr14b control bind", ctl) != 0) return 2;
  if (prepare_sentinel_read(ctl, &ctrl_idx, NULL) != 1)
    return setup_fail("nr14b control sentinel", "read setup failed");
  (void)np_uv_ctx_run_nowait(ctl);
  ctrl_events = (uint32_t)count_events(ctl, EV_READ, 0);
  rec("event=control|read-events=%u", ctrl_events);
  /* The sole When. */
  run = ok_u32(np_uv_ctx_run_nowait(a));
  stale_events = (uint32_t)count_events(b, EV_READ, 0);
  rec("event=stale|run=%u|b-read-events=%u|b-conn=%u", run, stale_events, idx);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

struct nr14c_ctrl_args { uint64_t h; uint32_t sends; uint64_t target; };
struct nr14c_stale_args { uint64_t stale; uint64_t valid; uint32_t sends; uint64_t target; };

static void *nr14c_ctrl_helper(void *p) {
  struct nr14c_ctrl_args *a = (struct nr14c_ctrl_args *)p;
  run_gate_wait_entered();
  (void)np_uv_ctx_wheel_wake(a->h);
  g_win_on = 0;
  a->sends = (uint32_t)g_send_count;
  a->target = g_last_send_target;
  run_gate_open();
  return NULL;
}

static void *nr14c_stale_helper(void *p) {
  struct nr14c_stale_args *a = (struct nr14c_stale_args *)p;
  run_gate_wait_entered();
  g_send_count = 0;
  g_last_send_target = 0;
  g_win_on = 1; strcpy(g_window, "stale");
  /* The sole When. */
  (void)np_uv_ctx_wheel_wake(a->stale);
  g_win_on = 0;
  a->sends = (uint32_t)g_send_count;
  a->target = g_last_send_target;
  /* Wake the real parked successor with the window closed so the loop can leave its gate. */
  (void)np_uv_ctx_wheel_wake(a->valid);
  run_gate_open();
  return NULL;
}

static int sel_nr14c(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t ctrl_sends, stale_sends;
  uint64_t stale_target;
  struct nr14c_ctrl_args cargs = {0};
  struct nr14c_stale_args sargs = {0};
  pthread_t ctrl_th, stale_th;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr14c B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  if (!g_b_async_seen) return setup_fail("nr14c B async", "no async registration observed");
  rec("event=b-async|handle=%llu", (unsigned long long)g_b_async);
  ctl = new_plain("control");
  if (bind_owner_ctx("nr14c control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);

  /* Park the control loop, observe its parked-only wheel wake on a foreign thread, then release it. */
  run_gate_arm();
  g_send_count = 0;
  g_last_send_target = 0;
  g_win_on = 1; strcpy(g_window, "ctrl");
  cargs.h = ctl;
  if (pthread_create(&ctrl_th, NULL, nr14c_ctrl_helper, &cargs) != 0)
    return setup_fail("nr14c control helper", "pthread_create failed");
  (void)np_uv_ctx_run_once_timeout(ctl, 0);
  pthread_join(ctrl_th, NULL);
  ctrl_sends = cargs.sends;
  rec("event=control|sends=%u", ctrl_sends);

  /* Park the successor B, test the stale window against its parked wake, then wake B validly. */
  run_gate_arm();
  sargs.stale = a;
  sargs.valid = b;
  if (pthread_create(&stale_th, NULL, nr14c_stale_helper, &sargs) != 0)
    return setup_fail("nr14c stale helper", "pthread_create failed");
  (void)np_uv_ctx_run_once_timeout(b, 0);
  pthread_join(stale_th, NULL);
  stale_sends = sargs.sends;
  stale_target = sargs.target;
  rec("event=stale|sends=%u|target=%llu|b-async=%llu", stale_sends,
      (unsigned long long)stale_target, (unsigned long long)g_b_async);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr14d(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t ctrl_signals, stale_signals, stale_return;
  int ctrl_signum = 0, stale_signum = 0;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr14d B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  ctl = new_plain("control");
  if (bind_owner_ctx("nr14d control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  g_signal_count = 0;
  g_win_on = 1; strcpy(g_window, "ctrl");
  (void)np_uv_ctx_signal_watch(ctl, SIGUSR1, 0);
  (void)np_uv_ctx_run_nowait(ctl);
  g_win_on = 0;
  ctrl_signals = (uint32_t)g_signal_count;
  ctrl_signum = g_last_signal;
  rec("event=control|signals=%u|signum=%d", ctrl_signals, ctrl_signum);
  g_signal_count = 0;
  g_win_on = 1; strcpy(g_window, "stale");
  /* The sole When. */
  stale_return = ok_u32(np_uv_ctx_signal_watch(a, SIGUSR2, 0));
  (void)np_uv_ctx_run_nowait(b);
  g_win_on = 0;
  stale_signals = (uint32_t)g_signal_count;
  stale_signum = g_last_signal;
  rec("event=stale|return=%u|signals=%u|signum=%d|b-signum=%d", stale_return, stale_signals,
      stale_signum, SIGUSR2);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

/* Queue one completed-connect event on `h` without draining it. */
static int queue_connect_event(uint64_t h, uint16_t port, uint32_t token) {
  if (ok_u32(np_uv_ctx_connect(h, 0x7F000001u, port, token, 0)) != 1) return 0;
  for (int i = 0; i < 500; i++) (void)np_uv_ctx_run_nowait(h);
  return 1;
}

static int first_event_of_kind(uint64_t h, uint32_t kind, const char *who) {
  evt es[64];
  int n = drain_events(h, es, 64);
  int len = n;
  int found = 0;
  for (int i = 0; i < n; i++) if (es[i].kind == kind) found = 1;
  rec("event=readout|who=%s|len=%d|found=%d|kind=%u", who, len, found, kind);
  return found;
}

static int sel_nr14e(void) {
  uint64_t a = 0, b = 0, ctl;
  uint16_t portb, portc;
  int lfd_b, lfd_c, peer = -1, idx;
  int ctl_found, b_found, stale_len;
  evt es[64];
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr14e B bind", b) != 0) return 2;
  lfd_b = posix_listen(AF_INET, &portb);
  if (lfd_b < 0) return setup_fail("nr14e listener", "bind failed");
  idx = connect_ctx(b, 4, portb, lfd_b, &peer, 0x11u);
  if (idx < 0) return setup_fail("nr14e B connect", "connect failed");
  if (!queue_connect_event(b, portb, 0x12u)) return setup_fail("nr14e B event", "second connect refused");
  lfd_c = posix_listen(AF_INET, &portc);
  if (lfd_c < 0) return setup_fail("nr14e control listener", "bind failed");
  ctl = new_plain("control");
  if (bind_owner_ctx("nr14e control bind", ctl) != 0) return 2;
  if (connect_ctx(ctl, 4, portc, lfd_c, NULL, 0x21u) < 0) return setup_fail("nr14e control connect", "failed");
  if (!queue_connect_event(ctl, portc, 0x22u)) return setup_fail("nr14e control event", "second connect refused");
  ctl_found = first_event_of_kind(ctl, EV_CONNECT, "control");
  /* The sole When. */
  stale_len = drain_events(a, es, 64);
  rec("event=stale|events=%d", stale_len);
  b_found = first_event_of_kind(b, EV_CONNECT, "b");
  rec("event=found|control=%d|b=%d", ctl_found, b_found);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(lfd_b); close(lfd_c);
  return 0;
}

static int sel_nr14f(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t idx = 0, ctrl_idx = 0, ctrl_stop, b_run, b_reads;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr14f B bind", b) != 0) return 2;
  if (prepare_sentinel_read(b, &idx, NULL) != 1) return setup_fail("nr14f B sentinel", "read setup failed");
  ctl = new_plain("control");
  if (bind_owner_ctx("nr14f control bind", ctl) != 0) return 2;
  if (prepare_sentinel_read(ctl, &ctrl_idx, NULL) != 1)
    return setup_fail("nr14f control sentinel", "read setup failed");
  (void)np_uv_ctx_stop(ctl);
  ctrl_stop = ok_u32(np_uv_ctx_run_nowait(ctl));
  rec("event=control|stop-drive=%u", ctrl_stop);
  /* The sole When. */
  (void)np_uv_ctx_stop(a);
  b_run = ok_u32(np_uv_ctx_run_nowait(b));
  b_reads = (uint32_t)count_events(b, EV_READ, 0);
  rec("event=b-after|run=%u|read-events=%u|b-conn=%u", b_run, b_reads, idx);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr14g(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t ctrl_free, stale_free;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  ctl = new_plain("control");
  ctrl_free = free_ctx("control", ctl);
  /* The sole When: the stale free. Nothing uses B afterwards. */
  stale_free = free_ctx("A-stale", a);
  rec("event=stale|free-result=%u|b-handle=%llu", stale_free, (unsigned long long)b);
  rec("event=control|free-result=%u", ctrl_free);
  return 0;
}

/* --- listener and accept-route stale-handle scenarios -------------------------------------------- */

static int sel_nr15a(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t ctrl_port, stale_port, b_probe;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15a B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr15a control bind", ctl) != 0) return 2;
  ctrl_port = ok_u32(np_uv_ctx_start(ctl, 0));
  rec("event=control|port=%u", ctrl_port);
  /* The sole When. */
  stale_port = ok_u32(np_uv_ctx_start(a, 0));
  rec("event=stale|port=%u", stale_port);
  b_probe = ok_u32(np_uv_ctx_start(b, 0));
  rec("event=b-probe|port=%u", b_probe);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr15b(void) {
  uint64_t a = 0, b = 0, ctl;
  unsigned char packed[16];
  int ctrl_len, stale_len;
  uint32_t b_probe;
  unsigned char loop[4] = {127, 0, 0, 1};
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15b B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr15b control bind", ctl) != 0) return 2;
  ctrl_len = take_bytes(np_uv_ctx_start_addr(ctl, 4, sarray(loop, 4), 0, 0), packed, 16);
  rec("event=control|packed-len=%d", ctrl_len);
  /* The sole When. */
  stale_len = take_bytes(np_uv_ctx_start_addr(a, 4, sarray(loop, 4), 0, 0), packed, 16);
  rec("event=stale|packed-len=%d", stale_len);
  b_probe = ok_u32(np_uv_ctx_start(b, 0));
  rec("event=b-probe|port=%u", b_probe);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr15c(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t ctrl_port, stale_port, b_probe;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15c B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr15c control bind", ctl) != 0) return 2;
  ctrl_port = ok_u32(np_uv_ctx_start_group(ctl, 0, 1));
  rec("event=control|port=%u", ctrl_port);
  /* The sole When. */
  stale_port = ok_u32(np_uv_ctx_start_group(a, 0, 1));
  rec("event=stale|port=%u", stale_port);
  b_probe = ok_u32(np_uv_ctx_start_group(b, 0, 1));
  rec("event=b-probe|port=%u", b_probe);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr15d(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t b_port, ctrl_port, ctrl_mode, b_mode, stale_mode;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15d B bind", b) != 0) return 2;
  b_port = ok_u32(np_uv_ctx_start_group(b, 0, 1));
  b_mode = ok_u32(np_uv_ctx_listener_mode(b));
  ctl = new_plain("control");
  if (bind_owner_ctx("nr15d control bind", ctl) != 0) return 2;
  ctrl_port = ok_u32(np_uv_ctx_start_group(ctl, 0, 1));
  ctrl_mode = ok_u32(np_uv_ctx_listener_mode(ctl));
  rec("event=control|port=%u|mode=%u", ctrl_port, ctrl_mode);
  /* The sole When. */
  stale_mode = ok_u32(np_uv_ctx_listener_mode(a));
  rec("event=stale|mode=%u|b-mode=%u|b-port=%u", stale_mode, b_mode, b_port);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr15e(void) {
  uint64_t a = 0, b = 0, t, ca, ct;
  uint32_t b_port, ctl_add, ctl_arm, stale_result, b_arm;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15e B bind", b) != 0) return 2;
  b_port = ok_u32(np_uv_ctx_start_group(b, 0, 1));
  if (b_port == 0) return setup_fail("nr15e B acceptor", "start_group failed");
  t = new_plain("T");
  if (bind_owner_ctx("nr15e T bind", t) != 0) return 2;
  ca = new_plain("control-acceptor");
  ct = new_plain("control-target");
  if (bind_owner_ctx("nr15e control-acceptor bind", ca) != 0) return 2;
  if (bind_owner_ctx("nr15e control-target bind", ct) != 0) return 2;
  (void)np_uv_ctx_start_group(ca, 0, 1);
  ctl_add = ok_u32(np_uv_ctx_add_accept_target(ca, ct));
  ctl_arm = ok_u32(np_uv_ctx_arm_accept(ca));
  rec("event=control|add=%u|arm=%u", ctl_add, ctl_arm);
  /* The sole When. */
  stale_result = ok_u32(np_uv_ctx_add_accept_target(a, t));
  b_arm = ok_u32(np_uv_ctx_arm_accept(b));
  rec("event=stale|result=%u|b-arm=%u", stale_result, b_arm);
  free_ctx("B", b);
  free_ctx("T", t);
  free_ctx("control-acceptor", ca);
  free_ctx("control-target", ct);
  return 0;
}

static int sel_nr15f(void) {
  uint64_t a = 0, b = 0, x, ca, ct;
  uint32_t x_port, ctl_add, ctl_arm, stale_result, x_arm;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15f B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  x = new_plain("X");
  if (bind_owner_ctx("nr15f X bind", x) != 0) return 2;
  x_port = ok_u32(np_uv_ctx_start_group(x, 0, 1));
  if (x_port == 0) return setup_fail("nr15f X acceptor", "start_group failed");
  ca = new_plain("control-acceptor");
  ct = new_plain("control-target");
  if (bind_owner_ctx("nr15f control-acceptor bind", ca) != 0) return 2;
  if (bind_owner_ctx("nr15f control-target bind", ct) != 0) return 2;
  (void)np_uv_ctx_start_group(ca, 0, 1);
  ctl_add = ok_u32(np_uv_ctx_add_accept_target(ca, ct));
  ctl_arm = ok_u32(np_uv_ctx_arm_accept(ca));
  rec("event=control|add=%u|arm=%u", ctl_add, ctl_arm);
  /* The sole When. */
  stale_result = ok_u32(np_uv_ctx_add_accept_target(x, a));
  x_arm = ok_u32(np_uv_ctx_arm_accept(x));
  rec("event=stale|result=%u|x-arm=%u|b-successor=%llu", stale_result, x_arm,
      (unsigned long long)b);
  free_ctx("B", b);
  free_ctx("X", x);
  free_ctx("control-acceptor", ca);
  free_ctx("control-target", ct);
  return 0;
}

static int sel_nr15g(void) {
  uint64_t a = 0, b = 0, tb, ca, ct;
  uint32_t b_port, b_add, ctl_add, ctl_arm, stale_result, b_arm_after;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15g B bind", b) != 0) return 2;
  b_port = ok_u32(np_uv_ctx_start_group(b, 0, 1));
  tb = new_plain("B-target");
  if (bind_owner_ctx("nr15g B-target bind", tb) != 0) return 2;
  b_add = ok_u32(np_uv_ctx_add_accept_target(b, tb));
  if (b_port == 0 || b_add != 1) return setup_fail("nr15g B acceptor", "registration failed");
  ca = new_plain("control-acceptor");
  ct = new_plain("control-target");
  if (bind_owner_ctx("nr15g control-acceptor bind", ca) != 0) return 2;
  if (bind_owner_ctx("nr15g control-target bind", ct) != 0) return 2;
  (void)np_uv_ctx_start_group(ca, 0, 1);
  ctl_add = ok_u32(np_uv_ctx_add_accept_target(ca, ct));
  ctl_arm = ok_u32(np_uv_ctx_arm_accept(ca));
  rec("event=control|add=%u|arm=%u", ctl_add, ctl_arm);
  /* The sole When. */
  stale_result = ok_u32(np_uv_ctx_arm_accept(a));
  b_arm_after = ok_u32(np_uv_ctx_arm_accept(b));
  rec("event=stale|result=%u|b-arm-after=%u", stale_result, b_arm_after);
  free_ctx("B", b);
  free_ctx("B-target", tb);
  free_ctx("control-acceptor", ca);
  free_ctx("control-target", ct);
  return 0;
}

/* One fallback acceptor with one target, unarmed, and a client connected through it. Returns the
 * acceptor port. */
static uint32_t setup_handoff_pair(uint64_t acc, uint64_t target) {
  uint32_t port = ok_u32(np_uv_ctx_start_group(acc, 0, 1));
  uint32_t add, arm;
  (void)np_uv_ctx_run_nowait(target);
  add = ok_u32(np_uv_ctx_add_accept_target(acc, target));
  arm = ok_u32(np_uv_ctx_arm_accept(acc));
  if (port == 0 || add != 1 || arm != 1) return 0;
  return port;
}

/* One dedicated owner TID performs the whole NR15h context lifecycle. The main/orchestration TID
 * issues the sole stale-A stop while the owner is parked at the uv_accept gate. */
struct nr15h_owner {
  uint64_t a, b, x, dx, dt;
  uint32_t x_port, dport;
  uint32_t ctrl_stop_delivery, ctrl_delivery, sentinel_delivery;
  int cfd, cfd2;
  int failed;
  int rc;
};

static void nr15h_mark_failed(struct nr15h_owner *o) {
  pthread_mutex_lock(&g_gate_mu);
  o->failed = 1;
  pthread_cond_broadcast(&g_gate_cv);
  pthread_mutex_unlock(&g_gate_mu);
}

static int nr15h_fail(struct nr15h_owner *o, const char *what, const char *detail) {
  o->rc = setup_fail(what, detail);
  nr15h_mark_failed(o);
  return o->rc;
}

static void *nr15h_owner_thread(void *p) {
  struct nr15h_owner *o = (struct nr15h_owner *)p;
  evt e;
  o->rc = slot_ab(&o->a, &o->b);
  if (o->rc != 0) { nr15h_mark_failed(o); return NULL; }
  if (bind_owner_ctx("nr15h B bind", o->b) != 0) {
    o->rc = 2;
    nr15h_mark_failed(o);
    return NULL;
  }
  o->x = new_plain("X");
  if (bind_owner_ctx("nr15h X bind", o->x) != 0) {
    o->rc = 2;
    nr15h_mark_failed(o);
    return NULL;
  }
  o->x_port = setup_handoff_pair(o->x, o->b);
  if (o->x_port == 0) { nr15h_fail(o, "nr15h X pair", "acceptor registration failed"); return NULL; }
  o->dx = new_plain("control-acceptor");
  o->dt = new_plain("control-target");
  if (bind_owner_ctx("nr15h control-acceptor bind", o->dx) != 0) {
    o->rc = 2;
    nr15h_mark_failed(o);
    return NULL;
  }
  if (bind_owner_ctx("nr15h control-target bind", o->dt) != 0) {
    o->rc = 2;
    nr15h_mark_failed(o);
    return NULL;
  }
  o->dport = setup_handoff_pair(o->dx, o->dt);
  if (o->dport == 0) { nr15h_fail(o, "nr15h control pair", "registration failed"); return NULL; }
  /* The disposable stop control, on the owner TID. */
  {
    int dclient = connect_client4((uint16_t)o->dport);
    if (dclient < 0) { nr15h_fail(o, "nr15h control client", "connect failed"); return NULL; }
    (void)np_uv_ctx_run_nowait(o->dx);     /* accept and queue the descriptor to dt */
    (void)np_uv_ctx_stop_accepts(o->dt);   /* the detector's positive stop */
    (void)np_uv_ctx_run_nowait(o->dt);     /* applying it closes instead of adopting */
    o->ctrl_stop_delivery = (uint32_t)count_events(o->dt, EV_ACCEPT, 0);
    close(dclient);
  }
  rec("event=control-stop|evaccept=%u", o->ctrl_stop_delivery);
  /* The X->B control delivery, on the owner TID. */
  o->cfd = connect_client4((uint16_t)o->x_port);
  if (o->cfd < 0) { nr15h_fail(o, "nr15h control client", "connect failed"); return NULL; }
  o->ctrl_delivery = (uint32_t)accept_delivery(o->x, o->b, &e, 2000);
  close(o->cfd);
  o->cfd = -1;
  rec("event=control-delivery|evaccept=%u", o->ctrl_delivery);
  /* The sentinel client is accepted at the uv_accept barrier. The owner TID drives X until the
   * wrapper records entry and waits; the main/orchestration TID issues the sole When meanwhile. */
  o->cfd2 = connect_client4((uint16_t)o->x_port);
  if (o->cfd2 < 0) { nr15h_fail(o, "nr15h sentinel client", "connect failed"); return NULL; }
  pthread_mutex_lock(&g_gate_mu);
  g_accept_entered = 0;
  g_accept_open = 0;
  g_accept_armed = 1;
  pthread_mutex_unlock(&g_gate_mu);
  (void)np_uv_ctx_run_nowait(o->x);
  /* The wrapper forwarded exactly one real accept after the main TID opened the gate. */
  o->sentinel_delivery = (uint32_t)accept_delivery(o->x, o->b, &e, 2000);
  rec("event=sentinel|evaccept=%u", o->sentinel_delivery);
  close(o->cfd2);
  o->cfd2 = -1;
  free_ctx("B", o->b);
  free_ctx("X", o->x);
  free_ctx("control-acceptor", o->dx);
  free_ctx("control-target", o->dt);
  return NULL;
}

static int sel_nr15h(void) {
  struct nr15h_owner o;
  pthread_t th;
  memset(&o, 0, sizeof(o));
  o.cfd = -1;
  o.cfd2 = -1;
  if (pthread_create(&th, NULL, nr15h_owner_thread, &o) != 0)
    return setup_fail("nr15h owner thread", "pthread_create failed");
  pthread_mutex_lock(&g_gate_mu);
  while (!g_accept_entered && !o.failed) pthread_cond_wait(&g_gate_cv, &g_gate_mu);
  pthread_mutex_unlock(&g_gate_mu);
  if (o.failed) {
    pthread_join(th, NULL);
    return o.rc;
  }
  /* The sole When, on the main/orchestration TID: stale A stops target adoption. */
  (void)np_uv_ctx_stop_accepts(o.a);
  pthread_mutex_lock(&g_gate_mu);
  g_accept_open = 1;
  pthread_cond_broadcast(&g_gate_cv);
  pthread_mutex_unlock(&g_gate_mu);
  pthread_join(th, NULL);
  return o.rc;
}

static int sel_nr15i(void) {
  uint64_t a = 0, b = 0, l;
  uint16_t portb, portc;
  int lfd_b, lfd_c, cfd, cfd2, idx;
  uint32_t ctrl_first, ctrl_second, b_first, b_second, b_run, stale_return;
  evt e;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr15i B bind", b) != 0) return 2;
  {
    uint32_t bp = ok_u32(np_uv_ctx_start(b, 0));
    if (bp == 0) return setup_fail("nr15i B listener", "bind failed");
    portb = (uint16_t)bp;
  }
  /* Control: the same export stops a listener, so a later pending client is not accepted. */
  l = new_plain("control-listener");
  if (bind_owner_ctx("nr15i control-listener bind", l) != 0) return 2;
  {
    uint32_t cp = ok_u32(np_uv_ctx_start(l, 0));
    if (cp == 0) return setup_fail("nr15i control listener", "bind failed");
    portc = (uint16_t)cp;
  }
  cfd = connect_client4(portc);
  if (cfd < 0) return setup_fail("nr15i control client", "connect failed");
  ctrl_first = (uint32_t)accept_delivery(l, l, &e, 500);
  (void)np_uv_ctx_stop_listener(l);
  (void)np_uv_ctx_run_nowait(l);
  cfd2 = connect_client4(portc);
  if (cfd2 >= 0) {
    ctrl_second = (uint32_t)accept_delivery(l, l, &e, 200);
  } else {
    ctrl_second = 0;
  }
  rec("event=control|first=%u|second=%u", ctrl_first, ctrl_second);
  /* B: one fresh acceptance, then a pending sentinel client. */
  cfd = connect_client4(portb);
  if (cfd < 0) return setup_fail("nr15i B client", "connect failed");
  b_first = (uint32_t)accept_delivery(b, b, &e, 2000);
  rec("event=b-first|evaccept=%u", b_first);
  cfd2 = connect_client4(portb);
  if (cfd2 < 0) return setup_fail("nr15i sentinel client", "connect failed");
  /* The sole When. */
  stale_return = ok_u32(np_uv_ctx_stop_listener(a));
  b_run = ok_u32(np_uv_ctx_run_nowait(b));
  b_second = (uint32_t)count_events(b, EV_ACCEPT, 0);
  rec("event=stale|return=%u|b-run=%u|second-evaccept=%u", stale_return, b_run, b_second);
  free_ctx("B", b);
  free_ctx("control-listener", l);
  return 0;
}

/* --- connection stale-handle scenarios ----------------------------------------------------------- */

typedef struct { int idx; int peer; int lfd; uint16_t port; } bconn;

static int make_conn(uint64_t h, int family, uint32_t token, bconn *bc) {
  bc->lfd = posix_listen(family == 4 ? AF_INET : AF_INET6, &bc->port);
  if (bc->lfd < 0) return 0;
  bc->idx = connect_ctx(h, family, bc->port, bc->lfd, &bc->peer, token);
  return bc->idx >= 0 && bc->peer >= 0;
}

static void bytes_hex(const unsigned char *p, int n, char *out, size_t cap) {
  size_t o = 0;
  for (int i = 0; i < n && o + 3 < cap; i++) {
    snprintf(out + o, cap - o, "%02x", p[i]);
    o += 2;
  }
  out[o] = 0;
}

static int sel_nr16a_family(int family) {
  uint64_t a = 0, b = 0, ctl;
  uint16_t port;
  int lfd, ctl_idx, ctl_peer = -1, sentinel_peer = -1, found;
  evt e;
  uint32_t stale_return;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16 B bind", b) != 0) return 2;
  lfd = posix_listen(family == 4 ? AF_INET : AF_INET6, &port);
  if (lfd < 0) return setup_fail("nr16 connect listener", "bind failed");
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16 control bind", ctl) != 0) return 2;
  ctl_idx = connect_ctx(ctl, family, port, lfd, &ctl_peer, 0x51u);
  rec("event=control|connected=%d|idx=%d", ctl_idx >= 0 && ctl_peer >= 0, ctl_idx);
  (void)np_uv_ctx_run_nowait(b);
  /* The sole When. */
  if (family == 4) {
    stale_return = ok_u32(np_uv_ctx_connect(a, 0x7F000001u, port, 0x52u, 0));
  } else {
    unsigned char addr[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
    stale_return = ok_u32(np_uv_ctx_connect6(a, sarray(addr, 16), port, 0x52u, 0));
  }
  found = drive_until(b, EV_CONNECT, &e, 500);
  sentinel_peer = accept_bounded(lfd, 100);
  rec("event=stale|return=%u|drive-found=%d|accepted=%d", stale_return, found,
      sentinel_peer >= 0);
  if (sentinel_peer >= 0) close(sentinel_peer);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(lfd);
  if (ctl_peer >= 0) close(ctl_peer);
  return 0;
}

static int sel_nr16a(void) { return sel_nr16a_family(4); }
static int sel_nr16b(void) { return sel_nr16a_family(6); }

static int sel_nr16c(void) {
  uint64_t a = 0, b = 0, ctl;
  bconn cb, cc;
  char stale_txt[64] = "", b_txt[64] = "", ctl_txt[64] = "";
  int stale_len, b_len, ctl_len;
  unsigned char buf[64];
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16c B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16c control bind", ctl) != 0) return 2;
  if (!make_conn(b, 4, 0x61u, &cb)) return setup_fail("nr16c B connection", "setup failed");
  if (!make_conn(ctl, 4, 0x62u, &cc)) return setup_fail("nr16c control connection", "setup failed");
  /* Queue the sentinel bytes in B's own connection buffer. */
  peer_write(cb.peer, "SENTINEL-C", 10);
  (void)np_uv_ctx_read(b, (uint32_t)cb.idx, 10);
  if (!drive_until(b, EV_READ, NULL, 4000)) return setup_fail("nr16c B buffer", "read did not arrive");
  /* Positive control: the same export returns the control connection's bytes. */
  peer_write(cc.peer, "CTRL", 4);
  (void)np_uv_ctx_read(ctl, (uint32_t)cc.idx, 4);
  if (!drive_until(ctl, EV_READ, NULL, 4000)) return setup_fail("nr16c control buffer", "read did not arrive");
  ctl_len = take_bytes(np_uv_ctx_take(ctl, (uint32_t)cc.idx, 4), buf, 64);
  if (ctl_len > 0) { memcpy(ctl_txt, buf, (size_t)(ctl_len < 63 ? ctl_len : 63)); ctl_txt[ctl_len < 63 ? ctl_len : 63] = 0; }
  rec("event=control|len=%d|text=%s", ctl_len, ctl_txt);
  /* The sole When. */
  stale_len = take_bytes(np_uv_ctx_take(a, (uint32_t)cb.idx, 10), buf, 64);
  if (stale_len > 0) { memcpy(stale_txt, buf, (size_t)(stale_len < 63 ? stale_len : 63)); stale_txt[stale_len < 63 ? stale_len : 63] = 0; }
  rec("event=stale|len=%d|text=%s", stale_len, stale_txt);
  b_len = take_bytes(np_uv_ctx_take(b, (uint32_t)cb.idx, 10), buf, 64);
  if (b_len > 0) { memcpy(b_txt, buf, (size_t)(b_len < 63 ? b_len : 63)); b_txt[b_len < 63 ? b_len : 63] = 0; }
  rec("event=b-after|len=%d|text=%s", b_len, b_txt);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(cb.lfd); close(cc.lfd);
  return 0;
}

static int sel_nr16d(void) {
  uint64_t a = 0, b = 0, ctl;
  bconn cb, cc;
  int stale_got = 0, stale_len = 0, later_len = 0, ctl_len;
  unsigned char buf[64];
  char stale_txt[64] = "", later_txt[64] = "";
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16d B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16d control bind", ctl) != 0) return 2;
  if (!make_conn(b, 4, 0x71u, &cb)) return setup_fail("nr16d B connection", "setup failed");
  if (!make_conn(ctl, 4, 0x72u, &cc)) return setup_fail("nr16d control connection", "setup failed");
  peer_write(cb.peer, "SENTINEL-D", 10);
  peer_write(cc.peer, "CTRL-D", 6);
  (void)np_uv_ctx_read(ctl, (uint32_t)cc.idx, 6);
  if (!drive_until(ctl, EV_READ, NULL, 4000)) return setup_fail("nr16d control read", "no completion");
  ctl_len = take_bytes(np_uv_ctx_take(ctl, (uint32_t)cc.idx, 6), buf, 64);
  rec("event=control|len=%d", ctl_len);
  /* The sole When. */
  (void)np_uv_ctx_read(a, (uint32_t)cb.idx, 10);
  for (int i = 0; i < 500; i++) {
    evt es[32];
    int n;
    (void)np_uv_ctx_run_nowait(b);
    n = drain_events(b, es, 32);
    for (int j = 0; j < n; j++) if (es[j].kind == EV_READ) { stale_got = 1; }
    if (stale_got) break;
  }
  if (stale_got) {
    stale_len = take_bytes(np_uv_ctx_take(b, (uint32_t)cb.idx, 10), buf, 64);
    if (stale_len > 0) { memcpy(stale_txt, buf, (size_t)(stale_len < 63 ? stale_len : 63)); stale_txt[stale_len < 63 ? stale_len : 63] = 0; }
  }
  rec("event=stale|got=%d|len=%d|text=%s", stale_got, stale_len, stale_txt);
  (void)np_uv_ctx_read(b, (uint32_t)cb.idx, 10);
  if (drive_until(b, EV_READ, NULL, 4000)) {
    later_len = take_bytes(np_uv_ctx_take(b, (uint32_t)cb.idx, 10), buf, 64);
    if (later_len > 0) { memcpy(later_txt, buf, (size_t)(later_len < 63 ? later_len : 63)); later_txt[later_len < 63 ? later_len : 63] = 0; }
  }
  rec("event=later|len=%d|text=%s", later_len, later_txt);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(cb.lfd); close(cc.lfd);
  return 0;
}

static int nr16_write_case(int vectored) {
  uint64_t a = 0, b = 0, ctl;
  bconn cb, cc;
  int ctl_len, stale_len;
  unsigned char buf[64];
  char ctl_txt[64] = "", stale_txt[64] = "";
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16 B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16 control bind", ctl) != 0) return 2;
  if (!make_conn(b, 4, 0x81u, &cb)) return setup_fail("nr16 write B connection", "setup failed");
  if (!make_conn(ctl, 4, 0x82u, &cc)) return setup_fail("nr16 write control connection", "setup failed");
  if (vectored) {
    lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(2));
    chunks = lean_array_push(chunks, sarray("CTRL-", 5));
    chunks = lean_array_push(chunks, sarray("V", 1));
    (void)np_uv_ctx_writev(ctl, (uint32_t)cc.idx, chunks);
  } else {
    (void)np_uv_ctx_write(ctl, (uint32_t)cc.idx, sarray("CTRL-W", 6));
  }
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_len = probe_read(cc.peer, buf, 64);
  if (ctl_len > 0) { memcpy(ctl_txt, buf, (size_t)(ctl_len < 63 ? ctl_len : 63)); ctl_txt[ctl_len < 63 ? ctl_len : 63] = 0; }
  rec("event=control|len=%d|text=%s", ctl_len, ctl_txt);
  /* The sole When. */
  if (vectored) {
    lean_object *chunks = lean_mk_empty_array_with_capacity(lean_box(2));
    chunks = lean_array_push(chunks, sarray("SEN", 3));
    chunks = lean_array_push(chunks, sarray("TINEL-V", 7));
    (void)np_uv_ctx_writev(a, (uint32_t)cb.idx, chunks);
  } else {
    (void)np_uv_ctx_write(a, (uint32_t)cb.idx, sarray("SENTINEL-W", 10));
  }
  (void)np_uv_ctx_run_nowait(b);
  stale_len = probe_read(cb.peer, buf, 64);
  if (stale_len > 0) { memcpy(stale_txt, buf, (size_t)(stale_len < 63 ? stale_len : 63)); stale_txt[stale_len < 63 ? stale_len : 63] = 0; }
  rec("event=stale|len=%d|text=%s", stale_len, stale_txt);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(cb.lfd); close(cc.lfd);
  return 0;
}

static int sel_nr16e(void) { return nr16_write_case(0); }
static int sel_nr16f(void) { return nr16_write_case(1); }

static int sel_nr16g(void) {
  uint64_t a = 0, b = 0, ctl;
  bconn cb, cc;
  int ctl_eof, stale_eof;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16g B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16g control bind", ctl) != 0) return 2;
  if (!make_conn(b, 4, 0x91u, &cb)) return setup_fail("nr16g B connection", "setup failed");
  if (!make_conn(ctl, 4, 0x92u, &cc)) return setup_fail("nr16g control connection", "setup failed");
  (void)np_uv_ctx_shutdown(ctl, (uint32_t)cc.idx);
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_eof = probe_eof(cc.peer);
  rec("event=control|eof=%d", ctl_eof);
  /* The sole When. */
  (void)np_uv_ctx_shutdown(a, (uint32_t)cb.idx);
  (void)np_uv_ctx_run_nowait(b);
  stale_eof = probe_eof(cb.peer);
  rec("event=stale|eof=%d", stale_eof);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(cb.lfd); close(cc.lfd);
  return 0;
}

static int sel_nr16h(void) {
  uint64_t a = 0, b = 0, ctl;
  bconn cb, cc;
  int ctl_eof, stale_eof, b_len = 0;
  unsigned char buf[32];
  char b_txt[32] = "";
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16h B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16h control bind", ctl) != 0) return 2;
  if (!make_conn(b, 4, 0xA1u, &cb)) return setup_fail("nr16h B connection", "setup failed");
  if (!make_conn(ctl, 4, 0xA2u, &cc)) return setup_fail("nr16h control connection", "setup failed");
  (void)np_uv_ctx_close(ctl, (uint32_t)cc.idx);
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_eof = probe_eof(cc.peer);
  rec("event=control|closed=%d", ctl_eof);
  /* The sole When. */
  (void)np_uv_ctx_close(a, (uint32_t)cb.idx);
  (void)np_uv_ctx_run_nowait(b);
  stale_eof = probe_eof(cb.peer);
  peer_write(cb.peer, "OK", 2);
  (void)np_uv_ctx_read(b, (uint32_t)cb.idx, 2);
  if (drive_until(b, EV_READ, NULL, 1000)) {
    b_len = take_bytes(np_uv_ctx_take(b, (uint32_t)cb.idx, 2), buf, 32);
    if (b_len > 0) { memcpy(b_txt, buf, (size_t)(b_len < 31 ? b_len : 31)); b_txt[b_len < 31 ? b_len : 31] = 0; }
  }
  if (b_len <= 0) snprintf(b_txt, sizeof(b_txt), "none");
  rec("event=stale|closed=%d|b-usable=%d|b-text=%s", stale_eof, b_len, b_txt);
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(cb.lfd); close(cc.lfd);
  return 0;
}

static int sel_nr16_meta(int which) {
  uint64_t a = 0, b = 0, ctl;
  bconn cb, cc;
  uint32_t b_val = 0, ctl_val = 0, stale_val = 0;
  int family = which == 3 ? 6 : 4;
  unsigned char b_bytes[16], stale_bytes[16];
  int b_len = 0, stale_len;
  char b_hex[64] = "", stale_hex[64] = "";
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr16 meta B bind", b) != 0) return 2;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr16 meta control bind", ctl) != 0) return 2;
  if (!make_conn(b, family, 0xB0u + (uint32_t)which, &cb))
    return setup_fail("nr16 meta B connection", "setup failed");
  if (!make_conn(ctl, family, 0xC0u + (uint32_t)which, &cc))
    return setup_fail("nr16 meta control connection", "setup failed");
  switch (which) {
    case 0:
      b_val = ok_u32(np_uv_ctx_peer_family(b, (uint32_t)cb.idx));
      ctl_val = ok_u32(np_uv_ctx_peer_family(ctl, (uint32_t)cc.idx));
      break;
    case 1:
      b_val = ok_u32(np_uv_ctx_peer_ipv4(b, (uint32_t)cb.idx));
      ctl_val = ok_u32(np_uv_ctx_peer_ipv4(ctl, (uint32_t)cc.idx));
      break;
    case 2:
      b_val = ok_u32(np_uv_ctx_peer_port(b, (uint32_t)cb.idx));
      ctl_val = ok_u32(np_uv_ctx_peer_port(ctl, (uint32_t)cc.idx));
      break;
    case 3:
      b_len = take_bytes(np_uv_ctx_peer_ipv6(b, (uint32_t)cb.idx), b_bytes, 16);
      (void)take_bytes(np_uv_ctx_peer_ipv6(ctl, (uint32_t)cc.idx), stale_bytes, 16);
      bytes_hex(b_bytes, b_len, b_hex, sizeof(b_hex));
      break;
  }
  rec("event=control|value=%u", ctl_val);
  /* The sole When. */
  if (which == 3) {
    stale_len = take_bytes(np_uv_ctx_peer_ipv6(a, (uint32_t)cb.idx), stale_bytes, 16);
    bytes_hex(stale_bytes, stale_len, stale_hex, sizeof(stale_hex));
    rec("event=stale|len=%d|hex=%s|b-len=%d|b-hex=%s", stale_len, stale_hex, b_len, b_hex);
  } else {
    switch (which) {
      case 0: stale_val = ok_u32(np_uv_ctx_peer_family(a, (uint32_t)cb.idx)); break;
      case 1: stale_val = ok_u32(np_uv_ctx_peer_ipv4(a, (uint32_t)cb.idx)); break;
      case 2: stale_val = ok_u32(np_uv_ctx_peer_port(a, (uint32_t)cb.idx)); break;
    }
    rec("event=stale|value=%u|b-value=%u", stale_val, b_val);
  }
  free_ctx("B", b);
  free_ctx("control", ctl);
  close(cb.lfd); close(cc.lfd);
  return 0;
}

static int sel_nr16i(void) { return sel_nr16_meta(0); }
static int sel_nr16j(void) { return sel_nr16_meta(1); }
static int sel_nr16l(void) { return sel_nr16_meta(2); }
static int sel_nr16k(void) {
  /* A missing IPv6 loopback is a prerequisite block, not a red. */
  int fd = socket(AF_INET6, SOCK_STREAM, 0);
  if (fd < 0) return setup_fail("nr16k ipv6", "no IPv6 socket");
  close(fd);
  return sel_nr16_meta(3);
}

/* --- resolver stale-handle scenarios ------------------------------------------------------------- */

static uint32_t resolve_ctx(uint64_t h, const char *host, uint32_t token) {
  lean_object *s = lean_mk_string(host);
  uint32_t v = ok_u32(np_uv_ctx_resolve(h, s, token));
  rec("event=resolve|host=%s|token=%u|value=%u", host, token, v);
  return v;
}

static int sel_nr17a(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t stale_return;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr17a B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  ctl = new_plain("control");
  if (bind_owner_ctx("nr17a control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  g_win_on = 1; strcpy(g_window, "ctrl");
  (void)resolve_ctx(ctl, "n1.control.invalid", 0xE1u);
  (void)np_uv_ctx_run_nowait(ctl);
  g_win_on = 0;
  g_win_on = 1; strcpy(g_window, "stale");
  /* The sole When. */
  stale_return = resolve_ctx(a, "n1.invalid", 0xE2u);
  (void)np_uv_ctx_run_nowait(b);
  g_win_on = 0;
  rec("event=stale|return=%u", stale_return);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr17b(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t ctl_status, stale_status, ctl_fail = 0;
  int b_kind = 0;
  int b_len = 0;
  unsigned char bbuf[64];
  uint32_t token_b = 0xE12u, token_c = 0xE13u;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr17b B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  ctl = new_plain("control");
  if (bind_owner_ctx("nr17b control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  /* The control runs first, so its delivery cannot complete B's pending request. */
  (void)resolve_ctx(ctl, "n1.c.invalid", token_c);
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_status = ok_u32(np_uv_ctx_resolve_cancel(ctl, token_c));
  g_fake_deliver = 1;
  (void)np_uv_ctx_run_nowait(ctl);
  g_fake_deliver = 0;
  {
    evt es[16];
    int n = drain_events(ctl, es, 16);
    for (int i = 0; i < n; i++) if (es[i].kind == EV_RESOLVE_FAIL) ctl_fail = 1;
  }
  rec("event=control|cancel=%u|fail=%u", ctl_status, ctl_fail);
  (void)resolve_ctx(b, "n1.b.invalid", token_b);
  (void)np_uv_ctx_run_nowait(b);
  /* The sole When. */
  stale_status = ok_u32(np_uv_ctx_resolve_cancel(a, token_b));
  rec("event=stale|cancel=%u", stale_status);
  g_fake_deliver = 1;
  for (int i = 0; i < 500 && b_kind == 0; i++) {
    evt es[16];
    int n;
    (void)np_uv_ctx_run_nowait(b);
    n = drain_events(b, es, 16);
    for (int j = 0; j < n; j++)
      if (es[j].kind == EV_RESOLVE || es[j].kind == EV_RESOLVE_FAIL) { b_kind = (int)es[j].kind; break; }
  }
  g_fake_deliver = 0;
  b_len = take_bytes(np_uv_ctx_resolved(b, token_b), bbuf, 64);
  rec("event=b-after|kind=%d|resolved-len=%d", b_kind, b_len);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr17c(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t token_b = 0xE22u, token_c = 0xE23u;
  int ctl_len, stale_len, b_len;
  unsigned char buf[64];
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr17c B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  (void)resolve_ctx(b, "n1.c.b.invalid", token_b);
  (void)np_uv_ctx_run_nowait(b);
  g_fake_deliver = 1; (void)np_uv_ctx_run_nowait(b); g_fake_deliver = 0;
  ctl = new_plain("control");
  if (bind_owner_ctx("nr17c control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  (void)resolve_ctx(ctl, "n1.c.ctl.invalid", token_c);
  (void)np_uv_ctx_run_nowait(ctl);
  g_fake_deliver = 1; (void)np_uv_ctx_run_nowait(ctl); g_fake_deliver = 0;
  ctl_len = take_bytes(np_uv_ctx_resolved(ctl, token_c), buf, 64);
  rec("event=control|resolved-len=%d", ctl_len);
  /* The sole When. */
  stale_len = take_bytes(np_uv_ctx_resolved(a, token_b), buf, 64);
  rec("event=stale|resolved-len=%d", stale_len);
  b_len = take_bytes(np_uv_ctx_resolved(b, token_b), buf, 64);
  rec("event=b-after|resolved-len=%d", b_len);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr17d(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t b_started, ctl_started, stale_started;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr17d B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  (void)resolve_ctx(b, "n1.d.b.invalid", 0xE32u);
  (void)np_uv_ctx_run_nowait(b);
  b_started = ok_u32(np_uv_ctx_resolve_started(b));
  ctl = new_plain("control");
  if (bind_owner_ctx("nr17d control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  (void)resolve_ctx(ctl, "n1.d.ctl.invalid", 0xE33u);
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_started = ok_u32(np_uv_ctx_resolve_started(ctl));
  rec("event=control|started=%u|b-started=%u", ctl_started, b_started);
  /* The sole When. */
  stale_started = ok_u32(np_uv_ctx_resolve_started(a));
  rec("event=stale|started=%u", stale_started);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr17e(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t b_live, ctl_live, stale_live;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr17e B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  (void)resolve_ctx(b, "n1.e.b.invalid", 0xE42u);
  (void)np_uv_ctx_run_nowait(b);
  b_live = ok_u32(np_uv_ctx_resolve_live(b));
  ctl = new_plain("control");
  if (bind_owner_ctx("nr17e control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  (void)resolve_ctx(ctl, "n1.e.ctl.invalid", 0xE43u);
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_live = ok_u32(np_uv_ctx_resolve_live(ctl));
  rec("event=control|live=%u|b-live=%u", ctl_live, b_live);
  /* The sole When. */
  stale_live = ok_u32(np_uv_ctx_resolve_live(a));
  rec("event=stale|live=%u", stale_live);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

static int sel_nr17f(void) {
  uint64_t a = 0, b = 0, ctl;
  uint32_t b_status, ctl_status, b_late, ctl_late, stale_late;
  int rc = slot_ab(&a, &b);
  if (rc != 0) return rc;
  if (bind_owner_ctx("nr17f B bind", b) != 0) return 2;
  (void)np_uv_ctx_run_nowait(b);
  ctl = new_plain("control");
  if (bind_owner_ctx("nr17f control bind", ctl) != 0) return 2;
  (void)np_uv_ctx_run_nowait(ctl);
  (void)resolve_ctx(ctl, "n1.f.ctl.invalid", 0xE53u);
  (void)np_uv_ctx_run_nowait(ctl);
  ctl_status = ok_u32(np_uv_ctx_resolve_cancel(ctl, 0xE53u));
  g_fake_deliver = 1; (void)np_uv_ctx_run_nowait(ctl); g_fake_deliver = 0;
  ctl_late = ok_u32(np_uv_ctx_resolve_late(ctl));
  (void)resolve_ctx(b, "n1.f.b.invalid", 0xE52u);
  (void)np_uv_ctx_run_nowait(b);
  b_status = ok_u32(np_uv_ctx_resolve_cancel(b, 0xE52u));
  g_fake_deliver = 1; (void)np_uv_ctx_run_nowait(b); g_fake_deliver = 0;
  b_late = ok_u32(np_uv_ctx_resolve_late(b));
  rec("event=control|cancel=%u|late=%u|b-cancel=%u|b-late=%u", ctl_status, ctl_late, b_status, b_late);
  /* The sole When. */
  stale_late = ok_u32(np_uv_ctx_resolve_late(a));
  rec("event=stale|late=%u", stale_late);
  free_ctx("B", b);
  free_ctx("control", ctl);
  return 0;
}

/* --- post-stop submission refusal (NR24-NR26) ---------------------------------------------------- */

static int sel_nr24(void) {
  uint64_t h = new_plain("A");
  u32_result run, control, stop, stale;
  if (h == 0) return setup_fail("nr24 context", "np_uv_ctx_new returned 0");
  if (bind_owner_ctx("nr24 A bind", h) != 0) return 2;
  run = read_u32(np_uv_ctx_run_nowait(h)); /* bound owner drives its initialized loop */
  if (!run.ok || run.value != 0) {
    rec("event=given|phase=run|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, run.ok ? "ok" : "error", run.value);
    free_ctx("A", h);
    return setup_fail("nr24 given", "the context drive did not return an ok 0");
  }
  rec("event=given|phase=run|ctx=%llu|kind=ok|result=%u",
      (unsigned long long)h, run.value);
  control = read_u32(np_uv_ctx_signal_watch(h, SIGUSR2, 0));
  if (!control.ok || control.value != 1) {
    rec("event=control|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, control.ok ? "ok" : "error", control.value);
    free_ctx("A", h);
    return setup_fail("nr24 control", "the pre-stop signal-watch control did not return an ok 1");
  }
  rec("event=control|ctx=%llu|kind=ok|result=%u", (unsigned long long)h, control.value);
  stop = read_u32(np_uv_ctx_stop(h)); /* synchronously sets stopping under sub_lock */
  if (!stop.ok || stop.value != 0) {
    rec("event=given|phase=stop|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, stop.ok ? "ok" : "error", stop.value);
    free_ctx("A", h);
    return setup_fail("nr24 stop", "np_uv_ctx_stop did not return an ok 0");
  }
  rec("event=given|phase=stop|ctx=%llu|kind=ok|result=%u",
      (unsigned long long)h, stop.value);
  stale = read_u32(np_uv_ctx_signal_watch(h, SIGUSR2, 0));
  rec("event=stale|ctx=%llu|kind=%s|result=%u",
      (unsigned long long)h, stale.ok ? "ok" : "error", stale.value);
  return 0;
}

static int sel_nr25(void) {
  uint64_t h = new_plain("A");
  uint16_t port;
  int lfd;
  u32_result run, control, stop, stale;
  if (h == 0) return setup_fail("nr25 context", "np_uv_ctx_new returned 0");
  if (bind_owner_ctx("nr25 A bind", h) != 0) return 2;
  lfd = posix_listen(AF_INET, &port);
  if (lfd < 0) return setup_fail("nr25 listener", "bind failed");
  run = read_u32(np_uv_ctx_run_nowait(h));
  if (!run.ok || run.value != 0) {
    rec("event=given|phase=run|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, run.ok ? "ok" : "error", run.value);
    free_ctx("A", h);
    close(lfd);
    return setup_fail("nr25 given", "the context drive did not return an ok 0");
  }
  rec("event=given|phase=run|ctx=%llu|kind=ok|result=%u",
      (unsigned long long)h, run.value);
  control = read_u32(np_uv_ctx_connect(h, 0x7F000001u, port, 0x2401u, 0));
  if (!control.ok || control.value != 1) {
    rec("event=control|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, control.ok ? "ok" : "error", control.value);
    free_ctx("A", h);
    close(lfd);
    return setup_fail("nr25 control", "the pre-stop IPv4 connect control did not return an ok 1");
  }
  rec("event=control|ctx=%llu|kind=ok|result=%u", (unsigned long long)h, control.value);
  stop = read_u32(np_uv_ctx_stop(h));
  if (!stop.ok || stop.value != 0) {
    rec("event=given|phase=stop|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, stop.ok ? "ok" : "error", stop.value);
    free_ctx("A", h);
    close(lfd);
    return setup_fail("nr25 stop", "np_uv_ctx_stop did not return an ok 0");
  }
  rec("event=given|phase=stop|ctx=%llu|kind=ok|result=%u",
      (unsigned long long)h, stop.value);
  stale = read_u32(np_uv_ctx_connect(h, 0x7F000001u, port, 0x2402u, 0));
  rec("event=stale|ctx=%llu|kind=%s|result=%u",
      (unsigned long long)h, stale.ok ? "ok" : "error", stale.value);
  close(lfd);
  return 0;
}

static int sel_nr26(void) {
  uint64_t h = new_plain("A");
  uint16_t port;
  int lfd;
  unsigned char addr[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};
  u32_result run, control, stop, stale;
  if (h == 0) return setup_fail("nr26 context", "np_uv_ctx_new returned 0");
  if (bind_owner_ctx("nr26 A bind", h) != 0) return 2;
  lfd = posix_listen(AF_INET6, &port);
  if (lfd < 0) return setup_fail("nr26 listener", "bind failed");
  run = read_u32(np_uv_ctx_run_nowait(h));
  if (!run.ok || run.value != 0) {
    rec("event=given|phase=run|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, run.ok ? "ok" : "error", run.value);
    free_ctx("A", h);
    close(lfd);
    return setup_fail("nr26 given", "the context drive did not return an ok 0");
  }
  rec("event=given|phase=run|ctx=%llu|kind=ok|result=%u",
      (unsigned long long)h, run.value);
  control = read_u32(np_uv_ctx_connect6(h, sarray(addr, 16), port, 0x2601u, 0));
  if (!control.ok || control.value != 1) {
    rec("event=control|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, control.ok ? "ok" : "error", control.value);
    free_ctx("A", h);
    close(lfd);
    return setup_fail("nr26 control", "the pre-stop IPv6 connect control did not return an ok 1");
  }
  rec("event=control|ctx=%llu|kind=ok|result=%u", (unsigned long long)h, control.value);
  stop = read_u32(np_uv_ctx_stop(h));
  if (!stop.ok || stop.value != 0) {
    rec("event=given|phase=stop|ctx=%llu|kind=%s|result=%u",
        (unsigned long long)h, stop.ok ? "ok" : "error", stop.value);
    free_ctx("A", h);
    close(lfd);
    return setup_fail("nr26 stop", "np_uv_ctx_stop did not return an ok 0");
  }
  rec("event=given|phase=stop|ctx=%llu|kind=ok|result=%u",
      (unsigned long long)h, stop.value);
  stale = read_u32(np_uv_ctx_connect6(h, sarray(addr, 16), port, 0x2602u, 0));
  rec("event=stale|ctx=%llu|kind=%s|result=%u",
      (unsigned long long)h, stale.ok ? "ok" : "error", stale.value);
  close(lfd);
  return 0;
}

/* --- NR27: a wrong-owner accept-target registration refuses with the owner error ------------------ */

struct nr27_owner {
  uint64_t h;
  long tid;
  u32_result bind;
  u32_result run;
};

static void *nr27_owner_thread(void *p) {
  struct nr27_owner *o = (struct nr27_owner *)p;
  o->tid = (long)syscall(SYS_gettid);
  o->bind = read_u32(np_uv_ctx_bind_owner(o->h));
  if (o->bind.ok && o->bind.value == 1)
    o->run = read_u32(np_uv_ctx_run_nowait(o->h));
  return NULL;
}

static int sel_nr27(void) {
  uint64_t a = new_plain("A");
  uint64_t b = new_plain("B");
  uint64_t c = new_plain("C");
  struct nr27_owner u = {0};
  pthread_t th;
  u32_result a_run, c_run, control;
  result_reader when;
  long main_tid = (long)syscall(SYS_gettid);
  if (a == 0 || b == 0 || c == 0)
    return setup_fail("nr27 contexts", "a context creation failed");
  if (a == b || a == c || b == c)
    return setup_fail("nr27 contexts", "context handles are not distinct");
  /* T owns A and C; U owns B by binding and driving it on its own thread first. */
  if (bind_owner_ctx("nr27 A bind", a) != 0) return 2;
  if (bind_owner_ctx("nr27 C bind", c) != 0) return 2;
  a_run = read_u32(np_uv_ctx_run_nowait(a));
  c_run = read_u32(np_uv_ctx_run_nowait(c));
  u.h = b;
  if (pthread_create(&th, NULL, nr27_owner_thread, &u) != 0)
    return setup_fail("nr27 owner thread", "pthread_create failed");
  pthread_join(th, NULL);
  if (!u.bind.ok || u.bind.value != 1)
    return setup_fail("nr27 B bind", "np_uv_ctx_bind_owner did not return ok 1 on the target owner thread");
  rec("event=given|a=%llu|b=%llu|c=%llu|tid-t=%ld|tid-u=%ld|a-run=%s|a-value=%u|c-run=%s|"
      "c-value=%u|b-run=%s|b-value=%u",
      (unsigned long long)a, (unsigned long long)b, (unsigned long long)c, main_tid, u.tid,
      a_run.ok ? "ok" : "error", a_run.value, c_run.ok ? "ok" : "error", c_run.value,
      u.run.ok ? "ok" : "error", u.run.value);
  if (!a_run.ok || a_run.value != 0)
    return setup_fail("nr27 A drive", "A was not live and drained");
  if (!c_run.ok || c_run.value != 0)
    return setup_fail("nr27 C drive", "C was not live and drained");
  if (!u.run.ok || u.run.value != 0)
    return setup_fail("nr27 B drive", "B was not live and drained");
  if (u.tid == 0 || u.tid == main_tid)
    return setup_fail("nr27 owner ids", "the target owner and caller share one TID");
  /* The same-A control proves A is usable and its unarmed target set has capacity. */
  control = read_u32(np_uv_ctx_add_accept_target(a, c));
  rec("event=control|kind=%s|value=%u", control.ok ? "ok" : "error", control.value);
  if (!control.ok || control.value != 1)
    return setup_fail("nr27 control", "registering C on A did not return an ok 1");
  /* The sole When: T registers U's target B on A. */
  read_result(np_uv_ctx_add_accept_target(a, b), &when);
  rec("event=when|kind=%s|value=%u|user-error=%d|message=%s", when.ok ? "ok" : "error",
      when.value, when.user_error, when.message);
  return 0;
}

/* --- NR28: a stopping accept target refuses the descriptor --------------------------------------- */

static int sel_nr28(void) {
  uint64_t a = new_plain("A");
  uint64_t b = new_plain("B");
  uint64_t actl = new_plain("ACTL");
  uint64_t c = new_plain("C");
  uint32_t aport, cport, a_add, a_arm, c_add, c_arm, b_stop = 0, c_stop = 0, c_run = 0;
  uint32_t acc0, dup0, ctl_accept, ctl_dup, when_accept, when_dup;
  uint32_t ctl_fails = 0, when_fails = 0;
  evt ctl_evt = {0}, when_evt = {0};
  evt es[256];
  u32_result b_run;
  int fd, n, i, j;
  if (a == 0 || b == 0 || actl == 0 || c == 0)
    return setup_fail("nr28 contexts", "a context creation failed");
  if (a == b || a == actl || a == c || b == actl || b == c || actl == c)
    return setup_fail("nr28 contexts", "context handles are not distinct");
  if (bind_owner_ctx("nr28 A bind", a) != 0) return 2;
  if (bind_owner_ctx("nr28 B bind", b) != 0) return 2;
  if (bind_owner_ctx("nr28 Actl bind", actl) != 0) return 2;
  if (bind_owner_ctx("nr28 C bind", c) != 0) return 2;
  aport = ok_u32(np_uv_ctx_start_group(a, 0, 1));
  if (aport == 0) return setup_fail("nr28 A listener", "start_group returned 0");
  b_run = read_u32(np_uv_ctx_run_nowait(b));
  if (!b_run.ok || b_run.value != 0)
    return setup_fail("nr28 B drive", "np_uv_ctx_run_nowait did not return an ok 0");
  a_add = ok_u32(np_uv_ctx_add_accept_target(a, b));
  a_arm = ok_u32(np_uv_ctx_arm_accept(a));
  cport = ok_u32(np_uv_ctx_start_group(actl, 0, 1));
  if (cport == 0) return setup_fail("nr28 Actl listener", "start_group returned 0");
  (void)np_uv_ctx_run_nowait(c);
  c_add = ok_u32(np_uv_ctx_add_accept_target(actl, c));
  c_arm = ok_u32(np_uv_ctx_arm_accept(actl));
  if (a_add != 1 || a_arm != 1 || c_add != 1 || c_arm != 1)
    return setup_fail("nr28 registration", "an acceptor did not register and arm its target");
  rec("event=given|a=%llu|b=%llu|actl=%llu|c=%llu|aport=%u|cport=%u|a-add=%u|a-arm=%u|"
      "c-add=%u|c-arm=%u",
      (unsigned long long)a, (unsigned long long)b, (unsigned long long)actl,
      (unsigned long long)c, aport, cport, a_add, a_arm, c_add, c_arm);
  /* Positive A->B delivery through the EV_ACCEPT detector, then cleared. */
  fd = connect_client4((uint16_t)aport);
  if (fd < 0) return setup_fail("nr28 A control client", "connect failed");
  n = accept_delivery(a, b, &ctl_evt, 4000);
  if (!n || ctl_evt.kind != EV_ACCEPT)
    return setup_fail("nr28 A control", "the live A to B delivery was not observed");
  close(fd);
  (void)drain_events(b, es, 256);
  (void)drain_events(a, es, 256);
  rec("event=a-control|delivery=1|kind=%u|conn=%u", ctl_evt.kind, ctl_evt.conn);
  /* Positive EV_ACCEPT_FAIL control: C's loop retires while its storage stays allocated. */
  {
    u32_result stop = read_u32(np_uv_ctx_stop(c));
    if (!stop.ok || stop.value != 0)
      return setup_fail("nr28 C stop", "np_uv_ctx_stop did not return an ok result");
    c_stop = stop.value;
  }
  for (i = 0; i < 8; i++) {
    c_run = ok_u32(np_uv_ctx_run_nowait(c));
    if (c_run == 2) break;
  }
  if (c_run != 2) return setup_fail("nr28 C drive", "the stopped target loop did not retire");
  acc0 = g_accept_ok;
  dup0 = g_dup_ok;
  fd = connect_client4((uint16_t)cport);
  if (fd < 0) return setup_fail("nr28 Actl control client", "connect failed");
  for (i = 0; i < 4000; i++) {
    (void)np_uv_ctx_run_nowait(actl);
    n = drain_events(actl, es, 256);
    for (j = 0; j < n; j++)
      if (es[j].kind == EV_ACCEPT_FAIL) {
        if (ctl_fails < 8) ctl_evt = es[j];
        ctl_fails++;
      }
    if (ctl_fails > 0 || (g_accept_ok - acc0) > 0) break;
  }
  for (i = 0; i < 8; i++) {
    (void)np_uv_ctx_run_nowait(actl);
    n = drain_events(actl, es, 256);
    for (j = 0; j < n; j++)
      if (es[j].kind == EV_ACCEPT_FAIL) {
        if (ctl_fails < 8) ctl_evt = es[j];
        ctl_fails++;
      }
  }
  ctl_accept = g_accept_ok - acc0;
  ctl_dup = g_dup_ok - dup0;
  rec("event=control|a-ctl=1|c-stop=%u|c-run=%u|ctl-accept=%u|ctl-dup=%u|ctl-fail=%u|"
      "ctl-kind=%u|ctl-conn=%u|ctl-arg=%d",
      c_stop, c_run, ctl_accept, ctl_dup, ctl_fails, ctl_evt.kind, ctl_evt.conn,
      (int)(int32_t)ctl_evt.arg);
  close(fd);
  if (ctl_accept != 1 || ctl_dup != 1)
    return setup_fail("nr28 control", "the control accept/dup pair was not exactly one");
  if (ctl_fails != 1 || ctl_evt.kind != EV_ACCEPT_FAIL || ctl_evt.conn != 0 ||
      (int32_t)ctl_evt.arg != NR_UV_ENOMEM)
    return setup_fail("nr28 control event", "the control EV_ACCEPT_FAIL tuple was not exact");
  /* Clear the control event before the When detector relies on the same parser. */
  (void)drain_events(actl, es, 256);
  /* Given: B's queue is empty, then its owner requests stop and does not drive B. */
  n = drain_events(b, es, 256);
  if (n != 0) return setup_fail("nr28 B queue", "B held events before the When");
  {
    u32_result stop = read_u32(np_uv_ctx_stop(b));
    if (!stop.ok || stop.value != 0)
      return setup_fail("nr28 B stop", "np_uv_ctx_stop did not return an ok 0");
    b_stop = stop.value;
    rec("event=given-b|b-run-kind=%s|b-run-value=%u|b-stop-kind=%s|b-stop-value=%u",
        b_run.ok ? "ok" : "error", b_run.value, stop.ok ? "ok" : "error", stop.value);
  }
  acc0 = g_accept_ok;
  dup0 = g_dup_ok;
  fd = connect_client4((uint16_t)aport);
  if (fd < 0) return setup_fail("nr28 When client", "connect failed");
  for (i = 0; i < 4000; i++) {
    (void)np_uv_ctx_run_nowait(a);
    n = drain_events(a, es, 256);
    for (j = 0; j < n; j++)
      if (es[j].kind == EV_ACCEPT_FAIL) {
        if (when_fails < 8) when_evt = es[j];
        when_fails++;
      }
    if ((g_accept_ok - acc0) > 0 && (g_dup_ok - dup0) > 0) break;
  }
  for (i = 0; i < 8; i++) {
    (void)np_uv_ctx_run_nowait(a);
    n = drain_events(a, es, 256);
    for (j = 0; j < n; j++)
      if (es[j].kind == EV_ACCEPT_FAIL) {
        if (when_fails < 8) when_evt = es[j];
        when_fails++;
      }
  }
  when_accept = g_accept_ok - acc0;
  when_dup = g_dup_ok - dup0;
  close(fd);
  rec("event=when|b-stop=%u|accept=%u|dup=%u|fail=%u|kind=%u|conn=%u|arg=%d", b_stop,
      when_accept, when_dup, when_fails, when_evt.kind, when_evt.conn,
      (int)(int32_t)when_evt.arg);
  if (when_accept != 1 || when_dup != 1)
    return setup_fail("nr28 When", "the When accept/dup pair was not exactly one");
  if (when_fails > 1)
    return setup_fail("nr28 When event", "the acceptor reported duplicate EV_ACCEPT_FAIL records");
  if (when_fails == 1 &&
      (when_evt.kind != EV_ACCEPT_FAIL || when_evt.conn != 0 ||
       (int32_t)when_evt.arg != NR_UV_ENOMEM))
    return setup_fail("nr28 When event", "the EV_ACCEPT_FAIL tuple was malformed");
  return 0;
}

/* --- NR32: accepted raw callbacks are marked multi-threaded -------------------------------------- */

static int sel_nr32(void) {
  uint64_t h = new_plain("NR32");
  if (h == 0) return setup_fail("NR32 context", "np_uv_ctx_new returned 0");
  lean_object *zero_k = mk_cb((void *)cb_m1);
  lean_object *dup_k = mk_cb((void *)cb_m2);
  lean_object *pri_k = mk_cb((void *)cb_m3);
  lean_object *ovf_k = mk_cb((void *)cb_m4);
  lean_object *leg_k = mk_cb((void *)cb_m5);
  int zero_mt_before = mt_of(zero_k);
  int dup_mt_before = mt_of(dup_k);
  int pri_mt_before = mt_of(pri_k);
  int ovf_mt_before = mt_of(ovf_k);
  int leg_mt_before = mt_of(leg_k);
  long pri_fun_before = (long)(uintptr_t)lean_closure_fun(pri_k);
  long ovf_fun_before = (long)(uintptr_t)lean_closure_fun(ovf_k);
  long leg_fun_before = (long)(uintptr_t)lean_closure_fun(leg_k);
  rec("event=given|zeroMtBefore=%d|duplicateMtBefore=%d|primaryMtBefore=%d|"
      "overflowMtBefore=%d|legacyMtBefore=%d",
      zero_mt_before, dup_mt_before, pri_mt_before, ovf_mt_before, leg_mt_before);
  /* The two refusal objects keep one extra reference so they remain live to inspect after the refused
   * registration has released the reference it was handed. */
  lean_inc(zero_k);
  lean_inc(dup_k);
  uint32_t pri_reg = ok_u32(np_ctx_raw_register_t(h, 1, 0, 101, pri_k));
  uint32_t ovf_reg = ok_u32(np_ctx_raw_register_t(h, 1, 0, 102, ovf_k));
  uint32_t leg_reg = ok_u32(np_ctx_raw_register(h, 2, 0, leg_k));
  uint32_t zero_reg = ok_u32(np_ctx_raw_register_t(h, 1, 0, 0, zero_k));
  uint32_t dup_reg = ok_u32(np_ctx_raw_register_t(h, 1, 0, 101, dup_k));
  int zero_mt_after = mt_of(zero_k);
  int dup_mt_after = mt_of(dup_k);
  mt_take_info pri = observe_mt_take(np_ctx_raw_take_t(h, 1, 0, 101));
  mt_take_info ovf = observe_mt_take(np_ctx_raw_take_t(h, 1, 0, 102));
  mt_take_info leg = observe_mt_take(np_ctx_raw_take(h, 2, 0));
  rec("event=then|zeroReg=%u|zeroMtAfter=%d|duplicateReg=%u|duplicateMtAfter=%d|"
      "primaryReg=%u|primaryTake=%u|primaryMtAfter=%d|primaryFunBefore=%ld|primaryFunAfter=%ld|"
      "overflowReg=%u|overflowTake=%u|overflowMtAfter=%d|overflowFunBefore=%ld|overflowFunAfter=%ld|"
      "legacyReg=%u|legacyTake=%u|legacyMtAfter=%d|legacyFunBefore=%ld|legacyFunAfter=%ld",
      zero_reg, zero_mt_after, dup_reg, dup_mt_after,
      pri_reg, pri.some, pri.mt, pri_fun_before, pri.fun,
      ovf_reg, ovf.some, ovf.mt, ovf_fun_before, ovf.fun,
      leg_reg, leg.some, leg.mt, leg_fun_before, leg.fun);
  lean_dec(zero_k);
  lean_dec(dup_k);
  free_ctx("NR32", h);
  return 0;
}

/* --- pass-through event gate (NR1/NR5/NR6/NR7) ---------------------------------------------------- */

extern lean_object *__real_np_uv_ctx_events(uint64_t handle);
extern lean_object *__real_np_uv_ctx_events_ticketed(uint64_t handle) __attribute__((weak));
extern lean_object *__real_np_uv_ctx_take_t(uint64_t handle, uint32_t full_id, uint64_t count,
                                             uint64_t ticket) __attribute__((weak));
extern lean_object *__real_np_uv_read_t(uint32_t idx, uint64_t size, uint64_t ticket);

#define GATE_WORDS (3 * 256)
#define GATE_PAYLOAD 256

typedef struct {
  int armed;
  int mode;                 /* 0: hold one record; 1: hold the whole returned batch */
  uint32_t kind;
  int held;
  uint32_t ev[3];
  uint32_t words[GATE_WORDS];
  int nwords;
  int release;
  int saved_valid;
  size_t saved_len;
  unsigned char saved_payload[GATE_PAYLOAD];
  int ticketed;             /* 1 when the held record came from the ticketed ABI */
  uint32_t saved_id;        /* full connection id (ticketed) or low index (base) */
  uint64_t saved_ticket;
} gate_slot;

static gate_slot g_gates[2];
static const char *g_gate_scenario = "?";
static int g_take_armed;
static int g_take_slot = -1;

/* Gate one returned batch. The base ABI carries three words per record; the fixed ABI carries five,
 * the established prefix plus the private registration ticket. The held record is replayed complete,
 * so a private tail is never parsed or reconstructed, and a held read's payload is captured through
 * the take export of the same ABI. */
static lean_object *gate_events(lean_object *real, uint64_t handle, int ticketed) {
  lean_object *out;
  uint32_t flat[GATE_WORDS];
  int n = 0;
  int stride = ticketed ? 5 : 3;
  int off = -1;
  if (!lean_io_result_is_ok(real)) return real;
  {
    lean_object *a = (lean_object *)lean_io_result_take_value(real);
    n = (int)lean_array_size(a);
    if (n > GATE_WORDS) n = GATE_WORDS;
    for (int i = 0; i < n; i++) flat[i] = lean_unbox_uint32(lean_array_get_core(a, (size_t)i));
    lean_dec(a);
  }
  out = lean_mk_empty_array_with_capacity(lean_box((size_t)(n + 6)));
  for (int s = 0; s < 2; s++) {
    gate_slot *g = &g_gates[s];
    if (g->release && g->held) {
      for (int i = 0; i < g->nwords; i++)
        out = lean_array_push(out, lean_box_uint32(g->words[i]));
      g->held = 0;
      g->release = 0;
      rec("event=gate-released|slot=%d|scenario=%s|words=%d", s, g_gate_scenario, g->nwords);
    }
  }
  for (int i = 0; i + stride <= n; i += stride) {
    for (int s = 0; s < 2; s++) {
      gate_slot *g = &g_gates[s];
      if (g->armed && !g->held && flat[i] == g->kind) { off = i; goto found; }
    }
  }
found:
  if (off >= 0) {
    int s = 0;
    gate_slot *g;
    if (!(g_gates[0].armed && !g_gates[0].held && flat[off] == g_gates[0].kind)) s = 1;
    g = &g_gates[s];
    if (g->mode) {
      g->nwords = n;
      memcpy(g->words, flat, (size_t)n * sizeof(uint32_t));
    } else {
      g->nwords = stride;
      memcpy(g->words, flat + off, (size_t)stride * sizeof(uint32_t));
    }
    g->ticketed = ticketed;
    g->saved_id = ticketed ? flat[off + 1] : (flat[off + 1] & 0xFFFu);
    g->saved_ticket = ticketed
      ? ((uint64_t)flat[off + 3] | ((uint64_t)flat[off + 4] << 32))
      : 0;
    g->held = 1;
    g->armed = 0;
    rec("event=gate-held|slot=%d|kind=%u|conn=%u|arg=%u|words=%d", s, flat[off], flat[off + 1],
        flat[off + 2], g->nwords);
    if (flat[off] == EV_READ && (int32_t)flat[off + 2] > 0) {
      lean_object *r = NULL;
      if (ticketed && __real_np_uv_ctx_take_t != NULL)
        r = __real_np_uv_ctx_take_t(handle, flat[off + 1], (uint64_t)flat[off + 2],
                                    g->saved_ticket);
      else if (!ticketed)
        r = __real_np_uv_ctx_take(handle, flat[off + 1] & 0xFFFu, (uint64_t)flat[off + 2]);
      if (r != NULL) {
        int got = take_bytes(r, g->saved_payload, GATE_PAYLOAD);
        if (got >= 0) {
          g->saved_valid = 1;
          g->saved_len = (size_t)got;
        }
      }
    }
    if (g->mode) return lean_io_result_mk_ok(out);
    for (int i = 0; i < n; i += stride) {
      if (i == off) continue;
      for (int w = 0; w < stride; w++)
        out = lean_array_push(out, lean_box_uint32(flat[i + w]));
    }
    return lean_io_result_mk_ok(out);
  }
  for (int i = 0; i + stride <= n; i += stride)
    for (int w = 0; w < stride; w++)
      out = lean_array_push(out, lean_box_uint32(flat[i + w]));
  return lean_io_result_mk_ok(out);
}

lean_object *__wrap_np_uv_ctx_events(uint64_t handle) {
  return gate_events(__real_np_uv_ctx_events(handle), handle, 0);
}

/* The ticketed exports exist only on the fixed source. They are optional here: the fixed runtime
 * calls them and the gate replays its complete five-word records; on the base the weak references
 * stay null and no base runtime caller reaches this wrapper. */
lean_object *__wrap_np_uv_ctx_events_ticketed(uint64_t handle) {
  if (__real_np_uv_ctx_events_ticketed == NULL)
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  return gate_events(__real_np_uv_ctx_events_ticketed(handle), handle, 1);
}

/* The take path a held record resumes through. When a held read's saved payload is armed, the next
 * claim of the same ABI returns those exact bytes once; every other take forwards to the real export. */
lean_object *__wrap_np_uv_ctx_take(uint64_t handle, uint32_t idx, uint64_t count) {
  int s = g_take_slot;
  if (g_take_armed && s >= 0 && s < 2 && g_gates[s].saved_valid && !g_gates[s].ticketed) {
    gate_slot *g = &g_gates[s];
    size_t n = g->saved_len;
    lean_object *a;
    if ((uint64_t)n > count) n = (size_t)count;
    a = lean_alloc_sarray(1, n, n);
    if (n > 0) memcpy(lean_sarray_cptr(a), g->saved_payload, n);
    g->saved_valid = 0;
    g_take_armed = 0;
    g_take_slot = -1;
    rec("event=gate-take|slot=%d|len=%zu", s, n);
    return lean_io_result_mk_ok(a);
  }
  return __real_np_uv_ctx_take(handle, idx, count);
}

/* The fixed runtime names the read registration by full connection id and ticket; only the exact
 * identity consumes the saved payload, so an unrelated take falls through to the real export. */
lean_object *__wrap_np_uv_ctx_take_t(uint64_t handle, uint32_t full_id, uint64_t count,
                                     uint64_t ticket) {
  int s = g_take_slot;
  if (g_take_armed && s >= 0 && s < 2 && g_gates[s].saved_valid && g_gates[s].ticketed &&
      g_gates[s].saved_id == full_id && g_gates[s].saved_ticket == ticket) {
    gate_slot *g = &g_gates[s];
    size_t n = g->saved_len;
    lean_object *a;
    if ((uint64_t)n > count) n = (size_t)count;
    a = lean_alloc_sarray(1, n, n);
    if (n > 0) memcpy(lean_sarray_cptr(a), g->saved_payload, n);
    g->saved_valid = 0;
    g_take_armed = 0;
    g_take_slot = -1;
    rec("event=gate-take|slot=%d|len=%zu", s, n);
    return lean_io_result_mk_ok(a);
  }
  if (__real_np_uv_ctx_take_t == NULL)
    return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  return __real_np_uv_ctx_take_t(handle, full_id, count, ticket);
}

/* The default context (handle 0) runs its `Io.driveOnce` drain through the legacy `np_uv_events`, and a
 * held read's bytes are consumed there through `np_uv_take`; the context-indexed wrappers above never
 * see either call. These two mirror the gate for that path: every selector other than NR5 and
 * NR8-timeout returns the real result untouched, and those two forward to the real export while holding
 * the whole original base event object and the exact payload it belongs to. */
extern lean_object *__real_np_uv_events(void);
extern lean_object *__real_np_uv_take(uint32_t idx, uint64_t count);

static int default_event_gate_selector(void) {
  return strcmp(g_sel, "NR5") == 0 || strcmp(g_sel, "NR8-timeout") == 0;
}

lean_object *__wrap_np_uv_events(void) {
  if (!default_event_gate_selector()) return __real_np_uv_events();
  lean_object *real = __real_np_uv_events();
  lean_object *out;
  uint32_t flat[GATE_WORDS];
  int n, m = 0;
  int opaque_captured = 0;
  if (!lean_io_result_is_ok(real)) return real;
  {
    lean_object *a = (lean_object *)lean_io_result_take_value(real);
    n = (int)lean_array_size(a);
    if (n > GATE_WORDS) n = GATE_WORDS;
    for (int i = 0; i < n; i++) flat[i] = lean_unbox_uint32(lean_array_get_core(a, (size_t)i));
    lean_dec(a);
  }
  out = lean_mk_empty_array_with_capacity(lean_box((size_t)(n + 6)));
  for (int s = 0; s < 2; s++) {
    gate_slot *g = &g_gates[s];
    if (g->release && g->held) {
      if (g->mode) {
        for (int i = 0; i < g->nwords; i++)
          out = lean_array_push(out, lean_box_uint32(g->words[i]));
      } else {
        for (int i = 0; i < 3; i++)
          out = lean_array_push(out, lean_box_uint32(g->ev[i]));
      }
      g->held = 0;
      g->release = 0;
      rec("event=gate-released|slot=%d|scenario=%s|words=%d", s, g_gate_scenario,
          g->mode ? g->nwords : 3);
    }
  }
  if (n >= 3) {
    for (int s = 0; s < 2 && !opaque_captured; s++) {
      gate_slot *g = &g_gates[s];
      if (g->mode && g->armed && !g->held && flat[0] == g->kind) {
        g->nwords = n;
        memcpy(g->words, flat, (size_t)n * sizeof(uint32_t));
        g->ticketed = 0;
        g->held = 1;
        g->armed = 0;
        opaque_captured = 1;
        rec("event=gate-held|slot=%d|kind=%u|conn=%u|arg=%u|words=%d", s, flat[0], flat[1],
            flat[2], n);
        if (g->kind == EV_READ && (int32_t)flat[2] > 0) {
          lean_object *r = __real_np_uv_take(flat[1] & 0xFFFu, (uint64_t)flat[2]);
          int got = take_bytes(r, g->saved_payload, GATE_PAYLOAD);
          if (got >= 0) {
            g->saved_valid = 1;
            g->saved_len = (size_t)got;
          }
        }
      }
    }
    if (opaque_captured) return lean_io_result_mk_ok(out);
  }
  for (int i = 0; i + 2 < n; i += 3) {
    uint32_t k = flat[i], c = flat[i + 1], a = flat[i + 2];
    int captured = 0;
    for (int s = 0; s < 2 && !captured; s++) {
      gate_slot *g = &g_gates[s];
      if (!g->mode && g->armed && !g->held && k == g->kind) {
        g->ev[0] = k; g->ev[1] = c; g->ev[2] = a;
        g->ticketed = 0;
        g->held = 1;
        g->armed = 0;
        captured = 1;
        rec("event=gate-held|slot=%d|kind=%u|conn=%u|arg=%u", s, k, c, a);
      }
    }
    if (captured) continue;
    out = lean_array_push(out, lean_box_uint32(k));
    out = lean_array_push(out, lean_box_uint32(c));
    out = lean_array_push(out, lean_box_uint32(a));
    m += 3;
  }
  (void)m;
  return lean_io_result_mk_ok(out);
}

/* The default-context take path for a held read's payload, mirroring `__wrap_np_uv_ctx_take`. Only NR5
 * and NR8-timeout are gated; every other selector forwards unchanged. */
lean_object *__wrap_np_uv_take(uint32_t idx, uint64_t count) {
  if (!default_event_gate_selector()) return __real_np_uv_take(idx, count);
  int s = g_take_slot;
  if (g_take_armed && s >= 0 && s < 2 && g_gates[s].saved_valid && !g_gates[s].ticketed) {
    gate_slot *g = &g_gates[s];
    size_t n = g->saved_len;
    lean_object *a;
    if ((uint64_t)n > count) n = (size_t)count;
    a = lean_alloc_sarray(1, n, n);
    if (n > 0) memcpy(lean_sarray_cptr(a), g->saved_payload, n);
    g->saved_valid = 0;
    g_take_armed = 0;
    g_take_slot = -1;
    rec("event=gate-take|slot=%d|len=%zu", s, n);
    return lean_io_result_mk_ok(a);
  }
  return __real_np_uv_take(idx, count);
}

LEAN_EXPORT lean_object *nr_gate_arm_opaque(uint32_t slot, uint32_t kind) {
  if (slot < 2) {
    g_gates[slot].armed = 1;
    g_gates[slot].mode = 1;
    g_gates[slot].kind = kind;
    g_gates[slot].held = 0;
    g_gates[slot].release = 0;
    g_gates[slot].nwords = 0;
    g_gates[slot].saved_valid = 0;
  }
  rec("event=gate-arm-opaque|slot=%u|kind=%u", slot, kind);
  return lean_io_result_mk_ok(lean_box_uint32(slot < 2 ? 1 : 0));
}

LEAN_EXPORT lean_object *nr_gate_arm_take(uint32_t slot) {
  if (slot < 2) {
    g_take_armed = 1;
    g_take_slot = (int)slot;
  }
  rec("event=gate-arm-take|slot=%u", slot);
  return lean_io_result_mk_ok(lean_box_uint32(slot < 2 ? 1 : 0));
}

/* --- NR9 refusal staging: B is admitted behind A's refused read submission ------------------------ */

static lean_object *g_nr9_resume;
static int g_nr9_armed;
static int g_nr9_staged;
static int g_nr9_release;
static pthread_mutex_t g_nr9_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_nr9_cv = PTHREAD_COND_INITIALIZER;

lean_object *__wrap_np_uv_read_t(uint32_t conn, uint64_t size, uint64_t ticket) {
  if (g_nr9_armed) {
    g_nr9_armed = 0;
    uint64_t b_ticket = ticket ^ 0x51A7ULL;
    if (b_ticket == 0 || b_ticket == ticket) b_ticket = ticket + 1;
    u32_result admitted =
        read_u32(np_ctx_raw_register_t(0, conn, OP_READ, b_ticket, g_nr9_resume));
    g_nr9_resume = NULL;
    rec("event=nr9-b-admitted|idx=%u|a-ticket=%llu|b-ticket=%llu|admitted=%u", conn,
        (unsigned long long)ticket, (unsigned long long)b_ticket,
        admitted.ok && admitted.value == 1 ? 1u : 0u);
    pthread_mutex_lock(&g_nr9_mu);
    g_nr9_staged = 1;
    pthread_cond_broadcast(&g_nr9_cv);
    while (!g_nr9_release) pthread_cond_wait(&g_nr9_cv, &g_nr9_mu);
    pthread_mutex_unlock(&g_nr9_mu);
    rec("event=nr9-refused|idx=%u", conn);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  return __real_np_uv_read_t(conn, size, ticket);
}

LEAN_EXPORT lean_object *nr_nr9_wait_staged(void) {
  pthread_mutex_lock(&g_nr9_mu);
  while (!g_nr9_staged) pthread_cond_wait(&g_nr9_cv, &g_nr9_mu);
  pthread_mutex_unlock(&g_nr9_mu);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *nr_nr9_release(void) {
  pthread_mutex_lock(&g_nr9_mu);
  g_nr9_release = 1;
  pthread_cond_broadcast(&g_nr9_cv);
  pthread_mutex_unlock(&g_nr9_mu);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* --- Lean-callable helpers ----------------------------------------------------------------------- */

static int g_peer_lfd = -1;
static int g_peer_fds[8];
static int g_peer_n;
static uint16_t g_peer_port;

static void *peer_accept_loop(void *p) {
  (void)p;
  for (;;) {
    int fd = accept(g_peer_lfd, NULL, NULL);
    if (fd < 0) return NULL;
    if (g_peer_n < 8) g_peer_fds[g_peer_n++] = fd;
    else close(fd);
  }
}

LEAN_EXPORT lean_object *nr_peer_start(void) {
  pthread_t th;
  g_peer_lfd = posix_listen(AF_INET, &g_peer_port);
  if (g_peer_lfd < 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (pthread_create(&th, NULL, peer_accept_loop, NULL) != 0) {
    close(g_peer_lfd); g_peer_lfd = -1;
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  pthread_detach(th);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)g_peer_port));
}

LEAN_EXPORT lean_object *nr_peer_write(uint32_t pair, uint32_t release, lean_object *s) {
  const char *p = lean_string_cstr(s);
  size_t n = strlen(p);
  int sent;
  for (int i = 0; i < 200000 && g_peer_n <= (int)pair; i++) sched_yield();
  if (g_peer_n <= (int)pair) { lean_dec(s); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  sent = peer_write(g_peer_fds[pair], p, n);
  rec("event=peer-write|pair=%u|len=%zu|sent=%d|release=%u", pair, n, sent, release);
  if (release) g_gates[0].release = 1;
  lean_dec(s);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(sent == (int)n)));
}

LEAN_EXPORT lean_object *nr_peer_drain(uint32_t pair) {
  unsigned char buf[128];
  int n;
  if (g_peer_n <= (int)pair) return lean_io_result_mk_ok(lean_box_uint32(0));
  n = probe_read(g_peer_fds[pair], buf, 128);
  if (n > 0) {
    char txt[160];
    int k = n < 127 ? n : 127;
    memcpy(txt, buf, (size_t)k); txt[k] = 0;
    rec("event=peer-bytes|len=%d|text=%s", n, txt);
  } else {
    rec("event=peer-bytes|len=%d|text=", n);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(n > 0 ? n : 0)));
}

LEAN_EXPORT lean_object *nr_gate_release(void) {
  g_gates[0].release = 1;
  rec("event=gate-release-armed");
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *nr_gate_arm(uint32_t kind, uint32_t release_on_write) {
  g_gates[0].armed = 1;
  g_gates[0].mode = 0;
  g_gates[0].kind = kind;
  g_gates[0].held = 0;
  g_gates[0].release = 0;
  (void)release_on_write;
  rec("event=gate-arm|kind=%u|release-on-write=%u", kind, release_on_write);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *nr_gate_arm2(uint32_t slot, uint32_t kind) {
  if (slot < 2) {
    g_gates[slot].armed = 1;
    g_gates[slot].mode = 0;
    g_gates[slot].kind = kind;
    g_gates[slot].held = 0;
    g_gates[slot].release = 0;
  }
  rec("event=gate-arm2|slot=%u|kind=%u", slot, kind);
  return lean_io_result_mk_ok(lean_box_uint32(slot < 2 ? 1 : 0));
}

LEAN_EXPORT lean_object *nr_gate_release2(uint32_t slot) {
  if (slot < 2) g_gates[slot].release = 1;
  rec("event=gate-release2|slot=%u", slot);
  return lean_io_result_mk_ok(lean_box_uint32(slot < 2 ? 1 : 0));
}

LEAN_EXPORT lean_object *nr_gate_held(uint32_t slot) {
  uint32_t h = slot < 2 ? (uint32_t)g_gates[slot].held : 0;
  return lean_io_result_mk_ok(lean_box_uint32(h));
}

/* Read a slot's saved capture without consuming it. The observer validates the whole capture — the
 * saved-valid bit, the exact length and the exact bytes against `want_hex` — before it records
 * anything, so a missing, short or wrong payload is setup rather than a recorded Given. It returns 1
 * only when the capture is present and exact; the client withholds the deadline When otherwise. */
LEAN_EXPORT lean_object *nr_gate_capture_observe(uint32_t slot, uint32_t want_len,
                                                lean_object *want_hex) {
  const char *want = lean_string_cstr(want_hex);
  char payload_hex[2 * GATE_PAYLOAD + 1];
  int ok = slot < 2;
  if (ok) {
    gate_slot *g = &g_gates[slot];
    ok = g->saved_valid && g->saved_len == (size_t)want_len &&
         strlen(want) == 2 * g->saved_len;
    for (size_t i = 0; ok && i < g->saved_len; i++) {
      snprintf(payload_hex + 2 * i, 3, "%02x", (unsigned)g->saved_payload[i]);
      ok = want[2 * i] == payload_hex[2 * i] && want[2 * i + 1] == payload_hex[2 * i + 1];
    }
    if (ok) {
      payload_hex[2 * g->saved_len] = 0;
      rec("event=given|phase=b-capture|saved-valid=true|length=%zu|payload-hex=%s",
          g->saved_len, payload_hex);
    }
  }
  return lean_io_result_mk_ok(lean_box_uint32(ok ? 1 : 0));
}

LEAN_EXPORT lean_object *nr_nr9_arm(lean_object *resume) {
  g_nr9_resume = resume;
  g_nr9_armed = 1;
  g_nr9_staged = 0;
  g_nr9_release = 0;
  rec("event=nr9-armed");
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* --- NR12: owner teardown waits for one admitted resolver use ------------------------------------- */

static pthread_mutex_t g_nr12_phase_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_nr12_phase_cv = PTHREAD_COND_INITIALIZER;
static int g_nr12_owner_ready;
static int g_nr12_go_park;
static int g_nr12_park_done;
static int g_nr12_go_free;

struct nr12_free_args { uint64_t h; uint32_t free_result; long tid; int owner_bound; };
struct nr12_resolve_args {
  uint64_t h;
  lean_object *host;
  uint32_t token;
  uint32_t result;
  long tid;
};

static uint64_t nr12_new(const char *label, int which) {
  lean_object *r;
  uint64_t h;
  g_nr12_record = which;
  r = np_uv_ctx_new();
  g_nr12_record = 0;
  h = ok_u64(r);
  rec("event=nr12-new|ctx=%s|handle=%llu|store=%llu", label, (unsigned long long)h,
      (unsigned long long)(uintptr_t)g_nr12_store[which - 1]);
  return h;
}

/* The one shared tagged free-return observer. The disposable control free and the target owner free
 * both return through this state, keyed by the exact (handle, tag) pair: the control's recorded
 * return is the positive control for the target-key absence that the held-drain barrier reads from
 * this same state, and the target's recorded return is its own evidence afterwards. The stdout
 * record is emitted only after the state holds the entry, so no observer can see a return the state
 * does not have. */
enum { NR12_RETURN_CAP = 4 };

struct nr12_return {
  int used;
  uint64_t handle;
  char tag[16];
  uint32_t result;
};

static struct nr12_return g_nr12_returns[NR12_RETURN_CAP];
static int g_nr12_return_n;
static pthread_mutex_t g_nr12_return_mu = PTHREAD_MUTEX_INITIALIZER;

static void nr12_return_store(uint64_t h, const char *tag, uint32_t result) {
  pthread_mutex_lock(&g_nr12_return_mu);
  if (g_nr12_return_n < NR12_RETURN_CAP) {
    struct nr12_return *e = &g_nr12_returns[g_nr12_return_n++];
    e->used = 1;
    e->handle = h;
    e->result = result;
    snprintf(e->tag, sizeof(e->tag), "%s", tag);
  }
  pthread_mutex_unlock(&g_nr12_return_mu);
}

/* How many returns the shared state holds for this exact key. The barrier reads zero here for the
 * target key after the control key has been affirmed. */
static int nr12_return_count(uint64_t h, const char *tag) {
  int n = 0;
  pthread_mutex_lock(&g_nr12_return_mu);
  for (int i = 0; i < g_nr12_return_n; i++)
    if (g_nr12_returns[i].used && g_nr12_returns[i].handle == h &&
        strcmp(g_nr12_returns[i].tag, tag) == 0)
      n++;
  pthread_mutex_unlock(&g_nr12_return_mu);
  return n;
}

static int nr12_return_lookup(uint64_t h, const char *tag, uint32_t *result) {
  int found = 0;
  pthread_mutex_lock(&g_nr12_return_mu);
  for (int i = 0; i < g_nr12_return_n; i++) {
    struct nr12_return *e = &g_nr12_returns[i];
    if (e->used && e->handle == h && strcmp(e->tag, tag) == 0) {
      found = 1;
      if (result != NULL) *result = e->result;
      break;
    }
  }
  pthread_mutex_unlock(&g_nr12_return_mu);
  return found;
}

static uint32_t nr12_free_observed(const char *who, uint64_t h) {
  uint32_t v = ok_u32(np_uv_ctx_free(h));
  nr12_return_store(h, who, v);
  rec("event=nr12-free|who=%s|handle=%llu|result=%u", who, (unsigned long long)h, v);
  return v;
}

static void *nr12_free_thread(void *p) {
  struct nr12_free_args *a = (struct nr12_free_args *)p;
  u32_result bind;
  a->tid = (long)syscall(SYS_gettid);
  bind = read_u32(np_uv_ctx_bind_owner(a->h));
  a->owner_bound = bind.ok && bind.value == 1;
  if (a->owner_bound)
    (void)np_uv_ctx_run_nowait(a->h);       /* create the loop after binding this owner */
  pthread_mutex_lock(&g_nr12_phase_mu);
  g_nr12_owner_ready = 1;
  pthread_cond_broadcast(&g_nr12_phase_cv);
  if (!a->owner_bound) {
    pthread_mutex_unlock(&g_nr12_phase_mu);
    return NULL;
  }
  while (!g_nr12_go_park) pthread_cond_wait(&g_nr12_phase_cv, &g_nr12_phase_mu);
  pthread_mutex_unlock(&g_nr12_phase_mu);
  (void)np_uv_ctx_run_once_timeout(a->h, 0);
  pthread_mutex_lock(&g_nr12_phase_mu);
  g_nr12_park_done = 1;
  pthread_cond_broadcast(&g_nr12_phase_cv);
  while (!g_nr12_go_free) pthread_cond_wait(&g_nr12_phase_cv, &g_nr12_phase_mu);
  pthread_mutex_unlock(&g_nr12_phase_mu);
  a->free_result = nr12_free_observed("target", a->h);
  return NULL;
}

static void *nr12_resolve_thread(void *p) {
  struct nr12_resolve_args *a = (struct nr12_resolve_args *)p;
  a->tid = (long)syscall(SYS_gettid);
  a->result = ok_u32(np_uv_ctx_resolve(a->h, a->host, a->token));
  return NULL;
}

static int nr12_wait_observer(int ms) {
  struct timespec ts;
  int ready;
  clock_gettime(CLOCK_REALTIME, &ts);
  ts.tv_sec += ms / 1000;
  ts.tv_nsec += (long)(ms % 1000) * 1000000L;
  if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
  pthread_mutex_lock(&g_nr12_obs_mu);
  while (!g_nr12_obs_ready) {
    if (pthread_cond_timedwait(&g_nr12_obs_cv, &g_nr12_obs_mu, &ts) == ETIMEDOUT) break;
  }
  ready = g_nr12_obs_ready;
  pthread_mutex_unlock(&g_nr12_obs_mu);
  return ready;
}

static void nr12_wait_unlock_held(void) {
  pthread_mutex_lock(&g_nr12_send_mu);
  while (!g_nr12_unlock_held) pthread_cond_wait(&g_nr12_send_cv, &g_nr12_send_mu);
  pthread_mutex_unlock(&g_nr12_send_mu);
}

static int nr12_unlock_held_now(void) {
  int held;
  pthread_mutex_lock(&g_nr12_send_mu);
  held = g_nr12_unlock_held && !g_nr12_unlock_open;
  pthread_mutex_unlock(&g_nr12_send_mu);
  return held;
}

/* The deterministic resolver fake is the link-time uv_getaddrinfo wrapper above; the admitted call is
 * held before the loop can apply its submission, so no lookup runs.
 *
 * The drain-wait observer is armed only after the owner thread has announced itself and while it is
 * blocked in its phase wait. That phase wait ran before arming, so the next condition wait on the
 * owner's TID is the one inside np_uv_ctx_free -- the active-use drain it seals before teardown. The
 * barrier captures the mutex that wait holds and re-locks it, proving the free thread is parked
 * there while the resolver is still inside the gate. */
static int sel_nr12(void) {
  uint64_t target, control;
  uint32_t control_free, control_result = 0, target_result = 0;
  int control_returns, target_returns, target_seen;
  pthread_t free_th, resolve_th;
  struct nr12_free_args fargs = {0};
  struct nr12_resolve_args rargs = {0};
  int ready, drain_wait, resolver_held_before, target_release_before;

  target = nr12_new("target", 1);
  if (target == 0 || g_nr12_store[0] == NULL) return setup_fail("NR12 target", "np_uv_ctx_new failed");
  control = nr12_new("control", 2);
  if (control == 0 || g_nr12_store[1] == NULL) return setup_fail("NR12 control", "np_uv_ctx_new failed");
  if (g_nr12_store[0] == g_nr12_store[1])
    return setup_fail("NR12 storage identity", "target and control share one loop_ctx address");
  control_free = nr12_free_observed("control", control);
  if (control_free != 1) return setup_fail("NR12 control release", "the disposable free did not complete");
  if (g_nr12_release_count[1] != 1)
    return setup_fail("NR12 control release", "the release observer did not record exactly one control release");
  /* The control's return is affirmed through the shared tagged state before the target key is read
   * as absent, so both observations come from one detector. */
  control_returns = nr12_return_count(control, "control");
  (void)nr12_return_lookup(control, "control", &control_result);
  if (control_returns != 1 || control_result != 1)
    return setup_fail("NR12 control return",
                      "the shared return observer did not record the control's successful return");
  target_returns = nr12_return_count(target, "target");
  if (target_returns != 0)
    return setup_fail("NR12 target return",
                      "the shared return observer held a target return before the target free");
  rec("event=nr12-given|control-free=%u|control-release=%d|control-return=%d|control-result=%u|"
      "target-return-before=%d|target-store=%llu|control-store=%llu",
      control_free, g_nr12_release_count[1], control_returns, control_result, target_returns,
      (unsigned long long)(uintptr_t)g_nr12_store[0],
      (unsigned long long)(uintptr_t)g_nr12_store[1]);

  g_nr12_wake_seen = 0;
  g_nr12_wake_target = 0;
  g_nr12_unlock_armed = 0;
  g_nr12_unlock_held = 0;
  g_nr12_unlock_released = 0;
  g_nr12_unlock_open = 0;

  /* The owner thread binds before its first loop drive, parks the loop at the wrapped uv_run gate,
   * then waits to free. */
  fargs.h = target;
  if (pthread_create(&free_th, NULL, nr12_free_thread, &fargs) != 0)
    return setup_fail("NR12 owner thread", "pthread_create failed");
  pthread_mutex_lock(&g_nr12_phase_mu);
  while (!g_nr12_owner_ready) pthread_cond_wait(&g_nr12_phase_cv, &g_nr12_phase_mu);
  pthread_mutex_unlock(&g_nr12_phase_mu);
  if (!fargs.owner_bound) {
    pthread_join(free_th, NULL);
    return setup_fail("NR12 owner bind", "np_uv_ctx_bind_owner failed");
  }

  run_gate_arm();
  pthread_mutex_lock(&g_nr12_phase_mu);
  g_nr12_go_park = 1;
  pthread_cond_broadcast(&g_nr12_phase_cv);
  pthread_mutex_unlock(&g_nr12_phase_mu);
  run_gate_wait_entered();

  /* Admit one resolver use on a worker; the parked-only wake forwards to real libuv and the use is
   * held after the queue-admission unlock, before the call returns. */
  rargs.h = target;
  rargs.host = lean_mk_string("n1.nr12.invalid");
  rargs.token = 0x12C5u;
  __atomic_store_n(&g_nr12_send_armed, 1, __ATOMIC_RELEASE);
  if (pthread_create(&resolve_th, NULL, nr12_resolve_thread, &rargs) != 0)
    return setup_fail("NR12 resolver thread", "pthread_create failed");
  nr12_wait_unlock_held();
  rec("event=nr12-admitted|token=%u", rargs.token);
  run_gate_open();
  pthread_mutex_lock(&g_nr12_phase_mu);
  while (!g_nr12_park_done) pthread_cond_wait(&g_nr12_phase_cv, &g_nr12_phase_mu);
  pthread_mutex_unlock(&g_nr12_phase_mu);

  /* Arm the drain-wait observer for the free thread, then let it free. */
  pthread_mutex_lock(&g_nr12_phase_mu);
  __atomic_store_n(&g_nr12_tagged_tid, fargs.tid, __ATOMIC_RELAXED);
  __atomic_store_n(&g_nr12_cw_armed, 1, __ATOMIC_RELEASE);
  g_nr12_go_free = 1;
  pthread_cond_broadcast(&g_nr12_phase_cv);
  pthread_mutex_unlock(&g_nr12_phase_mu);

  ready = nr12_wait_observer(10000);
  drain_wait = 0;
  if (ready) {
    pthread_mutex_lock(g_nr12_wait_mu);
    pthread_mutex_unlock(g_nr12_wait_mu);
    drain_wait = 1;
  }
  /* The resolver is still held at the post-unlock gate, so it cannot have returned; the target key is
   * queried through the same shared state that affirmed the control. */
  resolver_held_before = nr12_unlock_held_now();
  target_returns = nr12_return_count(target, "target");
  target_release_before = g_nr12_release_count[0];
  rec("event=nr12-wait|drain-wait=%d|resolver-held-before=%d|target-return-before=%d|"
      "target-release-before=%d",
      drain_wait, resolver_held_before, target_returns, target_release_before);
  if (target_returns != 0) {
    /* Free returned while the admitted use was still held: the barrier observation is the finding,
     * so stop without releasing the gate, joining, or touching the target again. */
    return 0;
  }

  /* Release the admitted use; free drains and returns. */
  pthread_mutex_lock(&g_nr12_send_mu);
  g_nr12_unlock_open = 1;
  pthread_cond_broadcast(&g_nr12_send_cv);
  pthread_mutex_unlock(&g_nr12_send_mu);
  pthread_join(resolve_th, NULL);
  pthread_join(free_th, NULL);
  lean_dec(rargs.host);

  target_seen = nr12_return_lookup(target, "target", &target_result);
  rec("event=nr12-result|free-result=%u|target-release=%d|resolver-result=%u|target-return=%d|"
      "target-result=%u",
      fargs.free_result, g_nr12_release_count[0], rargs.result, target_seen,
      target_seen ? target_result : 0);
  return 0;
}

/* --- dispatch ------------------------------------------------------------------------------------ */

typedef int (*sel_fn)(void);

struct entry { const char *name; sel_fn fn; };

static struct entry g_selectors[] = {
  {"NR2", sel_nr2}, {"NR3", sel_nr3},
  {"NR4a", sel_nr4a}, {"NR4b", sel_nr4b}, {"NR4c", sel_nr4c}, {"NR4d", sel_nr4d},
  {"NR10", sel_nr10}, {"NR12", sel_nr12}, {"NR13", sel_nr13},
  {"NR14a", sel_nr14a}, {"NR14b", sel_nr14b}, {"NR14c", sel_nr14c}, {"NR14d", sel_nr14d},
  {"NR14e", sel_nr14e}, {"NR14f", sel_nr14f}, {"NR14g", sel_nr14g},
  {"NR15a", sel_nr15a}, {"NR15b", sel_nr15b}, {"NR15c", sel_nr15c}, {"NR15d", sel_nr15d},
  {"NR15e", sel_nr15e}, {"NR15f", sel_nr15f}, {"NR15g", sel_nr15g}, {"NR15h", sel_nr15h},
  {"NR15i", sel_nr15i},
  {"NR16a", sel_nr16a}, {"NR16b", sel_nr16b}, {"NR16c", sel_nr16c}, {"NR16d", sel_nr16d},
  {"NR16e", sel_nr16e}, {"NR16f", sel_nr16f}, {"NR16g", sel_nr16g}, {"NR16h", sel_nr16h},
  {"NR16i", sel_nr16i}, {"NR16j", sel_nr16j}, {"NR16k", sel_nr16k}, {"NR16l", sel_nr16l},
  {"NR17a", sel_nr17a}, {"NR17b", sel_nr17b}, {"NR17c", sel_nr17c}, {"NR17d", sel_nr17d},
  {"NR17e", sel_nr17e}, {"NR17f", sel_nr17f},
  {"NR24", sel_nr24}, {"NR25", sel_nr25}, {"NR26", sel_nr26},
  {"NR27", sel_nr27}, {"NR28", sel_nr28},
  {"NR32", sel_nr32},
  {NULL, NULL}
};

LEAN_EXPORT lean_object *nr_set_selector(lean_object *sel) {
  snprintf(g_sel_buf, sizeof(g_sel_buf), "%s", lean_string_cstr(sel));
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *nrRunNative(lean_object *sel) {
  const char *name = lean_string_cstr(sel);
  int code = 2;
  snprintf(g_sel_buf, sizeof(g_sel_buf), "%s", name);
  g_sel = g_sel_buf;
  for (struct entry *e = g_selectors; e->name != NULL; e++) {
    if (strcmp(e->name, name) == 0) { code = e->fn(); break; }
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)code));
}
