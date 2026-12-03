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
/* Set only while the loop thread is inside the *blocking* poll of `np_uv_run_once_timeout`. This is the precise
   "the loop is parked" signal a wake needs: `g_loop_running` marks the non-blocking drain iterations, and a
   driver running tasks between iterations is in neither, so checking it would fire spuriously on every push a
   busy driver makes. A wake fires only when the loop is genuinely asleep in `epoll_wait` -- which is the one
   case a cross-thread push (a stock-task completion, a `Handle.spawn`, an off-carrier resolution) must end,
   because nothing else will. */
static volatile int g_loop_parked = 0;
static submit_t g_sub[MAX_SUBMIT];
static int g_sub_head = 0, g_sub_n = 0;
static uv_mutex_t g_sub_lock;
static int g_mutex_up = 0;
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
  dprintf(2, "npuv ops accept=%llu read=%llu write=%llu writev=%llu shutdown=%llu close=%llu events=%llu iters=%llu\n",
          (unsigned long long)g_cnt[CNT_ACCEPT], (unsigned long long)g_cnt[CNT_READ],
          (unsigned long long)g_cnt[CNT_WRITE], (unsigned long long)g_cnt[CNT_WRITEV],
          (unsigned long long)g_cnt[CNT_SHUTDOWN], (unsigned long long)g_cnt[CNT_CLOSE],
          (unsigned long long)g_cnt[CNT_EVENTS], (unsigned long long)g_cnt[CNT_ITER]);
}

static int g_stopping = 0;
static int g_listening = 0;
static int g_async_up = 0;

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
static void destroy_loop(void);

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
  if (g_loop != NULL) return 1;
  g_loop = malloc(sizeof(uv_loop_t));
  if (g_loop == NULL) return 0;
  if (uv_loop_init(g_loop) != 0) { free(g_loop); g_loop = NULL; return 0; }
  if (!g_mutex_up) {
    if (uv_mutex_init(&g_sub_lock) != 0) { uv_loop_close(g_loop); free(g_loop); g_loop = NULL; return 0; }
    g_mutex_up = 1;
  }
  if (!g_raw_up) {
    if (uv_mutex_init(&g_raw_lock) != 0) { uv_loop_close(g_loop); free(g_loop); g_loop = NULL; return 0; }
    g_raw_up = 1;
  }
  uv_async_init(g_loop, &g_async, on_async);
  g_async_up = 1;
  uv_unref((uv_handle_t *)&g_async);
  uv_timer_init(g_loop, &g_wheel_timer);
  g_wheel_timer_up = 1;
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
   callback, which frees both. The fixed table is what lets `close_all` cancel a resolution a stop interrupts. */
typedef struct {
  uv_getaddrinfo_t req;
  uint32_t token;
  char *host;
} resolve_req_t;
#define MAX_RESOLVE_REQ 32
static resolve_req_t *g_res_requests[MAX_RESOLVE_REQ];

