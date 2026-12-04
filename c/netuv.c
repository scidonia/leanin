/* The portable I/O path: our own libuv loop, driven from Lean, with no callback entering Lean.
 *
 * Portability is the reason this exists rather than the epoll shim beside it: libuv is epoll on Linux, kqueue on
 * the BSDs and macOS, and IOCP on Windows, while epoll is Linux alone. LeanIn builds only the two Linux systems
 * the flake names, and this file is POSIX C: the headers below, `clock_gettime`, `dprintf`, and the POSIX
 * descriptor handoff in the accept-group route have no Windows form here. libuv's IOCP backend is therefore not
 * wired by this shim; Windows is unsupported (scidonia/leanin#60), not another backend choice.
 *
 * Shape. Each loop belongs to us and runs on a *Lean* thread, one iteration at a time, driven by
 * `np_uv_run_once_timeout`. So every libuv callback below fires on a thread Lean already knows about, and
 * crossing back into Lean would be legal -- but none of them do. Each callback only records an event (and, for
 * reads, leaves the bytes in the connection's own buffer), and Lean drains that queue with `np_uv_events` and
 * `np_uv_take`. The file therefore never calls `lean_apply_*`, and never runs Lean code from a thread Lean did
 * not create.
 *
 *   np_uv_start(port)        create our loop, bind, listen; returns the bound port (0 on failure)
 *   np_uv_run_once()         apply the queued submissions, then one loop iteration (uv_run, UV_RUN_ONCE);
 *                            returns 1 while the loop has anything left to do and 0 once it is stopped and
 *                            drained, which is the loop thread's exit condition
 *   np_uv_events()           drain the event queue: (kind, conn, arg) triples, flat in one Array
 *   np_uv_take(idx, n)       the first `n` bytes accumulated on that connection, leaving the rest queued
 *   np_uv_read(idx, size)    begin one read, holding the read to at most `size` bytes
 *   np_uv_write(idx, bytes)  one write, copying the bytes into memory the write request owns
 *   np_uv_shutdown(idx)      uv_shutdown, then close the handle on its completion, then report it
 *   np_uv_close(idx)         close a connection whose completion was an error
 *   np_uv_stop()             ask the loop to stop and drain; callable from any thread
 *   np_uv_err_name(code)     the libuv name of an error code, for a message Lean builds
 *
 * **Contexts.** Every mutable object behind those calls lives in a `loop_ctx`: the loop and its handles, the
 * connection slot table, the submission and event queues, the raw registry, the resolve state, the signal
 * watcher and the timing-wheel timer. The calls above drive one static default context. `np_uv_ctx_new`
 * creates another, and every call has an `np_uv_ctx_*` twin whose first argument is that handle (0 names the
 * default context); `np_uv_ctx_free` tears one down and releases only its handles, requests, event buffer,
 * raw registrations and locks. Two contexts in one process therefore have separate queues and separate
 * connection tables, and their connection ids stay distinct because slot generations come from one
 * process-wide counter. The state is otherwise not shared: a callback finds its context through the handle's
 * `data` or the connection's owner, never through a process global.
 *
 * Event kinds: 1 = accepted (the connection index), 2 = read completed (arg = the byte count, 0 for end of
 * stream, negative for a failure -- the negated libuv error code), 3 = write completed (arg = the status),
 * 4 = shutdown completed (arg = the status), 5 = the event queue could not be grown (an allocation failure, the
 * only way an event is ever dropped), 6 = no free connection slot, 7 = a watched signal fired, 8 = a connect
 * completed, 9 = a connect failed (arg = the negated libuv status), 10 = a native close was acknowledged,
 * 11 = a name resolution completed (arg = address count, token in conn), 12 = a name resolution failed
 * (arg = the negated libuv status, token in conn). Read
 * end-of-stream arrives from libuv as `UV_EOF` (-4095) rather than as a zero length, and the shim normalizes it
 * to 0 so that a closed peer is not reported as a failure. A failed accept (ECONNABORTED and its relatives) is
 * deliberately *not* an event: it is the client's own departure, and there is no connection to report.
 *
 * Two threads, and one rule between them. The operations (`np_uv_read`/`np_uv_write`/`np_uv_shutdown`/
 * `np_uv_close`) are called from the runtime's carrier threads, and **all connection state is touched by the
 * owning loop thread only**: a submission appends a record to that context's queue under `ctx->sub_lock` and
 * wakes the loop with
 * `uv_async_send`, and the loop thread applies the queue at the top of `np_uv_run_once`, before `uv_run`.
 * Submissions are applied in arrival order, which is what keeps the bytes of two writes on one connection in the
 * order the caller made them.
 *
 * Read completions, and the read-ahead that keeps them cheap. The handle stays armed while `reading` is set, so
 * bytes that arrive with no submission pending are buffered below `MAX_BUF` (`alloc_cb` offers `READ_CHUNK` for
 * them). With a submission pending, `alloc_cb` offers at most the requested size, capped at `MAX_READ`, and
 * `deliver_read` reports at most that size even when more has been buffered: one completion never returns more
 * than Lean asked for, and the rest waits for the next submission. Reaching `MAX_BUF` stops the read as
 * backpressure, and a later `np_uv_take` that frees capacity re-arms it. The read path copies nothing on
 * arrival: `alloc_cb` hands libuv the tail of the connection's own buffer, so the kernel reads straight into it
 * and `on_read` only advances a length. `np_uv_take` is called from the loop thread alone, so the bytes a
 * completion names are still that connection's bytes when they are copied into Lean.
 *
 * Slot reuse, and the order that makes it safe. A connection's index is its slot in `ctx->conns`, and a slot is
 * marked free only in `on_close`, after its handle is closed. libuv delivers a pending read callback (with
 * UV_ECANCELED) *before* the close callback of the same handle, and both happen inside one loop iteration, so
 * every event naming a slot is drained by Lean before that slot can be handed out again.
 *
 * The signal watcher is explicit: no loop installs a handler until Lean asks for one with
 * `np_uv_signal_watch`. A process has one disposition per signal, and Lean's own event loop -- the one behind
 * `Std.Async.Signal`, in a *different* copy of libuv -- may install its own handler for the same signal.
 * Whichever `sigaction` runs later wins, so watching a signal that other loop also awaits is the caller's
 * choice rather than something a loop arranges on its own. `np_uv_stop` is how this loop is stopped, called by
 * Lean.
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <uv.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <stdint.h>
#include <errno.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <string.h>

#define MAX_CONN 4096
#define MAX_SUBMIT 8192
#define READ_CHUNK 16384
#define MAX_READ 65536

#define EV_ACCEPT 1
#define EV_READ 2
#define EV_WRITE 3
#define EV_SHUTDOWN 4
#define EV_OVERFLOW 5
#define EV_NO_SLOT 6
#define EV_CONNECT 8
#define EV_CONNECT_FAIL 9
#define EV_CLOSE 10
#define EV_RESOLVE 11
#define EV_RESOLVE_FAIL 12
#define EV_ACCEPT_FAIL 13

#define SUB_READ 1
#define MAX_BUF (256 * 1024)
#define SUB_WRITE 2
#define SUB_SHUTDOWN 3
#define SUB_CLOSE 4
#define SUB_WRITEV 5
#define SUB_SIGNAL 6
#define SUB_CONNECT 7
#define SUB_RESOLVE 8
#define SUB_LISTENER_STOP 9
#define SUB_ACCEPT_FD 10

/* The most carriers one fallback listener can dispatch to. A group larger than this refuses to start rather
   than silently dropping a target's share of the connections. */
#define MAX_ACCEPT_TARGETS 64

/* The in-flight resolution table's bound. Defined here because the cancellation state below is sized from it;
   the table itself lives next to the callback. */
#define MAX_RESOLVE_REQ 32

typedef struct loop_ctx loop_ctx;

typedef struct {
  uv_tcp_t handle;
  char *buf;
  size_t len, cap;
  size_t want;
  int idx;
  int used;
  int shutting;
  /* A read that stays armed: bytes arriving with no Lean read pending are buffered here (up to MAX_BUF), and one
     event per delivery; `np_uv_take` drains the buffer and re-arms if backpressure stopped it. */
  int reading;
  int pending;
  int writes;        /* writes in flight through the queue; a loop-thread write goes direct only at 0 */
  int eof;
  int rerr;      /* SUB_SHUTDOWN was applied: the write side is going away, so a close must drain first */
  uint32_t id;   /* slot index plus a generation, the identity every event carries */
  loop_ctx *owner; /* the context whose loop, slot table and event queue own this handle */
} conn_t;

typedef struct {
  int kind;
  uint32_t conn;
  char *p;
  char *buf;         /* SUB_WRITEV: the one block the buffers were copied into */
  size_t n;
  size_t want;
  uint32_t token;    /* SUB_CONNECT/SUB_RESOLVE: the caller's one-shot identity */
  uint32_t timeout;  /* SUB_CONNECT: milliseconds, 0 for no deadline */
  int family;        /* SUB_CONNECT: 4 or 6; the IPv4 export leaves it at 4 */
  unsigned char a6[16]; /* SUB_CONNECT with family 6: the address bytes, network order */
  int fd;            /* SUB_ACCEPT_FD: the accepted descriptor the target opens, or -1 */
} submit_t;

typedef struct { uv_write_t req; conn_t *c; char *p; } write_req_t;
typedef struct { uv_shutdown_t req; conn_t *c; } shutdown_req_t;
typedef struct {
  uv_connect_t req;
  uv_timer_t timer;
  conn_t *c;
  uint32_t token;
  int done;
  int refs;
  int timed;
} connect_req_t;

/* A connection taken off the backlog when no slot was free, so the listener does not spin on it. Heap-allocated
   because the handle outlives the callback that created it: libuv closes it in a later pass. */
typedef struct { uv_tcp_t handle; } reject_t;

/* One accepted socket, held only long enough to duplicate its descriptor for the target loop. The handle is
   closed on the acceptor's loop after the duplicate exists, so the target owns the only remaining reference. */
typedef struct { uv_tcp_t handle; } accept_tmp_t;

/* Resolved-name slots. `uv_getaddrinfo` completes on the loop thread, and `np_uv_resolved` is called by the
   driver while dispatching that completion, which is the same thread; a slot table therefore needs no lock. A
   slot carries the family and the raw address bytes so Lean can rebuild a `Std.Net.SocketAddress` without a
   second allocation in C. Lean owns the slot from the EV_RESOLVE event until it calls `np_uv_resolved`. */
#define MAX_RESOLVE 64
#define MAX_RESOLVE_ADDR 32
typedef struct {
  uint32_t token;
  int used;
  int count;
  unsigned char addr[MAX_RESOLVE_ADDR][17]; /* [0] = family (4 or 6), [1..] = address bytes */
} resolve_slot_t;

/* An in-flight resolution. The heap object outlives the submission and the host string stays valid until the
   callback, which frees both. The fixed table is what lets `close_all` cancel a resolution a stop interrupts.
   The request stays in the table until its callback, even when `uv_cancel` reports success: the callback is
   the only place that owns the request and can free it, and a lookup whose worker had already started still
   completes normally. Whether a cancellation was requested lives in the shared intent table, not here. */
typedef struct {
  uv_getaddrinfo_t req;
  uint32_t token;
  char *host;
  loop_ctx *ctx;
} resolve_req_t;

#define MAX_RES_CANCEL (MAX_RESOLVE_REQ + 1)
#define MAX_RAW (4 * MAX_CONN)

/* **One loop context.** Every mutable part of the shim lives here: the libuv loop and its handles, the
   connection slot table, the submission queue, the event queue, the raw completion registry, the resolve
   slots and request table, the signal watcher, and the timing wheel timer. The default context below is what
   every legacy `np_uv_*` export drives; a context made by `np_uv_ctx_new` has the same state and is driven by
   the `np_uv_ctx_*` exports. The two share only one thing -- the process-wide connection-generation source,
   because a connection identity must be unequal across contexts as well as across slot reuse. */
struct loop_ctx {
  uv_loop_t *loop;
  uv_tcp_t server;
  uv_async_t async;
  uv_timer_t wheel_timer;
  int wheel_timer_up;
  uv_signal_t signal;
  int signal_up;
  int signal_repeating;
  conn_t conns[MAX_CONN];
  lean_object *raw[MAX_RAW];
  size_t raw_live_count;
  uv_mutex_t raw_lock;
  int raw_up;
  uint64_t (*ev)[3];
  size_t ev_cap;
  int ev_n;
  int ev_dropped;
  /* Set while this context's loop thread is inside a *non-blocking* iteration. */
  int loop_running;
  submit_t sub[MAX_SUBMIT];
  int sub_head, sub_n;
  uv_mutex_t sub_lock;
  int mutex_up;
  uint64_t cnt[8];
  uint64_t last_report_ms;
  int ops_report;
  int stopping;
  int listening;
  /* How this context's listening handle was obtained: 0 none, 1 SO_REUSEPORT, 2 plain listener (the
     fallback acceptor's own socket, which it alone accepts from). */
  int listener_mode;
  /* The fallback group route. One context owns the sole listening handle and its `on_conn` callback; each
     accepted socket's descriptor is duplicated and queued to a target context round-robin, whose owner opens
     it as a normal connection slot. `accept_targets` is filled before the callback is installed and stays
     immutable while `accept_armed` is set. */
  loop_ctx *accept_targets[MAX_ACCEPT_TARGETS];
  int accept_target_count;
  int accept_target_rr;
  int accept_dispatch;
  int accept_armed;
  /* A target rejects a queued descriptor once its accept side is stopped, so a shutdown never turns an
     already-accepted socket into a connection nobody will serve. */
  int accepts_stopped;
  int async_up;
  uv_mutex_t res_lock;
  int res_lock_up;
  uint64_t res_started, res_live, res_late;
  uv_mutex_t resint_lock;
  int resint_up;
  uint32_t res_active[MAX_RESOLVE_REQ];
  int res_active_n;
  int res_claimed;
  uint32_t res_claimed_token;
  uint32_t res_intent[MAX_RES_CANCEL];
  int res_intent_n;
  uint32_t res_cancel[MAX_RES_CANCEL];
  int res_cancel_n;
  resolve_slot_t resolved[MAX_RESOLVE];
  resolve_req_t *res_requests[MAX_RESOLVE_REQ];
};

/* The legacy single-loop API drives this context. It is the only context that is not heap allocated, so the
   zero initialisation the static object starts with is the same "nothing is up yet" state every other context
   is created in. */
static loop_ctx g_default_ctx = { .ops_report = -1 };

/* A context handle is the context pointer, or 0 for the default context. 0 is therefore the legacy context's
   handle and never a valid pointer, which is what keeps a default-context export from allocating. */
static loop_ctx *ctx_of(uint64_t handle) {
  return handle == 0 ? &g_default_ctx : (loop_ctx *)(uintptr_t)handle;
}

