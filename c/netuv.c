/* The portable I/O path: our own libuv loop, driven from Lean, with no callback entering Lean.
 *
 * Portability is the reason this exists rather than the epoll shim beside it: libuv is epoll on Linux, kqueue on
 * the BSDs and macOS, and IOCP on Windows, while epoll is Linux alone.
 *
 * Shape. The loop belongs to us and runs on a *Lean* thread, one iteration at a time, driven by
 * `np_uv_run_once`. So every libuv callback below fires on a thread Lean already knows about, and crossing back
 * into Lean would be legal -- but none of them do. Each callback only records an event (and, for reads, leaves
 * the bytes in the connection's own buffer), and Lean drains that queue with `np_uv_events` and `np_uv_take`.
 * The file therefore never calls `lean_apply_*`, and never runs Lean code from a thread Lean did not create.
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
 * loop thread only**: a submission appends a record to the queue under `g_sub_lock` and wakes the loop with
 * `uv_async_send`, and the loop thread applies the queue at the top of `np_uv_run_once`, before `uv_run`.
 * Submissions are applied in arrival order, which is what keeps the bytes of two writes on one connection in the
 * order the caller made them.
 *
 * One read per submission. `on_read` stops reading as soon as it has something to report, so bytes are only ever
 * read where Lean asked for them, and the read callback hands back exactly one read's worth. The read path
 * copies nothing: `alloc_cb` hands libuv the tail of the connection's own buffer, so the kernel reads straight
 * into it and `on_read` only advances a length. `np_uv_take` is called from the loop thread alone, so the bytes
 * a completion names are still that connection's bytes when they are copied into Lean.
 *
 * Slot reuse, and the order that makes it safe. A connection's index is its slot in `g_conns`, and a slot is
 * marked free only in `on_close`, after its handle is closed. libuv delivers a pending read callback (with
 * UV_ECANCELED) *before* the close callback of the same handle, and both happen inside one loop iteration, so
 * every event naming a slot is drained by Lean before that slot can be handed out again.
 *
 * What this shim does not do: it installs no signal handler. A process has one disposition per signal, and
 * Lean's own event loop -- the one behind `Std.Async.Signal`, in a *different* copy of libuv -- installs its own
 * handlers for SIGINT and SIGTERM. A handler here would replace that one (the later `sigaction` wins) or be
 * replaced by it, and `Runtime.awaitSignal` would stop seeing the signal it waits for. `np_uv_stop` is how this
 * loop is stopped, called by Lean; a process-level signal keeps its default disposition.
 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <uv.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <stdint.h>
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

#define SUB_READ 1
#define MAX_BUF (256 * 1024)
#define SUB_WRITE 2
#define SUB_SHUTDOWN 3
#define SUB_CLOSE 4
#define SUB_WRITEV 5
#define SUB_SIGNAL 6
#define SUB_CONNECT 7
#define SUB_RESOLVE 8

/* The in-flight resolution table's bound. Defined here because the cancellation state below is sized from it;
   the table itself lives next to the callback. */
#define MAX_RESOLVE_REQ 32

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

static uv_loop_t *g_loop = NULL;
static uv_tcp_t g_server;
static uv_async_t g_async;
static uv_timer_t g_wheel_timer;
static int g_wheel_timer_up = 0;
static uv_signal_t g_signal;
static int g_signal_up = 0;
static conn_t g_conns[MAX_CONN];
/* A generation is advanced for every slot allocation. The public id uses 20 generation bits and 12 slot bits,
   so a queued event from a previous occupant can never name a new occupant of the same slot. */
static uint32_t g_conn_gen = 1;
#define CONN_IDX_MASK 0xFFFu
static uint32_t public_id(uint32_t idx) { return idx < MAX_CONN ? g_conns[idx].id : 0; }
/* The event queue grows: it holds the events of one loop iteration, and an iteration's worth of events is set by
   how many connections are ready at once, not by anything the shim can bound in advance. A fixed ring would have
   to drop events when it filled, and a dropped event is a completion a parked operation never receives. */
/* The raw completion registry: one owned Lean closure per (connection, op), held here rather than in a Lean
   reference. Storing it in a Lean ref (global or reached through one) marks the closure and everything it
   captures multi-threaded, which disables exclusive updates; a C pointer is invisible to that classification and
   the shim still never calls Lean. The lock is required for the same reason the Lean registry had one. */
#define MAX_RAW (4 * MAX_CONN)
static lean_object *g_raw[MAX_RAW];
static size_t g_raw_live_count = 0;
static uv_mutex_t g_raw_lock;
static int g_raw_up = 0;

/* Contract: `k` is an owned Lean reference (extern arguments are owned; the compiler inserts an increment when a
   value is used again), so this function either stores it or decrements it -- never both, never neither. A
   refusal is reported as 0 so the Lean caller fails loudly rather than leaving the operation stranded. */
LEAN_EXPORT lean_object *np_raw_register(uint32_t idx, uint32_t op, lean_object *k) {
  size_t i = (size_t)idx * 4 + op;
  if (i >= MAX_RAW || !g_raw_up) {
    if (getenv("NETUV_RAW_CHECK")) fprintf(stderr, "raw_register refused: idx=%u op=%u i=%zu up=%d max=%d\n", idx, op, i, g_raw_up, MAX_RAW);
    lean_dec(k); return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  if (getenv("NETUV_RAW_CHECK")) {
    if (lean_is_scalar(k)) { lean_dec(k); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  }
  uv_mutex_lock(&g_raw_lock);
  lean_object *old = g_raw[i];
  if (old == NULL) g_raw_live_count++;
  g_raw[i] = k;
  uv_mutex_unlock(&g_raw_lock);
  if (old) lean_dec(old);   /* `old == k` is legal: the second use of one closure carries its own increment */
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *np_raw_count(void) {
  size_t n = 0;
  if (g_raw_up) { uv_mutex_lock(&g_raw_lock); n = g_raw_live_count; uv_mutex_unlock(&g_raw_lock); }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)n));
}

/* Release every registration still held at loop teardown: those continuations can never run, and dropping
   them here is what keeps a stop/restart from leaking them. */
static void raw_drain(void) {
  if (!g_raw_up) return;
  uv_mutex_lock(&g_raw_lock);
  for (size_t i = 0; i < MAX_RAW; i++) {
    if (g_raw[i] != NULL) { lean_dec(g_raw[i]); g_raw[i] = NULL; }
  }
  g_raw_live_count = 0;
  uv_mutex_unlock(&g_raw_lock);
}

LEAN_EXPORT lean_object *np_raw_take(uint32_t idx, uint32_t op) {
  size_t i = (size_t)idx * 4 + op;
  lean_object *k = NULL;
  if (i < MAX_RAW && g_raw_up) {
    uv_mutex_lock(&g_raw_lock);
    k = g_raw[i];
    if (k != NULL) { g_raw[i] = NULL; g_raw_live_count--; }
    uv_mutex_unlock(&g_raw_lock);
  }
  lean_object *r;
  if (k != NULL) { r = lean_alloc_ctor(1, 1, 0); lean_ctor_set(r, 0, k); }
  else           { r = lean_alloc_ctor(0, 0, 0); }
  return lean_io_result_mk_ok(r);
}

LEAN_EXPORT lean_object *np_raw_live(void) {
  int live = 0;
  if (g_raw_up) {
    uv_mutex_lock(&g_raw_lock);
    live = g_raw_live_count != 0;
    uv_mutex_unlock(&g_raw_lock);
  }
  return lean_io_result_mk_ok(lean_box(live));
}

static uint64_t (*g_ev)[3] = NULL;
static size_t g_ev_cap = 0;
static int g_ev_n = 0;
static int g_ev_dropped = 0;

/* Set while the loop thread is inside a *non-blocking* iteration. A submission made by a carrier while this is set
   need not wake the loop: another iteration follows immediately in the same call, and it re-applies the queue
   after that one, so the submission is found without a wake. The *parking* poll leaves the flag clear on purpose
   -- a submission that arrives while the loop is parked there is exactly the one `uv_async_send` exists for, and
   the queue is only re-checked after the poll returns, which is what needed the wake. `uv_async_send` is
   level-triggered, so a wake raised in the window between an iteration and the poll is serviced, not lost. */