static void on_resolve(uv_getaddrinfo_t *req, int status, struct addrinfo *res) {
  resolve_req_t *rr = (resolve_req_t *)req;
  uint32_t token = rr->token;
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
  if (g_loop == NULL || !g_mutex_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  char *h = strdup(lean_string_cstr(host));
  if (h == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_mutex_lock(&g_sub_lock);
  if (g_sub_n >= MAX_SUBMIT) { uv_mutex_unlock(&g_sub_lock); free(h); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  g_sub[g_sub_n].kind = SUB_RESOLVE; g_sub[g_sub_n].conn = 0; g_sub[g_sub_n].p = h;
  g_sub[g_sub_n].buf = NULL; g_sub[g_sub_n].n = 0; g_sub[g_sub_n].want = 0;
  g_sub[g_sub_n].token = token; g_sub[g_sub_n].timeout = 0;
  g_sub[g_sub_n].family = 4; memset(g_sub[g_sub_n].a6, 0, 16); g_sub_n++;
  uv_mutex_unlock(&g_sub_lock);
  if (!g_stopping && g_async_up && !g_loop_running) uv_async_send(&g_async);
  return lean_io_result_mk_ok(lean_box_uint32(1));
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
    if (rr == NULL || free_slot < 0) {
      free(rr);
      free(s->p);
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
    int r = uv_getaddrinfo(g_loop, &rr->req, on_resolve, rr->host, NULL, &hints);
    if (r != 0) {
      free(rr->host);
      free(rr);
      push_ev(EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)r);
      return;
    }
    g_res_requests[free_slot] = rr;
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

/* The loop thread's half of the queue. Submissions are applied in arrival order, and one arriving while this
   runs is picked up in the same pass: the lock is held only for the take, never across a libuv call. */
static void apply_submits(void) {
  for (;;) {
    uv_mutex_lock(&g_sub_lock);
    if (g_sub_head >= g_sub_n) { g_sub_n = 0; g_sub_head = 0; uv_mutex_unlock(&g_sub_lock); return; }
    submit_t s = g_sub[g_sub_head++];
    uv_mutex_unlock(&g_sub_lock);
    apply_submit(&s);
  }
}

static void close_all(void) {
  for (int i = 0; i < MAX_RESOLVE_REQ; i++)
    if (g_res_requests[i] != NULL) { uv_cancel((uv_req_t *)&g_res_requests[i]->req); g_res_requests[i] = NULL; }
  if (g_async_up) { uv_close((uv_handle_t *)&g_async, NULL); g_async_up = 0; }
  if (g_wheel_timer_up) { uv_close((uv_handle_t *)&g_wheel_timer, NULL); g_wheel_timer_up = 0; }
  if (g_signal_up) { uv_close((uv_handle_t *)&g_signal, NULL); g_signal_up = 0; }
  if (g_listening) { uv_close((uv_handle_t *)&g_server, NULL); g_listening = 0; }
  for (int i = 0; i < MAX_CONN; i++)
    if (g_conns[i].used && !uv_is_closing((uv_handle_t *)&g_conns[i].handle))
      uv_close((uv_handle_t *)&g_conns[i].handle, on_close);
}

static void destroy_loop(void) {
  raw_drain();
  if (uv_loop_close(g_loop) == 0) free(g_loop);   /* a loop that will not close is leaked rather than freed */
  g_loop = NULL;
  g_stopping = 0;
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
    g_stopping = 1;
    close_all();
    while (uv_run(g_loop, UV_RUN_NOWAIT) != 0) { }
    destroy_loop();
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
  if (g_stopping) {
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
    if (active == 0) { destroy_loop(); return lean_io_result_mk_ok(lean_box_uint32(2)); }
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
  }
  if (timeout_ms > 0) uv_timer_start(&g_wheel_timer, on_wheel_timer, timeout_ms, 0);
  g_loop_parked = 1;
  int active = uv_run(g_loop, UV_RUN_ONCE);
  g_loop_parked = 0;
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
  if (g_stopping) {
    close_all();
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(g_loop, UV_RUN_NOWAIT);
    if (active == 0) { destroy_loop(); return lean_io_result_mk_ok(lean_box_uint32(2)); }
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
  }
  int active = uv_run(g_loop, UV_RUN_NOWAIT);
  return lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0));
}

/* End the poll the loop is parked in so it re-reads the wheel, and so a cross-thread push — a stock-task
   completion, a `Handle.spawn`, an off-carrier resolution — reaches a driver that has no other reason to wake.
   Fires only when the loop is genuinely parked (`g_loop_parked`), so a driver running tasks or dispatching its
   own completions is not woken spuriously. Level-triggered, so a wake raised between iterations is serviced. */
LEAN_EXPORT lean_object *np_uv_wheel_wake(void) {
  if (g_loop != NULL && !g_stopping && g_async_up && g_loop_parked) uv_async_send(&g_async);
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
  if (g_loop != NULL) {
    g_stopping = 1;
    if (g_async_up) uv_async_send(&g_async);   /* end the poll the loop thread is parked in */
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