/* A generation is advanced for every slot allocation. The public id uses 20 generation bits and 12 slot bits,
   so a queued event from a previous occupant can never name a new occupant of the same slot. The counter is
   process-wide rather than per context: two contexts allocating the same slot must carry different
   generations, or the contract that makes a stale event name nothing would not hold across them. */
static uint32_t g_conn_gen = 1;
#define CONN_IDX_MASK 0xFFFu
static uint32_t public_id(loop_ctx *ctx, uint32_t idx) { return idx < MAX_CONN ? ctx->conns[idx].id : 0; }

static uint32_t next_generation(void) {
  for (;;) {
    uint32_t g = __atomic_add_fetch(&g_conn_gen, 1u, __ATOMIC_RELAXED) & 0xFFFFFu;
    if (g != 0) return g;
  }
}

/* Lazy lock initialisation. The default context's locks are initialised once, through the global `uv_once`
   below; a context created by `np_uv_ctx_new` initialises its own before it is published. `uv_once` runs a
   no-argument callback, which is why the default context has the fixed target and a created context does not
   need the callback at all. A failed initialisation leaves its flag clear, so every later caller refuses
   instead of touching a half-initialised lock. */
static void init_ctx_locks(loop_ctx *ctx) {
  if (uv_mutex_init(&ctx->sub_lock) == 0) ctx->mutex_up = 1;
  if (uv_mutex_init(&ctx->raw_lock) == 0) ctx->raw_up = 1;
  if (uv_mutex_init(&ctx->res_lock) == 0) ctx->res_lock_up = 1;
  if (uv_mutex_init(&ctx->resint_lock) == 0) ctx->resint_up = 1;
}

static void init_default_locks(void) { init_ctx_locks(&g_default_ctx); }
static uv_once_t g_default_locks_once = UV_ONCE_INIT;

static void ensure_ctx_locks(loop_ctx *ctx) {
  if (ctx == &g_default_ctx) uv_once(&g_default_locks_once, init_default_locks);
}

/* Contract: `k` is an owned Lean reference (extern arguments are owned; the compiler inserts an increment when a
   value is used again), so this function either stores it or decrements it -- never both, never neither. A
   refusal is reported as 0 so the Lean caller fails loudly rather than leaving the operation stranded. */
LEAN_EXPORT lean_object *np_ctx_raw_register(uint64_t handle, uint32_t idx, uint32_t op, lean_object *k) {
  loop_ctx *ctx = ctx_of(handle);
  size_t i = (size_t)idx * 4 + op;
  if (i >= MAX_RAW || !ctx->raw_up) {
    if (getenv("NETUV_RAW_CHECK")) fprintf(stderr, "raw_register refused: idx=%u op=%u i=%zu up=%d max=%d\n", idx, op, i, ctx->raw_up, MAX_RAW);
    lean_dec(k); return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  if (getenv("NETUV_RAW_CHECK")) {
    if (lean_is_scalar(k)) { lean_dec(k); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  }
  uv_mutex_lock(&ctx->raw_lock);
  lean_object *old = ctx->raw[i];
  if (old == NULL) ctx->raw_live_count++;
  ctx->raw[i] = k;
  uv_mutex_unlock(&ctx->raw_lock);
  if (old) lean_dec(old);   /* `old == k` is legal: the second use of one closure carries its own increment */
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *np_ctx_raw_count(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  size_t n = 0;
  if (ctx->raw_up) { uv_mutex_lock(&ctx->raw_lock); n = ctx->raw_live_count; uv_mutex_unlock(&ctx->raw_lock); }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)n));
}

/* Release every registration still held at loop teardown: those continuations can never run, and dropping
   them here is what keeps a stop/restart from leaking them. */
static void raw_drain(loop_ctx *ctx) {
  if (!ctx->raw_up) return;
  uv_mutex_lock(&ctx->raw_lock);
  for (size_t i = 0; i < MAX_RAW; i++) {
    if (ctx->raw[i] != NULL) { lean_dec(ctx->raw[i]); ctx->raw[i] = NULL; }
  }
  ctx->raw_live_count = 0;
  uv_mutex_unlock(&ctx->raw_lock);
}

LEAN_EXPORT lean_object *np_ctx_raw_take(uint64_t handle, uint32_t idx, uint32_t op) {
  loop_ctx *ctx = ctx_of(handle);
  size_t i = (size_t)idx * 4 + op;
  lean_object *k = NULL;
  if (i < MAX_RAW && ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    k = ctx->raw[i];
    if (k != NULL) { ctx->raw[i] = NULL; ctx->raw_live_count--; }
    uv_mutex_unlock(&ctx->raw_lock);
  }
  lean_object *r;
  if (k != NULL) { r = lean_alloc_ctor(1, 1, 0); lean_ctor_set(r, 0, k); }
  else           { r = lean_alloc_ctor(0, 0, 0); }
  return lean_io_result_mk_ok(r);
}

LEAN_EXPORT lean_object *np_ctx_raw_live(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  int live = 0;
  if (ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    live = ctx->raw_live_count != 0;
    uv_mutex_unlock(&ctx->raw_lock);
  }
  return lean_io_result_mk_ok(lean_box(live));
}

/* Per-kind operation counters, and the loop's own progress. Held unconditionally -- an increment is three
   instructions -- and reported from the loop thread every few seconds as `npuv ops` when NPUV_OPS is set, so a
   measurement does not need a graceful exit to read them. Off by default, and the environment is consulted once. */
#define CNT_ACCEPT 0
#define CNT_READ 1
#define CNT_WRITE 2
#define CNT_WRITEV 3
#define CNT_SHUTDOWN 4
#define CNT_CLOSE 5
#define CNT_EVENTS 6
#define CNT_ITER 7
static void res_counts_read(loop_ctx *ctx, uint64_t *started, uint64_t *live, uint64_t *late);

static uint64_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

static void report_counts(loop_ctx *ctx) {
  if (ctx->ops_report < 0) ctx->ops_report = getenv("NPUV_OPS") != NULL ? 1 : 0;
  if (!ctx->ops_report) return;
  uint64_t now = now_ms();
  if (ctx->last_report_ms == 0) { ctx->last_report_ms = now; return; }
  if (now - ctx->last_report_ms < 2000) return;
  ctx->last_report_ms = now;
  uint64_t res_started, res_live, res_late;
  res_counts_read(ctx, &res_started, &res_live, &res_late);
  dprintf(2, "npuv ops accept=%llu read=%llu write=%llu writev=%llu shutdown=%llu close=%llu events=%llu iters=%llu resolve=%llu resolve_live=%llu resolve_late=%llu\n",
          (unsigned long long)ctx->cnt[CNT_ACCEPT], (unsigned long long)ctx->cnt[CNT_READ],
          (unsigned long long)ctx->cnt[CNT_WRITE], (unsigned long long)ctx->cnt[CNT_WRITEV],
          (unsigned long long)ctx->cnt[CNT_SHUTDOWN], (unsigned long long)ctx->cnt[CNT_CLOSE],
          (unsigned long long)ctx->cnt[CNT_EVENTS], (unsigned long long)ctx->cnt[CNT_ITER],
          (unsigned long long)res_started, (unsigned long long)res_live, (unsigned long long)res_late);
}

/* The loop thread's synchronized view of a stop request. Every write of `ctx->stopping` (stop, start-failure,
   teardown) is under the lifecycle lock, so this read shares that lock rather than racing them. */
static int stopping_requested(loop_ctx *ctx) {
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  int v = ctx->stopping;
  uv_mutex_unlock(&ctx->sub_lock);
  return v;
}

#define RES_CANCEL_QUEUED 1
#define RES_CANCEL_ACCEPTED 2
#define RES_CANCEL_NOTHING 3
#define RES_CANCEL_REFUSED 4

/* Cancellation of resolutions, kept apart from the ordinary submission queue: that queue is shared with every
   other operation family, and a resolver cancellation must not be refused because ordinary traffic filled it.
   The state is:
     `active`   tokens libuv currently holds (at most `MAX_RESOLVE_REQ`),
     `claimed`  the one `SUB_RESOLVE` the loop has copied out of the queue and not yet applied,
     `intent`   a cancellation recorded for a token, consumed exactly once — by `on_resolve` when the callback
                wins, or by `apply_submit` when the lookup has not started,
     `cancel`   the tokens the loop thread must try `uv_cancel` on.
   Sizing `intent` and `cancel` at the active bound plus the one claimed item is what makes a coalesced
   cancellation of an outstanding request impossible to refuse for lack of space. `ctx->resint_lock` is held only
   for these short table operations: never across `uv_getaddrinfo`, `uv_cancel`, or a counter lock. */
/* The token-table operations. Every caller holds `ctx->resint_lock`. */
static int res_token_index(const uint32_t *tab, int n, uint32_t token) {
  for (int i = 0; i < n; i++)
    if (tab[i] == token) return i;
  return -1;
}

static int res_token_add(uint32_t *tab, int *n, int cap, uint32_t token) {
  if (res_token_index(tab, *n, token) >= 0) return 1;
  if (*n >= cap) return 0;
  tab[(*n)++] = token;
  return 1;
}

static void res_token_remove(uint32_t *tab, int *n, uint32_t token) {
  int i = res_token_index(tab, *n, token);
  if (i < 0) return;
  tab[i] = tab[--(*n)];
}

static void push_ev(loop_ctx *ctx, uint64_t kind, uint64_t conn, uint64_t arg) {
  if ((size_t)ctx->ev_n == ctx->ev_cap) {
    size_t cap = ctx->ev_cap ? ctx->ev_cap * 2 : 4096;
    uint64_t (*grown)[3] = realloc(ctx->ev, cap * sizeof(uint64_t[3]));
    if (grown == NULL) {
      /* Out of memory, which is the one failure this queue cannot absorb: reported once, as kind 5, when there is
         room to report it. Nothing else drops an event. */
      ctx->ev_dropped = 1;
      return;
    }
    ctx->ev = grown; ctx->ev_cap = cap;
  }
  ctx->ev[ctx->ev_n][0] = kind; ctx->ev[ctx->ev_n][1] = conn; ctx->ev[ctx->ev_n][2] = arg; ctx->ev_n++;
}

static void alloc_cb(uv_handle_t *h, size_t suggested, uv_buf_t *out);
static void on_read(uv_stream_t *s, ssize_t nread, const uv_buf_t *b);
static void on_close(uv_handle_t *h);

/* **Read whatever the peer still has, and only then close.**
 *
 * Closing a socket whose receive buffer holds unread data makes the kernel send RST rather than a clean FIN, so
 * the peer sees the connection reset instead of the end of the stream -- a failed request on its side rather than
 * a late one. Nothing else in this file reads the peer's FIN: reading stops at the header terminator, so the
 * receive side is nearly always dirty at the moment a connection is retired. This drain is the whole of that fix:
 * one read that ends at the peer's own end of stream, or at whatever it sent after our FIN, after which the
 * buffer is empty and the close is clean. */
static void on_drain(uv_stream_t *s, ssize_t nread, const uv_buf_t *b) {
  (void)nread;
  (void)b;
  conn_t *c = (conn_t *)s->data;
  uv_read_stop(s);
  if (!uv_is_closing((uv_handle_t *)&c->handle))
    uv_close((uv_handle_t *)&c->handle, on_close);
}
static void apply_submits(loop_ctx *ctx);
static void close_all(loop_ctx *ctx);
static void discard_server(loop_ctx *ctx);
static int destroy_loop(loop_ctx *ctx);

static conn_t *slot_alloc(loop_ctx *ctx) {
  for (int i = 0; i < MAX_CONN; i++)
    if (!ctx->conns[i].used) {
      memset(&ctx->conns[i], 0, sizeof(conn_t));
      ctx->conns[i].used = 1;
      ctx->conns[i].idx = i;
      ctx->conns[i].owner = ctx;
      uint32_t gen = next_generation();
      ctx->conns[i].id = (gen << 12) | (uint32_t)i;
      return &ctx->conns[i];
    }
  return NULL;
}

static void on_close(uv_handle_t *h) {
  conn_t *c = (conn_t *)h->data;
  loop_ctx *ctx = c->owner;
  uint32_t id = c->id;
  free(c->buf);
  c->buf = NULL; c->len = 0; c->cap = 0; c->want = 0; c->used = 0;
  c->reading = 0; c->pending = 0; c->eof = 0; c->rerr = 0;
  c->id = 0;
  push_ev(ctx, EV_CLOSE, id, 0);
}

static void on_reject_close(uv_handle_t *h) {
  free(h);
}

/* A target's descriptor could not be opened into its slot. The slot stays reserved until this close finishes,
   so `slot_alloc` cannot hand the same handle out with a close still pending. */
static void on_open_fail_close(uv_handle_t *h) {
  conn_t *c = (conn_t *)h->data;
  c->used = 0;
  c->id = 0;
  c->owner = NULL;
}

static void on_async(uv_async_t *h) {
  /* Nothing to do here: the wake only ends the poll, and `np_uv_run_once` applies the queue before the next
     `uv_run` whether or not this callback ran. A callback that did the work would be a second place submissions
     are applied, and only one of the two could be the one that ran. */
  (void)h;
}

static void on_wheel_timer(uv_timer_t *h) {
  /* The wheel timer's only job is to end the poll at the deadline; the Lean loop thread fires the due timers
     itself when `np_uv_run_once_timeout` returns, so there is nothing to do in the callback. */
  (void)h;
}

/* Create this context's loop and async wake if they do not exist yet. Shared by the listener path
   (`np_uv_ctx_start`) and the timer path (`np_uv_ctx_run_once_timeout`), because the wheel's timer needs a loop
   even when nothing is listening. The async wake is unreferenced: a referenced one would keep a timer-only
   loop alive forever, where it must instead drain and exit once no timer is armed. `uv_async_send` wakes an
   unreferenced handle just the same, and a listening loop stays alive on its listening handle regardless.
   Returns 1 when the loop is usable, 0 on failure. */