static int g_loop_running = 0;
static submit_t g_sub[MAX_SUBMIT];
static int g_sub_head = 0, g_sub_n = 0;
static uv_mutex_t g_sub_lock;
static int g_mutex_up = 0;
/* The submission mutex cannot guard its own initialization. `uv_once` serializes the first initialization for
   every caller, and the flag is published only after the mutex is usable; a failed initialization leaves the
   flag clear, so every later caller refuses instead of touching a half-initialized lock. */
static uv_once_t g_sub_once = UV_ONCE_INIT;

static void init_sub_lock(void) {
  if (uv_mutex_init(&g_sub_lock) != 0) return;
  g_mutex_up = 1;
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
static uint64_t g_cnt[8];
static uint64_t g_last_report_ms = 0;
/* The report is off unless NPUV_OPS is set, and the environment is read once, at the first iteration. */
static int g_ops_report = -1;

static void res_counts_read(uint64_t *started, uint64_t *live, uint64_t *late);

static uint64_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

static void report_counts(void) {
  if (g_ops_report < 0) g_ops_report = getenv("NPUV_OPS") != NULL ? 1 : 0;
  if (!g_ops_report) return;
  uint64_t now = now_ms();
  if (g_last_report_ms == 0) { g_last_report_ms = now; return; }
  if (now - g_last_report_ms < 2000) return;
  g_last_report_ms = now;
  uint64_t res_started, res_live, res_late;
  res_counts_read(&res_started, &res_live, &res_late);
  dprintf(2, "npuv ops accept=%llu read=%llu write=%llu writev=%llu shutdown=%llu close=%llu events=%llu iters=%llu resolve=%llu resolve_live=%llu resolve_late=%llu\n",
          (unsigned long long)g_cnt[CNT_ACCEPT], (unsigned long long)g_cnt[CNT_READ],
          (unsigned long long)g_cnt[CNT_WRITE], (unsigned long long)g_cnt[CNT_WRITEV],
          (unsigned long long)g_cnt[CNT_SHUTDOWN], (unsigned long long)g_cnt[CNT_CLOSE],
          (unsigned long long)g_cnt[CNT_EVENTS], (unsigned long long)g_cnt[CNT_ITER],
          (unsigned long long)res_started, (unsigned long long)res_live, (unsigned long long)res_late);
}

static int g_stopping = 0;
static int g_listening = 0;
static int g_async_up = 0;

/* The loop thread's synchronized view of a stop request. Every write of `g_stopping` (stop, start-failure,
   teardown) is under the lifecycle lock, so this read shares that lock rather than racing them. */
static int stopping_requested(void) {
  uv_once(&g_sub_once, init_sub_lock);
  if (!g_mutex_up) return 0;
  uv_mutex_lock(&g_sub_lock);
  int v = g_stopping;
  uv_mutex_unlock(&g_sub_lock);
  return v;
}

/* Resolution instrumentation, apart from the loop-thread-owned request table because it is read from carriers:
   `started` is monotone and increments immediately before every `uv_getaddrinfo` call (an immediate error
   included), `live` counts requests handed to libuv and not yet called back, and `late` counts callbacks that
   arrived after a cancellation was requested for them. The lock is never held across a libuv call. */
static uv_mutex_t g_res_lock;
static int g_res_lock_up = 0;
static uint64_t g_res_started = 0;
static uint64_t g_res_live = 0;
static uint64_t g_res_late = 0;

/* Cancellation of resolutions, kept apart from the ordinary submission queue: that queue is shared with every
   other operation family, and a resolver cancellation must not be refused because ordinary traffic filled it.
   The state is:
     `active`   tokens libuv currently holds (at most `MAX_RESOLVE_REQ`),
     `claimed`  the one `SUB_RESOLVE` the loop has copied out of the queue and not yet applied,
     `intent`   a cancellation recorded for a token, consumed exactly once — by `on_resolve` when the callback
                wins, or by `apply_submit` when the lookup has not started,
     `cancel`   the tokens the loop thread must try `uv_cancel` on.
   Sizing `intent` and `cancel` at the active bound plus the one claimed item is what makes a coalesced
   cancellation of an outstanding request impossible to refuse for lack of space. `g_resint_lock` is held only
   for these short table operations: never across `uv_getaddrinfo`, `uv_cancel`, or a counter lock. */
#define MAX_RES_CANCEL (MAX_RESOLVE_REQ + 1)
#define RES_CANCEL_QUEUED 1
#define RES_CANCEL_ACCEPTED 2
#define RES_CANCEL_NOTHING 3
#define RES_CANCEL_REFUSED 4

static uv_mutex_t g_resint_lock;
static int g_resint_up = 0;
static uint32_t g_res_active[MAX_RESOLVE_REQ];
static int g_res_active_n = 0;
static int g_res_claimed = 0;
static uint32_t g_res_claimed_token = 0;
static uint32_t g_res_intent[MAX_RES_CANCEL];
static int g_res_intent_n = 0;
static uint32_t g_res_cancel[MAX_RES_CANCEL];
static int g_res_cancel_n = 0;

/* The token-table operations. Every caller holds `g_resint_lock`. */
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

static void push_ev(uint64_t kind, uint64_t conn, uint64_t arg) {
  if ((size_t)g_ev_n == g_ev_cap) {
    size_t cap = g_ev_cap ? g_ev_cap * 2 : 4096;
    uint64_t (*grown)[3] = realloc(g_ev, cap * sizeof(uint64_t[3]));
    if (grown == NULL) {
      /* Out of memory, which is the one failure this queue cannot absorb: reported once, as kind 5, when there is
         room to report it. Nothing else drops an event. */
      g_ev_dropped = 1;
      return;
    }
    g_ev = grown; g_ev_cap = cap;
  }
  g_ev[g_ev_n][0] = kind; g_ev[g_ev_n][1] = conn; g_ev[g_ev_n][2] = arg; g_ev_n++;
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
static void apply_submits(void);
static void close_all(void);
static int destroy_loop(void);

static conn_t *slot_alloc(void) {
  for (int i = 0; i < MAX_CONN; i++)
    if (!g_conns[i].used) {
      memset(&g_conns[i], 0, sizeof(conn_t));
      g_conns[i].used = 1;
      g_conns[i].idx = i;
      g_conn_gen = (g_conn_gen + 1) & 0xFFFFFu;
      if (g_conn_gen == 0) g_conn_gen = 1;
      g_conns[i].id = (g_conn_gen << 12) | (uint32_t)i;
      return &g_conns[i];
    }
  return NULL;
}

static void on_close(uv_handle_t *h) {
  conn_t *c = (conn_t *)h->data;
  uint32_t id = c->id;
  free(c->buf);
  c->buf = NULL; c->len = 0; c->cap = 0; c->want = 0; c->used = 0;
  c->reading = 0; c->pending = 0; c->eof = 0; c->rerr = 0;
  c->id = 0;
  push_ev(EV_CLOSE, id, 0);
}

static void on_reject_close(uv_handle_t *h) {
  free(h);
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

/* Create the loop, its submission mutex and its async wake if they do not exist yet. Shared by the listener
   path (`np_uv_start`) and the timer path (`np_uv_run_once_timeout`), because the wheel's timer needs a loop
   even when nothing is listening. The async wake is unreferenced: a referenced one would keep a timer-only
   loop alive forever, where it must instead drain and exit once no timer is armed. `uv_async_send` wakes an
   unreferenced handle just the same, and a listening loop stays alive on its listening handle regardless.
   Returns 1 when the loop is usable, 0 on failure. */
static int ensure_loop(void) {
  /* The submission mutex cannot guard its own initialization: `uv_once` serializes the first initialization,
     and every concurrent caller blocks there until the mutex's publication is visible. The initialized lock is
     then held across loop creation, handle initialization, and publication. A first initialization cannot
     overlap a valid cancellation because no Lean loop table exists before this function returns; a later one
     reuses the once-initialized lock. */
  uv_once(&g_sub_once, init_sub_lock);
  if (!g_mutex_up) return 0;
  uv_mutex_lock(&g_sub_lock);
  if (g_loop != NULL) { uv_mutex_unlock(&g_sub_lock); return 1; }
  uv_loop_t *loop = malloc(sizeof(uv_loop_t));
  if (loop == NULL) { uv_mutex_unlock(&g_sub_lock); return 0; }
  if (uv_loop_init(loop) != 0) { free(loop); uv_mutex_unlock(&g_sub_lock); return 0; }
  if (!g_raw_up) {
    if (uv_mutex_init(&g_raw_lock) != 0) {
      uv_loop_close(loop); free(loop); uv_mutex_unlock(&g_sub_lock); return 0;
    }
    g_raw_up = 1;
  }
  if (!g_res_lock_up) {
    if (uv_mutex_init(&g_res_lock) != 0) {
      uv_loop_close(loop); free(loop); uv_mutex_unlock(&g_sub_lock); return 0;
    }
    g_res_lock_up = 1;
  }
  if (!g_resint_up) {
    if (uv_mutex_init(&g_resint_lock) != 0) {
      uv_loop_close(loop); free(loop); uv_mutex_unlock(&g_sub_lock); return 0;
    }
    g_resint_up = 1;
  }
  /* The loop is fully initialized before it is published: the wake and wheel handles exist, so a concurrent
     `ensure_loop` that returns on the published pointer, or a resolve submission that sees the loop live,
     finds the handles ready. The lock spans publication and the readiness flags, so no caller observes a
     half-initialized loop. */
  if (uv_async_init(loop, &g_async, on_async) != 0) {
    uv_loop_close(loop); free(loop); uv_mutex_unlock(&g_sub_lock); return 0;
  }
  uv_unref((uv_handle_t *)&g_async);
  if (uv_timer_init(loop, &g_wheel_timer) != 0) {
    /* The wake handle exists but the loop cannot be used; let its close run before discarding the loop, and
       never publish readiness. */
    uv_close((uv_handle_t *)&g_async, NULL);
    while (uv_run(loop, UV_RUN_NOWAIT) != 0) { }
    uv_loop_close(loop); free(loop); uv_mutex_unlock(&g_sub_lock); return 0;
  }
  g_loop = loop;
  g_async_up = 1;
  g_wheel_timer_up = 1;
  uv_mutex_unlock(&g_sub_lock);
  return 1;
}

static void on_conn(uv_stream_t *server, int status) {
  if (status < 0) return;   /* the client left before we took it: nothing to report and no connection */
  conn_t *c = slot_alloc();
  if (c == NULL) {
    /* No free slot. Take the connection off the backlog anyway -- leaving it there would keep the listening
       socket readable and spin this callback -- and report it, so the accept waiting for it fails loudly. */
    reject_t *r = malloc(sizeof(reject_t));
    if (r != NULL) {
      uv_tcp_init(g_loop, &r->handle);
      r->handle.data = NULL;
      uv_accept(server, (uv_stream_t *)&r->handle);
      uv_close((uv_handle_t *)&r->handle, on_reject_close);
    }
    push_ev(EV_NO_SLOT, 0, 0);
    return;
  }
  uv_tcp_init(g_loop, &c->handle);
  c->handle.data = c;
  if (uv_accept(server, (uv_stream_t *)&c->handle) != 0) {
    uv_close((uv_handle_t *)&c->handle, on_close);
    return;
  }
  /* Nagle off, as the listener this replaces did: `noDelay` on a listening socket is inherited by everything
     `accept` returns, and the shim has no listener handle of its own to set it on. A response written as more
     than one segment otherwise waits on the peer's delayed ACK, which is tens of milliseconds on loopback. */
  uv_tcp_nodelay(&c->handle, 1);
  g_cnt[CNT_ACCEPT]++;
  push_ev(EV_ACCEPT, (uint64_t)c->id, 0);
}

static void alloc_cb(uv_handle_t *h, size_t suggested, uv_buf_t *out) {
  (void)suggested;
  conn_t *c = (conn_t *)h->data;
  size_t want = c->want ? c->want : READ_CHUNK;
  if (want > MAX_READ) want = MAX_READ;
  if (c->cap < want) {
    char *p = realloc(c->buf, want);
    if (p == NULL) { out->base = NULL; out->len = 0; return; }
    c->buf = p; c->cap = want;
  }
  out->base = c->buf + c->len;
  out->len = (c->cap - c->len < want) ? (c->cap - c->len) : want;
}

/* Hand the pending read whatever is ready: buffered bytes first, then the end-of-stream or failure marker on a
   later submission (the take that follows the data event drains the buffer). Keeping the handle armed is what
   makes a request-at-a-time peer cost no epoll_ctl per read. */
static void deliver_read(conn_t *c) {
  if (!c->pending) return;
  if (c->len > 0) {
    /* The submitted size caps what one read returns, including bytes already buffered from an earlier read. The
       rest stays in the connection's buffer for the next submission; handing back all of it would make a read
       size advisory and let a caller that asked for seven bytes receive ten. */
    size_t n = c->len;
    if (c->want != 0 && n > c->want) n = c->want;
    c->pending = 0; c->want = 0;
    push_ev(EV_READ, (uint64_t)c->id, (uint64_t)n);
    return;
  }
  if (c->eof) {
    c->pending = 0; c->want = 0;
    push_ev(EV_READ, (uint64_t)c->id, 0);
    return;
  }
  if (c->rerr) {
    int e = c->rerr; c->rerr = 0; c->pending = 0; c->want = 0;
    push_ev(EV_READ, (uint64_t)c->id, (uint64_t)(int64_t)e);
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
  if (c->writes > 0) c->writes--;
  free(w->p);
  free(w);
  push_ev(EV_WRITE, (uint64_t)c->id, (uint64_t)(int64_t)status);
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
    push_ev(EV_CONNECT_FAIL, (uint64_t)(int64_t)status, token);
    cr_release(cr);
    return;
  }
  uv_tcp_nodelay(&c->handle, 1);
  push_ev(EV_CONNECT, (uint64_t)c->id, token);
  cr_release(cr);
}

static void on_connect_timeout(uv_timer_t *h) {
  connect_req_t *cr = (connect_req_t *)h->data;
  if (cr->done) return;
  cr->done = 1;
  uv_timer_stop(&cr->timer);
  uv_close((uv_handle_t *)&cr->timer, on_connect_timer_close);
  conn_t *c = cr->c;
  if (c != NULL && !uv_is_closing((uv_handle_t *)&c->handle))
    uv_close((uv_handle_t *)&c->handle, on_close);
  push_ev(EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ETIMEDOUT, cr->token);
}

static void on_shutdown(uv_shutdown_t *req, int status) {
  shutdown_req_t *sh = (shutdown_req_t *)req;
  conn_t *c = sh->c;
  free(sh);
  /* The write side is done, so the peer can read the FIN. The handle is **not** closed here: closing it while the
     peer still has bytes in flight is what turns this clean end of stream into a reset. The close comes from
     `SUB_CLOSE`, which drains first (see `on_drain`). */
  push_ev(EV_SHUTDOWN, (uint64_t)c->id, (uint64_t)(int64_t)status);
}

/* Append one submission. Returns 1 when it was queued, 0 when the queue is full or the loop is gone -- a caller
   that sees 0 must fail its operation rather than wait for a completion that was never asked for. */
static int push_submit(int kind, uint32_t conn, char *p, size_t n, size_t want) {
  if (g_loop == NULL || !g_mutex_up) { free(p); return 0; }
  uv_mutex_lock(&g_sub_lock);
  if (g_sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&g_sub_lock); free(p); return 0; }
  g_sub[g_sub_n].kind = kind; g_sub[g_sub_n].conn = conn; g_sub[g_sub_n].p = p;
  g_sub[g_sub_n].n = n; g_sub[g_sub_n].want = want; g_sub[g_sub_n].token = 0; g_sub[g_sub_n].timeout = 0;
  g_sub[g_sub_n].family = 4; memset(g_sub[g_sub_n].a6, 0, 16);
  g_sub[g_sub_n].buf = NULL; g_sub_n++;
  uv_mutex_unlock(&g_sub_lock);
  if (!g_stopping && g_async_up && !g_loop_running) uv_async_send(&g_async);
  return 1;
}

/* Submit an outbound IPv4 connect. The address and port are host order. The token identifies the Lean
   waiter; the loop allocates the slot, so a carrier never touches g_conns. Returns 1 when queued, 0 when the
   loop is gone or the submission queue is full. */
LEAN_EXPORT lean_object *np_uv_connect(uint32_t addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  if (g_loop == NULL || !g_mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&g_sub_lock);
  if (g_sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&g_sub_lock); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  g_sub[g_sub_n].kind = SUB_CONNECT; g_sub[g_sub_n].conn = 0; g_sub[g_sub_n].p = NULL;
  g_sub[g_sub_n].buf = NULL; g_sub[g_sub_n].n = addr; g_sub[g_sub_n].want = port;
  g_sub[g_sub_n].token = token; g_sub[g_sub_n].timeout = timeout_ms;
  g_sub[g_sub_n].family = 4; memset(g_sub[g_sub_n].a6, 0, 16); g_sub_n++;
  uv_mutex_unlock(&g_sub_lock);
  if (!g_stopping && g_async_up && !g_loop_running) uv_async_send(&g_async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

/* Submit an outbound IPv6 connect. `addr` is the 16 address bytes in network order; the port is host order. The
   token identifies the Lean waiter exactly as the IPv4 export's does. Returns 1 when queued, 0 when the loop is
   gone, the submission queue is full, or the byte array is not 16 bytes. */
LEAN_EXPORT lean_object *np_uv_connect6(lean_object *addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  if (g_loop == NULL || !g_mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (lean_sarray_size(addr) < 16) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&g_sub_lock);
  if (g_sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&g_sub_lock); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  g_sub[g_sub_n].kind = SUB_CONNECT; g_sub[g_sub_n].conn = 0; g_sub[g_sub_n].p = NULL;
  g_sub[g_sub_n].buf = NULL; g_sub[g_sub_n].n = 0; g_sub[g_sub_n].want = port;
  g_sub[g_sub_n].token = token; g_sub[g_sub_n].timeout = timeout_ms;
  g_sub[g_sub_n].family = 6; memcpy(g_sub[g_sub_n].a6, lean_sarray_cptr(addr), 16); g_sub_n++;
  uv_mutex_unlock(&g_sub_lock);
  if (!g_stopping && g_async_up && !g_loop_running) uv_async_send(&g_async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

#define EV_SIGNAL 7

/* Resolved-name slots. `uv_getaddrinfo` completes on the loop thread, and `np_uv_resolved` is called by the
   driver while dispatching that completion, which is the same thread; the table therefore needs no lock. A slot
   carries the family and the raw address bytes so Lean can rebuild a `Std.Net.SocketAddress` without a second
   allocation in C. Lean owns the slot from the EV_RESOLVE event until it calls `np_uv_resolved`. */
#define MAX_RESOLVE 64
#define MAX_RESOLVE_ADDR 32
typedef struct {
  uint32_t token;
  int used;
  int count;
  unsigned char addr[MAX_RESOLVE_ADDR][17]; /* [0] = family (4 or 6), [1..] = address bytes */
} resolve_slot_t;
static resolve_slot_t g_resolved[MAX_RESOLVE];

/* An in-flight resolution. The heap object outlives the submission and the host string stays valid until the
   callback, which frees both. The fixed table is what lets `close_all` cancel a resolution a stop interrupts.
   The request stays in the table until its callback, even when `uv_cancel` reports success: the callback is
   the only place that owns the request and can free it, and a lookup whose worker had already started still
   completes normally. Whether a cancellation was requested lives in the shared intent table, not here. */
typedef struct {
  uv_getaddrinfo_t req;
  uint32_t token;
  char *host;
} resolve_req_t;
static resolve_req_t *g_res_requests[MAX_RESOLVE_REQ];

static void res_started_inc(void) {
  if (!g_res_lock_up) return;
  uv_mutex_lock(&g_res_lock); g_res_started++; uv_mutex_unlock(&g_res_lock);
}

static void res_live_inc(void) {
  if (!g_res_lock_up) return;
  uv_mutex_lock(&g_res_lock); g_res_live++; uv_mutex_unlock(&g_res_lock);
}

static void res_live_dec(void) {
  if (!g_res_lock_up) return;
  uv_mutex_lock(&g_res_lock); if (g_res_live > 0) g_res_live--; uv_mutex_unlock(&g_res_lock);
}

static void res_late_inc(void) {
  if (!g_res_lock_up) return;
  uv_mutex_lock(&g_res_lock); g_res_late++; uv_mutex_unlock(&g_res_lock);
}

static void res_counts_read(uint64_t *started, uint64_t *live, uint64_t *late) {
  if (!g_res_lock_up) { *started = 0; *live = 0; *late = 0; return; }
  uv_mutex_lock(&g_res_lock);
  *started = g_res_started; *live = g_res_live; *late = g_res_late;
  uv_mutex_unlock(&g_res_lock);
}

static void on_resolve(uv_getaddrinfo_t *req, int status, struct addrinfo *res) {
  resolve_req_t *rr = (resolve_req_t *)req;
  uint32_t token = rr->token;
  /* One callback per request. The cancellation intent is consumed under the same lock the carrier recorded it
     with, so a callback that wins the race against the loop's `uv_cancel` attempt still observes the request
     and counts it exactly once. The late count and the counter lock are touched only after the state lock is
     released. */
  int late = 0;
  if (g_resint_up) {
    uv_mutex_lock(&g_resint_lock);
    res_token_remove(g_res_active, &g_res_active_n, token);
    res_token_remove(g_res_cancel, &g_res_cancel_n, token);  /* a pending drain will find no request */
    if (res_token_index(g_res_intent, g_res_intent_n, token) >= 0) {
      res_token_remove(g_res_intent, &g_res_intent_n, token);
      late = 1;
    }
    uv_mutex_unlock(&g_resint_lock);
  }
  if (late) res_late_inc();
  res_live_dec();
  for (int i = 0; i < MAX_RESOLVE_REQ; i++)
    if (g_res_requests[i] == rr) g_res_requests[i] = NULL;
  if (status < 0) {
    push_ev(EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)status);
  } else {
    resolve_slot_t *slot = NULL;
    for (int i = 0; i < MAX_RESOLVE; i++)
      if (!g_resolved[i].used) { slot = &g_resolved[i]; break; }
    if (slot == NULL) {
      push_ev(EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOMEM);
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
        push_ev(EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOENT);
      } else if (ai != NULL) {
        /* More records than the slot holds: report the refusal rather than quietly trying a prefix. */
        slot->used = 0;
        push_ev(EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOBUFS);
      } else {
        push_ev(EV_RESOLVE, token, slot->count);
      }
    }
  }
  if (res != NULL) uv_freeaddrinfo(res);
  free(rr->host);
  free(rr);
}

/* Submit a name resolution. The host is copied before returning, because a Lean string may move. Returns 1 when
   queued, 0 when the loop is gone, the submission queue is full, or the request table is full. */
LEAN_EXPORT lean_object *np_uv_resolve(lean_object *host, uint32_t token) {
  uv_once(&g_sub_once, init_sub_lock);
  if (!g_mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  char *h = strdup(lean_string_cstr(host));
  if (h == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
  /* Liveness, enqueue and wake are all decided under the lock that publishes `g_loop` and the async handle's
     readiness and that serializes the handle's close: a submission either sees the loop live and enqueues
     before teardown can publish it gone, or refuses rather than queueing into a dead loop; and its wake cannot
     race the handle's teardown. */
  uv_mutex_lock(&g_sub_lock);
  if (g_loop == NULL || g_stopping) {
    uv_mutex_unlock(&g_sub_lock); free(h);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  if (g_sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&g_sub_lock); free(h); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  g_sub[g_sub_n].kind = SUB_RESOLVE; g_sub[g_sub_n].conn = 0; g_sub[g_sub_n].p = h;
  g_sub[g_sub_n].buf = NULL; g_sub[g_sub_n].n = 0; g_sub[g_sub_n].want = 0;
  g_sub[g_sub_n].token = token; g_sub[g_sub_n].timeout = 0;
  g_sub[g_sub_n].family = 4; memset(g_sub[g_sub_n].a6, 0, 16); g_sub_n++;
  /* Readiness is lock-published; an extra wake while the loop is running is harmless and avoids touching the
     unsynchronized running flag. */
  if (g_async_up) uv_async_send(&g_async);
  uv_mutex_unlock(&g_sub_lock);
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
LEAN_EXPORT lean_object *np_uv_resolve_cancel(uint32_t token) {
  uint32_t status = RES_CANCEL_NOTHING;
  int wake = 0;
  /* The queue mutex's first initialization is serialized by `uv_once`; without it nothing was ever
     initialized, so no submission and no request state can exist. */
  uv_once(&g_sub_once, init_sub_lock);
  if (!g_mutex_up) return lean_io_result_mk_ok(lean_box_uint32(RES_CANCEL_NOTHING));
  /* The loop's teardown clears the loop and, on a clean close, the reserved state — but it leaves the
     submission queue as it was. A cancellation that arrives after teardown can still find its queued
     submission, and that is removed first; `g_sub` is inspected under its own lock whether or not a loop is
     running. The queue lock is taken before the state lock everywhere, so the order stays consistent. */
  uv_mutex_lock(&g_sub_lock);
  /* The loop pointer is written under this same lock by `destroy_loop`, so the liveness decision below is
     synchronized with teardown rather than a race against it. */
  int live = g_loop != NULL;
  int removed = 0;
  for (int i = g_sub_head; i < g_sub_n; i++) {
    if (g_sub[i].kind == SUB_RESOLVE && g_sub[i].token == token) {
      free(g_sub[i].p);
      memmove(&g_sub[i], &g_sub[i + 1], (size_t)(g_sub_n - i - 1) * sizeof(submit_t));
      g_sub_n--;
      removed = 1;
      break;
    }
  }
  if (removed) {
    /* The lookup never started and no callback will come. */
    status = RES_CANCEL_QUEUED;
  } else if (g_resint_up) {
    uv_mutex_lock(&g_resint_lock);
    int claimed = g_res_claimed && g_res_claimed_token == token;
    int active = res_token_index(g_res_active, g_res_active_n, token) >= 0;
    if (claimed || active) {
      if (!live) {
        /* The loop is gone and this request survived it: there is no path to withdraw it. */
        status = RES_CANCEL_REFUSED;
      } else {
        int intent = res_token_index(g_res_intent, g_res_intent_n, token) >= 0;
        if (intent) {
          /* A second request for the same token is coalesced; the callback (or the pending drain) owns it. */
          status = RES_CANCEL_ACCEPTED;
        } else if (!res_token_add(g_res_intent, &g_res_intent_n, MAX_RES_CANCEL, token)) {
          status = RES_CANCEL_REFUSED;
        } else if (res_token_index(g_res_cancel, g_res_cancel_n, token) >= 0) {
          status = RES_CANCEL_ACCEPTED;
        } else if (g_res_cancel_n >= MAX_RES_CANCEL) {
          /* The reserved path has room for every active token plus the claimed one; reaching this is a genuine
             refusal. The intent is withdrawn so a callback cannot count a cancellation that was never queued. */
          res_token_remove(g_res_intent, &g_res_intent_n, token);
          status = RES_CANCEL_REFUSED;
        } else {
          g_res_cancel[g_res_cancel_n++] = token;
          wake = 1;
          status = RES_CANCEL_ACCEPTED;
        }
      }
    } else {
      status = RES_CANCEL_NOTHING;
    }
    uv_mutex_unlock(&g_resint_lock);
  } else {
    /* The queue lock exists but the state lock never did, so nothing could have been claimed or active. */
    status = RES_CANCEL_NOTHING;
  }
  /* The wake decision and the send are made while the queue lock is held: `close_all` closes the async handle
     and clears `g_async_up` under that same lock, so a send cannot race the handle's teardown. A loop that is
     merely running a non-blocking iteration may take one extra wake; that is harmless and avoids reading the
     unsynchronized running flag here. */
  if (wake && live && g_async_up) uv_async_send(&g_async);
  uv_mutex_unlock(&g_sub_lock);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* The addresses of one completed resolution, as `count` records of 17 bytes. The slot is released here; a token
   with no slot reports an empty array, which the Lean side treats as a mismatched completion. */
LEAN_EXPORT lean_object *np_uv_resolved(uint32_t token) {
  for (int i = 0; i < MAX_RESOLVE; i++) {
    resolve_slot_t *slot = &g_resolved[i];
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
   queue delivers it. libuv shares one disposition across watchers, so this coexists with the handler Lean's own
   `Std.Async.Signal` may have installed for the same signal — both fire, and ours is the one the runtime reads.
   A one-shot watch stops after the first fire; a repeating one stays armed. */
static int g_signal_repeating = 0;
static void on_signal(uv_signal_t *h, int signum) {
  push_ev(EV_SIGNAL, (uint64_t)signum, 0);
  if (!g_signal_repeating) uv_signal_stop(h);
}

static void apply_submit(submit_t *s) {
  if (s->kind == SUB_SIGNAL) {
    /* A signal watch: registered here, on the loop's own thread, which is the only thread that may touch a
       libuv handle. `s->want` is the signal number, `s->n` the one-shot (0) or repeating (1) flag. */
    if (!g_signal_up) { uv_signal_init(g_loop, &g_signal); g_signal_up = 1; }
    g_signal_repeating = (int)s->n;
    uv_signal_start(&g_signal, on_signal, (int)s->want);
    free(s->p);
    return;
  }
  if (s->kind == SUB_RESOLVE) {
    resolve_req_t *rr = malloc(sizeof(resolve_req_t));
    int free_slot = -1;
    for (int i = 0; i < MAX_RESOLVE_REQ; i++)
      if (g_res_requests[i] == NULL) { free_slot = i; break; }
    /* The pre-start decision and the submission itself are serialized by the lifecycle lock. A cancellation
       either records its intent before this critical section — and is consumed here without starting anything —
       or arrives after `uv_getaddrinfo` has been called, which is the post-submit case with `uv_cancel`,
       callback lifetime, and one late count. The state lock is released before the libuv call. */
    uv_mutex_lock(&g_sub_lock);
    if (rr == NULL || free_slot < 0) {
      free(rr);
      free(s->p);
      if (g_resint_up) {
        uv_mutex_lock(&g_resint_lock);
        res_token_remove(g_res_intent, &g_res_intent_n, s->token);
        res_token_remove(g_res_cancel, &g_res_cancel_n, s->token);
        g_res_claimed = 0; g_res_claimed_token = 0;
        uv_mutex_unlock(&g_resint_lock);
      }
      uv_mutex_unlock(&g_sub_lock);
      push_ev(EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)UV_ENOMEM);
      return;
    }
    memset(rr, 0, sizeof(resolve_req_t));
    rr->token = s->token;
    rr->host = s->p;
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    int cancelled = 0;
    if (g_resint_up) {
      uv_mutex_lock(&g_resint_lock);
      if (res_token_index(g_res_intent, g_res_intent_n, s->token) >= 0) {
        res_token_remove(g_res_intent, &g_res_intent_n, s->token);
        res_token_remove(g_res_cancel, &g_res_cancel_n, s->token);
        g_res_claimed = 0; g_res_claimed_token = 0;
        cancelled = 1;
      }
      uv_mutex_unlock(&g_resint_lock);
    }
    if (cancelled) {
      uv_mutex_unlock(&g_sub_lock);
      free(rr->host);
      free(rr);
      return;
    }
    /* The started count is monotone and is taken here, immediately before the call, so an immediate error is
       counted as a start too. The live count covers requests libuv holds until their callback. */
    res_started_inc();
    res_live_inc();
    int r = uv_getaddrinfo(g_loop, &rr->req, on_resolve, rr->host, NULL, &hints);
    if (r != 0) {
      res_live_dec();
      if (g_resint_up) {
        uv_mutex_lock(&g_resint_lock);
        res_token_remove(g_res_intent, &g_res_intent_n, s->token);
        res_token_remove(g_res_cancel, &g_res_cancel_n, s->token);
        g_res_claimed = 0; g_res_claimed_token = 0;
        uv_mutex_unlock(&g_resint_lock);
      }
      uv_mutex_unlock(&g_sub_lock);
      free(rr->host);
      free(rr);
      push_ev(EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)r);
      return;
    }
    /* The transition from claimed to active is one critical section under the same lifecycle lock, so a
       cancellation recorded from here on is unambiguously post-submit. */
    if (g_resint_up) {
      uv_mutex_lock(&g_resint_lock);
      res_token_add(g_res_active, &g_res_active_n, MAX_RESOLVE_REQ, s->token);
      g_res_claimed = 0; g_res_claimed_token = 0;
      uv_mutex_unlock(&g_resint_lock);
    }
    g_res_requests[free_slot] = rr;
    uv_mutex_unlock(&g_sub_lock);
    return;
  }
  if (s->kind == SUB_CONNECT) {
    conn_t *nc = slot_alloc();
    if (nc == NULL) {
      push_ev(EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token);
      return;
    }
    uv_tcp_init(g_loop, &nc->handle);
    nc->handle.data = nc;
    connect_req_t *cr = malloc(sizeof(connect_req_t));
    if (cr == NULL) {
      uv_close((uv_handle_t *)&nc->handle, on_close);
      push_ev(EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token);
      return;
    }
    cr->c = nc; cr->token = s->token; cr->done = 0; cr->refs = 2; cr->timed = s->timeout > 0;
    if (s->timeout > 0) {
      if (uv_timer_init(g_loop, &cr->timer) != 0) {
        free(cr);
        uv_close((uv_handle_t *)&nc->handle, on_close);
        push_ev(EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_EINVAL, s->token);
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
      push_ev(EV_CONNECT_FAIL, (uint64_t)(int64_t)r, s->token);
      cr_release(cr);
    }
    return;
  }
  if (s->conn >= MAX_CONN) { free(s->p); return; }
  conn_t *c = &g_conns[s->conn];
  int dead = !c->used || uv_is_closing((uv_handle_t *)&c->handle);
  switch (s->kind) {
    case SUB_READ:
      g_cnt[CNT_READ]++;
      if (dead) { push_ev(EV_READ, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      c->want = s->want ? s->want : READ_CHUNK;
      c->pending = 1;
      if (c->len > 0 || c->eof || c->rerr) {
        deliver_read(c);
      } else if (!c->reading) {
        if (uv_read_start((uv_stream_t *)&c->handle, alloc_cb, on_read) != 0) {
          c->want = 0; c->pending = 0;
          push_ev(EV_READ, c->id, (uint64_t)(int64_t)UV_EIO);
        } else {
          c->reading = 1;
        }
      }
      break;
    case SUB_WRITEV: {
      g_cnt[CNT_WRITEV]++;
      /* one write for several buffers: copied into one block here, so the peer reads one segment rather than one
         per buffer. Two segments would be two writes back to back, which is exactly what Nagle holds back. */
      if (s->buf == NULL || s->n == 0) { free(s->buf); push_ev(EV_WRITE, c->id, 0); break; }
      if (dead) { free(s->buf); push_ev(EV_WRITE, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      write_req_t *wv = malloc(sizeof(write_req_t));
      if (wv == NULL) { free(s->buf); push_ev(EV_WRITE, c->id, (uint64_t)(int64_t)UV_ENOMEM); break; }
      wv->c = c; wv->p = s->buf;
      uv_buf_t bv = uv_buf_init(s->buf, (unsigned int)s->n);
      if (uv_write(&wv->req, (uv_stream_t *)&c->handle, &bv, 1, on_write) != 0) {
        free(wv->p); free(wv);
        push_ev(EV_WRITE, c->id, (uint64_t)(int64_t)UV_EIO);
      }
      break;
    }
    case SUB_WRITE: {
      g_cnt[CNT_WRITE]++;
      if (s->n == 0) { free(s->p); push_ev(EV_WRITE, c->id, 0); break; }   /* nothing to write is written */
      if (dead) { free(s->p); push_ev(EV_WRITE, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      write_req_t *w = malloc(sizeof(write_req_t));
      if (w == NULL) { free(s->p); push_ev(EV_WRITE, c->id, (uint64_t)(int64_t)UV_ENOMEM); break; }
      w->c = c; w->p = s->p;
      uv_buf_t b = uv_buf_init(s->p, (unsigned int)s->n);
      if (uv_write(&w->req, (uv_stream_t *)&c->handle, &b, 1, on_write) != 0) {
        free(w->p); free(w);
        push_ev(EV_WRITE, c->id, (uint64_t)(int64_t)UV_EIO);
      }
      break;
    }
    case SUB_SHUTDOWN: {
      g_cnt[CNT_SHUTDOWN]++;
      if (dead) { push_ev(EV_SHUTDOWN, c->id, (uint64_t)(int64_t)UV_ECANCELED); break; }
      c->shutting = 1;
      shutdown_req_t *sh = malloc(sizeof(shutdown_req_t));
      if (sh == NULL) { push_ev(EV_SHUTDOWN, c->id, (uint64_t)(int64_t)UV_ENOMEM); break; }
      sh->c = c;
      if (uv_shutdown(&sh->req, (uv_stream_t *)&c->handle, on_shutdown) != 0) {
        free(sh);
        push_ev(EV_SHUTDOWN, c->id, (uint64_t)(int64_t)UV_EIO);
      }
      break;
    }
    case SUB_CLOSE:
      g_cnt[CNT_CLOSE]++;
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
          push_ev(EV_READ, c->id, (uint64_t)(int64_t)UV_ECANCELED);
        }
        if (c->shutting) { c->want = 0; uv_read_start((uv_stream_t *)&c->handle, alloc_cb, on_drain); }
        else uv_close((uv_handle_t *)&c->handle, on_close);
      } else if (c->used) {
        push_ev(EV_CLOSE, c->id, 0);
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
static void drain_resolve_cancels(void) {
  if (!g_resint_up) return;
  uint32_t tokens[MAX_RES_CANCEL];
  int n;
  uv_mutex_lock(&g_resint_lock);
  n = g_res_cancel_n;
  if (n > 0) {
    memcpy(tokens, g_res_cancel, (size_t)n * sizeof(uint32_t));
    g_res_cancel_n = 0;
  }
  uv_mutex_unlock(&g_resint_lock);
  for (int k = 0; k < n; k++) {
    int found = 0;
    for (int i = 0; i < MAX_RESOLVE_REQ; i++) {
      resolve_req_t *rr = g_res_requests[i];
      if (rr != NULL && rr->token == tokens[k]) {
        uv_cancel((uv_req_t *)&rr->req);
        found = 1;
        break;
      }
    }
    if (!found) {
      uv_mutex_lock(&g_resint_lock);
      res_token_remove(g_res_intent, &g_res_intent_n, tokens[k]);
      uv_mutex_unlock(&g_resint_lock);
    }
  }
}

/* The loop thread's half of the queue. Submissions are applied in arrival order, and one arriving while this
   runs is picked up in the same pass: the lock is held only for the take, never across a libuv call. */
static void apply_submits(void) {
  for (;;) {
    uv_mutex_lock(&g_sub_lock);
    if (g_sub_head >= g_sub_n) { g_sub_n = 0; g_sub_head = 0; uv_mutex_unlock(&g_sub_lock); return; }
    submit_t s = g_sub[g_sub_head++];
    /* The claim is published while the queue lock is still held, so a cancellation either finds the record in
       the queue and removes it, or finds it claimed. The two states cannot both be missed. */
    if (s.kind == SUB_RESOLVE && g_resint_up) {
      uv_mutex_lock(&g_resint_lock);
      g_res_claimed = 1; g_res_claimed_token = s.token;
      uv_mutex_unlock(&g_resint_lock);
    }
    uv_mutex_unlock(&g_sub_lock);
    apply_submit(&s);
  }
}

static void close_all(void) {
  for (int i = 0; i < MAX_RESOLVE_REQ; i++)
    if (g_res_requests[i] != NULL) {
      /* A request cancelled by a stop is a cancellation too: its intent is recorded so the callback that
         follows `uv_cancel` counts it late exactly once, and any pending drain for the token is superseded. */
      uint32_t tok = g_res_requests[i]->token;
      if (g_resint_up) {
        uv_mutex_lock(&g_resint_lock);
        res_token_add(g_res_intent, &g_res_intent_n, MAX_RES_CANCEL, tok);
        res_token_remove(g_res_cancel, &g_res_cancel_n, tok);
        uv_mutex_unlock(&g_resint_lock);
      }
      uv_cancel((uv_req_t *)&g_res_requests[i]->req);
      g_res_requests[i] = NULL;
    }
  /* A cancellation may be sending on the async handle from another thread; the close and the readiness flag
     are published under the same lock its send holds. */
  if (g_mutex_up) {
    uv_mutex_lock(&g_sub_lock);
    if (g_async_up) { uv_close((uv_handle_t *)&g_async, NULL); g_async_up = 0; }
    uv_mutex_unlock(&g_sub_lock);
  } else if (g_async_up) {
    uv_close((uv_handle_t *)&g_async, NULL); g_async_up = 0;
  }
  if (g_wheel_timer_up) { uv_close((uv_handle_t *)&g_wheel_timer, NULL); g_wheel_timer_up = 0; }
  if (g_signal_up) { uv_close((uv_handle_t *)&g_signal, NULL); g_signal_up = 0; }
  if (g_listening) { uv_close((uv_handle_t *)&g_server, NULL); g_listening = 0; }
  for (int i = 0; i < MAX_CONN; i++)
    if (g_conns[i].used && !uv_is_closing((uv_handle_t *)&g_conns[i].handle))
      uv_close((uv_handle_t *)&g_conns[i].handle, on_close);
}

/* Returns 1 when the loop was closed, freed and published as gone, 0 when `uv_loop_close` refused: the loop
   still owns live handles or requests, so it is neither freed nor erased. A failed close keeps `g_loop`, the
   stop request and the resolver state reachable, which is what lets a later stop iteration retry the close;
   erasing them would lose the only pointer to a loop that is still live. */
static int destroy_loop(void) {
  raw_drain();
  /* The close/free, the NULL publication, and the old loop's resolver-state retirement are one critical section
     of the lifecycle lock. A submission or an `ensure_loop` either runs before it (on the old loop) or after it
     (refused, or the new loop), never against a freed loop; and a new loop's state cannot be erased by the old
     loop's retirement. The state lock nests inside in the established sub→intent order. */
  if (g_mutex_up) {
    uv_mutex_lock(&g_sub_lock);
    int status = uv_loop_close(g_loop);
    if (status != 0) {
      fprintf(stderr, "netuv: uv_loop_close failed: %s\n", uv_strerror(status));
      uv_mutex_unlock(&g_sub_lock);
      return 0;
    }
    free(g_loop);
    g_loop = NULL;
    g_stopping = 0;
    /* A closed loop has no live request, so every callback that could consume a cancel intent has run;
       anything left belongs to the destroyed loop. */
    if (g_resint_up) {
      uv_mutex_lock(&g_resint_lock);
      g_res_active_n = 0; g_res_claimed = 0; g_res_claimed_token = 0;
      g_res_intent_n = 0; g_res_cancel_n = 0;
      uv_mutex_unlock(&g_resint_lock);
    }
    uv_mutex_unlock(&g_sub_lock);
    return 1;
  }
  g_loop = NULL;
  g_stopping = 0;
  return 1;
}

LEAN_EXPORT lean_object *np_uv_start(uint32_t port) {
  /* One listener at a time, but not one loop: a bare connect or a timer may already have created the loop
     (`ensure_loop`), and it has no listening handle, so it is reused rather than refused. `g_listening`, not
     `g_loop`, is the thing a second bind would collide with. */
  if (g_listening) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ensure_loop()) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_tcp_init(g_loop, &g_server);
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", (int)port, &addr);
  if (uv_tcp_bind(&g_server, (const struct sockaddr *)&addr, 0) != 0 ||
      uv_listen((uv_stream_t *)&g_server, 511, on_conn) != 0) {
    g_listening = 1;
    uv_mutex_lock(&g_sub_lock);
    g_stopping = 1;
    uv_mutex_unlock(&g_sub_lock);
    close_all();
    while (uv_run(g_loop, UV_RUN_NOWAIT) != 0) { }
    /* The start failure's result stays 0 either way; destroy_loop reports a refused close itself, and a retry
       belongs to a later stop iteration. */
    (void)destroy_loop();
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  g_listening = 1;
  int len = sizeof(addr);
  uv_tcp_getsockname(&g_server, (struct sockaddr *)&addr, &len);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(addr.sin_port)));
}

/* One loop iteration with a park timeout, in milliseconds: the wheel timer is armed to fire after `timeout_ms`
   so the loop wakes for a deadline exactly as it wakes for a socket or a submission, and the Lean side fires the
   due timers itself when this returns. A `timeout_ms` of 0 arms no timer -- the loop parks only on I/O and
   submissions, which is the listener's shape. The loop is created on demand (`ensure_loop`) so a timer-only
   program has one without binding a listener. */
LEAN_EXPORT lean_object *np_uv_run_once_timeout(uint32_t timeout_ms) {
  if (!ensure_loop()) return lean_io_result_mk_ok(lean_box_uint32(0));
  g_cnt[CNT_ITER]++;
  report_counts();
  apply_submits();
  drain_resolve_cancels();
  if (stopping_requested()) {
    /* The stopped loop is closed and drained here, never by the thread that asked for the stop: the close
       callbacks would otherwise be run by a `uv_run` racing this one on the same loop. Everything is already
       closed, so the poll is given a zero timeout -- what is left to do is run those callbacks, and a poll with
       nothing to wait for must not be allowed to wait. A drained stop reports 2, not 0: 0 is "nothing armed"
       (a timer-only loop may simply be idle and must decide by its wheel), while 2 tells the loop thread the
       loop is gone for good so it exits rather than letting `ensure_loop` build a fresh one for a leftover
       timer. */
    close_all();
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(g_loop, UV_RUN_NOWAIT);
    /* 2 means "the loop is gone for good"; report it only once the close actually succeeded. A refused close
       leaves the loop and the stop request live, so report an active iteration and let a later call retry. */
    if (active == 0) return lean_io_result_mk_ok(lean_box_uint32(destroy_loop() ? 2 : 1));
    return lean_io_result_mk_ok(lean_box_uint32(1));
  }
  /* Non-blocking iterations while submissions are queued: a submission landing during one is found by the next
     `apply_submits` in this same call, which is what makes skipping its wake safe. The blocking poll below runs
     with the flag clear, because a submission arriving while the loop is parked there must wake it. */
  for (;;) {
    int queued;
    uv_mutex_lock(&g_sub_lock);
    queued = g_sub_head < g_sub_n;
    uv_mutex_unlock(&g_sub_lock);
    if (!queued) break;
    g_loop_running = 1;
    uv_run(g_loop, UV_RUN_NOWAIT);
    g_loop_running = 0;
    apply_submits();
    drain_resolve_cancels();
  }
  if (timeout_ms > 0) uv_timer_start(&g_wheel_timer, on_wheel_timer, timeout_ms, 0);
  int active = uv_run(g_loop, UV_RUN_ONCE);
  if (timeout_ms > 0) uv_timer_stop(&g_wheel_timer);
  return lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0));
}

/* Non-blocking drain and poll: apply the queued submissions, run non-blocking iterations until they are all
   applied, then one UV_RUN_NOWAIT poll. Never parks -- the driver calls this when it has just produced work
   itself (a fired timer's continuation is now in the executor's inject) and must harvest socket events without
   sleeping, because the executor's queue is the thing it has to get back to, not the kernel's. */
LEAN_EXPORT lean_object *np_uv_run_nowait(void) {
  if (!ensure_loop()) return lean_io_result_mk_ok(lean_box_uint32(0));
  apply_submits();
  drain_resolve_cancels();
  if (stopping_requested()) {
    close_all();
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(g_loop, UV_RUN_NOWAIT);
    /* 2 means "the loop is gone for good"; report it only once the close actually succeeded. A refused close
       leaves the loop and the stop request live, so report an active iteration and let a later call retry. */
    if (active == 0) return lean_io_result_mk_ok(lean_box_uint32(destroy_loop() ? 2 : 1));
    return lean_io_result_mk_ok(lean_box_uint32(1));
  }
  for (;;) {
    int queued;
    uv_mutex_lock(&g_sub_lock);
    queued = g_sub_head < g_sub_n;
    uv_mutex_unlock(&g_sub_lock);
    if (!queued) break;
    g_loop_running = 1;
    uv_run(g_loop, UV_RUN_NOWAIT);
    g_loop_running = 0;
    apply_submits();
    drain_resolve_cancels();
  }
  int active = uv_run(g_loop, UV_RUN_NOWAIT);
  return lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0));
}

/* End the poll the loop is parked in so it re-reads the wheel, and so a cross-thread push — a stock-task
   completion, a `Handle.spawn`, an off-carrier resolution — reaches a driver that has no other reason to wake.
   The wake is sent whenever the loop and its wake handle are live, under the lifecycle lock; it does not depend
   on a parked flag, so a wake raised between the loop's timeout selection and its poll cannot be lost. The async
   send is level-triggered and coalesced, so an extra wake costs nothing of consequence. */
LEAN_EXPORT lean_object *np_uv_wheel_wake(void) {
  /* The loop, stop and readiness checks, and the send, share the lifecycle lock with stop/close/teardown, so a
     wake neither targets a torn-down loop nor races the async handle's close. */
  uv_once(&g_sub_once, init_sub_lock);
  if (g_mutex_up) {
    uv_mutex_lock(&g_sub_lock);
    if (g_loop != NULL && !g_stopping && g_async_up) uv_async_send(&g_async);
    uv_mutex_unlock(&g_sub_lock);
  }
  return lean_io_result_mk_ok(lean_box(0));
}

/* Watch a signal, as a submission the loop applies on its own thread (the only place a libuv handle may be
   touched): `uv_signal_start` for `signum`, recorded by `on_signal` and delivered by the loop exactly as a
   socket or timer event. `repeating` 0 for one-shot, 1 to stay armed. The signal ends the loop's park itself. */
LEAN_EXPORT lean_object *np_uv_signal_watch(uint32_t signum, uint32_t repeating) {
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(SUB_SIGNAL, 0, NULL, repeating, signum)));
}

LEAN_EXPORT lean_object *np_uv_events(void) {
  if (g_ev_dropped && g_ev_n == 0) { push_ev(EV_OVERFLOW, 0, 0); g_ev_dropped = 0; }
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box((size_t)(3 * g_ev_n)));
  for (int i = 0; i < g_ev_n; i++) {
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)g_ev[i][0]));
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)g_ev[i][1]));
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)g_ev[i][2]));
  }
  g_cnt[CNT_EVENTS] += (uint64_t)g_ev_n;
  g_ev_n = 0;
  return lean_io_result_mk_ok(arr);
}