static int ensure_loop(loop_ctx *ctx) {
  /* The context's locks are established before its loop is: the default context through the global
     one-time initialiser, a created context at its own creation. The submission lock is then held across loop
     creation, handle initialization and publication. */
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up || !ctx->raw_up || !ctx->res_lock_up || !ctx->resint_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop != NULL) { uv_mutex_unlock(&ctx->sub_lock); return 1; }
  uv_loop_t *loop = malloc(sizeof(uv_loop_t));
  if (loop == NULL) { uv_mutex_unlock(&ctx->sub_lock); return 0; }
  if (uv_loop_init(loop) != 0) { free(loop); uv_mutex_unlock(&ctx->sub_lock); return 0; }
  /* The loop is fully initialized before it is published: the wake and wheel handles exist, so a concurrent
     `ensure_loop` that returns on the published pointer, or a resolve submission that sees the loop live,
     finds the handles ready. The lock spans publication and the readiness flags, so no caller observes a
     half-initialized loop. */
  if (uv_async_init(loop, &ctx->async, on_async) != 0) {
    uv_loop_close(loop); free(loop); uv_mutex_unlock(&ctx->sub_lock); return 0;
  }
  uv_unref((uv_handle_t *)&ctx->async);
  if (uv_timer_init(loop, &ctx->wheel_timer) != 0) {
    /* The wake handle exists but the loop cannot be used; let its close run before discarding the loop, and
       never publish readiness. */
    uv_close((uv_handle_t *)&ctx->async, NULL);
    while (uv_run(loop, UV_RUN_NOWAIT) != 0) { }
    uv_loop_close(loop); free(loop); uv_mutex_unlock(&ctx->sub_lock); return 0;
  }
  ctx->loop = loop;
  ctx->async_up = 1;
  ctx->wheel_timer_up = 1;
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

static void on_accept_tmp_close(uv_handle_t *h) {
  free(h);
}

/* Queue an accepted descriptor to a target context's owner. Returns 1 when the record is queued, 0 when the
   target's loop or queue cannot take it; the caller closes the descriptor on 0. */
static int push_accept_fd(loop_ctx *target, int fd) {
  if (target == NULL || target->loop == NULL || !target->mutex_up) return 0;
  uv_mutex_lock(&target->sub_lock);
  if (target->sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&target->sub_lock); return 0; }
  submit_t *s = &target->sub[target->sub_n++];
  memset(s, 0, sizeof(*s));
  s->kind = SUB_ACCEPT_FD;
  s->fd = fd;
  uv_mutex_unlock(&target->sub_lock);
  if (!target->stopping && target->async_up && !target->loop_running) uv_async_send(&target->async);
  return 1;
}

/* Take one client off the acceptor's backlog and hand its descriptor to a target. The temporary handle is
   closed on this loop after `dup`, so the target loop's `uv_tcp_open` owns the only remaining reference. The
   target set and the round-robin cursor are the owner thread's alone here: registration finishes before the
   listening callback is installed. */
static void on_conn_dispatch(loop_ctx *ctx, uv_stream_t *server, int status) {
  if (status < 0) return;
  accept_tmp_t *t = malloc(sizeof(accept_tmp_t));
  if (t == NULL) { push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ENOMEM); return; }
  uv_tcp_init(ctx->loop, &t->handle);
  t->handle.data = NULL;
  if (uv_accept(server, (uv_stream_t *)&t->handle) != 0) {
    uv_close((uv_handle_t *)&t->handle, on_accept_tmp_close);
    return;
  }
  uv_os_fd_t fd;
  int dupfd = -1;
  if (uv_fileno((uv_handle_t *)&t->handle, &fd) == 0) dupfd = dup((int)fd);
  uv_close((uv_handle_t *)&t->handle, on_accept_tmp_close);
  uv_mutex_lock(&ctx->sub_lock);
  int stopped = ctx->accepts_stopped;
  uv_mutex_unlock(&ctx->sub_lock);
  int n = ctx->accept_target_count;
  if (stopped) {
    /* The listener is retiring: take the client off the backlog and close it rather than turning it into a
       connection no owner will serve. */
    if (dupfd >= 0) close(dupfd);
    return;
  }
  if (dupfd < 0 || n <= 0) {
    if (dupfd >= 0) close(dupfd);
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)(dupfd < 0 ? UV_EIO : UV_ECANCELED));
    return;
  }
  int slot = ctx->accept_target_rr;
  ctx->accept_target_rr = (slot + 1) % n;
  if (!push_accept_fd(ctx->accept_targets[slot], dupfd)) {
    /* The target could not take the record: close the descriptor and surface the failure on this loop. */
    close(dupfd);
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ENOMEM);
  }
}

static void on_conn(uv_stream_t *server, int status) {
  loop_ctx *ctx = (loop_ctx *)server->data;
  if (ctx->accept_dispatch) { on_conn_dispatch(ctx, server, status); return; }
  if (status < 0) return;   /* the client left before we took it: nothing to report and no connection */
  conn_t *c = slot_alloc(ctx);
  if (c == NULL) {
    /* No free slot. Take the connection off the backlog anyway -- leaving it there would keep the listening
       socket readable and spin this callback -- and report it, so the accept waiting for it fails loudly. */
    reject_t *r = malloc(sizeof(reject_t));
    if (r != NULL) {
      uv_tcp_init(ctx->loop, &r->handle);
      r->handle.data = NULL;
      uv_accept(server, (uv_stream_t *)&r->handle);
      uv_close((uv_handle_t *)&r->handle, on_reject_close);
    }
    push_ev(ctx, EV_NO_SLOT, 0, 0);
    return;
  }
  uv_tcp_init(ctx->loop, &c->handle);
  c->handle.data = c;
  if (uv_accept(server, (uv_stream_t *)&c->handle) != 0) {
    uv_close((uv_handle_t *)&c->handle, on_close);
    return;
  }
  /* Nagle off, as the listener this replaces did: `noDelay` on a listening socket is inherited by everything
     `accept` returns, and the shim has no listener handle of its own to set it on. A response written as more
     than one segment otherwise waits on the peer's delayed ACK, which is tens of milliseconds on loopback. */
  uv_tcp_nodelay(&c->handle, 1);
  ctx->cnt[CNT_ACCEPT]++;
  push_ev(ctx, EV_ACCEPT, (uint64_t)c->id, 0);
}

static void alloc_cb(uv_handle_t *h, size_t suggested, uv_buf_t *out) {
  (void)suggested;
  conn_t *c = (conn_t *)h->data;
  size_t want = c->want ? c->want : READ_CHUNK;
  if (want > MAX_READ) want = MAX_READ;
  /* Leave room for this submission's `want` bytes after what is already buffered, never past the MAX_BUF stop.
     Comparing the requested size with the capacity alone ignores `c->len`: once the buffer's tail has been filled
     exactly, the comparison can still pass while the tail is empty, so libuv receives a zero-length slice and a
     read below MAX_BUF fails with ENOBUFS. Grow to the needed total when the tail is exhausted, or when an
     explicit request needs more room than the buffer has; a keep-armed read-ahead with a positive tail keeps
     using that tail, so a stream of partial reads does not realloc on every callback. */
  if (c->len < MAX_BUF) {
    size_t need = c->len + want;
    if (need > MAX_BUF) need = MAX_BUF;
    if (c->cap == c->len || (c->want != 0 && c->cap < need)) {
      char *p = realloc(c->buf, need);
      if (p == NULL) { out->base = NULL; out->len = 0; return; }
      c->buf = p; c->cap = need;
    }
  }
  out->base = c->buf + c->len;
  out->len = (c->cap - c->len < want) ? (c->cap - c->len) : want;
}

/* Hand the pending read whatever is ready: buffered bytes first, then the end-of-stream or failure marker on a
   later submission (the take that follows the data event drains the buffer). Keeping the handle armed is what
   makes a request-at-a-time peer cost no epoll_ctl per read. */
static void deliver_read(conn_t *c) {
  loop_ctx *ctx = c->owner;
  if (!c->pending) return;
  if (c->len > 0) {
    /* The submitted size caps what one read returns, including bytes already buffered from an earlier read. The
       rest stays in the connection's buffer for the next submission; handing back all of it would make a read
       size advisory and let a caller that asked for seven bytes receive ten. */
    size_t n = c->len;
    if (c->want != 0 && n > c->want) n = c->want;
    c->pending = 0; c->want = 0;
    push_ev(ctx, EV_READ, (uint64_t)c->id, (uint64_t)n);
    return;
  }
  if (c->eof) {
    c->pending = 0; c->want = 0;
    push_ev(ctx, EV_READ, (uint64_t)c->id, 0);
    return;
  }
  if (c->rerr) {
    int e = c->rerr; c->rerr = 0; c->pending = 0; c->want = 0;
    push_ev(ctx, EV_READ, (uint64_t)c->id, (uint64_t)(int64_t)e);
    return;
  }
}

static void on_read(uv_stream_t *s, ssize_t nread, const uv_buf_t *b) {
  (void)b;
  conn_t *c = (conn_t *)s->data;
  /* A zero `nread` is not end of stream: for a stream it is `EAGAIN`/`EWOULDBLOCK`, "no data right now", and the
   * submission it fired for is still outstanding. End of stream arrives only as `UV_EOF` (-4095), a *negative*
   * code. Report nothing here and leave the read started, so the callback fires again when the bytes (or the real
   * `UV_EOF`) arrive. */
  if (nread == 0)
    return;
  if (nread > 0) {
    c->len += (size_t)nread;
  } else if (nread == UV_EOF) {
    c->eof = 1;
  } else {
    c->rerr = (int)nread;  /* a failure, the negated libuv code */
  }
  if (c->len >= MAX_BUF) {
    /* Backpressure: stop reading until a take drains the buffer. */
    uv_read_stop(s);
    c->reading = 0;
  }
  deliver_read(c);
}

static void on_write(uv_write_t *req, int status) {
  write_req_t *w = (write_req_t *)req;
  conn_t *c = w->c;
  loop_ctx *ctx = c->owner;
  if (c->writes > 0) c->writes--;
  free(w->p);
  free(w);
  push_ev(ctx, EV_WRITE, (uint64_t)c->id, (uint64_t)(int64_t)status);
}

static void cr_release(connect_req_t *cr) {
  if (cr != NULL && --cr->refs == 0) free(cr);
}

static void on_connect_timer_close(uv_handle_t *h) {
  cr_release((connect_req_t *)h->data);
}

static void on_connect(uv_connect_t *req, int status) {
  connect_req_t *cr = (connect_req_t *)req;
  conn_t *c = cr->c;
  loop_ctx *ctx = c->owner;
  uint32_t token = cr->token;
  if (cr->done) { cr_release(cr); return; }
  cr->done = 1;
  if (cr->timed) {
    uv_timer_stop(&cr->timer);
    uv_close((uv_handle_t *)&cr->timer, on_connect_timer_close);
  }
  if (status < 0) {
    /* A failed connect has no usable handle. Close it now; the close callback releases the slot.  The
       failure event is queued before the close callback runs, so Lean sees the cause before reuse. */
    if (!uv_is_closing((uv_handle_t *)&c->handle))
      uv_close((uv_handle_t *)&c->handle, on_close);
    push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)status, token);
    cr_release(cr);
    return;
  }
  uv_tcp_nodelay(&c->handle, 1);
  push_ev(ctx, EV_CONNECT, (uint64_t)c->id, token);
  cr_release(cr);
}

static void on_connect_timeout(uv_timer_t *h) {
  connect_req_t *cr = (connect_req_t *)h->data;
  loop_ctx *ctx = cr->c->owner;
  if (cr->done) return;
  cr->done = 1;
  uv_timer_stop(&cr->timer);
  uv_close((uv_handle_t *)&cr->timer, on_connect_timer_close);
  conn_t *c = cr->c;
  if (c != NULL && !uv_is_closing((uv_handle_t *)&c->handle))
    uv_close((uv_handle_t *)&c->handle, on_close);
  push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ETIMEDOUT, cr->token);
}

static void on_shutdown(uv_shutdown_t *req, int status) {
  shutdown_req_t *sh = (shutdown_req_t *)req;
  conn_t *c = sh->c;
  loop_ctx *ctx = c->owner;
  free(sh);
  /* The write side is done, so the peer can read the FIN. The handle is **not** closed here: closing it while the
     peer still has bytes in flight is what turns this clean end of stream into a reset. The close comes from
     `SUB_CLOSE`, which drains first (see `on_drain`). */
  push_ev(ctx, EV_SHUTDOWN, (uint64_t)c->id, (uint64_t)(int64_t)status);
}

/* Append one submission. Returns 1 when it was queued, 0 when the queue is full or the loop is gone -- a caller
   that sees 0 must fail its operation rather than wait for a completion that was never asked for. */
static int push_submit(loop_ctx *ctx, int kind, uint32_t conn, char *p, size_t n, size_t want) {
  if (ctx->loop == NULL || !ctx->mutex_up) { free(p); return 0; }
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&ctx->sub_lock); free(p); return 0; }
  ctx->sub[ctx->sub_n].kind = kind; ctx->sub[ctx->sub_n].conn = conn; ctx->sub[ctx->sub_n].p = p;
  ctx->sub[ctx->sub_n].n = n; ctx->sub[ctx->sub_n].want = want; ctx->sub[ctx->sub_n].token = 0; ctx->sub[ctx->sub_n].timeout = 0;
  ctx->sub[ctx->sub_n].family = 4; memset(ctx->sub[ctx->sub_n].a6, 0, 16);
  ctx->sub[ctx->sub_n].buf = NULL; ctx->sub[ctx->sub_n].fd = -1; ctx->sub_n++;
  uv_mutex_unlock(&ctx->sub_lock);
  if (!ctx->stopping && ctx->async_up && !ctx->loop_running) uv_async_send(&ctx->async);
  return 1;
}

/* Submit an outbound IPv4 connect. The address and port are host order. The token identifies the Lean
   waiter; the loop allocates the slot, so a carrier never touches ctx->conns. Returns 1 when queued, 0 when the
   loop is gone or the submission queue is full. */
LEAN_EXPORT lean_object *np_uv_ctx_connect(uint64_t handle, uint32_t addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  loop_ctx *ctx = ctx_of(handle);
  if (ctx->loop == NULL || !ctx->mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&ctx->sub_lock); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  ctx->sub[ctx->sub_n].kind = SUB_CONNECT; ctx->sub[ctx->sub_n].conn = 0; ctx->sub[ctx->sub_n].p = NULL;
  ctx->sub[ctx->sub_n].buf = NULL; ctx->sub[ctx->sub_n].n = addr; ctx->sub[ctx->sub_n].want = port;
  ctx->sub[ctx->sub_n].token = token; ctx->sub[ctx->sub_n].timeout = timeout_ms;
  ctx->sub[ctx->sub_n].family = 4; memset(ctx->sub[ctx->sub_n].a6, 0, 16);
  ctx->sub[ctx->sub_n].fd = -1; ctx->sub_n++;
  uv_mutex_unlock(&ctx->sub_lock);
  if (!ctx->stopping && ctx->async_up && !ctx->loop_running) uv_async_send(&ctx->async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* Submit an outbound IPv6 connect. `addr` is the 16 address bytes in network order; the port is host order. The
   token identifies the Lean waiter exactly as the IPv4 export's does. Returns 1 when queued, 0 when the loop is
   gone, the submission queue is full, or the byte array is not 16 bytes. */
LEAN_EXPORT lean_object *np_uv_ctx_connect6(uint64_t handle, lean_object *addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  loop_ctx *ctx = ctx_of(handle);
  if (ctx->loop == NULL || !ctx->mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (lean_sarray_size(addr) < 16) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&ctx->sub_lock); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  ctx->sub[ctx->sub_n].kind = SUB_CONNECT; ctx->sub[ctx->sub_n].conn = 0; ctx->sub[ctx->sub_n].p = NULL;
  ctx->sub[ctx->sub_n].buf = NULL; ctx->sub[ctx->sub_n].n = 0; ctx->sub[ctx->sub_n].want = port;
  ctx->sub[ctx->sub_n].token = token; ctx->sub[ctx->sub_n].timeout = timeout_ms;
  ctx->sub[ctx->sub_n].family = 6; memcpy(ctx->sub[ctx->sub_n].a6, lean_sarray_cptr(addr), 16);
  ctx->sub[ctx->sub_n].fd = -1; ctx->sub_n++;
  uv_mutex_unlock(&ctx->sub_lock);
  if (!ctx->stopping && ctx->async_up && !ctx->loop_running) uv_async_send(&ctx->async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

#define EV_SIGNAL 7

/* Resolution instrumentation, apart from the loop-thread-owned request table because it is read from carriers:
   `started` is monotone and increments immediately before every `uv_getaddrinfo` call (an immediate error
   included), `live` counts requests handed to libuv and not yet called back, and `late` counts callbacks that
   arrived after a cancellation was requested for them. The lock is never held across a libuv call. */
static void res_started_inc(loop_ctx *ctx) {
  if (!ctx->res_lock_up) return;
  uv_mutex_lock(&ctx->res_lock); ctx->res_started++; uv_mutex_unlock(&ctx->res_lock);
}

static void res_live_inc(loop_ctx *ctx) {
  if (!ctx->res_lock_up) return;
  uv_mutex_lock(&ctx->res_lock); ctx->res_live++; uv_mutex_unlock(&ctx->res_lock);
}

static void res_live_dec(loop_ctx *ctx) {
  if (!ctx->res_lock_up) return;
  uv_mutex_lock(&ctx->res_lock); if (ctx->res_live > 0) ctx->res_live--; uv_mutex_unlock(&ctx->res_lock);
}

static void res_late_inc(loop_ctx *ctx) {
  if (!ctx->res_lock_up) return;
  uv_mutex_lock(&ctx->res_lock); ctx->res_late++; uv_mutex_unlock(&ctx->res_lock);
}

static void res_counts_read(loop_ctx *ctx, uint64_t *started, uint64_t *live, uint64_t *late) {
  if (!ctx->res_lock_up) { *started = 0; *live = 0; *late = 0; return; }
  uv_mutex_lock(&ctx->res_lock);
  *started = ctx->res_started; *live = ctx->res_live; *late = ctx->res_late;
  uv_mutex_unlock(&ctx->res_lock);
}

static void on_resolve(uv_getaddrinfo_t *req, int status, struct addrinfo *res) {
  resolve_req_t *rr = (resolve_req_t *)req;
  loop_ctx *ctx = rr->ctx;
  uint32_t token = rr->token;
  /* One callback per request. The cancellation intent is consumed under the same lock the carrier recorded it
     with, so a callback that wins the race against the loop's `uv_cancel` attempt still observes the request
     and counts it exactly once. The late count and the counter lock are touched only after the state lock is
     released. */
  int late = 0;
  if (ctx->resint_up) {
    uv_mutex_lock(&ctx->resint_lock);
    res_token_remove(ctx->res_active, &ctx->res_active_n, token);
    res_token_remove(ctx->res_cancel, &ctx->res_cancel_n, token);  /* a pending drain will find no request */
    if (res_token_index(ctx->res_intent, ctx->res_intent_n, token) >= 0) {
      res_token_remove(ctx->res_intent, &ctx->res_intent_n, token);
      late = 1;
    }
    uv_mutex_unlock(&ctx->resint_lock);
  }
  if (late) res_late_inc(ctx);
  res_live_dec(ctx);
  for (int i = 0; i < MAX_RESOLVE_REQ; i++)
    if (ctx->res_requests[i] == rr) ctx->res_requests[i] = NULL;
  if (status < 0) {
    push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)status);
  } else {
    resolve_slot_t *slot = NULL;
    for (int i = 0; i < MAX_RESOLVE; i++)
      if (!ctx->resolved[i].used) { slot = &ctx->resolved[i]; break; }
    if (slot == NULL) {
      push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOMEM);
    } else {
      slot->used = 1; slot->token = token; slot->count = 0;
      struct addrinfo *ai = res;
      for (; ai != NULL && slot->count < MAX_RESOLVE_ADDR; ai = ai->ai_next) {
        unsigned char *p = slot->addr[slot->count];
        if (ai->ai_family == AF_INET) {
          p[0] = 4;
          memcpy(p + 1, &((struct sockaddr_in *)ai->ai_addr)->sin_addr, 4);
          slot->count++;
        } else if (ai->ai_family == AF_INET6) {
          p[0] = 6;
          memcpy(p + 1, &((struct sockaddr_in6 *)ai->ai_addr)->sin6_addr, 16);
          slot->count++;
        }
      }
      if (slot->count == 0) {
        slot->used = 0;
        push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOENT);
      } else if (ai != NULL) {
        /* More records than the slot holds: report the refusal rather than quietly trying a prefix. */
        slot->used = 0;
        push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOBUFS);
      } else {
        push_ev(ctx, EV_RESOLVE, token, slot->count);
      }
    }
  }
  if (res != NULL) uv_freeaddrinfo(res);
  free(rr->host);
  free(rr);
}

/* Submit a name resolution. The host is copied before returning, because a Lean string may move. Returns 1 when
   queued, 0 when the loop is gone, the submission queue is full, or the request table is full. */