LEAN_EXPORT lean_object *np_uv_take(uint32_t idx, uint64_t count) {
  conn_t *c = (idx < MAX_CONN) ? &g_conns[idx] : NULL;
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

LEAN_EXPORT lean_object *np_uv_read(uint32_t idx, uint64_t size) {
  /* The cap one read may return, as the caller asked for it: the read is held to `size` bytes at the alloc site,
     which is where holding it costs nothing. A cap of zero or beyond the shim's own limit becomes the limit. */
  size_t want = (size_t)size;
  if (want == 0 || want > MAX_READ) want = MAX_READ;
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(SUB_READ, idx, NULL, 0, want)));
}

LEAN_EXPORT lean_object *np_uv_write(uint32_t idx, lean_object *bytes) {
  size_t n = lean_sarray_size(bytes);
  char *p = NULL;
  if (n > 0) {
    p = malloc(n);
    if (p == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
    memcpy(p, lean_sarray_cptr(bytes), n);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(SUB_WRITE, idx, p, n, 0)));
}

/* One write carrying every buffer of `chunks`, in order. The buffers are copied into one block, so the request
   owns one segment and the caller's array can go away immediately. */
LEAN_EXPORT lean_object *np_uv_writev(uint32_t idx, lean_object *chunks) {
  size_t total = 0;
  size_t k = lean_array_size(chunks);
  conn_t *c = (idx < MAX_CONN) ? &g_conns[idx] : NULL;
  /* A write the loop thread submits itself, with nothing queued and none in flight, goes straight out: the
     completion is pushed in this same iteration, so the driver does not park on it and the queue/wake is not
     touched. Partial writes and EAGAIN fall back to the ordinary submission, preserving order. */
  if (c != NULL && c->used && g_loop_running && g_sub_n == 0 && c->writes == 0 && k > 0 && k <= 8) {
    uv_buf_t bufs[8];
    size_t sum = 0;
    for (size_t i = 0; i < k; i++) {
      lean_object *ch = lean_array_get_core(chunks, i);
      bufs[i].base = lean_sarray_cptr(ch);
      bufs[i].len = lean_sarray_size(ch);
      sum += bufs[i].len;
    }
    if (sum == 0) { push_ev(EV_WRITE, public_id(idx), 0); return lean_io_result_mk_ok(lean_box_uint32(1)); }
    int r = uv_try_write((uv_stream_t *)&c->handle, bufs, (unsigned)k);
    if (r == (int)sum) { push_ev(EV_WRITE, public_id(idx), 0); return lean_io_result_mk_ok(lean_box_uint32(1)); }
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
      return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(SUB_WRITE, idx, q, rem, 0)));
    }
    if (r != UV_EAGAIN) { push_ev(EV_WRITE, public_id(idx), (uint64_t)(int64_t)r); return lean_io_result_mk_ok(lean_box_uint32(1)); }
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
  if (g_loop == NULL || !g_mutex_up) { free(p); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  uv_mutex_lock(&g_sub_lock);
  if (g_sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&g_sub_lock); free(p);
                               return lean_io_result_mk_ok(lean_box_uint32(0)); }
  g_sub[g_sub_n].kind = SUB_WRITEV; g_sub[g_sub_n].conn = idx;
  g_sub[g_sub_n].p = NULL; g_sub[g_sub_n].buf = p; g_sub[g_sub_n].n = total;
  g_sub[g_sub_n].want = 0; g_sub_n++;
  uv_mutex_unlock(&g_sub_lock);
  if (!g_stopping && g_async_up && !g_loop_running) uv_async_send(&g_async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *np_uv_shutdown(uint32_t idx) {
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(SUB_SHUTDOWN, idx, NULL, 0, 0)));
}