LEAN_EXPORT lean_object *np_uv_ctx_resolve(uint64_t handle, lean_object *host, uint32_t token) {
  loop_ctx *ctx = ctx_of(handle);
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  char *h = strdup(lean_string_cstr(host));
  if (h == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
  /* Liveness, enqueue and wake are all decided under the lock that publishes `ctx->loop` and the async handle's
     readiness and that serializes the handle's close: a submission either sees the loop live and enqueues
     before teardown can publish it gone, or refuses rather than queueing into a dead loop; and its wake cannot
     race the handle's teardown. */
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || ctx->stopping) {
    uv_mutex_unlock(&ctx->sub_lock); free(h);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  if (ctx->sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&ctx->sub_lock); free(h); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  ctx->sub[ctx->sub_n].kind = SUB_RESOLVE; ctx->sub[ctx->sub_n].conn = 0; ctx->sub[ctx->sub_n].p = h;
  ctx->sub[ctx->sub_n].buf = NULL; ctx->sub[ctx->sub_n].n = 0; ctx->sub[ctx->sub_n].want = 0;
  ctx->sub[ctx->sub_n].token = token; ctx->sub[ctx->sub_n].timeout = 0;
  ctx->sub[ctx->sub_n].family = 4; memset(ctx->sub[ctx->sub_n].a6, 0, 16);
  ctx->sub[ctx->sub_n].fd = -1; ctx->sub_n++;
  /* Readiness is lock-published; an extra wake while the loop is running is harmless and avoids touching the
     unsynchronized running flag. */
  if (ctx->async_up) uv_async_send(&ctx->async);
  uv_mutex_unlock(&ctx->sub_lock);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* Withdraw one resolution. A submission still in the queue is removed under the queue's lock and its copied
   host freed, so the lookup is never started; that is the one case that needs no loop pass. A submission the
   loop has already claimed gets an intent in the dedicated cancellation state: if the claim is consumed before
   `uv_getaddrinfo`, `apply_submit` withdraws it without starting a lookup (no request exists, so no `uv_cancel`
   applies); once submitted, the token is put on the reserved cancel list the loop thread drains, where
   `uv_cancel` is attempted and the request stays in the table until its callback. Returns RES_CANCEL_QUEUED
   (removed from the queue), RES_CANCEL_ACCEPTED (intent
   recorded), RES_CANCEL_NOTHING (no queued, claimed or active token remains — a gone loop with nothing
   outstanding is this, not a refusal), or RES_CANCEL_REFUSED (a claimed or active token survived a loop that
   could not close, or the reserved path cannot accept the token). The submission queue and its lock outlive the
   loop, so the queued check runs even when the loop is gone; only a missing queue lock means nothing can have
   been queued. The removal and the claim cannot both happen for one record: `apply_submits` copies the record
   and marks it claimed under the same queue lock this removal takes. */
LEAN_EXPORT lean_object *np_uv_ctx_resolve_cancel(uint64_t handle, uint32_t token) {
  loop_ctx *ctx = ctx_of(handle);
  uint32_t status = RES_CANCEL_NOTHING;
  int wake = 0;
  /* The queue mutex's first initialization is serialized by `uv_once`; without it nothing was ever
     initialized, so no submission and no request state can exist. */
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) return lean_io_result_mk_ok(lean_box_uint32(RES_CANCEL_NOTHING));
  /* The loop's teardown clears the loop and, on a clean close, the reserved state — but it leaves the
     submission queue as it was. A cancellation that arrives after teardown can still find its queued
     submission, and that is removed first; `ctx->sub` is inspected under its own lock whether or not a loop is
     running. The queue lock is taken before the state lock everywhere, so the order stays consistent. */
  uv_mutex_lock(&ctx->sub_lock);
  /* The loop pointer is written under this same lock by `destroy_loop`, so the liveness decision below is
     synchronized with teardown rather than a race against it. */
  int live = ctx->loop != NULL;
  int removed = 0;
  for (int i = ctx->sub_head; i < ctx->sub_n; i++) {
    if (ctx->sub[i].kind == SUB_RESOLVE && ctx->sub[i].token == token) {
      free(ctx->sub[i].p);
      memmove(&ctx->sub[i], &ctx->sub[i + 1], (size_t)(ctx->sub_n - i - 1) * sizeof(submit_t));
      ctx->sub_n--;
      removed = 1;
      break;
    }
  }
  if (removed) {
    /* The lookup never started and no callback will come. */
    status = RES_CANCEL_QUEUED;
  } else if (ctx->resint_up) {
    uv_mutex_lock(&ctx->resint_lock);
    int claimed = ctx->res_claimed && ctx->res_claimed_token == token;
    int active = res_token_index(ctx->res_active, ctx->res_active_n, token) >= 0;
    if (claimed || active) {
      if (!live) {
        /* The loop is gone and this request survived it: there is no path to withdraw it. */
        status = RES_CANCEL_REFUSED;
      } else {
        int intent = res_token_index(ctx->res_intent, ctx->res_intent_n, token) >= 0;
        if (intent) {
          /* A second request for the same token is coalesced; the callback (or the pending drain) owns it. */
          status = RES_CANCEL_ACCEPTED;
        } else if (!res_token_add(ctx->res_intent, &ctx->res_intent_n, MAX_RES_CANCEL, token)) {
          status = RES_CANCEL_REFUSED;
        } else if (res_token_index(ctx->res_cancel, ctx->res_cancel_n, token) >= 0) {
          status = RES_CANCEL_ACCEPTED;
        } else if (ctx->res_cancel_n >= MAX_RES_CANCEL) {
          /* The reserved path has room for every active token plus the claimed one; reaching this is a genuine
             refusal. The intent is withdrawn so a callback cannot count a cancellation that was never queued. */
          res_token_remove(ctx->res_intent, &ctx->res_intent_n, token);
          status = RES_CANCEL_REFUSED;
        } else {
          ctx->res_cancel[ctx->res_cancel_n++] = token;
          wake = 1;
          status = RES_CANCEL_ACCEPTED;
        }
      }
    } else {
      status = RES_CANCEL_NOTHING;
    }
    uv_mutex_unlock(&ctx->resint_lock);
  } else {
    /* The queue lock exists but the state lock never did, so nothing could have been claimed or active. */
    status = RES_CANCEL_NOTHING;
  }
  /* The wake decision and the send are made while the queue lock is held: `close_all` closes the async handle
     and clears `ctx->async_up` under that same lock, so a send cannot race the handle's teardown. A loop that is
     merely running a non-blocking iteration may take one extra wake; that is harmless and avoids reading the
     unsynchronized running flag here. */
  if (wake && live && ctx->async_up) uv_async_send(&ctx->async);
  uv_mutex_unlock(&ctx->sub_lock);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* The addresses of one completed resolution, as `count` records of 17 bytes. The slot is released here; a token
   with no slot reports an empty array, which the Lean side treats as a mismatched completion. */
LEAN_EXPORT lean_object *np_uv_ctx_resolved(uint64_t handle, uint32_t token) {
  loop_ctx *ctx = ctx_of(handle);
  for (int i = 0; i < MAX_RESOLVE; i++) {
    resolve_slot_t *slot = &ctx->resolved[i];
    if (slot->used && slot->token == token) {
      size_t n = (size_t)slot->count * 17;
      lean_object *arr = lean_alloc_sarray(1, n, n);
      memcpy(lean_sarray_cptr(arr), slot->addr, n);
      slot->used = 0;
      return lean_io_result_mk_ok(arr);
    }
  }
  lean_object *arr = lean_alloc_sarray(1, 0, 0);
  return lean_io_result_mk_ok(arr);
}

/* A signal the Lean side asked to watch: the callback only records it, and the loop thread that drains the
   queue delivers it. Each context has its own watcher handle, so two contexts may watch different signals
   independently; watching a signal that another copy of libuv also handles is the shared-disposition caveat
   at the top of this file. A one-shot watch stops after the first fire; a repeating one stays armed. */
static void on_signal(uv_signal_t *h, int signum) {
  loop_ctx *ctx = (loop_ctx *)h->data;
  push_ev(ctx, EV_SIGNAL, (uint64_t)signum, 0);
  if (!ctx->signal_repeating) uv_signal_stop(h);
}

static void apply_submit(loop_ctx *ctx, submit_t *s) {
  if (s->kind == SUB_ACCEPT_FD) {
    int fd = s->fd;
    uv_mutex_lock(&ctx->sub_lock);
    int stopped = ctx->accepts_stopped;
    uv_mutex_unlock(&ctx->sub_lock);
    if (stopped) { close(fd); return; }
    conn_t *c = slot_alloc(ctx);
    if (c == NULL) {
      close(fd);
      push_ev(ctx, EV_NO_SLOT, 0, 0);
      return;
    }
    uv_tcp_init(ctx->loop, &c->handle);
    c->handle.data = c;
    if (uv_tcp_open(&c->handle, (uv_os_sock_t)fd) != 0) {
      /* The target could not adopt the descriptor. Release the slot only after its handle closes, and report
         the failure so the parked accept learns about it instead of waiting forever. */
      close(fd);
      uv_close((uv_handle_t *)&c->handle, on_open_fail_close);
      push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_EIO);
      return;
    }
    uv_tcp_nodelay(&c->handle, 1);
    ctx->cnt[CNT_ACCEPT]++;
    push_ev(ctx, EV_ACCEPT, (uint64_t)c->id, 0);
    return;
  }
  if (s->kind == SUB_SIGNAL) {
    /* A signal watch: registered here, on the loop's own thread, which is the only thread that may touch a
       libuv handle. `s->want` is the signal number, `s->n` the one-shot (0) or repeating (1) flag. */
    if (!ctx->signal_up) { uv_signal_init(ctx->loop, &ctx->signal); ctx->signal.data = ctx; ctx->signal_up = 1; }
    ctx->signal_repeating = (int)s->n;
    uv_signal_start(&ctx->signal, on_signal, (int)s->want);
    free(s->p);
    return;
  }
  if (s->kind == SUB_RESOLVE) {
    resolve_req_t *rr = malloc(sizeof(resolve_req_t));
    int free_slot = -1;
    for (int i = 0; i < MAX_RESOLVE_REQ; i++)
      if (ctx->res_requests[i] == NULL) { free_slot = i; break; }
    /* The pre-start decision and the submission itself are serialized by the lifecycle lock. A cancellation
       either records its intent before this critical section — and is consumed here without starting anything —
       or arrives after `uv_getaddrinfo` has been called, which is the post-submit case with `uv_cancel`,
       callback lifetime, and one late count. The state lock is released before the libuv call. */
    uv_mutex_lock(&ctx->sub_lock);
    if (rr == NULL || free_slot < 0) {
      free(rr);
      free(s->p);
      if (ctx->resint_up) {
        uv_mutex_lock(&ctx->resint_lock);
        res_token_remove(ctx->res_intent, &ctx->res_intent_n, s->token);
        res_token_remove(ctx->res_cancel, &ctx->res_cancel_n, s->token);
        ctx->res_claimed = 0; ctx->res_claimed_token = 0;
        uv_mutex_unlock(&ctx->resint_lock);
      }
      uv_mutex_unlock(&ctx->sub_lock);
      push_ev(ctx, EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)UV_ENOMEM);
      return;
    }
    memset(rr, 0, sizeof(resolve_req_t));
    rr->ctx = ctx;
    rr->token = s->token;
    rr->host = s->p;
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    int cancelled = 0;
    if (ctx->resint_up) {
      uv_mutex_lock(&ctx->resint_lock);
      if (res_token_index(ctx->res_intent, ctx->res_intent_n, s->token) >= 0) {
        res_token_remove(ctx->res_intent, &ctx->res_intent_n, s->token);
        res_token_remove(ctx->res_cancel, &ctx->res_cancel_n, s->token);
        ctx->res_claimed = 0; ctx->res_claimed_token = 0;
        cancelled = 1;
      }
      uv_mutex_unlock(&ctx->resint_lock);
    }
    if (cancelled) {
      uv_mutex_unlock(&ctx->sub_lock);
      free(rr->host);
      free(rr);
      return;
    }
    /* The started count is monotone and is taken here, immediately before the call, so an immediate error is
       counted as a start too. The live count covers requests libuv holds until their callback. */
    res_started_inc(ctx);
    res_live_inc(ctx);
    int r = uv_getaddrinfo(ctx->loop, &rr->req, on_resolve, rr->host, NULL, &hints);
    if (r != 0) {
      res_live_dec(ctx);
      if (ctx->resint_up) {
        uv_mutex_lock(&ctx->resint_lock);
        res_token_remove(ctx->res_intent, &ctx->res_intent_n, s->token);
        res_token_remove(ctx->res_cancel, &ctx->res_cancel_n, s->token);
        ctx->res_claimed = 0; ctx->res_claimed_token = 0;
        uv_mutex_unlock(&ctx->resint_lock);
      }
      uv_mutex_unlock(&ctx->sub_lock);
      free(rr->host);
      free(rr);
      push_ev(ctx, EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)r);
      return;
    }
    /* The transition from claimed to active is one critical section under the same lifecycle lock, so a
       cancellation recorded from here on is unambiguously post-submit. */
    if (ctx->resint_up) {
      uv_mutex_lock(&ctx->resint_lock);
      res_token_add(ctx->res_active, &ctx->res_active_n, MAX_RESOLVE_REQ, s->token);
      ctx->res_claimed = 0; ctx->res_claimed_token = 0;
      uv_mutex_unlock(&ctx->resint_lock);
    }
    ctx->res_requests[free_slot] = rr;
    uv_mutex_unlock(&ctx->sub_lock);
    return;
  }
  if (s->kind == SUB_CONNECT) {
    conn_t *nc = slot_alloc(ctx);
    if (nc == NULL) {
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token);
      return;
    }
    uv_tcp_init(ctx->loop, &nc->handle);
    nc->handle.data = nc;
    connect_req_t *cr = malloc(sizeof(connect_req_t));
    if (cr == NULL) {
      uv_close((uv_handle_t *)&nc->handle, on_close);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token);
      return;
    }
    cr->c = nc; cr->token = s->token; cr->done = 0; cr->refs = 2; cr->timed = s->timeout > 0;
    if (s->timeout > 0) {
      if (uv_timer_init(ctx->loop, &cr->timer) != 0) {
        free(cr);
        uv_close((uv_handle_t *)&nc->handle, on_close);
        push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_EINVAL, s->token);
        return;
      }
      cr->timer.data = cr;
      uv_timer_start(&cr->timer, on_connect_timeout, (uint64_t)s->timeout, 0);
    } else {
      cr->refs = 1;
    }
    int r;
    if (s->family == 6) {
      struct sockaddr_in6 addr6;
      memset(&addr6, 0, sizeof(addr6));
      addr6.sin6_family = AF_INET6;
      addr6.sin6_port = htons((uint16_t)s->want);
      memcpy(&addr6.sin6_addr, s->a6, 16);
      r = uv_tcp_connect(&cr->req, &nc->handle, (const struct sockaddr *)&addr6, on_connect);
    } else {
      struct sockaddr_in addr;
      memset(&addr, 0, sizeof(addr));
      addr.sin_family = AF_INET;
      addr.sin_addr.s_addr = htonl((uint32_t)s->n);
      addr.sin_port = htons((uint16_t)s->want);
      r = uv_tcp_connect(&cr->req, &nc->handle, (const struct sockaddr *)&addr, on_connect);
    }
    if (r != 0) {
      cr->done = 1;
      if (s->timeout > 0) {
        uv_timer_stop(&cr->timer);
        uv_close((uv_handle_t *)&cr->timer, on_connect_timer_close);
      }
      if (!uv_is_closing((uv_handle_t *)&nc->handle))
        uv_close((uv_handle_t *)&nc->handle, on_close);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)r, s->token);
      cr_release(cr);
    }
    return;
  }
  if (s->kind == SUB_LISTENER_STOP) {
    /* Close this loop's own listening handle without stopping the loop (a reuseport sibling, a shared
       socket join, or the fallback's target set may still be serving the port). The handle is closed on
       the thread that owns the context, which is the only thread libuv allows to touch it. A target loop
       has no listening handle; the flag is what rejects a descriptor already queued for it. */
    uv_mutex_lock(&ctx->sub_lock);
    ctx->accepts_stopped = 1;
    ctx->accept_armed = 0;
    uv_mutex_unlock(&ctx->sub_lock);
    if (ctx->listening) {
      if (!uv_is_closing((uv_handle_t *)&ctx->server))
        uv_close((uv_handle_t *)&ctx->server, NULL);
      ctx->listening = 0;
      ctx->listener_mode = 0;
    }
    free(s->p);
    return;
  }
  if (s->conn >= MAX_CONN) { free(s->p); return; }
  conn_t *c = &ctx->conns[s->conn];
  int dead = !c->used || uv_is_closing((uv_handle_t *)&c->handle);
  switch (s->kind) {
    case SUB_READ:
      ctx->cnt[CNT_READ]++;
      if (dead) { push_ev(ctx, EV_READ, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      c->want = s->want ? s->want : READ_CHUNK;
      c->pending = 1;
      if (c->len > 0 || c->eof || c->rerr) {
        deliver_read(c);
      } else if (!c->reading) {
        if (uv_read_start((uv_stream_t *)&c->handle, alloc_cb, on_read) != 0) {
          c->want = 0; c->pending = 0;
          push_ev(ctx, EV_READ, c->id, (uint64_t)(int64_t)UV_EIO);
        } else {
          c->reading = 1;
        }
      }
      break;
    case SUB_WRITEV: {
      ctx->cnt[CNT_WRITEV]++;
      /* one write for several buffers: copied into one block here, so the peer reads one segment rather than one
         per buffer. Two segments would be two writes back to back, which is exactly what Nagle holds back. */
      if (s->buf == NULL || s->n == 0) { free(s->buf); push_ev(ctx, EV_WRITE, c->id, 0); break; }
      if (dead) { free(s->buf); push_ev(ctx, EV_WRITE, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      write_req_t *wv = malloc(sizeof(write_req_t));
      if (wv == NULL) { free(s->buf); push_ev(ctx, EV_WRITE, c->id, (uint64_t)(int64_t)UV_ENOMEM); break; }
      wv->c = c; wv->p = s->buf;
      uv_buf_t bv = uv_buf_init(s->buf, (unsigned int)s->n);
      if (uv_write(&wv->req, (uv_stream_t *)&c->handle, &bv, 1, on_write) != 0) {
        free(wv->p); free(wv);
        push_ev(ctx, EV_WRITE, c->id, (uint64_t)(int64_t)UV_EIO);
      }
      break;
    }
    case SUB_WRITE: {
      ctx->cnt[CNT_WRITE]++;
      if (s->n == 0) { free(s->p); push_ev(ctx, EV_WRITE, c->id, 0); break; }   /* nothing to write is written */
      if (dead) { free(s->p); push_ev(ctx, EV_WRITE, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      write_req_t *w = malloc(sizeof(write_req_t));
      if (w == NULL) { free(s->p); push_ev(ctx, EV_WRITE, c->id, (uint64_t)(int64_t)UV_ENOMEM); break; }
      w->c = c; w->p = s->p;
      uv_buf_t b = uv_buf_init(s->p, (unsigned int)s->n);
      if (uv_write(&w->req, (uv_stream_t *)&c->handle, &b, 1, on_write) != 0) {
        free(w->p); free(w);
        push_ev(ctx, EV_WRITE, c->id, (uint64_t)(int64_t)UV_EIO);
      }
      break;
    }
    case SUB_SHUTDOWN: {
      ctx->cnt[CNT_SHUTDOWN]++;
      if (dead) { push_ev(ctx, EV_SHUTDOWN, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      c->shutting = 1;
      shutdown_req_t *sh = malloc(sizeof(shutdown_req_t));
      if (sh == NULL) { push_ev(ctx, EV_SHUTDOWN, c->id, (uint64_t)(int64_t)UV_ENOMEM); break; }
      sh->c = c;
      if (uv_shutdown(&sh->req, (uv_stream_t *)&c->handle, on_shutdown) != 0) {
        free(sh);
        push_ev(ctx, EV_SHUTDOWN, c->id, (uint64_t)(int64_t)UV_EIO);
      }
      break;
    }
    case SUB_CLOSE:
      ctx->cnt[CNT_CLOSE]++;
      /* A connection whose write side has already been shut down is drained before it is closed, so the peer
         reads a clean end of stream; one that never got that far is closed here and now. An already-closing
         handle gets its acknowledgement here, because its close callback has already been or will be owned by
         the first request.

         A parked read is woken before the handle closes: libuv's `uv__stream_close` stops reading without
         invoking the read callback, so without this event a close would leave the read's owner parked forever.
         The event carries ECANCELED because a close is terminal for the read, and the queued data (if any) is
         dropped with the socket. */
      if (c->used && !uv_is_closing((uv_handle_t *)&c->handle)) {
        if (c->pending) {
          c->pending = 0; c->want = 0;
          push_ev(ctx, EV_READ, c->id, (uint64_t)(int64_t)UV_ECANCELED);
        }
        if (c->shutting) { c->want = 0; uv_read_start((uv_stream_t *)&c->handle, alloc_cb, on_drain); }
        else uv_close((uv_handle_t *)&c->handle, on_close);
      } else if (c->used) {
        push_ev(ctx, EV_CLOSE, c->id, 0);
      }
      break;
    default:
      break;
  }
}

/* The loop thread's half of the reserved cancellation path. The tokens are taken out of the pending list under
   the state lock, then `uv_cancel` is attempted with the lock released. The intent is deliberately not consumed
   here: the request's callback is where the late completion is counted, exactly once, even when that callback
   wins the race against this attempt. With no request left there can be no callback, so a leftover intent is
   withdrawn rather than left to be counted against a future request. */
static void drain_resolve_cancels(loop_ctx *ctx) {
  if (!ctx->resint_up) return;
  uint32_t tokens[MAX_RES_CANCEL];
  int n;
  uv_mutex_lock(&ctx->resint_lock);
  n = ctx->res_cancel_n;
  if (n > 0) {
    memcpy(tokens, ctx->res_cancel, (size_t)n * sizeof(uint32_t));
    ctx->res_cancel_n = 0;
  }
  uv_mutex_unlock(&ctx->resint_lock);
  for (int k = 0; k < n; k++) {
    int found = 0;
    for (int i = 0; i < MAX_RESOLVE_REQ; i++) {
      resolve_req_t *rr = ctx->res_requests[i];
      if (rr != NULL && rr->token == tokens[k]) {
        uv_cancel((uv_req_t *)&rr->req);
        found = 1;
        break;
      }
    }
    if (!found) {
      uv_mutex_lock(&ctx->resint_lock);
      res_token_remove(ctx->res_intent, &ctx->res_intent_n, tokens[k]);
      uv_mutex_unlock(&ctx->resint_lock);
    }
  }
}

/* Drop every submission still queued, freeing the payload it owns. Teardown uses this: those operations can
   never be applied to the loop being closed, and their copies of the write bytes or the resolver host are the
   context's own allocations. Records already claimed by `apply_submits` are no longer in this range. */
static void drain_submissions(loop_ctx *ctx) {
  if (!ctx->mutex_up) return;
  uv_mutex_lock(&ctx->sub_lock);
  for (int i = ctx->sub_head; i < ctx->sub_n; i++) {
    free(ctx->sub[i].p);
    free(ctx->sub[i].buf);
    if (ctx->sub[i].kind == SUB_ACCEPT_FD && ctx->sub[i].fd >= 0) close(ctx->sub[i].fd);
  }
  ctx->sub_head = 0; ctx->sub_n = 0;
  uv_mutex_unlock(&ctx->sub_lock);
}

/* The loop thread's half of the queue. Submissions are applied in arrival order, and one arriving while this
   runs is picked up in the same pass: the lock is held only for the take, never across a libuv call. */
static void apply_submits(loop_ctx *ctx) {
  for (;;) {
    uv_mutex_lock(&ctx->sub_lock);
    if (ctx->sub_head >= ctx->sub_n) { ctx->sub_n = 0; ctx->sub_head = 0; uv_mutex_unlock(&ctx->sub_lock); return; }
    submit_t s = ctx->sub[ctx->sub_head++];
    /* The claim is published while the queue lock is still held, so a cancellation either finds the record in
       the queue and removes it, or finds it claimed. The two states cannot both be missed. */
    if (s.kind == SUB_RESOLVE && ctx->resint_up) {
      uv_mutex_lock(&ctx->resint_lock);
      ctx->res_claimed = 1; ctx->res_claimed_token = s.token;
      uv_mutex_unlock(&ctx->resint_lock);
    }
    uv_mutex_unlock(&ctx->sub_lock);
    apply_submit(ctx, &s);
  }
}

static void close_all(loop_ctx *ctx) {
  /* No accepted descriptor may be adopted once teardown starts: the owner is about to retire every
     connection, and a descriptor applied to a slot now would only be closed again. */
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    ctx->accepts_stopped = 1;
    ctx->accept_armed = 0;
    uv_mutex_unlock(&ctx->sub_lock);
  } else {
    ctx->accepts_stopped = 1;
    ctx->accept_armed = 0;
  }
  for (int i = 0; i < MAX_RESOLVE_REQ; i++)
    if (ctx->res_requests[i] != NULL) {
      /* A request cancelled by a stop is a cancellation too: its intent is recorded so the callback that
         follows `uv_cancel` counts it late exactly once, and any pending drain for the token is superseded. */
      uint32_t tok = ctx->res_requests[i]->token;
      if (ctx->resint_up) {
        uv_mutex_lock(&ctx->resint_lock);
        res_token_add(ctx->res_intent, &ctx->res_intent_n, MAX_RES_CANCEL, tok);
        res_token_remove(ctx->res_cancel, &ctx->res_cancel_n, tok);
        uv_mutex_unlock(&ctx->resint_lock);
      }
      uv_cancel((uv_req_t *)&ctx->res_requests[i]->req);
      ctx->res_requests[i] = NULL;
    }
  /* A cancellation may be sending on the async handle from another thread; the close and the readiness flag
     are published under the same lock its send holds. */
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    if (ctx->async_up) { uv_close((uv_handle_t *)&ctx->async, NULL); ctx->async_up = 0; }
    uv_mutex_unlock(&ctx->sub_lock);
  } else if (ctx->async_up) {
    uv_close((uv_handle_t *)&ctx->async, NULL); ctx->async_up = 0;
  }
  if (ctx->wheel_timer_up) { uv_close((uv_handle_t *)&ctx->wheel_timer, NULL); ctx->wheel_timer_up = 0; }
  if (ctx->signal_up) { uv_close((uv_handle_t *)&ctx->signal, NULL); ctx->signal_up = 0; }
  if (ctx->listening) {
    if (!uv_is_closing((uv_handle_t *)&ctx->server))
      uv_close((uv_handle_t *)&ctx->server, NULL);
    ctx->listening = 0;
    ctx->listener_mode = 0;
  }
  for (int i = 0; i < MAX_CONN; i++)
    if (ctx->conns[i].used && !uv_is_closing((uv_handle_t *)&ctx->conns[i].handle))
      uv_close((uv_handle_t *)&ctx->conns[i].handle, on_close);
}

/* Returns 1 when the loop was closed, freed and published as gone, 0 when `uv_loop_close` refused: the loop
   still owns live handles or requests, so it is neither freed nor erased. A failed close keeps `ctx->loop`, the
   stop request and the resolver state reachable, which is what lets a later stop iteration retry the close;
   erasing them would lose the only pointer to a loop that is still live. */
static int destroy_loop(loop_ctx *ctx) {
  raw_drain(ctx);
  drain_submissions(ctx);
  /* The close/free, the NULL publication, and the old loop's resolver-state retirement are one critical section
     of the lifecycle lock. A submission or an `ensure_loop` either runs before it (on the old loop) or after it
     (refused, or the new loop), never against a freed loop; and a new loop's state cannot be erased by the old
     loop's retirement. The state lock nests inside in the established sub→intent order. */
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    int status = uv_loop_close(ctx->loop);
    if (status != 0) {
      fprintf(stderr, "netuv: uv_loop_close failed: %s\n", uv_strerror(status));
      uv_mutex_unlock(&ctx->sub_lock);
      return 0;
    }
    free(ctx->loop);
    ctx->loop = NULL;
    ctx->stopping = 0;
    /* A closed loop has no live request, so every callback that could consume a cancel intent has run;
       anything left belongs to the destroyed loop. */
    if (ctx->resint_up) {
      uv_mutex_lock(&ctx->resint_lock);
      ctx->res_active_n = 0; ctx->res_claimed = 0; ctx->res_claimed_token = 0;
      ctx->res_intent_n = 0; ctx->res_cancel_n = 0;
      uv_mutex_unlock(&ctx->resint_lock);
    }
    uv_mutex_unlock(&ctx->sub_lock);
    return 1;
  }
  ctx->loop = NULL;
  ctx->stopping = 0;
  return 1;
}

/* Pack a socket address as `[family][address bytes][port, big endian]`: family 4 with four address bytes, or
   family 6 with sixteen, and an unsupported address as the empty array. `pack_sockaddr` is the one encoding the
   listener bind result and the peer lookup share, so Lean reads both through the same decoder. */
static lean_object *pack_sockaddr(const struct sockaddr *sa) {
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
    lean_object *arr = lean_alloc_sarray(1, 7, 7);
    unsigned char *p = lean_sarray_cptr(arr);
    uint16_t port = ntohs(a->sin_port);
    p[0] = 4;
    memcpy(p + 1, &a->sin_addr, 4);
    p[5] = (unsigned char)(port >> 8);
    p[6] = (unsigned char)(port & 0xFF);
    return arr;
  }
  if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
    lean_object *arr = lean_alloc_sarray(1, 19, 19);
    unsigned char *p = lean_sarray_cptr(arr);
    uint16_t port = ntohs(a->sin6_port);
    p[0] = 6;
    memcpy(p + 1, &a->sin6_addr, 16);
    p[17] = (unsigned char)(port >> 8);
    p[18] = (unsigned char)(port & 0xFF);
    return arr;
  }
  return lean_alloc_sarray(1, 0, 0);
}

/* Bind `sa` and install the accept callback. `flags` is passed to `uv_tcp_bind`; the address-form caller uses
   `UV_TCP_IPV6ONLY` for an IPv6 address that must stay IPv6-only and 0 when its IPv4 mapping must work.
   Returns 1 when the context now owns a listening handle.

   One listener at a time, but not one loop: a bare connect or a timer may already have created the loop
   (`ensure_loop`), and it has no listening handle, so it is reused rather than refused. `ctx->listening`, not
   `ctx->loop`, is the thing a second bind would collide with. */
static int start_listener(loop_ctx *ctx, const struct sockaddr *sa, int flags) {
  if (ctx->listening) return 0;
  if (!ensure_loop(ctx)) return 0;
  uv_tcp_init(ctx->loop, &ctx->server);
  ctx->server.data = ctx;
  if (uv_tcp_bind(&ctx->server, sa, flags) != 0 ||
      uv_listen((uv_stream_t *)&ctx->server, 511, on_conn) != 0) {
    ctx->listening = 1;
    uv_mutex_lock(&ctx->sub_lock);
    ctx->stopping = 1;
    uv_mutex_unlock(&ctx->sub_lock);
    close_all(ctx);
    while (uv_run(ctx->loop, UV_RUN_NOWAIT) != 0) { }
    /* The start failure's result stays 0 either way; destroy_loop reports a refused close itself, and a retry
       belongs to a later stop iteration. */
    (void)destroy_loop(ctx);
    return 0;
  }
  ctx->listening = 1;
  ctx->listener_mode = 0;
  return 1;
}

LEAN_EXPORT lean_object *np_uv_ctx_start(uint64_t handle, uint32_t port) {
  loop_ctx *ctx = ctx_of(handle);
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", (int)port, &addr);
  if (!start_listener(ctx, (const struct sockaddr *)&addr, 0))
    return lean_io_result_mk_ok(lean_box_uint32(0));
  struct sockaddr_in bound;
  socklen_t len = sizeof(bound);
  if (uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&bound, &len) != 0)
    return lean_io_result_mk_ok(lean_box_uint32(port));
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(bound.sin_port)));
}

/* **Bind an explicit address.** `family` is 4 or 6, and `addr` holds that many address bytes in network order.
   `clear_ipv6_only` applies to IPv6 only: 0 passes `UV_TCP_IPV6ONLY`, 1 passes no flag so the socket accepts
   IPv4-mapped peers. Returns the address the bound handle reports, in `pack_sockaddr`'s encoding, or the empty
   array when the bind or listen failed, the bound address cannot be read, or the context already has a
   listener. */
LEAN_EXPORT lean_object *np_uv_ctx_start_addr(uint64_t handle, uint32_t family, lean_object *addr,
                                              uint32_t port, uint32_t clear_ipv6_only) {
  loop_ctx *ctx = ctx_of(handle);
  struct sockaddr_storage ss;
  memset(&ss, 0, sizeof(ss));
  int flags = 0;
  if (family == 4) {
    if (lean_sarray_size(addr) < 4) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
    struct sockaddr_in *a = (struct sockaddr_in *)&ss;
    a->sin_family = AF_INET;
    a->sin_port = htons((uint16_t)port);
    memcpy(&a->sin_addr, lean_sarray_cptr(addr), 4);
  } else if (family == 6) {
    if (lean_sarray_size(addr) < 16) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
    struct sockaddr_in6 *a = (struct sockaddr_in6 *)&ss;
    a->sin6_family = AF_INET6;
    a->sin6_port = htons((uint16_t)port);
    memcpy(&a->sin6_addr, lean_sarray_cptr(addr), 16);
    flags = clear_ipv6_only ? 0 : UV_TCP_IPV6ONLY;
  } else {
    return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  }
  if (!start_listener(ctx, (const struct sockaddr *)&ss, flags))
    return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  struct sockaddr_storage bound;
  socklen_t len = sizeof(bound);
  int status = uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&bound, &len);
  if (status != 0) {
    /* The handle is listening but its endpoint cannot be read, so the requested address is not what the OS
       bound: report the failure rather than a fabricated sockName. Discarding the listener keeps the context
       reusable, because the caller cannot name or retire a handle it was never told about. */
    fprintf(stderr, "netuv: uv_tcp_getsockname failed after binding: %s\n", uv_strerror(status));
    discard_server(ctx);
    ctx->listening = 0;
    ctx->listener_mode = 0;
    return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  }
  return lean_io_result_mk_ok(pack_sockaddr((const struct sockaddr *)&bound));
}

/* Close a listening handle whose bind/listen attempt failed or whose bound address cannot be read, without
   touching the rest of the loop. A failed group bind must leave the context usable: the multi-loop caller
   rolls the failure back and its sibling loops may still need their own contexts. `uv_run` with a zero
   timeout runs the close callback so the handle's memory is reusable; the caller is the loop's owner, so no
   other thread is driving it. */
static void discard_server(loop_ctx *ctx) {
  if (!uv_is_closing((uv_handle_t *)&ctx->server))
    uv_close((uv_handle_t *)&ctx->server, NULL);
  int active = 1;
  for (int i = 0; i < 8 && active != 0; i++)
    active = uv_run(ctx->loop, UV_RUN_NOWAIT);
}

/* **Bind one loop's listener for a group**, optionally only as the single-acceptor fallback's single bind.

   The group route is the only caller of this export; ordinary `np_uv_ctx_start` keeps an exclusive
   bind. `force_handoff` skips the reuseport attempt so a caller can exercise the fallback path on a
   platform that supports reuseport. The fallback binds the socket here but installs no listening
   callback: `np_uv_ctx_arm_accept` does that after every target context registered, so the single
   acceptor never sees a client before its dispatch set exists.

   The platform matrix is libuv's documented one: Linux 3.9+, FreeBSD 12.0+, DragonFlyBSD 3.6+,
   Solaris 11.4 and AIX 7.2.5+ load-balance TCP SO_REUSEPORT, while Darwin, OpenBSD, NetBSD and Windows
   do not. That matrix is libuv's, not LeanIn's: the flake builds only Linux, and Windows is unsupported
   (scidonia/leanin#60). The fallback route below is not a Windows path either -- it duplicates a POSIX
   descriptor with `dup` and adopts it with `uv_tcp_open`. The descriptor is created here so the option is
   set explicitly before `bind(2)`.

   The server statically links the Lean toolchain's libuv 1.48.0, whose `uv_tcp_bind` masks the
   flags argument down to `UV_TCP_IPV6ONLY`, so `UV_TCP_REUSEPORT` is silently ignored there even
   though the devshell's 1.52.1 header declares it. This route therefore sets `SO_REUSEPORT`
   explicitly on the descriptor before handing it to `uv_tcp_open`; a plain libuv bind is the
   fallback in all other cases. Revisit this mechanism if the linked libuv changes. */
#if defined(__linux__) || defined(__DragonFly__) || defined(__sun) || defined(_AIX) || \
    (defined(__FreeBSD__) && __FreeBSD_version >= 1200000)
#define NP_CAN_TRY_REUSEPORT 1
#else
#define NP_CAN_TRY_REUSEPORT 0
#endif

/* Try an independent SO_REUSEPORT listener on `ctx`. Returns 1 when the loop now owns a listening
   handle, 0 when no libuv handle was initialized (platform/kernel refusal before `uv_tcp_init`), and
   -1 when a handle was initialized and then discarded. Only 0 is followed by a plain bind in the
   same call; a -1 reply makes the caller return without touching `ctx->server` again, because
   `uv_close` has already been issued on it. The discard drains the loop, so the close callback has
   run before this returns and a later call may initialize `ctx->server` again. */