LEAN_EXPORT lean_object *np_uv_close(uint32_t idx) {
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(SUB_CLOSE, idx, NULL, 0, 0)));
}

LEAN_EXPORT lean_object *np_uv_stop(void) {
  /* The stop flag is published under the same lock a resolve submission checks it under, so once a stop is
     requested no further resolve can be queued for a loop that is about to be torn down. The wake is sent
     under the lock too, serialized with the async handle's close. */
  uv_once(&g_sub_once, init_sub_lock);
  if (g_mutex_up) {
    uv_mutex_lock(&g_sub_lock);
    if (g_loop != NULL) {
      g_stopping = 1;
      if (g_async_up) uv_async_send(&g_async);   /* end the poll the loop thread is parked in */
    }
    uv_mutex_unlock(&g_sub_lock);
  }
  return lean_io_result_mk_ok(lean_box(0));
}

/* The peer's address, for the request's RemoteAddr. The IPv4 address is returned as four octets packed in the
 * low 32 bits (network order) so Lean builds the SocketAddress without parsing, and the port separately. A
 * missing or refused lookup is (0, 0), which Lean reports as unavailable. */
static int peer_addr(uint32_t idx, struct sockaddr_storage *ss, socklen_t *len) {
  if (idx >= MAX_CONN || !g_conns[idx].used) return 0;
  *len = sizeof(*ss);
  return uv_tcp_getpeername(&g_conns[idx].handle, (struct sockaddr *)ss, len) == 0;
}