static int start_reuseport(loop_ctx *ctx, uint32_t port) {
#if !NP_CAN_TRY_REUSEPORT
  (void)ctx; (void)port;
  return 0;
#else
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 0;
  int on = 1;
  if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on)) != 0) {
    close(fd);
    return 0;
  }
  if (setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, sizeof(on)) != 0) {
    close(fd);
    return 0;
  }
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", (int)port, &addr);
  if (bind(fd, (const struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    return 0;
  }
  if (listen(fd, 511) != 0) {
    close(fd);
    return 0;
  }
  uv_tcp_init(ctx->loop, &ctx->server);
  ctx->server.data = ctx;
  if (uv_tcp_open(&ctx->server, (uv_os_sock_t)fd) != 0) {
    close(fd);
    discard_server(ctx);
    return -1;
  }
  if (uv_listen((uv_stream_t *)&ctx->server, 511, on_conn) != 0) {
    discard_server(ctx);
    return -1;
  }
  ctx->listening = 1;
  ctx->listener_mode = 1;
  return 1;
#endif
}

LEAN_EXPORT lean_object *np_uv_ctx_start_group(uint64_t handle, uint32_t port, uint32_t force_handoff) {
  loop_ctx *ctx = ctx_of(handle);
  if (ctx->listening) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ensure_loop(ctx)) return lean_io_result_mk_ok(lean_box_uint32(0));
  int reuse = force_handoff ? 0 : start_reuseport(ctx, port);
  if (reuse == 1) {
    struct sockaddr_in bound_addr;
    int len = sizeof(bound_addr);
    uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&bound_addr, &len);
    return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(bound_addr.sin_port)));
  }
  if (reuse < 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_tcp_init(ctx->loop, &ctx->server);
  ctx->server.data = ctx;
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", (int)port, &addr);
  int bound = uv_tcp_bind(&ctx->server, (const struct sockaddr *)&addr, 0);
  if (bound != 0) {
    discard_server(ctx);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  /* The listening callback is installed by `np_uv_ctx_arm_accept` after every target has registered, so no
     accepted socket can arrive before the dispatch set exists. `listening` is set here so the handle is
     closed by the ordinary listener-stop path whether or not the group ever arms it. */
  ctx->listening = 1;
  ctx->listener_mode = 2;
  ctx->accept_dispatch = 1;
  int len = sizeof(addr);
  uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&addr, &len);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(addr.sin_port)));
}

/* **The listener-route reading** for a bound context: 0 none, 1 SO_REUSEPORT, 2 the fallback acceptor. */
LEAN_EXPORT lean_object *np_uv_ctx_listener_mode(uint64_t handle) {
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ctx_of(handle)->listener_mode));
}

/* **Register a target for the fallback acceptor.** Each accepted socket's descriptor is queued to one of
   these contexts round-robin. Registration happens before `np_uv_ctx_arm_accept`, so the set is immutable
   while the listening callback runs. Returns 1 on registration, 0 when the acceptor is already armed, its
   loop is gone, or the set is full. */
LEAN_EXPORT lean_object *np_uv_ctx_add_accept_target(uint64_t acceptor, uint64_t target) {
  loop_ctx *a = ctx_of(acceptor);
  loop_ctx *t = ctx_of(target);
  ensure_ctx_locks(a);
  if (!a->mutex_up || a->loop == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
  /* The caller registers on the target's own owner thread, so its loop may be created here: a descriptor
     queued after the acceptor is armed needs that loop to apply it. */
  if (!ensure_loop(t)) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&a->sub_lock);
  int ok = !a->accept_armed && a->accept_target_count < MAX_ACCEPT_TARGETS;
  if (ok) a->accept_targets[a->accept_target_count++] = t;
  uv_mutex_unlock(&a->sub_lock);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

/* **Install the fallback acceptor's listening callback.** The bound socket exists from
   `np_uv_ctx_start_group`; this call is made on the acceptor's owner thread after every target registered.
   Returns 1 armed, 0 refused (not a dispatch listener, no targets, already armed, or `uv_listen` failed). */
LEAN_EXPORT lean_object *np_uv_ctx_arm_accept(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up || ctx->loop == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&ctx->sub_lock);
  int ok = ctx->accept_dispatch && !ctx->accept_armed && !ctx->accepts_stopped && ctx->listening &&
           ctx->accept_target_count > 0;
  if (ok) ctx->accept_armed = 1;
  uv_mutex_unlock(&ctx->sub_lock);
  if (!ok) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (uv_listen((uv_stream_t *)&ctx->server, 511, on_conn) != 0) {
    uv_mutex_lock(&ctx->sub_lock);
    ctx->accept_armed = 0;
    uv_mutex_unlock(&ctx->sub_lock);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* **Stop a target from adopting queued descriptors.** A descriptor already queued is closed when its owner
   applies it, and no further one is turned into a connection. Returns 1 whether or not the loop remains. */
LEAN_EXPORT lean_object *np_uv_ctx_stop_accepts(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&ctx->sub_lock);
  ctx->accepts_stopped = 1;
  int wake = ctx->loop != NULL && !ctx->stopping && ctx->async_up;
  uv_mutex_unlock(&ctx->sub_lock);
  if (wake) uv_async_send(&ctx->async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* **Queue the close of this loop's listening handle.** The close is applied by the loop's owner in
   `apply_submits`, because a libuv handle may be touched only by that thread. A reuseport sibling is an
   independent socket and a fallback target holds no listening handle, so this retires only the caller's
   own accept side. Returns 1 when the request was queued and 0 when the loop is gone. */
LEAN_EXPORT lean_object *np_uv_ctx_stop_listener(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  if (ctx->loop == NULL || !ctx->mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  return lean_io_result_mk_ok(lean_box_uint32(
    (uint32_t)push_submit(ctx, SUB_LISTENER_STOP, 0, NULL, 0, 0)));
}

/* One loop iteration with a park timeout, in milliseconds: the wheel timer is armed to fire after `timeout_ms`
   so the loop wakes for a deadline exactly as it wakes for a socket or a submission, and the Lean side fires the
   due timers itself when this returns. A `timeout_ms` of 0 arms no timer -- the loop parks only on I/O and
   submissions, which is the listener's shape. The loop is created on demand (`ensure_loop`) so a timer-only
   program has one without binding a listener. */
LEAN_EXPORT lean_object *np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms) {
  loop_ctx *ctx = ctx_of(handle);
  if (!ensure_loop(ctx)) return lean_io_result_mk_ok(lean_box_uint32(0));
  ctx->cnt[CNT_ITER]++;
  report_counts(ctx);
  apply_submits(ctx);
  drain_resolve_cancels(ctx);
  if (stopping_requested(ctx)) {
    /* The stopped loop is closed and drained here, never by the thread that asked for the stop: the close
       callbacks would otherwise be run by a `uv_run` racing this one on the same loop. Everything is already
       closed, so the poll is given a zero timeout -- what is left to do is run those callbacks, and a poll with
       nothing to wait for must not be allowed to wait. A drained stop reports 2, not 0: 0 is "nothing armed"
       (a timer-only loop may simply be idle and must decide by its wheel), while 2 tells the loop thread the
       loop is gone for good so it exits rather than letting `ensure_loop` build a fresh one for a leftover
       timer. */
    close_all(ctx);
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(ctx->loop, UV_RUN_NOWAIT);
    /* 2 means "the loop is gone for good"; report it only once the close actually succeeded. A refused close
       leaves the loop and the stop request live, so report an active iteration and let a later call retry. */
    if (active == 0) return lean_io_result_mk_ok(lean_box_uint32(destroy_loop(ctx) ? 2 : 1));
    return lean_io_result_mk_ok(lean_box_uint32(1));
  }
  /* Non-blocking iterations while submissions are queued: a submission landing during one is found by the next
     `apply_submits` in this same call, which is what makes skipping its wake safe. The blocking poll below runs
     with the flag clear, because a submission arriving while the loop is parked there must wake it. */
  for (;;) {
    int queued;
    uv_mutex_lock(&ctx->sub_lock);
    queued = ctx->sub_head < ctx->sub_n;
    uv_mutex_unlock(&ctx->sub_lock);
    if (!queued) break;
    ctx->loop_running = 1;
    uv_run(ctx->loop, UV_RUN_NOWAIT);
    ctx->loop_running = 0;
    apply_submits(ctx);
    drain_resolve_cancels(ctx);
  }
  if (timeout_ms > 0) uv_timer_start(&ctx->wheel_timer, on_wheel_timer, timeout_ms, 0);
  int active = uv_run(ctx->loop, UV_RUN_ONCE);
  if (timeout_ms > 0) uv_timer_stop(&ctx->wheel_timer);
  return lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0));
}

/* Non-blocking drain and poll: apply the queued submissions, run non-blocking iterations until they are all
   applied, then one UV_RUN_NOWAIT poll. Never parks -- the driver calls this when it has just produced work
   itself (a fired timer's continuation is now in the executor's inject) and must harvest socket events without
   sleeping, because the executor's queue is the thing it has to get back to, not the kernel's. */
LEAN_EXPORT lean_object *np_uv_ctx_run_nowait(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  if (!ensure_loop(ctx)) return lean_io_result_mk_ok(lean_box_uint32(0));
  apply_submits(ctx);
  drain_resolve_cancels(ctx);
  if (stopping_requested(ctx)) {
    close_all(ctx);
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(ctx->loop, UV_RUN_NOWAIT);
    /* 2 means "the loop is gone for good"; report it only once the close actually succeeded. A refused close
       leaves the loop and the stop request live, so report an active iteration and let a later call retry. */
    if (active == 0) return lean_io_result_mk_ok(lean_box_uint32(destroy_loop(ctx) ? 2 : 1));
    return lean_io_result_mk_ok(lean_box_uint32(1));
  }
  for (;;) {
    int queued;
    uv_mutex_lock(&ctx->sub_lock);
    queued = ctx->sub_head < ctx->sub_n;
    uv_mutex_unlock(&ctx->sub_lock);
    if (!queued) break;
    ctx->loop_running = 1;
    uv_run(ctx->loop, UV_RUN_NOWAIT);
    ctx->loop_running = 0;
    apply_submits(ctx);
    drain_resolve_cancels(ctx);
  }
  int active = uv_run(ctx->loop, UV_RUN_NOWAIT);
  return lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0));
}

/* End the poll the loop is parked in so it re-reads the wheel, and so a cross-thread push — a stock-task
   completion, a `Handle.spawn`, an off-carrier resolution — reaches a driver that has no other reason to wake.
   The wake is sent whenever the loop and its wake handle are live, under the lifecycle lock; it does not depend
   on a parked flag, so a wake raised between the loop's timeout selection and its poll cannot be lost. The async
   send is level-triggered and coalesced, so an extra wake costs nothing of consequence. */
LEAN_EXPORT lean_object *np_uv_ctx_wheel_wake(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  /* The loop, stop and readiness checks, and the send, share the lifecycle lock with stop/close/teardown, so a
     wake neither targets a torn-down loop nor races the async handle's close. */
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    if (ctx->loop != NULL && !ctx->stopping && ctx->async_up) uv_async_send(&ctx->async);
    uv_mutex_unlock(&ctx->sub_lock);
  }
  return lean_io_result_mk_ok(lean_box(0));
}

/* Watch a signal, as a submission the loop applies on its own thread (the only place a libuv handle may be
   touched): `uv_signal_start` for `signum`, recorded by `on_signal` and delivered by the loop exactly as a
   socket or timer event. `repeating` 0 for one-shot, 1 to stay armed. The signal ends the loop's park itself. */
LEAN_EXPORT lean_object *np_uv_ctx_signal_watch(uint64_t handle, uint32_t signum, uint32_t repeating) {
  loop_ctx *ctx = ctx_of(handle);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_SIGNAL, 0, NULL, repeating, signum)));
}

LEAN_EXPORT lean_object *np_uv_ctx_events(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  if (ctx->ev_dropped && ctx->ev_n == 0) { push_ev(ctx, EV_OVERFLOW, 0, 0); ctx->ev_dropped = 0; }
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box((size_t)(3 * ctx->ev_n)));
  for (int i = 0; i < ctx->ev_n; i++) {
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][0]));
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][1]));
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][2]));
  }
  ctx->cnt[CNT_EVENTS] += (uint64_t)ctx->ev_n;
  ctx->ev_n = 0;
  return lean_io_result_mk_ok(arr);
}

LEAN_EXPORT lean_object *np_uv_ctx_take(uint64_t handle, uint32_t idx, uint64_t count) {
  loop_ctx *ctx = ctx_of(handle);
  conn_t *c = (idx < MAX_CONN) ? &ctx->conns[idx] : NULL;
  size_t n = (c != NULL && c->used) ? c->len : 0;
  if (count < n) n = (size_t)count;
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (n > 0) memcpy(lean_sarray_cptr(arr), c->buf, n);
  if (c != NULL) {
    /* The completion names one read's bytes; anything after them was read with no consumer waiting and stays
       queued for the next submission. */
    if (n > 0 && n < c->len) memmove(c->buf, c->buf + n, c->len - n);
    c->len -= n;
    c->want = 0;
    if (c->used && !c->reading && !c->eof && !c->rerr) {
      if (uv_read_start((uv_stream_t *)&c->handle, alloc_cb, on_read) == 0) c->reading = 1;
    }
  }
  return lean_io_result_mk_ok(arr);
}

LEAN_EXPORT lean_object *np_uv_ctx_read(uint64_t handle, uint32_t idx, uint64_t size) {
  loop_ctx *ctx = ctx_of(handle);
  /* The cap one read may return, as the caller asked for it: the read is held to `size` bytes at the alloc site,
     which is where holding it costs nothing. A cap of zero or beyond the shim's own limit becomes the limit. */
  size_t want = (size_t)size;
  if (want == 0 || want > MAX_READ) want = MAX_READ;
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_READ, idx, NULL, 0, want)));
}

LEAN_EXPORT lean_object *np_uv_ctx_write(uint64_t handle, uint32_t idx, lean_object *bytes) {
  loop_ctx *ctx = ctx_of(handle);
  size_t n = lean_sarray_size(bytes);
  char *p = NULL;
  if (n > 0) {
    p = malloc(n);
    if (p == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
    memcpy(p, lean_sarray_cptr(bytes), n);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_WRITE, idx, p, n, 0)));
}

/* One write carrying every buffer of `chunks`, in order. The buffers are copied into one block, so the request
   owns one segment and the caller's array can go away immediately. */
LEAN_EXPORT lean_object *np_uv_ctx_writev(uint64_t handle, uint32_t idx, lean_object *chunks) {
  loop_ctx *ctx = ctx_of(handle);
  size_t total = 0;
  size_t k = lean_array_size(chunks);
  conn_t *c = (idx < MAX_CONN) ? &ctx->conns[idx] : NULL;
  /* A write the loop thread submits itself, with nothing queued and none in flight, goes straight out: the
     completion is pushed in this same iteration, so the driver does not park on it and the queue/wake is not
     touched. Partial writes and EAGAIN fall back to the ordinary submission, preserving order. */
  if (c != NULL && c->used && ctx->loop_running && ctx->sub_n == 0 && c->writes == 0 && k > 0 && k <= 8) {
    uv_buf_t bufs[8];
    size_t sum = 0;
    for (size_t i = 0; i < k; i++) {
      lean_object *ch = lean_array_get_core(chunks, i);
      bufs[i].base = lean_sarray_cptr(ch);
      bufs[i].len = lean_sarray_size(ch);
      sum += bufs[i].len;
    }
    if (sum == 0) { push_ev(ctx, EV_WRITE, public_id(ctx, idx), 0); return lean_io_result_mk_ok(lean_box_uint32(1)); }
    int r = uv_try_write((uv_stream_t *)&c->handle, bufs, (unsigned)k);
    if (r == (int)sum) { push_ev(ctx, EV_WRITE, public_id(ctx, idx), 0); return lean_io_result_mk_ok(lean_box_uint32(1)); }
    if (r >= 0) {
      size_t rem = sum - (size_t)r, off = (size_t)r, done = 0;
      char *q = malloc(rem);
      if (q == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
      for (size_t i = 0; i < k && done < rem; i++) {
        size_t len = bufs[i].len;
        if (off >= len) { off -= len; continue; }
        size_t take = len - off;
        if (take > rem - done) take = rem - done;
        memcpy(q + done, (const char *)bufs[i].base + off, take);
        done += take; off = 0;
      }
      c->writes++;
      return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_WRITE, idx, q, rem, 0)));
    }
    if (r != UV_EAGAIN) { push_ev(ctx, EV_WRITE, public_id(ctx, idx), (uint64_t)(int64_t)r); return lean_io_result_mk_ok(lean_box_uint32(1)); }
  }
  for (size_t i = 0; i < k; i++) total += lean_sarray_size(lean_array_get_core(chunks, i));
  char *p = NULL;
  if (total > 0) {
    p = malloc(total);
    if (p == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
    size_t off = 0;
    for (size_t i = 0; i < k; i++) {
      lean_object *b = lean_array_get_core(chunks, i);
      size_t n = lean_sarray_size(b);
      if (n > 0) { memcpy(p + off, lean_sarray_cptr(b), n); off += n; }
    }
  }
  if (ctx->loop == NULL || !ctx->mutex_up) { free(p); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&ctx->sub_lock); free(p);
                               return lean_io_result_mk_ok(lean_box_uint32(0)); }
  ctx->sub[ctx->sub_n].kind = SUB_WRITEV; ctx->sub[ctx->sub_n].conn = idx;
  ctx->sub[ctx->sub_n].p = NULL; ctx->sub[ctx->sub_n].buf = p; ctx->sub[ctx->sub_n].n = total;
  ctx->sub[ctx->sub_n].want = 0; ctx->sub[ctx->sub_n].fd = -1; ctx->sub_n++;
  uv_mutex_unlock(&ctx->sub_lock);
  if (!ctx->stopping && ctx->async_up && !ctx->loop_running) uv_async_send(&ctx->async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *np_uv_ctx_shutdown(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = ctx_of(handle);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_SHUTDOWN, idx, NULL, 0, 0)));
}

LEAN_EXPORT lean_object *np_uv_ctx_close(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = ctx_of(handle);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_CLOSE, idx, NULL, 0, 0)));
}

LEAN_EXPORT lean_object *np_uv_ctx_stop(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  /* The stop flag is published under the same lock a resolve submission checks it under, so once a stop is
     requested no further resolve can be queued for a loop that is about to be torn down. The wake is sent
     under the lock too, serialized with the async handle's close. */
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    if (ctx->loop != NULL) {
      ctx->stopping = 1;
      if (ctx->async_up) uv_async_send(&ctx->async);   /* end the poll the loop thread is parked in */
    }
    uv_mutex_unlock(&ctx->sub_lock);
  }
  return lean_io_result_mk_ok(lean_box(0));
}

/* The peer's address, for the request's RemoteAddr. Family 4 returns its four octets packed in the low 32 bits
 * (network order) so Lean builds the SocketAddress without parsing; family 6 returns the sixteen address bytes.
 * The port is read separately, and a refused lookup is family 0 and port 0, which Lean reports as unavailable.
 * An IPv4 client accepted on a dual-stack socket is AF_INET6 here with its v4-mapped address, not normalized. */
static int peer_addr(loop_ctx *ctx, uint32_t idx, struct sockaddr_storage *ss, socklen_t *len) {
  if (idx >= MAX_CONN || !ctx->conns[idx].used) return 0;
  *len = sizeof(*ss);
  return uv_tcp_getpeername(&ctx->conns[idx].handle, (struct sockaddr *)ss, len) == 0;
}

/* The peer's address family as 4 or 6, or 0 when the lookup is refused or the family is neither. */
LEAN_EXPORT lean_object *np_uv_ctx_peer_family(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = ctx_of(handle);
  struct sockaddr_storage ss; socklen_t len;
  if (!peer_addr(ctx, idx, &ss, &len)) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (ss.ss_family == AF_INET) return lean_io_result_mk_ok(lean_box_uint32(4));
  if (ss.ss_family == AF_INET6) return lean_io_result_mk_ok(lean_box_uint32(6));
  return lean_io_result_mk_ok(lean_box_uint32(0));
}

LEAN_EXPORT lean_object *np_uv_ctx_peer_ipv4(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = ctx_of(handle);
  struct sockaddr_storage ss; socklen_t len;
  if (!peer_addr(ctx, idx, &ss, &len) || ss.ss_family != AF_INET)
    return lean_io_result_mk_ok(lean_box(0));
  uint32_t ip = ntohl(((struct sockaddr_in *)&ss)->sin_addr.s_addr);
  return lean_io_result_mk_ok(lean_box_uint32(ip));
}

/* The peer's sixteen IPv6 address bytes, or the empty array when the peer is not AF_INET6. */
LEAN_EXPORT lean_object *np_uv_ctx_peer_ipv6(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = ctx_of(handle);
  struct sockaddr_storage ss; socklen_t len;
  if (!peer_addr(ctx, idx, &ss, &len) || ss.ss_family != AF_INET6)
    return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  lean_object *arr = lean_alloc_sarray(1, 16, 16);
  memcpy(lean_sarray_cptr(arr), &((struct sockaddr_in6 *)&ss)->sin6_addr, 16);
  return lean_io_result_mk_ok(arr);
}

LEAN_EXPORT lean_object *np_uv_ctx_peer_port(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = ctx_of(handle);
  struct sockaddr_storage ss; socklen_t len;
  if (!peer_addr(ctx, idx, &ss, &len)) return lean_io_result_mk_ok(lean_box(0));
  if (ss.ss_family == AF_INET)
    return lean_io_result_mk_ok(lean_box_uint32(ntohs(((struct sockaddr_in *)&ss)->sin_port)));
  if (ss.ss_family == AF_INET6)
    return lean_io_result_mk_ok(lean_box_uint32(ntohs(((struct sockaddr_in6 *)&ss)->sin6_port)));
  return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_object *np_uv_err_name(uint32_t code) {
  return lean_io_result_mk_ok(lean_mk_string(uv_err_name(-(int)code)));
}

/* The resolution counters, for a control or a contract to read: `np_uv_resolve_started` is monotone and counts
   every `uv_getaddrinfo` invocation (immediate errors included), `np_uv_resolve_live` counts requests libuv
   still holds, and `np_uv_resolve_late` counts callbacks that ran after a cancellation was requested. */
LEAN_EXPORT lean_object *np_uv_ctx_resolve_started(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  uint64_t started, live, late;
  res_counts_read(ctx, &started, &live, &late);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)started));
}

LEAN_EXPORT lean_object *np_uv_ctx_resolve_live(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  uint64_t started, live, late;
  res_counts_read(ctx, &started, &live, &late);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)live));
}

LEAN_EXPORT lean_object *np_uv_ctx_resolve_late(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  uint64_t started, live, late;
  res_counts_read(ctx, &started, &live, &late);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)late));
}

/* **The legacy single-loop exports.** Each one drives the default context with exactly the signature and
   meaning it had before contexts existed, so `Runtime.Io` and every existing contract keep the same binding.
   A caller that wants a context of its own uses the `np_uv_ctx_*` export beside it. */

LEAN_EXPORT lean_object *np_raw_register(uint32_t idx, uint32_t op, lean_object *k) {
  return np_ctx_raw_register(0, idx, op, k);
}
LEAN_EXPORT lean_object *np_raw_count(void) { return np_ctx_raw_count(0); }
LEAN_EXPORT lean_object *np_raw_take(uint32_t idx, uint32_t op) { return np_ctx_raw_take(0, idx, op); }
LEAN_EXPORT lean_object *np_raw_live(void) { return np_ctx_raw_live(0); }

LEAN_EXPORT lean_object *np_uv_connect(uint32_t addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  return np_uv_ctx_connect(0, addr, port, token, timeout_ms);
}
LEAN_EXPORT lean_object *np_uv_connect6(lean_object *addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  return np_uv_ctx_connect6(0, addr, port, token, timeout_ms);
}
LEAN_EXPORT lean_object *np_uv_resolve(lean_object *host, uint32_t token) {
  return np_uv_ctx_resolve(0, host, token);
}
LEAN_EXPORT lean_object *np_uv_resolve_cancel(uint32_t token) {
  return np_uv_ctx_resolve_cancel(0, token);
}
LEAN_EXPORT lean_object *np_uv_resolved(uint32_t token) { return np_uv_ctx_resolved(0, token); }
LEAN_EXPORT lean_object *np_uv_start(uint32_t port) { return np_uv_ctx_start(0, port); }
LEAN_EXPORT lean_object *np_uv_run_once_timeout(uint32_t timeout_ms) {
  return np_uv_ctx_run_once_timeout(0, timeout_ms);
}
LEAN_EXPORT lean_object *np_uv_run_nowait(void) { return np_uv_ctx_run_nowait(0); }
LEAN_EXPORT lean_object *np_uv_wheel_wake(void) { return np_uv_ctx_wheel_wake(0); }
LEAN_EXPORT lean_object *np_uv_signal_watch(uint32_t signum, uint32_t repeating) {
  return np_uv_ctx_signal_watch(0, signum, repeating);
}
LEAN_EXPORT lean_object *np_uv_events(void) { return np_uv_ctx_events(0); }
LEAN_EXPORT lean_object *np_uv_take(uint32_t idx, uint64_t count) {
  return np_uv_ctx_take(0, idx, count);
}
LEAN_EXPORT lean_object *np_uv_read(uint32_t idx, uint64_t size) {
  return np_uv_ctx_read(0, idx, size);
}
LEAN_EXPORT lean_object *np_uv_write(uint32_t idx, lean_object *bytes) {
  return np_uv_ctx_write(0, idx, bytes);
}
LEAN_EXPORT lean_object *np_uv_writev(uint32_t idx, lean_object *chunks) {
  return np_uv_ctx_writev(0, idx, chunks);
}
LEAN_EXPORT lean_object *np_uv_shutdown(uint32_t idx) { return np_uv_ctx_shutdown(0, idx); }
LEAN_EXPORT lean_object *np_uv_close(uint32_t idx) { return np_uv_ctx_close(0, idx); }
LEAN_EXPORT lean_object *np_uv_stop(void) { return np_uv_ctx_stop(0); }
LEAN_EXPORT lean_object *np_uv_peer_family(uint32_t idx) { return np_uv_ctx_peer_family(0, idx); }
LEAN_EXPORT lean_object *np_uv_peer_ipv4(uint32_t idx) { return np_uv_ctx_peer_ipv4(0, idx); }
LEAN_EXPORT lean_object *np_uv_peer_ipv6(uint32_t idx) { return np_uv_ctx_peer_ipv6(0, idx); }
LEAN_EXPORT lean_object *np_uv_peer_port(uint32_t idx) { return np_uv_ctx_peer_port(0, idx); }
LEAN_EXPORT lean_object *np_uv_resolve_started(void) { return np_uv_ctx_resolve_started(0); }
LEAN_EXPORT lean_object *np_uv_resolve_live(void) { return np_uv_ctx_resolve_live(0); }
LEAN_EXPORT lean_object *np_uv_resolve_late(void) { return np_uv_ctx_resolve_late(0); }

/* **A context of its own.** `np_uv_ctx_new` returns an opaque handle (never 0, which names the default context)
   and `np_uv_ctx_free` releases exactly that context: its handles, requests, event buffer, raw registrations
   and locks. The caller drives the context's loop with `np_uv_ctx_run_*` on one thread, as the default context
   has always been driven. Teardown runs the context's own close callbacks before `uv_loop_close`, and refuses
   (0) rather than discarding a loop that close still owns, so a partial teardown can be retried. */
LEAN_EXPORT lean_object *np_uv_ctx_new(void) {
  loop_ctx *ctx = malloc(sizeof(loop_ctx));
  if (ctx == NULL) return lean_io_result_mk_ok(lean_box_uint64(0));
  memset(ctx, 0, sizeof(loop_ctx));
  ctx->ops_report = -1;
  init_ctx_locks(ctx);
  if (!ctx->mutex_up || !ctx->raw_up || !ctx->res_lock_up || !ctx->resint_up) {
    if (ctx->mutex_up) uv_mutex_destroy(&ctx->sub_lock);
    if (ctx->raw_up) uv_mutex_destroy(&ctx->raw_lock);
    if (ctx->res_lock_up) uv_mutex_destroy(&ctx->res_lock);
    if (ctx->resint_up) uv_mutex_destroy(&ctx->resint_lock);
    free(ctx);
    return lean_io_result_mk_ok(lean_box_uint64(0));
  }
  return lean_io_result_mk_ok(lean_box_uint64((uint64_t)(uintptr_t)ctx));
}

LEAN_EXPORT lean_object *np_uv_ctx_free(uint64_t handle) {
  loop_ctx *ctx = ctx_of(handle);
  if (ctx == &g_default_ctx) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (ctx->loop != NULL) {
    ensure_ctx_locks(ctx);
    if (ctx->mutex_up) {
      uv_mutex_lock(&ctx->sub_lock);
      ctx->stopping = 1;
      if (ctx->async_up) uv_async_send(&ctx->async);
      uv_mutex_unlock(&ctx->sub_lock);
    }
    close_all(ctx);
    int active = 1;
    for (int i = 0; i < 64 && active != 0; i++) active = uv_run(ctx->loop, UV_RUN_NOWAIT);
    if (active != 0) return lean_io_result_mk_ok(lean_box_uint32(0));
    if (!destroy_loop(ctx)) return lean_io_result_mk_ok(lean_box_uint32(0));
  } else {
    raw_drain(ctx);
    drain_submissions(ctx);
  }
  free(ctx->ev);
  ctx->ev = NULL; ctx->ev_n = 0; ctx->ev_cap = 0;
  if (ctx->mutex_up) uv_mutex_destroy(&ctx->sub_lock);
  if (ctx->raw_up) uv_mutex_destroy(&ctx->raw_lock);
  if (ctx->res_lock_up) uv_mutex_destroy(&ctx->res_lock);
  if (ctx->resint_up) uv_mutex_destroy(&ctx->resint_lock);
  free(ctx);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}