LEAN_EXPORT lean_object *np_uv_peer_ipv4(uint32_t idx) {
  struct sockaddr_storage ss; socklen_t len;
  if (!peer_addr(idx, &ss, &len) || ss.ss_family != AF_INET)
    return lean_io_result_mk_ok(lean_box(0));
  uint32_t ip = ntohl(((struct sockaddr_in *)&ss)->sin_addr.s_addr);
  return lean_io_result_mk_ok(lean_box_uint32(ip));
}

LEAN_EXPORT lean_object *np_uv_peer_port(uint32_t idx) {
  struct sockaddr_storage ss; socklen_t len;
  if (!peer_addr(idx, &ss, &len) || ss.ss_family != AF_INET)
    return lean_io_result_mk_ok(lean_box(0));
  return lean_io_result_mk_ok(lean_box_uint32(ntohs(((struct sockaddr_in *)&ss)->sin_port)));
}

LEAN_EXPORT lean_object *np_uv_err_name(uint32_t code) {
  return lean_io_result_mk_ok(lean_mk_string(uv_err_name(-(int)code)));
}

/* The resolution counters, for a control or a contract to read: `np_uv_resolve_started` is monotone and counts
   every `uv_getaddrinfo` invocation (immediate errors included), `np_uv_resolve_live` counts requests libuv
   still holds, and `np_uv_resolve_late` counts callbacks that ran after a cancellation was requested. */
LEAN_EXPORT lean_object *np_uv_resolve_started(void) {
  uint64_t started, live, late;
  res_counts_read(&started, &live, &late);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)started));
}

LEAN_EXPORT lean_object *np_uv_resolve_live(void) {
  uint64_t started, live, late;
  res_counts_read(&started, &live, &late);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)live));
}

LEAN_EXPORT lean_object *np_uv_resolve_late(void) {
  uint64_t started, live, late;
  res_counts_read(&started, &live, &late);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)late));
}
