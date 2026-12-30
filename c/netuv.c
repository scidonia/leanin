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
 *   np_uv_shutdown(idx)      uv_shutdown and report its completion; np_uv_close closes the handle separately
 *   np_uv_close(idx)         close a connection whose completion was an error
 *   np_uv_stop()             ask the loop to stop and drain; callable from any thread
 *   np_uv_err_name(code)     the libuv name of an error code, for a message Lean builds
 *
 * **Contexts.** Every mutable object behind those calls lives in a `loop_ctx`: the loop and its handles, the
 * connection slot table, the submission and event queues, the raw registry, the resolve state, the signal
 * watcher and the timing-wheel timer. The calls above drive one static default context. `np_uv_ctx_new`
 * creates another, and every call has an `np_uv_ctx_*` twin whose first argument is that handle (0 names the
 * default context); `np_uv_ctx_free` tears one down and releases only its handles, requests, event buffer,
 * raw registrations and locks, and `np_uv_ctx_free_counted` reports that release's final resolution counts
 * beside its result. Two contexts in one process therefore have separate queues and separate
 * connection tables, and their connection ids stay distinct because slot generations come from one
 * process-wide counter. The state is otherwise not shared: a callback finds its context through the handle's
 * `data` or the connection's owner, never through a process global.
 *
 * Event kinds: 1 = accepted (the connection index), 2 = read completed (arg = the byte count, 0 for end of
 * stream, negative for a failure -- the negated libuv error code), 3 = write completed (arg = the status),
 * 4 = shutdown completed (arg = the status), 5 = the event queue could not be grown (an allocation failure, the
 * only way an event is ever dropped), 6 = no free connection slot, 7 = a signal watch's result (arg = 0 when the
 * signal fired, with the signum in conn; 1 when `uv_signal_init` failed; 2 when `uv_signal_start` failed; a
 * failure carries its negative status in conn), 8 = a connect completed, 9 = a connect failed (arg = the negated
 * libuv status), 10 = a native close was acknowledged,
 * 11 = a name resolution completed (arg = address count, token in conn), 12 = a name resolution failed
 * (arg = the negated libuv status, token in conn), 13 = an accept failure (arg = the actual negative status of a
 * listener callback or a dispatch-mode `uv_accept`, or the shim's own reason code for its fallback-dispatch
 * refusal; no connection id and no ticket), 14 = a pipe-pair end was adopted (conn = the connection id, arg =
 * the adoption token), 15 = a pipe-pair end could not be adopted (conn = the negated libuv status, arg = the
 * adoption token), 16 = a rehomed connection was adopted by the target loop (conn = the new connection's public
 * id), 17 = a rehome was refused (arg = one of the `REHOME_` reasons below; the ticket names the registration
 * that asked), 18 = a source loop applied a move's commit (the ticket names the registration waiting for the old
 * handle's descriptor to be closed), 19 = a spawn submission's result (conn = the spawn token, ticket = its
 * registration; the outcome is in the token-keyed seven-word result slot: spawn status, process identity, pid,
 * three connection identities and the direct post-fork cleanup kill status), 20 = a child exited (conn = the
 * process id, arg = the terminating signal or 0, ticket = the exit status; libuv's child reaper has already run,
 * so the child is reaped), 21 = a kill submission completed (conn = the process id, arg = the negated libuv
 * status, ticket = the kill registration), 22 = a per-delivery signal watcher's result (arg = 0 when the
 * watcher delivered, with the signum in conn; 1 when `uv_signal_init` failed; 2 when `uv_signal_start` failed;
 * a failure carries its negative status in conn; ticket = the watcher token, whose slot is released once the
 * result arrives). Per-delivery watcher operations are submissions of kind 18 (`SUB_SIGNAL_WATCHER`), kept
 * separate from the legacy signal submission and kind-7 event paths. Read
 * end-of-stream arrives from libuv as `UV_EOF` (-4095) rather than as a zero length, and the shim normalizes it
 * to 0 so that a closed peer is not reported as a failure. A failed accept on the standard listener path is
 * deliberately *not* an event: it is the client's own departure, and there is no connection to report. The
 * dispatch-mode listener reports its actual negative callback or `uv_accept` status through event 13, so a
 * parked public accept fails with the cause instead of waiting; linked Linux libuv invokes the callback with
 * status 0 for these accept errors, so no EMFILE forwarding is claimed. The fallback dispatch route also reports
 * its own descriptor failures through event 13, with a shim reason rather than a libuv status. The pipe listener
 * reports a non-transient listener or `uv_accept` failure through the same event; `EV_NO_SLOT` is emitted only
 * after a successful temporary accept.
 *
 * **Child processes.** A `uv_process_t` is not a stream, so a process has its own slot table
 * (`ctx->procs`, `MAX_PROC`) beside the connection table, its own generation-bearing identity, and its own exit
 * and close callbacks. A spawn is a submission: the loop's own thread performs `uv_spawn`, and its outcome is
 * carried to Lean by token in a reserved seven-word result slot (`ctx->proc_results`) plus event 16, because the
 * record cannot hold the token, status, process identity, pid, stdio identities and cleanup kill status at once.
 * The exit callback only records
 * what libuv reports — a normal exit has `term_signal == 0` and carries its status, a signal termination carries
 * the signal and no status — pushes event 17 and closes the handle, which is safe exactly then because libuv has
 * already reaped the child. A live process handle is **never** closed: that would leave a child libuv cannot
 * reap (`uv_loop_close` refuses the loop instead, which is loud). A kill is a submission naming the process's
 * identity, never its pid, and is refused with `UV_ESRCH` once the child has exited. The child's three standard
 * channels are pipes: each parent end is an ordinary connection slot initialized in the spawn submission, so the
 * existing read, write and close machinery serves them, and the child's exit callback never touches them. The
 * three connection identities are returned in the spawn's result slot beside the process identity and pid.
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
 * completion names are still that connection's bytes when they are copied into Lean. On the owning loop thread,
 * `np_ctx_owner_read_buffered` takes buffered bytes (or reports repeatable end of stream) synchronously from the
 * same buffer without a submission, callback, ticket or wake, and declines without consuming anything whenever a
 * queued read-order record, pending/ticketed/delivered read, close, shutdown, rehome, stop or read error is
 * present.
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
#include <signal.h>
#include <pthread.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <sched.h>
#include <time.h>
#include <string.h>

#define MAX_CONN 4096
/* Child processes one loop can own at once. A process slot is separate from a connection slot: a
   `uv_process_t` is not a stream, so it has its own table and its own close callback. */
#define MAX_PROC 256
/* Completed spawn results handed to Lean by token before it drains the spawn event. A fixed table like the
   resolver's: the loop thread fills a slot the submitting export reserved, and the loop thread's event handler
   takes it. */
#define MAX_PROC_RESULT 64
#define MAX_SUBMIT 8192
/* The process-wide bound on concurrent in-flight connection moves. A record is held from the moment a move is
   admitted on its source loop until the move's terminal handoff, and the table is static so admission is bounded
   rather than growing per move. */
#define MAX_MOVE_RECS 8192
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
#define EV_PIPE_OPEN 14
#define EV_PIPE_OPEN_FAIL 15
#define EV_REHOME 16
#define EV_REHOME_FAIL 17
#define EV_REHOME_FINISHED 18
#define EV_PROCESS_SPAWN 19
#define EV_PROCESS_EXIT 20
#define EV_PROCESS_KILL 21
/* UDP datagram family. The event kinds 22..27 and submission kinds 18..20 and 22 are disjoint from every kind
   above and from EV_SIGNAL (7, defined below): no existing event or submission uses these values. */
#define EV_UDP_BIND 23
#define EV_UDP_BIND_FAIL 24
#define EV_UDP_SEND 25
#define EV_UDP_RECV 26
#define EV_UDP_RECV_NONE 27
#define EV_UDP_CLOSE 28
/* Owner-lane direct raw read completion: the read was admitted directly from `np_ctx_owner_read` and its
   callback lives in the context's owner-read slot array rather than the general raw registry. */
#define EV_OWNER_READ 29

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
#define SUB_PIPE_OPEN 11
#define SUB_PIPE_CONNECT 12
#define SUB_REHOME 13
#define SUB_REHOME_FD 14
#define SUB_REHOME_COMMIT 15
#define SUB_PROCESS_SPAWN 16
#define SUB_PROCESS_KILL 17
/* UDP datagram submissions (18, 19, 20, 22); disjoint from every submission kind above (1..17). Value 21 is
   unused. */
#define SUB_UDP_BIND 19
#define SUB_UDP_SEND 20
#define SUB_UDP_RECV 21
#define SUB_UDP_CLOSE 22
/* Pollable descriptor source family. Event kinds 30..36 and submission kinds 23..28 are disjoint from every
   kind above and from EV_OWNER_READ = 29. Each source owns one `uv_poll_t`, sets its descriptor nonblocking,
   and carries at most one outstanding wait, read or write. */
#define MAX_IO_SOURCE 256
#define MAX_SRC_READ (4u * 1024u * 1024u)
/* A local status in the EV_SRC_FAIL channel for an operation settled by a close before it executed. Distinct
   from every libuv status so it cannot be mistaken for a kernel failure. */
#define SRC_STATUS_CLOSED (-4096)
#define EV_SRC_OPEN 30
#define EV_SRC_OPEN_FAIL 31
#define EV_SRC_READY 32
#define EV_SRC_READ 33
#define EV_SRC_WRITE 34
#define EV_SRC_FAIL 35
#define EV_SRC_CLOSE 36
#define SUB_SRC_OPEN 23
#define SUB_SRC_WAIT 24
#define SUB_SRC_READ 25
#define SUB_SRC_WRITE 26
#define SUB_SRC_CANCEL 27
#define SUB_SRC_CLOSE 28

/* Why a rehome was refused. These are the argument of `EV_REHOME_FAIL`, so the Lean side can report a distinct
   failure instead of a generic one. The export's own return values are separate admission codes: 1 queued,
   0 refused, and 2 for an exhausted move-record table. */
#define REHOME_OK 0
#define REHOME_STALE 1            /* the source slot no longer holds this connection identity */
#define REHOME_IO_STARTED 2       /* a read, write, writev, shutdown or close already reached the connection */
#define REHOME_DUP 3              /* the source descriptor could not be duplicated */
#define REHOME_TARGET_GONE 4      /* the target context is not live, or is the source context */
#define REHOME_TARGET_QUEUE 5     /* the target's submission queue is full or its loop is gone */
#define REHOME_TARGET_STOPPED 6   /* the target's accept side is stopped, so it will not adopt a descriptor */
#define REHOME_TARGET_SLOTS 7     /* the target has no free connection slot */
#define REHOME_TARGET_OPEN 8      /* the target could not open the descriptor into its loop */
#define REHOME_SAME_LOOP 9        /* the caller named the connection's own loop as the target */
#define REHOME_FINISH 10          /* the target adopted the descriptor but could not finish the move on the source */
#define REHOME_CLOSED 11          /* a close or shutdown already reached the connection (or it is closing) */
#define REHOME_UNSUPPORTED 12     /* the connection is a pipe-based handle, not a TCP socket */

/* The connection operations a rehome refuses to move past. A writev is a write; a shutdown or close is
   terminal for the socket and equally disqualifies the move. */
#define CONN_IO_READ 1
#define CONN_IO_WRITE 2
#define CONN_IO_SHUTDOWN 4
#define CONN_IO_CLOSE 8

/* The most carriers one fallback listener can dispatch to. A group larger than this refuses to start rather
   than silently dropping a target's share of the connections. */
#define MAX_ACCEPT_TARGETS 64

/* The in-flight resolution table's bound. Defined here because the cancellation state below is sized from it;
   the table itself lives next to the callback. */
#define MAX_RESOLVE_REQ 32

typedef struct loop_ctx loop_ctx;
typedef struct ctx_entry ctx_entry;
typedef struct ctx_owner ctx_owner;
typedef struct conn conn_t;

/* One write request: a heap allocation for a queued write, or the per-connection embedded slot a writev uses
   after its try-write sent only a prefix or returned EAGAIN. `embedded` makes `on_write` return the slot
   instead of freeing the request. */
typedef struct { uv_write_t req; conn_t *c; char *p; uint64_t ticket; uint32_t id; int embedded; } write_req_t;

struct conn {
  uv_tcp_t handle;
  /* A pipe-pair end's handle, when the slot is one: allocated for exactly that slot and NULL for a TCP
     connection. The slot is a TCP handle or an adopted pipe, never both, so a stream or close operation takes
     `conn_stream`/`conn_handle` rather than naming `handle` directly. */
  uv_pipe_t *pipe;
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
  /* Which connection operations the loop has applied, as `CONN_IO_*` bits. Rehome refuses a connection that
     has performed any I/O: the check runs on the same loop thread that sets these, so it needs no lock. */
  uint32_t io;
  /* Set when the source loop has duplicated this connection's descriptor and handed it to another loop; the
     handle is closing, so a later submission is refused before it reaches the queue. On a successful move it
     stays set after the close, which is what refuses a stale handle's I/O; only an abandoned move clears it, and
     a reused slot is zeroed by `slot_alloc`. It is the one connection word a non-owner thread writes (the
     caller's failed-move release), so every access goes through `conn_rehoming`/`conn_set_rehoming`. */
  int rehoming;
  /* Set with `rehoming` when the source loop reserved one submission slot for this move's commit, and cleared
     by the target's commit (consumed) or the caller's release (a refused move). The reservation is what makes a
     queue-full commit impossible after the target has adopted the descriptor. */
  int commit_reserved;
  /* The private ticket of the read submission whose completion is pending or whose delivered bytes are
     waiting for `np_uv_ctx_take`, and of the accepted close whose callback acknowledges it. They are cleared
     when the slot is released, so a stale ticket can never match a successor's state. */
  uint64_t read_ticket;
  uint64_t close_ticket;
  /* The completion a data delivery emitted but no take has consumed yet. It names exactly the bytes that
     delivery contributed, so reticketing the native read to a different registration discards only that
     prefix, and a matching take consumes only its own record. */
  int delivered_valid;
  size_t delivered_n;
  uint64_t delivered_ticket;
  uint32_t id;   /* slot index plus a generation, the identity every event carries */
  loop_ctx *owner; /* the context whose loop, slot table and event queue own this handle */
  /* The write request reserved before any byte of a writev is sent: when no write is queued and this slot is
     idle, the writev path tries the whole block on the loop first, and a partial prefix or EAGAIN queues the
     remainder through this request without allocating after the peer has seen bytes. `emb_write_busy` marks
     it owned by an in-flight libuv write; `on_write` clears the flag instead of freeing the struct. */
  write_req_t emb_write;
  int emb_write_busy;
  /* Atomic owner-lane write-order guard: high 32 bits are the full public identity this guard belongs to,
     low 31 bits count queued write/writev/shutdown/close/rehome submissions for that identity, and
     bit 31 is the owner-thread eager claim. The eager export claims this word with one compare-exchange only
     when it matches the exact live identity and the pending count is zero, so a concurrent queued submission
     either increments before the claim (the eager attempt declines) or after it (the record is ordered after
     the eager write). `slot_alloc` resets the word to the new identity, and a queued record's release only
     decrements a guard whose identity still matches, so slot reuse never aliases a retired record. */
  uint64_t write_guard;
  /* Atomic owner-lane read-order guard, the read-side mirror of `write_guard`: high 32 bits are the full
     identity, low 31 bits count queued read/shutdown/close/rehome submissions for that identity, and bit 31
     is the owner-thread eager claim. `np_ctx_owner_read` and `np_ctx_owner_read_buffered` claim it only on the
     exact live identity with no queued read-order record, so a queued read or close cannot be overtaken by the
     eager admission. */
  uint64_t read_guard;
  /* The private ticket of the read admitted through the owner-read slot array, if any; it lets the read event
     be routed to `EV_OWNER_READ` so dispatch takes the callback from the slot array instead of the raw registry. */
  uint64_t owner_read_ticket;
};

/* The stream and the handle of whichever kind this slot holds. A slot's `pipe` is non-NULL exactly when the
   slot was opened from a pipe-pair descriptor, so TCP paths that name `handle` directly stay unchanged. */
static uv_stream_t *conn_stream(conn_t *c) {
  return c->pipe != NULL ? (uv_stream_t *)c->pipe : (uv_stream_t *)&c->handle;
}

static uv_handle_t *conn_handle(conn_t *c) {
  return c->pipe != NULL ? (uv_handle_t *)c->pipe : (uv_handle_t *)&c->handle;
}

/* **A UDP datagram socket the loop owns.** Kept beside the connection table so a datagram handle is never a
   stream connection: its own slot table, generation-bearing identity, poll watcher and close callback. The
   receive path arms one datagram per submission with a buffer sized to the caller's `maxSize` (bounded by the
   largest possible UDP payload), stops the watcher on delivery, and reports the sender's actual datagram size
   and truncation flag from `recvmsg(MSG_TRUNC)` on Linux. On a platform without `MSG_TRUNC` the fallback arms
   a cap-sized buffer and computes the sender's actual size and truncation honestly from the full receive,
   clamping only the payload to the caller's `maxSize`. */
#define MAX_UDP 256
typedef struct udp_send udp_send_t;
typedef struct {
  int used;
  int closing;
  uint32_t id;
  int fd;
  uv_poll_t poll;
  int poll_active;
  int recv_armed;
  uint64_t recv_ticket;
  size_t recv_want;
  char *recv_buf;
  size_t recv_buf_len;
  int rec_valid;
  uint64_t rec_valid_ticket;
  char *rec_payload;
  size_t rec_len;
  uint64_t rec_datagram_size;
  int rec_truncated;
  unsigned char rec_src[19];
  size_t rec_src_len;
  udp_send_t *send_head;
  udp_send_t *send_tail;
  unsigned char bound[19];
  size_t bound_len;
  uint64_t close_ticket;
  loop_ctx *owner;
} udp_t;

/* **A pollable descriptor source the loop owns.** Kept beside the connection and datagram tables so a generic
   descriptor is never a stream connection or a datagram socket: its own slot table, generation-bearing
   identity, poll watcher and close callback. One outstanding wait, read or write is recorded in
   `pending_kind`; close is separate and may be requested by several callers, each queued on
   `close_waiters`. A delivered read record lives in the context until the loop-thread take consumes it. */
typedef struct src_close_waiter src_close_waiter_t;
typedef struct src_result src_result_t;
typedef struct {
  int used;
  int closing;
  uint32_t id;
  int fd;
  int owned;
  int is_socket;
  uv_poll_t poll;
  int poll_active;
  /* 0 none, 1 wait, 2 read, 3 write. */
  int pending_kind;
  uint64_t pending_ticket;
  unsigned int pending_mask;
  char *read_buf;
  size_t read_cap;
  size_t read_size;
  char *write_buf;
  size_t write_len;
  src_close_waiter_t *close_waiters;
  loop_ctx *owner;
} src_t;
struct src_close_waiter {
  src_close_waiter_t *next;
  uint64_t ticket;
};
struct src_result {
  src_result_t *next;
  uint32_t id;
  uint64_t ticket;
  char *bytes;
  size_t len;
};

/* **One child process the loop owns.** A `uv_process_t` is not a stream, so it is not a `conn_t`: it has its
   own slot table, its own generation-bearing identity and its own close callback. The slot is allocated and its
   handle initialized only on the loop's own thread, in `apply_submit`; `on_process_exit` records the terminal
   state and closes the handle, and `on_process_close` releases the slot. `exited` is set once libuv's child
   reaper has delivered the exit callback, which is the moment the child has been `waitpid`-reaped; a kill after
   that names no live child and is refused rather than risking a reused pid. */
typedef struct {
  uv_process_t handle;
  int used;
  int exited;
  int closing;
  int64_t exit_status;
  int term_signal;
  int idx;
  uint32_t id;      /* generation-bearing process identity; bits 8.. are the generation, bits 0..7 the slot */
  uint32_t pid;     /* the child's pid, valid while `used` after a successful spawn */
  loop_ctx *owner;
} proc_t;

/* Close one descriptor the shim owns in a pipe path and report the native status. A failed close is never
   retried: after an interrupted close the descriptor's state is unspecified, and a second attempt could release
   a descriptor another thread has since been issued. libuv's Unix status is the negated native errno, which is
   what `uv_translate_sys_error` returns, so a caller reports the close's own code rather than one invented
   here. Returns 0 on success and the negative status otherwise. */
static int close_owned_fd(int fd) {
  if (close(fd) == 0) return 0;
  return uv_translate_sys_error(errno);
}

typedef struct {
  int kind;
  uint32_t conn;     /* connection slot index; 0 for operations with no connection */
  uint32_t id;       /* connection ops: the full generation-bearing public identity */
  uint64_t ticket;   /* the private per-registration ticket the submission belongs to */
  uint64_t epoch;    /* the loop epoch current when this record was enqueued */
  char *p;
  char *buf;         /* SUB_WRITEV: the one block the buffers were copied into */
  size_t n;
  size_t want;
  uint32_t token;    /* SUB_CONNECT/SUB_RESOLVE: the caller's one-shot identity */
  uint32_t timeout;  /* SUB_CONNECT: milliseconds, 0 for no deadline */
  int family;        /* SUB_CONNECT: 4 or 6; the IPv4 export leaves it at 4 */
  unsigned char a6[16]; /* SUB_CONNECT with family 6: the address bytes, network order */
  int fd;            /* SUB_ACCEPT_FD/SUB_REHOME_FD: the descriptor the target opens, or -1 */
  uint64_t target;   /* SUB_REHOME: the opaque identity of the target context */
  uint64_t source;   /* SUB_REHOME: the opaque identity of the source context */
  uint64_t ticket2;  /* SUB_REHOME: the target-side registration ticket for the adoption */
  uint64_t ticket3;  /* SUB_REHOME: the source registration that awaits the commit's application */
  /* SUB_PROCESS_SPAWN: the C copies `uv_spawn` reads during the call. The submission owns them from the
     export until the loop applies the record, because the caller's Lean strings are not held across that
     boundary; `argv` is NUL-terminated, `argv[0]` is a copy of `file`, and `argc` counts it. `env` is a
     NUL-terminated vector of `KEY=VALUE` strings, or NULL to inherit the calling process's environment. */
  char *file;
  char **argv;
  int argc;
  char **env;
  int envc;
  char *cwd;         /* NULL inherits the calling process's working directory */
  int stdio_fd[3];   /* SUB_PROCESS_SPAWN: caller-owned descriptor wired to the child's stdio slot, -1 for a pipe */
} submit_t;

typedef struct { uv_shutdown_t req; conn_t *c; uint64_t ticket; uint32_t id; } shutdown_req_t;
typedef struct {
  uv_connect_t req;
  uv_timer_t timer;
  conn_t *c;
  uint32_t token;
  uint64_t ticket;
  int done;
  int refs;
  int timed;
} connect_req_t;

/* One filesystem-path connect: the same completion, deadline and reference shape as `connect_req_t`, with the
   started `uv_pipe_t` reachable through the slot's own `pipe` field rather than a TCP handle. */
typedef struct {
  uv_connect_t req;
  uv_timer_t timer;
  conn_t *c;
  uint32_t token;
  uint64_t ticket;
  int done;
  int refs;
  int timed;
} pipe_connect_req_t;

/* A connection taken off the backlog when no slot was free, so the listener does not spin on it. Heap-allocated
   because the handle outlives the callback that created it: libuv closes it in a later pass. */
typedef struct { uv_tcp_t handle; } reject_t;

/* One accepted socket, held only long enough to duplicate its descriptor for the target loop. The handle is
   closed on the acceptor's loop after the duplicate exists, so the target owns the only remaining reference. */
typedef struct { uv_tcp_t handle; } accept_tmp_t;

/* A connection's peer address, captured once on the loop thread when the connection is established. The
   record is published, cleared and copied under `sub_lock`, so a foreign reader never touches the live
   `uv_tcp_t` or a slot's mutable state. `packed` uses `pack_sockaddr_bytes`' encoding. */
typedef struct {
  int valid;
  uint32_t full_id;
  unsigned char packed[19];
} peer_snap_t;

/* One connection's captured peer credentials, written once on the loop thread when the connection is
   established and published, cleared and copied under `sub_lock`, so a foreign reader never touches the live
   handle. `status` is `UNIX_CRED_OK` with `uid`/`gid`/`pid`, `UNIX_CRED_UNSUPPORTED` for a build without
   `SO_PEERCRED`, or `UNIX_CRED_UNAVAILABLE` with the shim reason and `errno` of a refused capture. */
#define UNIX_CRED_OK 0
#define UNIX_CRED_UNSUPPORTED 1
#define UNIX_CRED_UNAVAILABLE 2
#define UNIX_CRED_REASON_NONE 0
#define UNIX_CRED_REASON_GETSOCKOPT 1
#define UNIX_CRED_REASON_FILENO 2
typedef struct {
  int valid;
  int status;
  int reason;
  int32_t err;
  uint32_t full_id;
  uint32_t uid;
  uint32_t gid;
  uint32_t pid;
} unix_cred_snap_t;

/* Encode a socket address as `[family][address bytes][port, big endian]`: family 4 with four address bytes, or
   family 6 with sixteen, and an unsupported address as zero length. */
static size_t pack_sockaddr_bytes(const struct sockaddr *sa, unsigned char out[19]) {
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
    uint16_t port = ntohs(a->sin_port);
    out[0] = 4;
    memcpy(out + 1, &a->sin_addr, 4);
    out[5] = (unsigned char)(port >> 8);
    out[6] = (unsigned char)(port & 0xFF);
    return 7;
  }
  if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
    uint16_t port = ntohs(a->sin6_port);
    out[0] = 6;
    memcpy(out + 1, &a->sin6_addr, 16);
    out[17] = (unsigned char)(port >> 8);
    out[18] = (unsigned char)(port & 0xFF);
    return 19;
  }
  return 0;
}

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

/* One spawn submission's outcome, handed to Lean by token as the private seven-word `UInt32` layout
   `(spawn_status, process_id, pid, stdin_id, stdout_id, stderr_id, cleanup_kill_status)`. The submitting
   export reserves the slot under `sub_lock`; `apply_submit` fills it on the loop thread, and that thread's event
   handler takes it, clearing `used`. `spawn_status` is the original `uv_spawn` status; `cleanup_kill` is the
   direct post-fork `uv_process_kill` status when that attempt ran, 0 when no attempt ran or it succeeded. A
   reserved slot whose event is dropped is cleared by a loop epoch restart like a resolution slot. */
typedef struct {
  uint32_t token;
  int used;
  int32_t status;        /* 0 on success, else the original `uv_spawn` status */
  uint32_t id;           /* the process identity on success or a post-fork partial child, 0 otherwise */
  uint32_t pid;          /* the child's pid on success or a post-fork partial child, 0 otherwise */
  uint32_t cin;          /* the stdin connection identity on success, 0 otherwise */
  uint32_t cout;         /* the stdout connection identity on success, 0 otherwise */
  uint32_t cerr;         /* the stderr connection identity on success, 0 otherwise */
  int32_t cleanup_kill;  /* direct post-fork `uv_process_kill` result, 0 when no attempt ran or it succeeded */
} proc_result_t;

/* An in-flight resolution. The heap object outlives the submission and the host string stays valid until the
   callback, which frees both. The fixed table is what lets `close_all` cancel a resolution a stop interrupts.
   The request stays in the table until its callback, even when `uv_cancel` reports success: the callback is
   the only place that owns the request and can free it, and a lookup whose worker had already started still
   completes normally. Whether a cancellation was requested lives in the shared intent table, not here. */
typedef struct {
  uv_getaddrinfo_t req;
  uint32_t token;
  uint64_t ticket;
  char *host;
  loop_ctx *ctx;
} resolve_req_t;

#define MAX_RES_CANCEL (MAX_RESOLVE_REQ + 1)
/* The raw registry keys a registration by slot and operation. Every supported operation gets its own stride,
   so the mapping `(slot, op) -> slot * RAW_OPS + op` is injective over the whole supported range: no pair can
   alias another, and no value can overflow the table index. Operations outside the six are refused. */
#define RAW_OPS 6
#define MAX_RAW (RAW_OPS * MAX_CONN)
/* The primary table holds at most one live registration per `(slot, operation)`. Overlapping operations on the
   same key — concurrent raw writes are the standing case — occupy the overflow pool instead, so a registration
   never overwrites or releases another still-pending continuation. The total bound is the sum of the two, and a
   full registry refuses a new registration loudly instead of dropping one. */
#define MAX_RAW_EXTRA MAX_CONN
typedef struct { lean_object *k; uint64_t ticket; uint32_t id; } raw_entry_t;
typedef struct { lean_object *k; uint64_t ticket; uint32_t id; uint32_t idx; uint32_t op; } raw_extra_t;
/* One owner-lane direct raw read slot: the callback, its exact connection identity and private ticket, and a
   tiny atomic spin bit used only to order a foreign exact-ticket withdrawal against owner completion. */
typedef struct { lean_object *k; uint64_t ticket; uint32_t id; int lock; } owner_read_entry_t;

/* Tiny atomic spin lock for one owner-read slot: only a cross-thread exact-ticket withdrawal and owner
   completion contend on the same entry, so an uncontended acquire is one compare-exchange and no blocking
   mutex is involved. */
static void owner_read_lock(owner_read_entry_t *e) {
  int expected = 0;
  while (!__atomic_compare_exchange_n(&e->lock, &expected, 1, 0,
                                      __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
    expected = 0;
    sched_yield();
  }
}

static void owner_read_unlock(owner_read_entry_t *e) {
  __atomic_store_n(&e->lock, 0, __ATOMIC_RELEASE);
}

/* **The owner-only direct slot table.** A direct single-owner connection has at most one raw read and one raw
   write outstanding at a time, so the table has one slot per `(connection index, direction)` and takes no lock:
   only the loop's owner thread registers, takes, clears and sweeps it. It is separate from the raw registry so a
   direct registration never touches `raw_lock` and the general registry keeps its own exact-ticket protocol.
   Entries carry the full generation-bearing connection identity, the high-bit direct stamp, and for a read the
   absolute deadline on the loop's wheel clock (`DIRECT_NO_DEADLINE` when the read is unbounded). The table and
   its compact armed-deadline list are allocated lazily on first use; `direct_drain` frees both. */
#define DIRECT_OPS 2
#define MAX_DIRECT (DIRECT_OPS * MAX_CONN)
#define DIRECT_STAMP_BIT 0x8000000000000000ULL
#define DIRECT_NO_DEADLINE UINT64_MAX
typedef struct {
  lean_object *k;
  uint32_t id;
  uint64_t stamp;
  uint64_t deadline;
} direct_entry_t;

/* **A connection's delivery route, published once.** The runtime installs a connection's route before the
   body's first step and only reads it afterwards, from whichever thread delivers a completion. This cell is
   that one-shot slot: `np_route_cell_publish` fills it and `np_route_cell_acquire` reads it, with an empty
   slot as the unset state every caller already handles. One atomic pointer replaces the lock the route took
   on every delivery.

   The cell is a Lean external object: its data is the pointer below, its value is the Lean `Delivery`
   descriptor, and its finalizer drops the cell's own reference to that descriptor. The reference outlives
   the socket on purpose, because a retained `Conn` or work already parked against one can read the route
   after the connection's native slot is closed and reused. It is dropped exactly once, when the last value
   naming the cell is gone.

   Order. Publication is a compare-exchange against the empty slot with release semantics; a read is an
   acquire load. A reader that observes the pointer therefore observes the whole descriptor it names, and the
   descriptor is fully initialized and immutable before its single publication, so acquire/release is
   sufficient (N1570 7.17.3, 5.1.2.4 paragraph 11) and no sequential consistency is needed. */
typedef struct { lean_object *published; } route_cell_t;

static void route_cell_finalize(void *data);
static void route_cell_foreach(void *data, b_lean_obj_arg fn);

static lean_external_class *g_route_cell_class;
static uv_once_t g_route_cell_once = UV_ONCE_INIT;

static void init_route_cell_class(void) {
  g_route_cell_class = lean_register_external_class(route_cell_finalize, route_cell_foreach);
}

/* Drop the cell's one reference to the descriptor it published, if it published one, then release the cell.
   The descriptor was marked multi-threaded before publication, so this release may run on any thread. */
static void route_cell_finalize(void *data) {
  route_cell_t *cell = (route_cell_t *)data;
  lean_object *d = __atomic_load_n(&cell->published, __ATOMIC_ACQUIRE);
  if (d != NULL) lean_dec(d);
  free(cell);
}

/* Report the descriptor as a Lean object the cell keeps alive, so a traversal that marks the cell's graph
   multi-threaded reaches it too. The callback consumes the reference it is handed and the runtime keeps its
   own reference to the callback, so both are incremented here and the cell's own reference is not moved. */
static void route_cell_foreach(void *data, b_lean_obj_arg fn) {
  route_cell_t *cell = (route_cell_t *)data;
  lean_object *d = __atomic_load_n(&cell->published, __ATOMIC_ACQUIRE);
  if (d == NULL) return;
  lean_inc(d);
  lean_inc(fn);
  lean_apply_1(fn, d);
}

/* A cell with nothing published. It is marked multi-threaded at creation because a `Conn` naming it is
   handed to other carriers, so its count is adjusted on more than one thread. */
LEAN_EXPORT lean_object *np_route_cell_new(void) {
  uv_once(&g_route_cell_once, init_route_cell_class);
  route_cell_t *cell = (route_cell_t *)malloc(sizeof(route_cell_t));
  if (cell == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "Io.Conn: the delivery-route cell could not be allocated")));
  cell->published = NULL;
  lean_object *o = lean_alloc_external(g_route_cell_class, cell);
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* Fill an empty cell. The argument is an owned reference, which the cell keeps; a cell that already holds a
   route refuses the second publication instead of replacing it, releasing the reference it was given. */
LEAN_EXPORT lean_object *np_route_cell_publish(b_lean_obj_arg cell_arg, lean_object *d) {
  route_cell_t *cell = (route_cell_t *)lean_get_external_data(cell_arg);
  /* The descriptor is about to become reachable from other threads, so it and the closures it names are
     marked shared before the release store; every later increment and decrement is atomic. */
  lean_mark_mt(d);
  lean_object *expected = NULL;
  if (__atomic_compare_exchange_n(&cell->published, &expected, d, 0, __ATOMIC_RELEASE, __ATOMIC_RELAXED))
    return lean_io_result_mk_ok(lean_box(0));
  lean_dec(d);
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
    "Io.Conn: the connection's delivery route was published twice")));
}

/* The published route with the caller's own reference, or `none` while the cell is empty. The caller holds
   the cell for the duration of the call, so the reference the cell keeps cannot be dropped between the load
   and the increment. */
LEAN_EXPORT lean_object *np_route_cell_acquire(b_lean_obj_arg cell_arg) {
  route_cell_t *cell = (route_cell_t *)lean_get_external_data(cell_arg);
  lean_object *d = __atomic_load_n(&cell->published, __ATOMIC_ACQUIRE);
  lean_object *r;
  if (d == NULL) {
    r = lean_box(0);
  } else {
    lean_inc(d);
    r = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(r, 0, d);
  }
  return lean_io_result_mk_ok(r);
}

/* **A join cell's one published payload.** A `Join` resolves once, and every later read of a resolved cell is a
   read of this slot: `np_join_value_publish` fills it with a compare-exchange against the empty slot and
   `np_join_value_acquire` loads it with acquire semantics. The waiter mutex stays the coordination point for
   registration and delivery; this cell is what lets the resolved-value read skip it.

   The cell is a Lean external object whose data is the pointer below and whose value is the published `α`.
   The reference it keeps is dropped exactly once, by the finalizer, when the last Lean value naming the cell is
   gone; `foreach` reports the value so a traversal that marks the cell's graph multi-threaded reaches it.

   Order. Publication is a compare-exchange against the empty slot with release semantics and a read is an
   acquire load (N1570 7.17.3p2-p4, 5.1.2.4p10-p11): a reader that observes the pointer observes the whole
   payload the release store was ordered after. The payload never changes after publication, so acquire and
   release suffice and no sequentially consistent operation is needed. A losing publisher drops its reference,
   which is what makes the second writer's value reclaimed rather than leaked. */
typedef struct { lean_object *value; } join_value_cell_t;

static void join_value_cell_finalize(void *data);
static void join_value_cell_foreach(void *data, b_lean_obj_arg fn);

static lean_external_class *g_join_value_cell_class;
static uv_once_t g_join_value_cell_once = UV_ONCE_INIT;

static void init_join_value_cell_class(void) {
  g_join_value_cell_class = lean_register_external_class(join_value_cell_finalize, join_value_cell_foreach);
}

/* Drop the cell's reference to the published value, if there is one, then release the cell. The value was
   marked multi-threaded before publication, so this release may run on any thread. */
static void join_value_cell_finalize(void *data) {
  join_value_cell_t *cell = (join_value_cell_t *)data;
  lean_object *v = __atomic_load_n(&cell->value, __ATOMIC_ACQUIRE);
  if (v != NULL) lean_dec(v);
  free(cell);
}

/* Report the published value as a Lean object the cell keeps alive. The callback consumes the reference it is
   handed and the runtime keeps its own reference to the callback, so both are incremented here; the cell's own
   reference is not moved. */
static void join_value_cell_foreach(void *data, b_lean_obj_arg fn) {
  join_value_cell_t *cell = (join_value_cell_t *)data;
  lean_object *v = __atomic_load_n(&cell->value, __ATOMIC_ACQUIRE);
  if (v == NULL) return;
  lean_inc(v);
  lean_inc(fn);
  lean_apply_1(fn, v);
}

/* An empty cell, marked multi-threaded at creation because its owner is handed to other carriers. */
LEAN_EXPORT lean_object *np_join_value_cell_new(void) {
  uv_once(&g_join_value_cell_once, init_join_value_cell_class);
  join_value_cell_t *cell = (join_value_cell_t *)malloc(sizeof(join_value_cell_t));
  if (cell == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "Task.Join: the value cell could not be allocated")));
  cell->value = NULL;
  lean_object *o = lean_alloc_external(g_join_value_cell_class, cell);
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* Publish `v` into an empty cell, taking ownership of the reference. The value is about to become reachable
   from other threads, so it and everything it names are marked shared before the release store. A cell that
   already holds a value refuses this one: it drops the reference it was handed and reports `false`, and the
   caller decides whether the losing writer is a defect (`Join.resolve`) or the first-wins rule
   (`Join.resolveFirst?`). */
LEAN_EXPORT lean_object *np_join_value_publish(b_lean_obj_arg cell_arg, lean_object *v) {
  join_value_cell_t *cell = (join_value_cell_t *)lean_get_external_data(cell_arg);
  if (!lean_is_scalar(v)) lean_mark_mt(v);
  lean_object *expected = NULL;
  if (__atomic_compare_exchange_n(&cell->value, &expected, v, 0, __ATOMIC_RELEASE, __ATOMIC_RELAXED))
    return lean_io_result_mk_ok(lean_box(1));
  lean_dec(v);
  return lean_io_result_mk_ok(lean_box(0));
}

/* The published value with the caller's own reference, or `none` while the cell is empty. The caller holds
   the cell for the duration of the call, so the reference the cell keeps cannot be dropped between the
   acquire load and the increment. */
LEAN_EXPORT lean_object *np_join_value_acquire(b_lean_obj_arg cell_arg) {
  join_value_cell_t *cell = (join_value_cell_t *)lean_get_external_data(cell_arg);
  lean_object *v = __atomic_load_n(&cell->value, __ATOMIC_ACQUIRE);
  lean_object *r;
  if (v == NULL) {
    r = lean_box(0);
  } else {
    lean_inc(v);
    r = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(r, 0, v);
  }
  return lean_io_result_mk_ok(r);
}

/* **A VM runAsync single-shot completion cell.** One machine completion meets one awaited continuation across
   threads, with no mutex. The cell holds two atomic slots:

   - `result`: NULL while unresolved, then the published value, owned by the cell. A compare-exchange from NULL
     is the first-wins resolution; a losing or duplicate resolve drops its own reference and reports no waiter.
   - `waiter`: NULL while no continuation is parked, then the awaited resume closure, owned by the cell until
     claimed by the resolver or withdrawn by the awaiter. Every claim and every withdrawal is an atomic
     exchange with NULL, so exactly one side moves the closure out.

   The logical states are: empty (both NULL before a park), awaiting (`result` NULL, `waiter` set), and
   resolved (`result` non-NULL, `waiter` NULL or a transient parking/withdrawal overlap). The cell is a Lean
   external object: its finalizer drops both retained references if still present and frees the cell;
   `foreach` reports both so a traversal that marks the cell's graph multi-threaded reaches them. It is marked
   multi-threaded at creation because the completing and awaiting threads differ.

   Order. The resolution CAS, the waiter store, the result loads and the two waiter exchanges are all
   `memory_order_seq_cst`. N1570 7.17.3p5-6 gives all sequentially consistent operations a single total order
   consistent with each operation's modification order, which is what makes the two-slot handshake sound: if
   the awaiter's final result load reads NULL it precedes the resolver's CAS in the total order, so the
   resolver's later waiter exchange follows the awaiter's waiter store and must observe and claim it; if the
   load reads the result, the awaiter tries to withdraw its waiter and the single exchange on `waiter` lets
   exactly one side win. Acquire/release alone (N1570 7.17.3p2-p4, 5.1.2.4p10-p11) does not rule out both
   sides missing the other on the two different slots. Publication still marks a non-scalar value or closure
   multi-threaded before making it reachable through either slot.

   Invariants: `result` never changes after its first CAS; `waiter` is written by at most one await and moved
   out by exactly one exchange (or left for the finalizer if the cell dies unresolved); a resolve claims at
   most one waiter and returns it once. */
typedef struct {
  lean_object *result;
  lean_object *waiter;
} vm_cell_t;

static void vm_cell_finalize(void *data);
static void vm_cell_foreach(void *data, b_lean_obj_arg fn);

static lean_external_class *g_vm_cell_class;
static uv_once_t g_vm_cell_once = UV_ONCE_INIT;

static void init_vm_cell_class(void) {
  g_vm_cell_class = lean_register_external_class(vm_cell_finalize, vm_cell_foreach);
}

/* Drop the cell's retained result and any unclaimed waiter, then release the cell. Both were marked
   multi-threaded before publication, so these releases may run on any thread. */
static void vm_cell_finalize(void *data) {
  vm_cell_t *cell = (vm_cell_t *)data;
  lean_object *r = __atomic_load_n(&cell->result, __ATOMIC_ACQUIRE);
  if (r != NULL) lean_dec(r);
  lean_object *w = __atomic_load_n(&cell->waiter, __ATOMIC_ACQUIRE);
  if (w != NULL) lean_dec(w);
  free(cell);
}

/* Report the cell's retained result and waiter as Lean objects the cell keeps alive, so a traversal that
   marks the cell's graph multi-threaded reaches them too. The callback consumes the reference it is handed
   and the runtime keeps its own reference to the callback, so both are incremented here and the cell's own
   references are not moved. */
static void vm_cell_foreach(void *data, b_lean_obj_arg fn) {
  vm_cell_t *cell = (vm_cell_t *)data;
  lean_object *r = __atomic_load_n(&cell->result, __ATOMIC_ACQUIRE);
  if (r != NULL) {
    lean_inc(r);
    lean_inc(fn);
    lean_apply_1(fn, r);
  }
  lean_object *w = __atomic_load_n(&cell->waiter, __ATOMIC_ACQUIRE);
  if (w != NULL) {
    lean_inc(w);
    lean_inc(fn);
    lean_apply_1(fn, w);
  }
}

/* An empty cell, marked multi-threaded at creation because the completing and awaiting threads differ. */
LEAN_EXPORT lean_object *np_vm_cell_new(void) {
  uv_once(&g_vm_cell_once, init_vm_cell_class);
  vm_cell_t *cell = (vm_cell_t *)malloc(sizeof(vm_cell_t));
  if (cell == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "VM.runAsync: the completion cell could not be allocated")));
  cell->result = NULL;
  cell->waiter = NULL;
  lean_object *o = lean_alloc_external(g_vm_cell_class, cell);
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* Resolve first-wins, taking ownership of `v`. A successful CAS publishes `v` as the cell's result and
   reports `none` unless a waiter was already parked; then the single exchange moves that waiter out and
   returns it as `some waiter`, so the caller invokes it on the resolving thread exactly once. A duplicate
   resolution loses the CAS, drops `v`, and reports `none`. The published result is marked multi-threaded
   before the exchange, so the resolving thread and any later reader share it safely. */
LEAN_EXPORT lean_object *np_vm_cell_resolve(b_lean_obj_arg cell_arg, lean_object *v) {
  vm_cell_t *cell = (vm_cell_t *)lean_get_external_data(cell_arg);
  if (!lean_is_scalar(v)) lean_mark_mt(v);
  lean_object *expected = NULL;
  if (!__atomic_compare_exchange_n(&cell->result, &expected, v, 0,
                                   __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
    lean_dec(v);
    return lean_io_result_mk_ok(lean_box(0));
  }
  lean_object *w = __atomic_exchange_n(&cell->waiter, NULL, __ATOMIC_SEQ_CST);
  if (w == NULL)
    return lean_io_result_mk_ok(lean_box(0));
  lean_object *r = lean_alloc_ctor(1, 1, 0);
  lean_ctor_set(r, 0, w);
  return lean_io_result_mk_ok(r);
}

/* Park `resume`, taking ownership of it, or return the already-published result as `some result` (owning a
   reference and dropping the unused resume). The first load takes the fast path of an already-resolved cell;
   otherwise the resume is stored in `waiter` and the result is loaded again. A second NULL load means the
   waiter is parked and the resolver's later exchange will claim it. A non-NULL second load races with the
   resolver: the single exchange on `waiter` decides whether this call withdraws its own resume and runs it
   with the result, or the resolver already claimed it and will run it. The resume is marked multi-threaded
   before it becomes reachable through `waiter`. */
LEAN_EXPORT lean_object *np_vm_cell_await(b_lean_obj_arg cell_arg, lean_object *resume) {
  vm_cell_t *cell = (vm_cell_t *)lean_get_external_data(cell_arg);
  lean_object *r = __atomic_load_n(&cell->result, __ATOMIC_SEQ_CST);
  if (r != NULL) {
    lean_dec(resume);
    lean_inc(r);
    lean_object *some = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(some, 0, r);
    return lean_io_result_mk_ok(some);
  }
  if (!lean_is_scalar(resume)) lean_mark_mt(resume);
  __atomic_store_n(&cell->waiter, resume, __ATOMIC_SEQ_CST);
  r = __atomic_load_n(&cell->result, __ATOMIC_SEQ_CST);
  if (r == NULL)
    return lean_io_result_mk_ok(lean_box(0));
  lean_object *w = __atomic_exchange_n(&cell->waiter, NULL, __ATOMIC_SEQ_CST);
  if (w == NULL)
    return lean_io_result_mk_ok(lean_box(0));
  lean_dec(w);
  lean_inc(r);
  lean_object *some = lean_alloc_ctor(1, 1, 0);
  lean_ctor_set(some, 0, r);
  return lean_io_result_mk_ok(some);
}

/* **A 64-bit atomic cell shared by Lean threads.** The scheduler's per-worker readiness bits are written by a
   pusher on whatever thread delivers work and read by a parking carrier under the shared cell's lock, so the
   word itself must be atomic rather than a `List Bool` in a mutex-guarded structure. This cell is that word: an
   ordinary `uint64_t` touched only through the `__atomic_*` builtins, never through a plain load or store.

   The cell is a Lean external object whose data is the malloc'd word and whose finalizer frees it when the
   last Lean value naming it is gone; it holds no Lean references, so its foreach has nothing to report. It is
   marked multi-threaded at creation because its owner is handed to other carriers: the Lean type is a plain
   `opaque`, carries no lock, and every read and write may run on any thread.

   Order. The three orders used here are the ones N1570 7.17.3p2-p4 defines: `memory_order_relaxed`,
   `memory_order_release` and `memory_order_acquire`. A release store and an acquire load do not by themselves
   promise that the load observes the store: the synchronizes-with edge exists only when the load reads the
   value the release store wrote, or a value in that store's release sequence (N1570 5.1.2.4p10-p11), so a
   caller that needs that edge must arrange for exactly that read rather than rely on the two operations being
   ordered in time. What the callers here use instead is the ordering their mutexes provide; the atomic word
   itself needs no sequentially consistent operation, which would make every access a full fence.
   `fetch_add` is an atomic read-modify-write whose prior-value result N1570 7.17.7.5p3-p4 specifies; with
   `memory_order_relaxed` it orders nothing of its own and is not a synchronization operation (N1570 7.17.3p2,
   5.1.2.4p5): it is a prior-value counter only, not a publication. Data visibility requires a separate
   release/acquire protocol on some location; if the increment itself must carry data, use a future
   release/acquire-ordered RMW variant. */
typedef struct { uint64_t value; } atomic_u64_t;

static void atomic_u64_finalize(void *data);
static void atomic_u64_foreach(void *data, b_lean_obj_arg fn);

static lean_external_class *g_atomic_u64_class;
static uv_once_t g_atomic_u64_once = UV_ONCE_INIT;

static void init_atomic_u64_class(void) {
  g_atomic_u64_class = lean_register_external_class(atomic_u64_finalize, atomic_u64_foreach);
}

/* Free the word the last Lean value naming this cell held. The finalizer may run on any thread: the cell has
   no Lean references and its storage is the external object's own. */
static void atomic_u64_finalize(void *data) {
  free(data);
}

/* The cell holds no Lean objects, so a traversal has nothing to visit. `fn` is borrowed and the runtime keeps
   its own reference, so an empty traversal consumes nothing. */
static void atomic_u64_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

/* A cell holding `initial`. Marked multi-threaded at creation because a carrier hands it to other threads. */
LEAN_EXPORT lean_object *np_atomic_u64_new(uint64_t initial) {
  uv_once(&g_atomic_u64_once, init_atomic_u64_class);
  atomic_u64_t *cell = (atomic_u64_t *)malloc(sizeof(atomic_u64_t));
  if (cell == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "Runtime.AtomicUInt64: the atomic cell could not be allocated")));
  __atomic_store_n(&cell->value, initial, __ATOMIC_RELAXED);
  lean_object *o = lean_alloc_external(g_atomic_u64_class, cell);
  lean_mark_mt(o);
  return lean_io_result_mk_ok(o);
}

/* Acquire load: a reader that observes a value stored with `np_atomic_u64_store_release` also observes every
   ordinary write that store was ordered after. */
LEAN_EXPORT uint64_t np_atomic_u64_load_acquire(b_lean_obj_arg cell_arg) {
  atomic_u64_t *cell = (atomic_u64_t *)lean_get_external_data(cell_arg);
  return __atomic_load_n(&cell->value, __ATOMIC_ACQUIRE);
}

/* Release store: everything this thread wrote before the call is visible to a thread whose acquire load reads
   the stored value. */
LEAN_EXPORT lean_object *np_atomic_u64_store_release(b_lean_obj_arg cell_arg, uint64_t value) {
  atomic_u64_t *cell = (atomic_u64_t *)lean_get_external_data(cell_arg);
  __atomic_store_n(&cell->value, value, __ATOMIC_RELEASE);
  return lean_box(0);
}

/* Relaxed read-modify-write, returning the value the cell held before the addition. It is a counter only; it
   does not publish or acquire other writes. See the ordering discussion above. */
LEAN_EXPORT uint64_t np_atomic_u64_fetch_add_relaxed(b_lean_obj_arg cell_arg, uint64_t delta) {
  atomic_u64_t *cell = (atomic_u64_t *)lean_get_external_data(cell_arg);
  return __atomic_fetch_add(&cell->value, delta, __ATOMIC_RELAXED);
}

/* **Checked increment: the prior value, or `UINT64_MAX` with the word left unchanged.** A compare-exchange loop
   rather than `fetch_add`, because the caller must never be handed a wrapped value: once the word holds
   `UINT64_MAX` there is no prior value left to return, so every later call reports `UINT64_MAX` -- a sentinel no
   successful call can return, since a success returns the value it exchanged from, which is at most
   `UINT64_MAX - 1`. The word is written only by a successful exchange, so an exhausted word stays at
   `UINT64_MAX` and the refusal repeats unchanged.

   Both the load and the exchange are `memory_order_relaxed`: the result is a prior-value counter and an
   exhaustion test only, so the operation orders nothing and publishes nothing (N1570 7.17.3p2, 5.1.2.4p5).
   Uniqueness of successful results is the exchange itself: each success moves the word from exactly the loaded
   value it returns to that value plus one, so two successes cannot return the same prior. */
static uint64_t atomic_u64_increment_checked_on(atomic_u64_t *cell) {
  uint64_t cur = __atomic_load_n(&cell->value, __ATOMIC_RELAXED);
  for (;;) {
    if (cur == UINT64_MAX)
      return UINT64_MAX;
    uint64_t expected = cur;
    if (__atomic_compare_exchange_n(&cell->value, &expected, cur + 1, 0,
                                    __ATOMIC_RELAXED, __ATOMIC_RELAXED))
      return cur;
    /* A concurrent exchange moved the word; `expected` holds what it moved to. Re-check that value for
       exhaustion rather than assuming the one loaded above is still there. */
    cur = expected;
  }
}

/* The checked increment on a caller-owned cell, so a fixture can drive it on a word it seeded. */
LEAN_EXPORT uint64_t np_atomic_u64_increment_checked(b_lean_obj_arg cell_arg) {
  return atomic_u64_increment_checked_on((atomic_u64_t *)lean_get_external_data(cell_arg));
}

/* **The process-wide registration-ticket source.** The word holds the last low-half ticket issued (0 before
   the first), and is touched only through the `__atomic_*` builtins. `np_ticket_next` returns the next
   nonzero ticket in `1..0x7FFFFFFFFFFFFFFF`, never reusing one and never wrapping, or 0 once every ticket in
   that range has been issued. Both the load and the exchange are relaxed: a ticket is a prior-value counter
   only and the call publishes nothing. The compare-exchange loop gives uniqueness: each success moves the
   word from the value it read to that value plus one, so two callers cannot receive the same ticket, and a
   caller that sees the cap returns 0 without advancing the word past it. No lock, no allocation. */
#define NP_TICKET_CAP 0x7FFFFFFFFFFFFFFFULL
static uint64_t g_ticket_next = 0;

LEAN_EXPORT uint64_t np_ticket_next(void) {
  uint64_t cur = __atomic_load_n(&g_ticket_next, __ATOMIC_RELAXED);
  for (;;) {
    if (cur >= NP_TICKET_CAP)
      return 0;
    uint64_t expected = cur;
    if (__atomic_compare_exchange_n(&g_ticket_next, &expected, cur + 1, 0,
                                    __ATOMIC_RELAXED, __ATOMIC_RELAXED))
      return cur + 1;
    /* A concurrent exchange moved the word; re-check the value it moved to against the cap. */
    cur = expected;
  }
}

/* **One loop context.** Every mutable part of the shim lives here: the libuv loop and its handles, the
   connection slot table, the submission queue, the event queue, the raw completion registry, the resolve
   slots and request table, the signal watcher, and the timing wheel timer. The default context below is what
   every legacy `np_uv_*` export drives; a context made by `np_uv_ctx_new` has the same state and is driven by
   the `np_uv_ctx_*` exports. The two share only one thing -- the process-wide connection-generation source,
   because a connection identity must be unequal across contexts as well as across slot reuse. */
struct loop_ctx {
  /* This context's opaque-identity registry entry, or NULL for the static default context. It is valid for as
     long as the storage is: the entry is released only after every admitted call and callback has retired. */
  ctx_entry *reg;
  uv_loop_t *loop;
  uv_tcp_t server;
  /* A filesystem-path listener's handle, or NULL while this context has none. Only one listening handle is
     live at a time: `listening` says one exists, and exactly one of `pipe_server` and the embedded TCP
     `server` names it. */
  uv_pipe_t *pipe_server;
  /* The path the live filesystem listener was bound to (empty when none is recorded), and the identity that
     directory entry had right after the bind. Written only by the loop's owner thread, like `pipe_server`. */
  char pipe_path[108];
  dev_t pipe_dev;
  ino_t pipe_ino;
  int server_ref; /* one live-use reference while the embedded listening handle exists */
  uv_async_t async;
  uv_timer_t wheel_timer;
  int wheel_timer_up;
  uv_signal_t signal;
  int signal_up;
  int signal_ref; /* one live-use reference while the signal watcher exists */
  int signal_repeating;
  conn_t conns[MAX_CONN];
  /* UDP datagram handles, kept apart from the stream connection table. */
  udp_t udps[MAX_UDP];
  /* Pollable descriptor sources, kept apart from the stream connection and datagram tables. */
  src_t srcs[MAX_IO_SOURCE];
  /* Completed source read results awaiting the loop-thread take during dispatch. */
  src_result_t *src_results;
  /* Per-slot peer snapshot, indexed like `conns`. Its publish, clear and copy all take `sub_lock`, so a
     foreign reader copies a coherent record without touching connection state. */
  peer_snap_t peers[MAX_CONN];
  /* Per-slot peer-credential snapshot, indexed like `conns` and published, cleared and copied under the same
     `sub_lock`. */
  unix_cred_snap_t creds[MAX_CONN];
  /* The original key-only raw registry (NR2): one replaceable entry per `(slot, operation)`, unchanged. */
  lean_object *raw_legacy[MAX_RAW];
  size_t raw_legacy_count;
  /* The ticketed registry: fixed key-indexed primary entries plus an overflow pool for overlapping
     registrations on the same key, all taken only by their exact identity and ticket. */
  raw_entry_t raw[MAX_RAW];
  raw_extra_t raw_extra[MAX_RAW_EXTRA];
  size_t raw_extra_count;
  size_t raw_live_count;
  uv_mutex_t raw_lock;
  int raw_up;
  /* Acquire-loaded mirrors of `raw_live_count != 0` and `raw_legacy_count != 0`, published under `raw_lock`
     after every count change so `np_uv_ctx_poll_status` can read them without taking the lock. */
  int raw_live_mirror;
  int raw_legacy_mirror;
  /* Set under `raw_lock` at every stop publication and cleared under `raw_lock` only when `destroy_loop`
     closes the loop and resets `stopping`. Ticketed registration admission checks it under `raw_lock`, so a
     registration admitted before stop is inserted and later drained while one that arrives after is refused. */
  int raw_closed;
  /* The lazily allocated owner-lane direct raw read slot array, one entry per connection slot. The owner
     thread stores a callback under the entry's tiny spin lock; a foreign withdrawal takes it under the same
     lock by exact identity and ticket. `owner_read_live_mirror` is an atomic live count whose nonzero value
     `np_uv_ctx_poll_status` exposes as bit 34 so the driver keeps polling while a read is outstanding. Slots
     are cleared by `direct_drain` and `np_ctx_direct_take_all` but the array itself is retained until final
     context storage release in `ctx_free_impl`, so an already-admitted foreign take never observes a freed
     array. */
  owner_read_entry_t *owner_reads;
  uint64_t owner_read_live_mirror;
  /* The lazy owner-only direct slot table and its compact list of armed read slots. `direct_live_count` is
     maintained by every owner-thread insert/remove, and the two counters are relaxed atomics read only by the
     read-only per-loop observation. */
  direct_entry_t *direct;
  uint32_t *direct_deadlines;
  size_t direct_deadline_n;
  size_t direct_live_count;
  uint64_t direct_stamp_seq;
  uint64_t direct_hits;
  uint64_t direct_fallbacks;
  /* Internal direct teardown gate: `direct_closing` is set once a teardown drain owns the table, and
     `direct_active` counts owner-thread direct-table accesses in flight. Every direct entry point enters by
     incrementing `direct_active` and re-checking `direct_closing` (refusing once closed) and leaves before
     returning; `np_ctx_direct_take_all` sets `direct_closing` and waits for `direct_active` to reach zero
     before touching the table, then publishes `direct_drain_done` once it has cleared the table so a live
     query after close can read the actual emptied table without reopening admission. All gate operations are
     sequentially consistent and lock-free, so the owner-only direct fast path takes no blocking lock. */
  int direct_closing;
  int direct_active;
  int direct_drain_done;
  /* Each event records its kind, connection, argument, the private registration ticket it belongs to, and the
     loop epoch current when it was queued. The public drain still yields the established (kind, conn, arg)
     prefix; the private ticketed drain appends the ticket words, and both drop records from an earlier epoch. */
  uint64_t (*ev)[5];
  size_t ev_cap;
  int ev_n;
  int ev_dropped;
  /* The default context is stopped and restarted (a listener bind retires the previous loop), while a created
     context is released instead. This counter, advanced once per new loop and never wrapped, is the fence that
     keeps a previous loop's queued events and results out of the restarted one. */
  uint64_t epoch;
  /* Set while this context's loop thread is inside a *non-blocking* iteration. */
  int loop_running;
  submit_t sub[MAX_SUBMIT];
  int sub_head, sub_n;
  /* Acquire-loaded mirror of `sub_head < sub_n`, written under `sub_lock` after every queue insertion or
     removal. It only says that the queue may hold work; a stale true bit costs a locked empty check. */
  int sub_pending;
  /* Submission slots reserved for the commit of a move in flight (guarded by `sub_lock`). Every ordinary
     admission counts them, so a reserved slot cannot be taken by other work before the target consumes it. */
  int sub_reserved;
  uv_mutex_t sub_lock;
  int mutex_up;
  uint64_t cnt[8];
  uint64_t last_report_ms;
  int ops_report;
  /* The NETUV_RAW_CHECK debug switch, read once when this context's locks are initialised so raw
     registrations do not scan the environment per operation. */
  int raw_check;
  int stopping;
  /* Acquire-loaded mirror of `stopping`, written under `sub_lock` alongside every `stopping` assignment, so
     the loop thread can test for a stop without taking the lifecycle lock. */
  int stopping_mirror;
  int listening;
  /* How this context's listening handle was obtained: 0 none, 1 SO_REUSEPORT, 2 plain listener (the
     fallback acceptor's own socket, which it alone accepts from). */
  int listener_mode;
  /* The fallback group route. One context owns the sole listening handle and its `on_conn` callback; each
     accepted socket's descriptor is duplicated and queued to a target context round-robin, whose owner opens
     it as a normal connection slot. `accept_target_ids` holds only opaque target identities, filled before the
     callback is installed and immutable while `accept_armed` is set, so a stale target cannot route through a
     reused allocator address. */
  uint64_t accept_target_ids[MAX_ACCEPT_TARGETS];
  int accept_target_count;
  int accept_target_rr;
  int accept_dispatch;
  int accept_armed;
  /* A target rejects a queued descriptor once its accept side is stopped, so a shutdown never turns an
     already-accepted socket into a connection nobody will serve. */
  int accepts_stopped;
  int async_up;
  /* The loop thread's park state and the pending wake request, both guarded by `sub_lock`. `parked` is set
     while the loop thread is inside a blocking poll; `wake_pending` records a submission or explicit wake
     raised while it is not parked, so the loop sees it before it can enter a blocking poll. */
  int parked;
  int wake_pending;
  uv_mutex_t res_lock;
  int res_lock_up;
  uint64_t res_started, res_live, res_late;
  /* Acquire-loaded mirror of `res_live`, published under `res_lock` after every change. */
  uint64_t res_live_mirror;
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
  /* Acquire-loaded mirror of `res_cancel_n > 0`, written under `resint_lock` with every list change. */
  int res_cancel_pending;
  resolve_slot_t resolved[MAX_RESOLVE];
  resolve_req_t *res_requests[MAX_RESOLVE_REQ];
  /* Child processes, kept apart from the connection table: a `uv_process_t` handle has its own callbacks and
     its own lifetime, and a live one may never be closed (that is a zombie libuv cannot reap). */
  proc_t procs[MAX_PROC];
  /* Spawn results awaiting the spawn event's Lean handler, one per submitted spawn. */
  proc_result_t proc_results[MAX_PROC_RESULT];
};

/* The legacy single-loop API drives this context. It is the only context that is not heap allocated, so the
   zero initialisation the static object starts with is the same "nothing is up yet" state every other context
   is created in. */
static loop_ctx g_default_ctx = { .ops_report = -1 };

/* Whether one more ordinary submission fits, counting the slots moves have reserved for their commits. A queue
   check that ignored `sub_reserved` could consume a reservation and make a commit refuse after its target
   already adopted the descriptor. The caller holds `sub_lock`. */
static int submit_room(loop_ctx *ctx) {
  return ctx->sub_n + ctx->sub_reserved < MAX_SUBMIT;
}

/* Refresh the queue's lock-free presence mirror. Every queue insertion and removal holds `sub_lock` and calls
   this, so an acquire load that returns 0 proves the queue held no submission at that moment; a stale 1 is
   safe because the reader still takes the lock and finds the authoritative range. */
static void sub_publish_locked(loop_ctx *ctx) {
  __atomic_store_n(&ctx->sub_pending, ctx->sub_head < ctx->sub_n, __ATOMIC_RELEASE);
}

/* Assign the stop flag and publish its acquire-readable mirror. Every write of `ctx->stopping` happens under
   `sub_lock` (or while the context has no lock and is single-threaded during construction/teardown). */
static void stopping_set_locked(loop_ctx *ctx, int v) {
  ctx->stopping = v;
  __atomic_store_n(&ctx->stopping_mirror, v, __ATOMIC_RELEASE);
}

/* Request that the loop thread observe a queued submission or wake. The caller holds `sub_lock`. The loop
   thread decides parking under this same lock: while it is parked, an async send ends the blocking poll;
   while it is not parked, the pending bit stops it from entering a blocking poll before it rechecks the
   queue, stop and events. The loop pointer and async readiness are checked under the lock that publishes,
   closes and clears them, so no send targets a closed handle or a freed loop. */
static void sub_wake_locked(loop_ctx *ctx) {
  if (ctx->loop == NULL || !ctx->async_up) return;
  if (ctx->parked) uv_async_send(&ctx->async);
  else ctx->wake_pending = 1;
}

/* Refresh the cancel-list mirror under `resint_lock` after any change to `res_cancel_n`. */
static void res_cancel_publish_locked(loop_ctx *ctx) {
  __atomic_store_n(&ctx->res_cancel_pending, ctx->res_cancel_n > 0, __ATOMIC_RELEASE);
}

/* **Opaque context identities.** A handle `np_uv_ctx_new` returns is an identity, never a storage address: a
   process-wide registry maps each identity to its context, so a caller can hold and compare a handle without
   learning anything about the storage behind it. One shared, monotonically increasing counter issues them, so
   a successful creation always names a greater identity than every successful creation before it; an identity
   is dropped when its context is released and is never issued again, so a later context cannot inherit it even
   when the allocator hands it the same storage. When no further nonzero identity can be issued, creation
   refuses with the existing failure value 0 and stays refused instead of wrapping. Handle 0 keeps naming the
   static default context, which the registry does not hold. */

/* **The owner record a nonzero context publishes exactly once.** The private Lean binding's native
   `np_uv_ctx_bind_owner` fills this record completely and only then stores its address in `ctx_entry.owner`
   with a release store; a reader acquire-loads that address, so it observes either no owner or one fully
   initialized record and never a half-published one. The record is immutable after publication.

   The record carries a context reference instead of being a bare thread id: `uses` is one reference counted in
   `reg->uses`, taken before the release store and released only when the record retires. While the record is
   published, the context storage it names therefore cannot be released, and a reader that has admitted a call
   holds its own reference for the length of the read, so neither the record nor the storage under it can be
   freed while a reader is using it. */
struct ctx_owner {
  uv_thread_t tid; /* the one thread that may drive and release the context */
  ctx_entry *reg;  /* the entry whose use count carries this record's reference */
  size_t uses;     /* that reference: 1 while the record is published */
};

typedef struct ctx_entry {
  uint64_t id;
  loop_ctx *ctx;
  /* Admitted export calls and live asynchronous operations that may still touch `ctx`. All accesses are atomic:
     admission increments it under `g_ctx_lock` after checking `sealed`, while release decrements it without the
     lock. The free path seals the entry so no new admission enters, waits for the admitted calls to retire,
     retires the loop, then requires the callbacks to have retired before releasing the storage. While an owner
     record is published, `uses` also carries the record's own reference; the drain excludes it, because the
     record is not an admitted call and only the successful free path retires it. */
  size_t uses;
  size_t callbacks;
  /* Atomic flag under `g_ctx_lock` writes: no new use may be admitted; one free owns the teardown. Release
     tests it with an atomic load so the unsealed path takes no lock. */
  int sealed;
  /* How many `ctx_release` calls are still touching this entry. Release increments it before its atomic `uses`
     decrement and decrements it as its last access; the free path waits until it is zero before releasing the
     entry, so a lock-free release can never observe freed storage. */
  size_t release_gate;
  /* The immutable owner record, or NULL while the context is unbound. It is published exactly once, under
     `g_ctx_lock`, by native `np_uv_ctx_bind_owner`; no loop-affine call claims it implicitly. Handle 0 is never
     registered and never bound. */
  ctx_owner *owner;
} ctx_entry;

/* **Thread-local bound-owner cache.** A fixed-size per-thread map from a nonzero handle to the entry the
   calling thread is the published owner of. It is populated only by the thread that successfully publishes or
   already holds the context's owner record (`np_uv_ctx_bind_owner`) or by a locked admission whose owner check
   named the calling thread, and a matching entry is removed only on the owning thread's complete teardown
   before the entry and context storage are freed. Because only the owner thread can free a bound context (a
   non-owner free refuses before sealing) and the owner thread is inside the call, a cache hit on that thread
   proves the entry alive and the caller its owner without taking `g_ctx_lock`; a hit that observes `sealed`
   still falls back to the locked path, and a miss is always resolved by the authoritative registry. Handle ids
   are never reused, so a stale handle cannot alias a later context. */
#define CTX_TLS_CACHE_SLOTS 8
typedef struct ctx_tls_entry {
  uint64_t handle;
  ctx_entry *entry;
} ctx_tls_entry;

static _Thread_local ctx_tls_entry tls_ctx_cache[CTX_TLS_CACHE_SLOTS];

static ctx_entry *ctx_tls_find(uint64_t handle) {
  if (handle == 0) return NULL;
  for (int i = 0; i < CTX_TLS_CACHE_SLOTS; i++)
    if (tls_ctx_cache[i].handle == handle) return tls_ctx_cache[i].entry;
  return NULL;
}

/* Whether `ref` is in this thread's cache. An entry here was placed only by this thread after it was proven the
   published owner of the context, so membership itself is the ownership proof. */
static int ctx_tls_contains(ctx_entry *ref) {
  if (ref == NULL) return 0;
  for (int i = 0; i < CTX_TLS_CACHE_SLOTS; i++)
    if (tls_ctx_cache[i].entry == ref && tls_ctx_cache[i].handle == ref->id) return 1;
  return 0;
}

static void ctx_tls_put(uint64_t handle, ctx_entry *e) {
  if (handle == 0 || e == NULL) return;
  for (int i = 0; i < CTX_TLS_CACHE_SLOTS; i++)
    if (tls_ctx_cache[i].handle == handle && tls_ctx_cache[i].entry == e) return;
  for (int i = 0; i < CTX_TLS_CACHE_SLOTS; i++) {
    if (tls_ctx_cache[i].entry == NULL) {
      tls_ctx_cache[i].handle = handle;
      tls_ctx_cache[i].entry = e;
      return;
    }
  }
  /* Full: evict one slot. A later hit on the evicted context simply misses and takes the authoritative path. */
  tls_ctx_cache[0].handle = handle;
  tls_ctx_cache[0].entry = e;
}

static void ctx_tls_remove(ctx_entry *e) {
  if (e == NULL) return;
  for (int i = 0; i < CTX_TLS_CACHE_SLOTS; i++) {
    if (tls_ctx_cache[i].entry == e) {
      tls_ctx_cache[i].handle = 0;
      tls_ctx_cache[i].entry = NULL;
    }
  }
}

/* Stable heap entries, because `loop_ctx` keeps a back-pointer to its own entry while the pointer array may be
   reallocated. An entry is freed only after the context storage it names has been released. */
static ctx_entry **g_ctx_entries;
static size_t g_ctx_entries_cap;
static size_t g_ctx_entries_n;
static uint64_t g_ctx_next_id = 1;
static int g_ctx_ids_exhausted;
static uv_mutex_t g_ctx_lock;
static uv_cond_t g_ctx_cond;
static int g_ctx_lock_up;
static int g_ctx_cond_up;
static uv_once_t g_ctx_lock_once = UV_ONCE_INIT;

static void init_ctx_registry(void) {
  g_ctx_lock_up = (uv_mutex_init(&g_ctx_lock) == 0);
  g_ctx_cond_up = g_ctx_lock_up && (uv_cond_init(&g_ctx_cond) == 0);
}

/* The entry for `id`, or NULL. The caller holds `g_ctx_lock`. */
static ctx_entry *ctx_entry_find(uint64_t id) {
  for (size_t i = 0; i < g_ctx_entries_n; i++)
    if (g_ctx_entries[i]->id == id) return g_ctx_entries[i];
  return NULL;
}

static int ctx_owner_check(ctx_entry *ref);

/* Admit one handle-taking call. Handle 0 names the static default context, which keeps its existing behavior
   and is never registered, sealed or reference counted. For a nonzero handle the identity is resolved and its
   live-use reference taken in one critical section, so the returned storage cannot be released before the
   caller drops the reference. Returns 0 for a stale, already-released or sealed handle; the caller must not
   touch context storage then. */
static int ctx_acquire(uint64_t handle, loop_ctx **out, ctx_entry **ref) {
  if (handle == 0) { *out = &g_default_ctx; *ref = NULL; return 1; }
  /* Owner-thread fast path: a cache hit proves this thread is the context's bound owner, so no other thread can
     seal or free it while this call runs. The acquire load of `sealed` rejects a partial teardown (which keeps
     the entry and cache); the relaxed increment is safe because the free that could race a use count can only
     run on this same thread, which is inside this call. */
  ctx_entry *cached = ctx_tls_find(handle);
  if (cached != NULL && !__atomic_load_n(&cached->sealed, __ATOMIC_ACQUIRE)) {
    __atomic_fetch_add(&cached->uses, 1, __ATOMIC_RELAXED);
    *out = cached->ctx;
    *ref = cached;
    return 1;
  }
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  if (!g_ctx_lock_up) return 0;
  uv_mutex_lock(&g_ctx_lock);
  ctx_entry *e = ctx_entry_find(handle);
  if (e == NULL || __atomic_load_n(&e->sealed, __ATOMIC_ACQUIRE)) {
    uv_mutex_unlock(&g_ctx_lock);
    return 0;
  }
  __atomic_fetch_add(&e->uses, 1, __ATOMIC_SEQ_CST);
  *out = e->ctx;
  *ref = e;
  uv_mutex_unlock(&g_ctx_lock);
  /* Cache the entry only when the locked path proved this thread the published owner; foreign and unbound
     callers keep taking the locked path. */
  if (ctx_owner_check(e)) ctx_tls_put(handle, e);
  return 1;
}

/* Whether the context's published owner record names the calling thread. The caller holds a live use of the
   context, so the entry and the record it publishes cannot be retired while this reads them. The record is
   read with one acquire load and no lock: it is immutable after publication, so the load observes either no
   owner or one complete record. A NULL entry is the static default context, which is never owned. */
static int ctx_owner_check(ctx_entry *ref) {
  if (ref == NULL) return 1;
  /* A cache entry is placed only by the thread its context is bound to, so finding `ref` in this thread's
     cache proves ownership without touching the owner record. Foreign threads hold no entry and compare the
     published record below. */
  if (ctx_tls_contains(ref)) return 1;
  ctx_owner *owner = __atomic_load_n(&ref->owner, __ATOMIC_ACQUIRE);
  if (owner == NULL) return 0;
  uv_thread_t self = uv_thread_self();
  return uv_thread_equal(&owner->tid, &self) != 0;
}

/* Whether every admitted call has retired. The published owner record's own context reference is not an
   admitted call: the free path holds it and releases it only when it retires the record, so the drain excludes
   it. The caller holds `g_ctx_lock`. */
static int ctx_uses_retired(ctx_entry *e) {
  ctx_owner *owner = __atomic_load_n(&e->owner, __ATOMIC_ACQUIRE);
  return __atomic_load_n(&e->uses, __ATOMIC_ACQUIRE) == (owner != NULL ? owner->uses : 0);
}

/* Drop an admitted call's reference. A NULL entry is the default context, which holds none. The unsealed path
   is lock-free: the release gate is raised before the atomic decrement and lowered as the last touch of the
   entry, so the free path's gate check covers every access a release makes. Only when the entry is already
   sealed (teardown) does release take `g_ctx_lock` and broadcast, so the waiting free sees the retired count.
   The sequentially consistent operations order the gate, the use count and the seal check so a free that
   observes a retired count either also observes the gate or waits for the release's broadcast. */
static void ctx_release(ctx_entry *ref) {
  if (ref == NULL) return;
  __atomic_fetch_add(&ref->release_gate, 1, __ATOMIC_SEQ_CST);
  __atomic_fetch_sub(&ref->uses, 1, __ATOMIC_SEQ_CST);
  if (__atomic_load_n(&ref->sealed, __ATOMIC_SEQ_CST)) {
    uv_mutex_lock(&g_ctx_lock);
    if (__atomic_load_n(&ref->sealed, __ATOMIC_ACQUIRE) && ctx_uses_retired(ref))
      uv_cond_broadcast(&g_ctx_cond);
    uv_mutex_unlock(&g_ctx_lock);
  }
  __atomic_fetch_sub(&ref->release_gate, 1, __ATOMIC_SEQ_CST);
}

/* Admit one loop-affine call on a nonzero handle without ever claiming ownership. The registry lock resolves
   the identity and takes the live-use reference, so the storage cannot be released while the call runs; the
   published owner record is then read without that lock, with the use just taken keeping its storage alive for
   the comparison. Native `np_uv_ctx_bind_owner` is the only linearization point that publishes an owner, so an
   accidental first call cannot bind a context that its Lean loop has not bound yet. A wrong owner and an
   unbound context are both reported as an owner refusal, separately from a stale/sealed handle, so the export
   can raise the owner-affinity `IO.Error` without touching loop state. Handle 0 is the static default context
   and is exempt: it is never bound and never refused for owner affinity. */
static int ctx_admit_affine(uint64_t handle, loop_ctx **out, ctx_entry **ref, int *owner_refused) {
  *owner_refused = 0;
  *out = NULL;
  *ref = NULL;
  if (handle == 0) { *out = &g_default_ctx; return 1; }
  /* Owner-thread fast path: the cache holds only contexts bound to the calling thread, so the hit both proves
     ownership (skipping `ctx_owner_check`) and guarantees no other thread can seal/free the entry while this
     call runs. A sealed hit falls back to the locked refusal path. */
  ctx_entry *cached = ctx_tls_find(handle);
  if (cached != NULL && !__atomic_load_n(&cached->sealed, __ATOMIC_ACQUIRE)) {
    __atomic_fetch_add(&cached->uses, 1, __ATOMIC_RELAXED);
    *out = cached->ctx;
    *ref = cached;
    return 1;
  }
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  if (!g_ctx_lock_up) return 0;
  uv_mutex_lock(&g_ctx_lock);
  ctx_entry *e = ctx_entry_find(handle);
  if (e == NULL || __atomic_load_n(&e->sealed, __ATOMIC_ACQUIRE)) {
    uv_mutex_unlock(&g_ctx_lock);
    return 0;
  }
  __atomic_fetch_add(&e->uses, 1, __ATOMIC_SEQ_CST);
  uv_mutex_unlock(&g_ctx_lock);
  if (!ctx_owner_check(e)) {
    ctx_release(e);
    *owner_refused = 1;
    return 0;
  }
  /* The locked path proved this thread the owner; cache it for later owner-thread admissions. */
  ctx_tls_put(handle, e);
  *out = e->ctx;
  *ref = e;
  return 1;
}

/* Protect one asynchronous operation that can call back into `ctx` after the export that started it returned.
   The free path retires the loop and requires these to fall to zero before releasing storage, so a callback
   never observes freed memory. The static default context keeps its old behavior: no reference. */
static void ctx_cb_acquire(loop_ctx *ctx) {
  if (ctx == NULL || ctx->reg == NULL) return;
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  if (!g_ctx_lock_up) return;
  uv_mutex_lock(&g_ctx_lock);
  ctx->reg->callbacks++;
  uv_mutex_unlock(&g_ctx_lock);
}

static void ctx_cb_release(loop_ctx *ctx) {
  if (ctx == NULL || ctx->reg == NULL) return;
  uv_mutex_lock(&g_ctx_lock);
  if (ctx->reg->callbacks > 0) ctx->reg->callbacks--;
  if (ctx->reg->callbacks == 0 && __atomic_load_n(&ctx->reg->sealed, __ATOMIC_ACQUIRE))
    uv_cond_broadcast(&g_ctx_cond);
  uv_mutex_unlock(&g_ctx_lock);
}

/* Issue the next identity for `ctx`, or 0 when the identity space is exhausted or the registry cannot grow.
   The caller releases `ctx` on 0. UINT64_MAX is issued and then exhaustion is recorded, so the counter never
   wraps to 0 or to an identity already issued. */
static uint64_t ctx_id_assign(loop_ctx *ctx) {
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  /* Without the drain condition the context could never be released, so refuse creation instead. */
  if (!g_ctx_lock_up || !g_ctx_cond_up) return 0;
  uint64_t id = 0;
  uv_mutex_lock(&g_ctx_lock);
  if (!g_ctx_ids_exhausted) {
    if (g_ctx_entries_n == g_ctx_entries_cap) {
      size_t cap = g_ctx_entries_cap == 0 ? 4 : g_ctx_entries_cap * 2;
      ctx_entry **grown = realloc(g_ctx_entries, cap * sizeof(*grown));
      if (grown != NULL) {
        g_ctx_entries = grown;
        g_ctx_entries_cap = cap;
      }
    }
    ctx_entry *e = (g_ctx_entries_n < g_ctx_entries_cap) ? malloc(sizeof(*e)) : NULL;
    if (e != NULL) {
      e->id = g_ctx_next_id;
      e->ctx = ctx;
      __atomic_store_n(&e->uses, 0, __ATOMIC_SEQ_CST);
      e->callbacks = 0;
      __atomic_store_n(&e->sealed, 0, __ATOMIC_SEQ_CST);
      __atomic_store_n(&e->release_gate, 0, __ATOMIC_SEQ_CST);
      e->owner = NULL;
      id = e->id;
      g_ctx_entries[g_ctx_entries_n++] = e;
      ctx->reg = e;
      if (id == UINT64_MAX) g_ctx_ids_exhausted = 1;
      else g_ctx_next_id = id + 1;
    }
  }
  uv_mutex_unlock(&g_ctx_lock);
  return id;
}

/* Remove the entry for `id`/`ctx` from the registry and return it for release. The caller holds g_ctx_lock. */
static ctx_entry *ctx_entry_remove(uint64_t id, loop_ctx *ctx) {
  for (size_t i = 0; i < g_ctx_entries_n; i++) {
    ctx_entry *e = g_ctx_entries[i];
    if (e->id == id && e->ctx == ctx) {
      g_ctx_entries[i] = g_ctx_entries[g_ctx_entries_n - 1];
      g_ctx_entries_n--;
      return e;
    }
  }
  return NULL;
}

/* Admit a handle-taking export. `ctx` is the context storage and `ctx_ref` the registry reference to release;
   handle 0 yields the static default context with no reference. A refused admission goes straight to the
   export's failure value, which must not touch context storage. */
#define CTX_ADMIT(handle) \
  loop_ctx *ctx = NULL; \
  ctx_entry *ctx_ref = NULL; \
  if (!ctx_acquire((handle), &ctx, &ctx_ref))

/* The same admission for an export that touches loop state (a driver, a bind, or a listener install). A
   non-default context must already have been bound by native `np_uv_ctx_bind_owner`; an unbound context or a
   wrong owner is refused with the owner-affinity `IO.Error` rather than the export's ordinary failure value. */
#define CTX_ADMIT_AFFINE(handle, failure_value) \
  loop_ctx *ctx = NULL; \
  ctx_entry *ctx_ref = NULL; \
  int ctx_owner_refused = 0; \
  if (!ctx_admit_affine((handle), &ctx, &ctx_ref, &ctx_owner_refused)) { \
    if (ctx_owner_refused) return ctx_owner_error(); \
    return (failure_value); \
  }

/* Evaluate the result exactly once while `ctx_ref` is still held, then drop the reference and return only the
   saved result. Evaluating after the release would let the free path tear the context down under the
   expression (a listener-mode read, a queued submission, `destroy_loop`) and use freed storage. */
#define CTX_RETURN(value) do { \
  lean_object *ctx_result = (value); \
  ctx_release(ctx_ref); \
  return ctx_result; \
} while (0)

/* The owner-affinity failure a wrong-owner loop-affine export returns. It is a genuine `IO.Error`, so the Lean
   call surface keeps `IO UInt32` and the drained-success `0` stays unambiguous. */
static lean_object *ctx_owner_error(void) {
  return lean_io_result_mk_error(lean_mk_io_user_error(
    lean_mk_string("Io.CarrierLoop: a loop is driven only by its owning carrier thread")));
}

/* A generation is advanced for every slot allocation. The public ID uses 20 generation bits and 12 slot bits,
   so a queued event from a previous occupant cannot name a new occupant of the same slot before the 20-bit
   generation counter wraps. The counter is process-wide rather than per context, so allocations of the same
   slot in different contexts receive distinct generations until wrap. */
static uint32_t g_conn_gen = 1;
#define CONN_IDX_MASK 0xFFFu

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
  ctx->raw_check = getenv("NETUV_RAW_CHECK") != NULL ? 1 : 0;
  if (uv_mutex_init(&ctx->sub_lock) == 0) ctx->mutex_up = 1;
  if (uv_mutex_init(&ctx->raw_lock) == 0) ctx->raw_up = 1;
  if (uv_mutex_init(&ctx->res_lock) == 0) ctx->res_lock_up = 1;
  if (uv_mutex_init(&ctx->resint_lock) == 0) ctx->resint_up = 1;
}

static void init_default_locks(void) { init_ctx_locks(&g_default_ctx); }
static uv_once_t g_default_locks_once = UV_ONCE_INIT;

/* Lazily allocate the owner-read slot array. Only the context's owner thread calls this, and the array pointer
   is published release/acquire so a foreign withdrawal thread observes a fully zeroed array or none. */
static owner_read_entry_t *owner_reads_ensure(loop_ctx *ctx) {
  owner_read_entry_t *arr = __atomic_load_n(&ctx->owner_reads, __ATOMIC_ACQUIRE);
  if (arr != NULL) return arr;
  arr = malloc((size_t)MAX_CONN * sizeof(*arr));
  if (arr == NULL) return NULL;
  memset(arr, 0, (size_t)MAX_CONN * sizeof(*arr));
  __atomic_store_n(&ctx->owner_reads, arr, __ATOMIC_RELEASE);
  return arr;
}

/* Drop one live owner-read count. Every caller holds the entry lock for the slot whose callback it just
   cleared, and admission raises the count under that same slot lock before publishing the callback. The
   guarded compare-exchange keeps a teardown/foreign race from underflowing the aggregate mirror. */
static void owner_read_live_dec(loop_ctx *ctx) {
  uint64_t cur = __atomic_load_n(&ctx->owner_read_live_mirror, __ATOMIC_ACQUIRE);
  for (;;) {
    if (cur == 0) return;
    if (__atomic_compare_exchange_n(&ctx->owner_read_live_mirror, &cur, cur - 1, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
  }
}

static void ensure_ctx_locks(loop_ctx *ctx) {
  if (ctx == &g_default_ctx) uv_once(&g_default_locks_once, init_default_locks);
}

/* Capture a newly established connection's peer address on the loop thread and publish it for the foreign
   getters. A refused `getpeername` publishes no valid record: the capture is one-time and is not retried. */
static void peer_snapshot_capture(loop_ctx *ctx, conn_t *c) {
  if (c->idx < 0 || c->idx >= MAX_CONN || !ctx->mutex_up) return;
  struct sockaddr_storage ss;
  socklen_t len = sizeof(ss);
  unsigned char packed[19];
  size_t n = 0;
  if (uv_tcp_getpeername(&c->handle, (struct sockaddr *)&ss, &len) == 0)
    n = pack_sockaddr_bytes((const struct sockaddr *)&ss, packed);
  uv_mutex_lock(&ctx->sub_lock);
  peer_snap_t *p = &ctx->peers[c->idx];
  p->valid = (n != 0);
  p->full_id = c->id;
  memset(p->packed, 0, sizeof(p->packed));
  if (n != 0) memcpy(p->packed, packed, n);
  uv_mutex_unlock(&ctx->sub_lock);
}

/* Clear a slot's peer record before the slot is released or reused, so a retained identity for the previous
   occupant cannot read the next occupant's address. */
static void peer_snapshot_clear(loop_ctx *ctx, uint32_t idx) {
  if (idx >= MAX_CONN || !ctx->mutex_up) return;
  uv_mutex_lock(&ctx->sub_lock);
  peer_snap_t *p = &ctx->peers[idx];
  p->valid = 0;
  p->full_id = 0;
  memset(p->packed, 0, sizeof(p->packed));
  uv_mutex_unlock(&ctx->sub_lock);
}

/* Copy one slot's peer record under its lock. Returns 1 when the copied record is valid. */
static int peer_snapshot_copy(loop_ctx *ctx, uint32_t idx, peer_snap_t *out) {
  if (idx >= MAX_CONN || !ctx->mutex_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  *out = ctx->peers[idx];
  uv_mutex_unlock(&ctx->sub_lock);
  return out->valid;
}

/* Capture a newly established connection's peer credentials on the loop thread and publish them for the
   foreign getter. The descriptor is read locally through `uv_fileno` and never exposed; a failed `getsockopt`
   records its errno and no credential value. A build without `SO_PEERCRED` records the unsupported status
   instead of zero credentials. */
static void unix_cred_snapshot_capture(loop_ctx *ctx, conn_t *c) {
  if (c->idx < 0 || c->idx >= MAX_CONN || !ctx->mutex_up) return;
  unix_cred_snap_t rec;
  memset(&rec, 0, sizeof(rec));
  rec.valid = 1;
  rec.full_id = c->id;
#if defined(SO_PEERCRED)
  uv_os_fd_t fd = (uv_os_fd_t)-1;
  int fr = uv_fileno(conn_handle(c), &fd);
  if (fr != 0 || (int)fd < 0) {
    rec.status = UNIX_CRED_UNAVAILABLE;
    rec.reason = UNIX_CRED_REASON_FILENO;
    rec.err = fr != 0 ? -fr : EBADF;
  } else {
    struct ucred uc;
    socklen_t len = sizeof(uc);
    memset(&uc, 0, sizeof(uc));
    if (getsockopt((int)fd, SOL_SOCKET, SO_PEERCRED, &uc, &len) != 0) {
      rec.status = UNIX_CRED_UNAVAILABLE;
      rec.reason = UNIX_CRED_REASON_GETSOCKOPT;
      rec.err = errno;
    } else if (len != sizeof(uc)) {
      rec.status = UNIX_CRED_UNAVAILABLE;
      rec.reason = UNIX_CRED_REASON_GETSOCKOPT;
      rec.err = EIO;
    } else {
      rec.status = UNIX_CRED_OK;
      rec.uid = (uint32_t)uc.uid;
      rec.gid = (uint32_t)uc.gid;
      rec.pid = (uint32_t)uc.pid;
    }
  }
#else
  rec.status = UNIX_CRED_UNSUPPORTED;
  rec.reason = UNIX_CRED_REASON_NONE;
  rec.err = 0;
#endif
  uv_mutex_lock(&ctx->sub_lock);
  ctx->creds[c->idx] = rec;
  uv_mutex_unlock(&ctx->sub_lock);
}

/* Clear a slot's peer-credential record before the slot is released or reused, so a retained identity for the
   previous occupant cannot read the next occupant's credentials. */
static void unix_cred_snapshot_clear(loop_ctx *ctx, uint32_t idx) {
  if (idx >= MAX_CONN || !ctx->mutex_up) return;
  uv_mutex_lock(&ctx->sub_lock);
  memset(&ctx->creds[idx], 0, sizeof(ctx->creds[idx]));
  uv_mutex_unlock(&ctx->sub_lock);
}

/* Copy one slot's peer-credential record under its lock. Returns 1 when the copied record is valid. */
static int unix_cred_snapshot_copy(loop_ctx *ctx, uint32_t idx, unix_cred_snap_t *out) {
  if (idx >= MAX_CONN || !ctx->mutex_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  *out = ctx->creds[idx];
  uv_mutex_unlock(&ctx->sub_lock);
  return out->valid;
}
/* The one key mapping the raw registry uses: `(slot, operation)` to `slot * RAW_OPS + operation`. It is
   injective over every supported pair (slot < MAX_CONN, operation < RAW_OPS), cannot overflow the table, and
   refuses anything outside that range, so two different operations or connections can never share an entry. */
static int raw_index(uint32_t idx, uint32_t op, size_t *out) {
  if (idx >= MAX_CONN || op >= RAW_OPS) return 0;
  *out = (size_t)idx * RAW_OPS + (size_t)op;
  return 1;
}

/* Publish the raw registry's lock-free liveness mirrors after any count change. The caller holds `raw_lock`. */
static void raw_publish_locked(loop_ctx *ctx) {
  __atomic_store_n(&ctx->raw_live_mirror, ctx->raw_live_count != 0, __ATOMIC_RELEASE);
  __atomic_store_n(&ctx->raw_legacy_mirror, ctx->raw_legacy_count != 0, __ATOMIC_RELEASE);
}

/* Validate the ticketed registry's occupancy accounting under `raw_lock` when `NETUV_RAW_CHECK` is set. The
   overflow count must equal the number of occupied overflow slots, and the occupied primary plus overflow
   count must equal `raw_live_count`. */
static void raw_occupancy_check(loop_ctx *ctx) {
  if (!ctx->raw_check) return;
  size_t primary = 0;
  size_t extra = 0;
  for (size_t i = 0; i < MAX_RAW; i++) if (ctx->raw[i].k != NULL) primary++;
  for (size_t i = 0; i < MAX_RAW_EXTRA; i++) if (ctx->raw_extra[i].k != NULL) extra++;
  if (extra != ctx->raw_extra_count || primary + extra != ctx->raw_live_count) {
    fprintf(stderr,
            "raw registry occupancy mismatch: extra_count=%zu extra_slots=%zu primary=%zu live=%zu\n",
            ctx->raw_extra_count, extra, primary, ctx->raw_live_count);
    abort();
  }
}

/* Contract: `k` is an owned Lean reference (extern arguments are owned; the compiler inserts an increment when a
   value is used again), so this function either stores it or decrements it -- never both, never neither. A
   refusal is reported as 0 so the Lean caller fails loudly rather than leaving the operation stranded.

   The entry carries the registration's private ticket. Registrations never replace one another: the primary
   table holds one live entry per `(slot, operation)` and the overflow pool holds every additional live one for
   that key, so overlapping operations on one connection retain their own continuations until each is taken by
   its exact ticket. A full registry refuses the new registration (0) without discarding any existing entry.
   Ticket 0 names no registration and is refused here, because it could never be matched exactly by a
   completion. */
LEAN_EXPORT lean_object *np_ctx_raw_register_t(uint64_t handle, uint32_t conn, uint32_t op,
                                               uint64_t ticket, lean_object *k) {
  CTX_ADMIT(handle) { lean_dec(k); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  uint32_t idx = conn & CONN_IDX_MASK;
  size_t i = 0;
  /* A listener's accept-side keepalive registration has no connection identity; every completion-bearing
     operation must name a nonzero one. Ticket 0 never names a registration. */
  if ((conn == 0 && op != 0) || ticket == 0 || !raw_index(idx, op, &i) || !ctx->raw_up) {
    if (ctx->raw_check) fprintf(stderr, "raw_register refused: conn=%u op=%u ticket=%llu up=%d max=%d\n",
                                conn, op, (unsigned long long)ticket, ctx->raw_up, MAX_RAW);
    lean_dec(k);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  if (ctx->raw_check) {
    if (lean_is_scalar(k)) { lean_dec(k); CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0))); }
  }
  /* A ticketed registration belongs to one loop incarnation. `raw_lock` is the admission linearization point
     with stop publication: `raw_closed` is set under `raw_lock` inside the stop-publication section, so a
     registration that wins the lock before stop is inserted and later drained by `raw_drain`, while one that
     arrives after observes `raw_closed` and is refused. A continuation is therefore never admitted after the
     drain that would have settled it. */
  int placed = 0;
  uv_mutex_lock(&ctx->raw_lock);
  if (!ctx->raw_closed) {
    raw_entry_t *entry = &ctx->raw[i];
    if (entry->k == NULL) {
      if (!lean_is_scalar(k)) lean_mark_mt(k);
      entry->k = k;
      entry->ticket = ticket;
      entry->id = conn;
      placed = 1;
    } else if (entry->ticket != ticket || entry->id != conn) {
      for (size_t j = 0; j < MAX_RAW_EXTRA; j++) {
        raw_extra_t *extra = &ctx->raw_extra[j];
        if (extra->k == NULL) {
          if (!lean_is_scalar(k)) lean_mark_mt(k);
          extra->k = k;
          extra->ticket = ticket;
          extra->id = conn;
          extra->idx = idx;
          extra->op = op;
          ctx->raw_extra_count++;
          placed = 1;
          break;
        }
      }
    }
  }
  if (placed) { ctx->raw_live_count++; raw_occupancy_check(ctx); raw_publish_locked(ctx); }
  uv_mutex_unlock(&ctx->raw_lock);
  if (!placed) {
    /* A duplicate key/ticket or a full registry is a loud refusal; no live continuation is dropped. */
    lean_dec(k);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

LEAN_EXPORT lean_object *np_ctx_raw_count_t(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  size_t n = 0;
  if (ctx->raw_up) { uv_mutex_lock(&ctx->raw_lock); n = ctx->raw_live_count; uv_mutex_unlock(&ctx->raw_lock); }
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)n)));
}

/* The original key-only raw registry. Its slot-index key, replace-on-register and key-only take semantics are
   unchanged; the ticketed registry above is the separate, private one the runtime uses. */
LEAN_EXPORT lean_object *np_ctx_raw_register(uint64_t handle, uint32_t idx, uint32_t op, lean_object *k) {
  CTX_ADMIT(handle) { lean_dec(k); return lean_io_result_mk_ok(lean_box_uint32(0)); }
  size_t i = 0;
  if (!raw_index(idx, op, &i) || !ctx->raw_up) {
    lean_dec(k);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  uv_mutex_lock(&ctx->raw_lock);
  if (ctx->raw_closed) {
    uv_mutex_unlock(&ctx->raw_lock);
    lean_dec(k);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  lean_object *old = ctx->raw_legacy[i];
  if (!lean_is_scalar(k)) lean_mark_mt(k);
  if (old == NULL) { ctx->raw_legacy_count++; raw_publish_locked(ctx); }
  ctx->raw_legacy[i] = k;
  uv_mutex_unlock(&ctx->raw_lock);
  if (old) lean_dec(old);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

LEAN_EXPORT lean_object *np_ctx_raw_take(uint64_t handle, uint32_t idx, uint32_t op) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  size_t i = 0;
  lean_object *k = NULL;
  if (raw_index(idx, op, &i) && ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    k = ctx->raw_legacy[i];
    if (k != NULL) {
      ctx->raw_legacy[i] = NULL;
      ctx->raw_legacy_count--;
      raw_publish_locked(ctx);
    }
    uv_mutex_unlock(&ctx->raw_lock);
  }
  lean_object *r;
  if (k != NULL) { r = lean_alloc_ctor(1, 1, 0); lean_ctor_set(r, 0, k); }
  else           { r = lean_alloc_ctor(0, 0, 0); }
  CTX_RETURN(lean_io_result_mk_ok(r));
}

/* The private ticket-0 event take: the key-only entry may be consulted only while the event's full
   generation-bearing identity still names the live slot, so a stale legacy event cannot consume a successor's
   registration. `np_ctx_raw_take` keeps its unchanged slot-keyed behavior for the public API. */
LEAN_EXPORT lean_object *np_ctx_raw_take0(uint64_t handle, uint32_t full_id, uint32_t op) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  ensure_ctx_locks(ctx);
  uint32_t idx = full_id & CONN_IDX_MASK;
  int current = 0;
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    current = full_id != 0 && idx < MAX_CONN && ctx->conns[idx].used && ctx->conns[idx].id == full_id;
    uv_mutex_unlock(&ctx->sub_lock);
  }
  size_t i = 0;
  lean_object *k = NULL;
  if (current && raw_index(idx, op, &i) && ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    k = ctx->raw_legacy[i];
    if (k != NULL) {
      ctx->raw_legacy[i] = NULL;
      ctx->raw_legacy_count--;
      raw_publish_locked(ctx);
    }
    uv_mutex_unlock(&ctx->raw_lock);
  }
  lean_object *r;
  if (k != NULL) { r = lean_alloc_ctor(1, 1, 0); lean_ctor_set(r, 0, k); }
  else           { r = lean_alloc_ctor(0, 0, 0); }
  CTX_RETURN(lean_io_result_mk_ok(r));
}

LEAN_EXPORT lean_object *np_ctx_raw_count(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  size_t n = 0;
  if (ctx->raw_up) { uv_mutex_lock(&ctx->raw_lock); n = ctx->raw_legacy_count; uv_mutex_unlock(&ctx->raw_lock); }
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)n)));
}

/* Release every registration still held at loop teardown: those continuations can never run, and dropping
   them here is what keeps a stop/restart from leaking them. */
static void raw_drain(loop_ctx *ctx) {
  if (!ctx->raw_up) return;
  uv_mutex_lock(&ctx->raw_lock);
  /* Teardown closes admission for the raw registry; only a complete `destroy_loop` that resets `stopping`
     clears this again, so a partial teardown keeps registrations refused. */
  ctx->raw_closed = 1;
  for (size_t i = 0; i < MAX_RAW; i++) {
    if (ctx->raw_legacy[i] != NULL) {
      lean_dec(ctx->raw_legacy[i]);
      ctx->raw_legacy[i] = NULL;
    }
  }
  ctx->raw_legacy_count = 0;
  for (size_t i = 0; i < MAX_RAW; i++) {
    if (ctx->raw[i].k != NULL) {
      lean_dec(ctx->raw[i].k);
      ctx->raw[i].k = NULL;
      ctx->raw[i].ticket = 0;
      ctx->raw[i].id = 0;
    }
  }
  for (size_t i = 0; i < MAX_RAW_EXTRA; i++) {
    if (ctx->raw_extra[i].k != NULL) {
      lean_dec(ctx->raw_extra[i].k);
      ctx->raw_extra[i].k = NULL;
      ctx->raw_extra[i].ticket = 0;
      ctx->raw_extra[i].id = 0;
      ctx->raw_extra[i].idx = 0;
      ctx->raw_extra[i].op = 0;
    }
  }
  ctx->raw_extra_count = 0;
  ctx->raw_live_count = 0;
  raw_occupancy_check(ctx);
  raw_publish_locked(ctx);
  uv_mutex_unlock(&ctx->raw_lock);
}

/* Take one registration only when its stored ticket is exactly the caller's: a completion or withdrawal from a
   retired registration therefore finds nothing instead of consuming a successor's same-key entry. */
LEAN_EXPORT lean_object *np_ctx_raw_take_t(uint64_t handle, uint32_t conn, uint32_t op, uint64_t ticket) {
  CTX_ADMIT(handle) {
    lean_object *none = lean_alloc_ctor(0, 0, 0);
    return lean_io_result_mk_ok(none);
  }
  uint32_t idx = conn & CONN_IDX_MASK;
  size_t i = 0;
  lean_object *k = NULL;
  if (conn != 0 && ticket != 0 && raw_index(idx, op, &i) && ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    raw_entry_t *entry = &ctx->raw[i];
    if (entry->k != NULL && entry->ticket == ticket && entry->id == conn) {
      k = entry->k;
      entry->k = NULL;
      entry->ticket = 0;
      entry->id = 0;
      ctx->raw_live_count--;
    } else if (ctx->raw_extra_count != 0) {
      for (size_t j = 0; j < MAX_RAW_EXTRA; j++) {
        raw_extra_t *extra = &ctx->raw_extra[j];
        if (extra->k != NULL && extra->ticket == ticket && extra->id == conn &&
            extra->idx == idx && extra->op == op) {
          k = extra->k;
          extra->k = NULL;
          extra->ticket = 0;
          extra->id = 0;
          extra->idx = 0;
          extra->op = 0;
          ctx->raw_extra_count--;
          ctx->raw_live_count--;
          break;
        }
      }
    }
    if (k != NULL) { raw_occupancy_check(ctx); raw_publish_locked(ctx); }
    uv_mutex_unlock(&ctx->raw_lock);
  }
  lean_object *r;
  if (k != NULL) { r = lean_alloc_ctor(1, 1, 0); lean_ctor_set(r, 0, k); }
  else           { r = lean_alloc_ctor(0, 0, 0); }
  CTX_RETURN(lean_io_result_mk_ok(r));
}

/* Take every ticketed raw registration still held, so teardown can settle the operations behind them instead of
   simply dropping their continuations. The legacy key-only registry is separate and keeps its original
   teardown behavior. The array holds the closures; no key or ticket is exposed. */
LEAN_EXPORT lean_object *np_ctx_raw_take_all(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  /* The snapshot buffer is sized for the whole table, independent of the live count, so a concurrent
     registration can neither make it too small nor race its capacity. On allocation failure the registry is
     left untouched and the failure is loud; nothing is discarded without a buffer to carry it. */
  lean_object **taken = malloc((size_t)(MAX_RAW + MAX_RAW_EXTRA) * sizeof(*taken));
  if (taken == NULL && ctx->raw_up)
    CTX_RETURN(lean_io_result_mk_error(lean_mk_io_user_error(
      lean_mk_string("Io: the raw registry could not be drained at teardown"))));
  size_t n = 0;
  if (ctx->raw_up && taken != NULL) {
    uv_mutex_lock(&ctx->raw_lock);
    /* Teardown closes ticketed raw admission atomically with taking the entries, so a registration racing
       the drain is refused rather than published after it. A complete loop destroy (`destroy_loop`) and the
       publication of a fresh loop (`ensure_loop`) clear this again. */
    ctx->raw_closed = 1;
    for (size_t i = 0; i < MAX_RAW; i++) {
      if (ctx->raw[i].k != NULL) {
        taken[n++] = ctx->raw[i].k;
        ctx->raw[i].k = NULL;
        ctx->raw[i].ticket = 0;
        ctx->raw[i].id = 0;
      }
    }
    for (size_t i = 0; i < MAX_RAW_EXTRA; i++) {
      if (ctx->raw_extra[i].k != NULL) {
        taken[n++] = ctx->raw_extra[i].k;
        ctx->raw_extra[i].k = NULL;
        ctx->raw_extra[i].ticket = 0;
        ctx->raw_extra[i].id = 0;
        ctx->raw_extra[i].idx = 0;
        ctx->raw_extra[i].op = 0;
      }
    }
    ctx->raw_extra_count = 0;
    ctx->raw_live_count = 0;
    raw_occupancy_check(ctx);
    raw_publish_locked(ctx);
    uv_mutex_unlock(&ctx->raw_lock);
  }
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(n));
  for (size_t i = 0; i < n; i++) arr = lean_array_push(arr, taken[i]);
  free(taken);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

LEAN_EXPORT lean_object *np_ctx_raw_live_t(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box(0));
  int live = 0;
  if (ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    live = ctx->raw_live_count != 0;
    uv_mutex_unlock(&ctx->raw_lock);
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box(live)));
}

LEAN_EXPORT lean_object *np_ctx_raw_live(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box(0));
  int live = 0;
  if (ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    live = ctx->raw_legacy_count != 0;
    uv_mutex_unlock(&ctx->raw_lock);
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box(live)));
}

/* **The direct slot table's owner-only protocol.**
   `direct_index` maps `(full id, direction)` to the one slot table entry for it (direction 0 is read, 1 is
   write); the slot's stored full id still has to match the event exactly. `direct_ensure` lazily allocates the
   table and its armed-deadline list; allocation failure refuses the registration. `direct_deadline_remove`
   compacts the armed-deadline list when a read slot is taken or cleared, and `direct_validate` checks the
   bookkeeping under `NETUV_RAW_CHECK`. All of these run on the loop owner thread, except where noted for the two
   relaxed counters. */
static int direct_index(uint32_t full_id, uint32_t op, size_t *out) {
  uint32_t idx = full_id & CONN_IDX_MASK;
  if (idx >= MAX_CONN || op >= DIRECT_OPS) return 0;
  *out = (size_t)idx * DIRECT_OPS + (size_t)op;
  return 1;
}

static int direct_ensure(loop_ctx *ctx) {
  if (ctx->direct != NULL) return 1;
  direct_entry_t *table = malloc((size_t)MAX_DIRECT * sizeof(*table));
  if (table == NULL) return 0;
  uint32_t *deadlines = malloc((size_t)MAX_CONN * sizeof(*deadlines));
  if (deadlines == NULL) {
    free(table);
    return 0;
  }
  memset(table, 0, (size_t)MAX_DIRECT * sizeof(*table));
  ctx->direct = table;
  ctx->direct_deadlines = deadlines;
  ctx->direct_deadline_n = 0;
  ctx->direct_live_count = 0;
  return 1;
}

static void direct_deadline_remove(loop_ctx *ctx, size_t slot) {
  for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
    if (ctx->direct_deadlines[i] == (uint32_t)slot) {
      ctx->direct_deadline_n--;
      ctx->direct_deadlines[i] = ctx->direct_deadlines[ctx->direct_deadline_n];
      return;
    }
  }
}

static void direct_validate(loop_ctx *ctx) {
  if (!ctx->raw_check) return;
  if (ctx->direct == NULL) {
    if (ctx->direct_live_count != 0 || ctx->direct_deadline_n != 0) {
      fprintf(stderr, "direct table invariant: absent table with live=%zu deadlines=%zu\n",
              ctx->direct_live_count, ctx->direct_deadline_n);
      abort();
    }
    return;
  }
  size_t live = 0, armed = 0;
  for (size_t i = 0; i < MAX_DIRECT; i++) {
    if (ctx->direct[i].k != NULL) {
      live++;
      if (ctx->direct[i].deadline != DIRECT_NO_DEADLINE) armed++;
    }
  }
  if (live != ctx->direct_live_count || armed != ctx->direct_deadline_n) {
    fprintf(stderr, "direct table invariant: live=%zu/%zu armed=%zu/%zu\n",
            live, ctx->direct_live_count, armed, ctx->direct_deadline_n);
    abort();
  }
  for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
    uint32_t slot = ctx->direct_deadlines[i];
    if (slot >= MAX_DIRECT || ctx->direct[slot].k == NULL ||
        ctx->direct[slot].deadline == DIRECT_NO_DEADLINE) {
      fprintf(stderr, "direct table invariant: deadline list entry %u is not an armed slot\n", slot);
      abort();
    }
    for (size_t j = 0; j < i; j++) {
      if (ctx->direct_deadlines[j] == slot) {
        fprintf(stderr, "direct table invariant: deadline list repeats slot %u\n", slot);
        abort();
      }
    }
  }
}

/* **Direct teardown gate.** The owner-thread direct fast path takes no blocking lock: a direct-table access
   increments `direct_active` and re-checks `direct_closing`, refusing new admission once a teardown drain has
   closed it. `np_ctx_direct_take_all` closes admission with a sequentially consistent compare-exchange and
   waits for active accesses to retire before taking the table. The owner's increment/check pair and the
   drain's close/wait pair are all sequentially consistent, so in their single total order either the drain
   observes the active access and waits, or the access observes closing and backs out without touching the
   table. */
static int direct_gate_enter(loop_ctx *ctx) {
  if (__atomic_load_n(&ctx->direct_closing, __ATOMIC_ACQUIRE)) return 0;
  __atomic_fetch_add(&ctx->direct_active, 1, __ATOMIC_SEQ_CST);
  if (__atomic_load_n(&ctx->direct_closing, __ATOMIC_SEQ_CST)) {
    __atomic_fetch_sub(&ctx->direct_active, 1, __ATOMIC_SEQ_CST);
    return 0;
  }
  return 1;
}

static void direct_gate_leave(loop_ctx *ctx) {
  __atomic_fetch_sub(&ctx->direct_active, 1, __ATOMIC_SEQ_CST);
}

static void direct_gate_reset(loop_ctx *ctx) {
  __atomic_store_n(&ctx->direct_drain_done, 0, __ATOMIC_SEQ_CST);
  __atomic_store_n(&ctx->direct_active, 0, __ATOMIC_SEQ_CST);
  __atomic_store_n(&ctx->direct_closing, 0, __ATOMIC_SEQ_CST);
}

/* **Per-connection owner-lane write-order guard.** The word's high half names the connection's full public
   identity, its low half carries a pending count of queued write-order records (bits 0..30) and the eager
   claim bit (bit 31). Every submission that writes, shuts down, closes or moves a connection takes the word
   before its record becomes visible, and every applied or dropped record releases it; the owner-thread eager
   export claims it with one compare-exchange against the exact identity so a queued record is never overtaken
   or reordered, and a stale identity or reused slot never inherits the previous occupant's count. */
#define CONN_WRITE_CLAIM 0x80000000u
#define CONN_WRITE_PENDING 0x7fffffffu
#define OWNER_WRITE_MAX_IOV 64u
#define OWNER_WRITE_DECLINE 0xffffffffffffffffULL
#define OWNER_WRITE_ERR_TAG (1ULL << 32)

static int conn_write_order_kind(int kind) {
  return kind == SUB_WRITE || kind == SUB_WRITEV || kind == SUB_SHUTDOWN ||
         kind == SUB_CLOSE || kind == SUB_REHOME || kind == SUB_REHOME_COMMIT;
}

#define CONN_READ_CLAIM 0x80000000u
#define CONN_READ_PENDING 0x7fffffffu

static int conn_read_order_kind(int kind) {
  return kind == SUB_READ || kind == SUB_SHUTDOWN ||
         kind == SUB_CLOSE || kind == SUB_REHOME || kind == SUB_REHOME_COMMIT;
}

/* Count one queued read-order record for this exact identity, when the slot still carries it. */
static void conn_read_pending_inc(loop_ctx *ctx, uint32_t idx, uint32_t full_id) {
  if (ctx == NULL || !ctx->mutex_up || full_id == 0 || idx >= MAX_CONN) return;
  conn_t *c = &ctx->conns[idx];
  uint64_t g = __atomic_load_n(&c->read_guard, __ATOMIC_ACQUIRE);
  for (;;) {
    if ((uint32_t)(g >> 32) != full_id) return;
    if (((uint32_t)g & CONN_READ_PENDING) == CONN_READ_PENDING) return;
    uint64_t next = g + 1;
    if (__atomic_compare_exchange_n(&c->read_guard, &g, next, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
  }
}

/* Release one applied or dropped read-order record's count, only while the identity still matches. */
static void conn_read_pending_dec(loop_ctx *ctx, uint32_t idx, uint32_t full_id) {
  if (ctx == NULL || full_id == 0 || idx >= MAX_CONN) return;
  conn_t *c = &ctx->conns[idx];
  uint64_t g = __atomic_load_n(&c->read_guard, __ATOMIC_ACQUIRE);
  for (;;) {
    if ((uint32_t)(g >> 32) != full_id) return;
    if (((uint32_t)g & CONN_READ_PENDING) == 0) return;
    uint64_t next = g - 1;
    if (__atomic_compare_exchange_n(&c->read_guard, &g, next, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
  }
}

/* Claim the eager read order for `full_id`: succeeds only on an idle guard naming that exact identity. */
static int conn_read_claim(conn_t *c, uint32_t full_id) {
  uint64_t expected = ((uint64_t)full_id) << 32;
  return __atomic_compare_exchange_n(&c->read_guard, &expected,
                                     expected | (uint64_t)CONN_READ_CLAIM, 0,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

/* Release the eager read claim while preserving any queued records admitted after the claim. */
static void conn_read_unclaim(conn_t *c) {
  __atomic_fetch_and(&c->read_guard, ~((uint64_t)CONN_READ_CLAIM), __ATOMIC_ACQ_REL);
}

/* Count one queued write-order record for this exact identity, when the slot still carries it. */
static void conn_write_pending_inc(loop_ctx *ctx, uint32_t idx, uint32_t full_id) {
  if (ctx == NULL || !ctx->mutex_up || full_id == 0 || idx >= MAX_CONN) return;
  conn_t *c = &ctx->conns[idx];
  uint64_t g = __atomic_load_n(&c->write_guard, __ATOMIC_ACQUIRE);
  for (;;) {
    if ((uint32_t)(g >> 32) != full_id) return;
    if (((uint32_t)g & CONN_WRITE_PENDING) == CONN_WRITE_PENDING) return;
    uint64_t next = g + 1;
    if (__atomic_compare_exchange_n(&c->write_guard, &g, next, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
  }
}

/* Release one applied or dropped write-order record's count, only while the identity still matches. */
static void conn_write_pending_dec(loop_ctx *ctx, uint32_t idx, uint32_t full_id) {
  if (ctx == NULL || full_id == 0 || idx >= MAX_CONN) return;
  conn_t *c = &ctx->conns[idx];
  uint64_t g = __atomic_load_n(&c->write_guard, __ATOMIC_ACQUIRE);
  for (;;) {
    if ((uint32_t)(g >> 32) != full_id) return;
    if (((uint32_t)g & CONN_WRITE_PENDING) == 0) return;
    uint64_t next = g - 1;
    if (__atomic_compare_exchange_n(&c->write_guard, &g, next, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
  }
}

/* Claim the eager write order for `full_id`: succeeds only on an idle guard naming that exact identity. */
static int conn_write_claim(conn_t *c, uint32_t full_id) {
  uint64_t expected = ((uint64_t)full_id) << 32;
  return __atomic_compare_exchange_n(&c->write_guard, &expected,
                                     expected | (uint64_t)CONN_WRITE_CLAIM, 0,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

/* Release the eager claim while preserving any queued records admitted after the claim. */
static void conn_write_unclaim(conn_t *c) {
  __atomic_fetch_and(&c->write_guard, ~((uint64_t)CONN_WRITE_CLAIM), __ATOMIC_ACQ_REL);
}

static uint64_t owner_write_error(int status) {
  return OWNER_WRITE_ERR_TAG | (uint64_t)(uint32_t)(int32_t)status;
}

static int push_submit(loop_ctx *ctx, int kind, uint32_t full_id, uint64_t ticket,
                       char *p, size_t n, size_t want);

/* Check whether `(full id, direction)` can take a direct slot: the identity/direction must be in range, the
   context must not be stopping and its table must exist, and the direction slot must be free. Returns 1 when a
   registration may proceed, 0 when the slot is occupied (caller falls back), and 2 on refusal. */
static uint32_t direct_slot_check(loop_ctx *ctx, uint32_t full_id, uint32_t op, size_t *slot) {
  if (full_id == 0 || !direct_index(full_id, op, slot)) return 2;
  if (__atomic_load_n(&ctx->stopping_mirror, __ATOMIC_ACQUIRE)) return 2;
  if (!direct_ensure(ctx)) return 2;
  return ctx->direct[*slot].k != NULL ? 0 : 1;
}

/* Mint one high-bit direct stamp from the loop's owner-only monotone counter. */
static uint64_t direct_mint_stamp(loop_ctx *ctx) {
  uint64_t seq = (ctx->direct_stamp_seq + 1) & (DIRECT_STAMP_BIT - 1);
  if (seq == 0) seq = 1;
  ctx->direct_stamp_seq = seq;
  return DIRECT_STAMP_BIT | seq;
}

/* Store `k` in a checked-free direct slot under `stamp`. Returns 1 on acceptance (table owns `k`) or 2 on
   refusal (the deadline list is full or a scalar callback was offered under `NETUV_RAW_CHECK`; `k` is left
   owned by the caller). The callback is marked shared before it is stored. */
static uint32_t direct_insert_checked_locked(loop_ctx *ctx, uint32_t full_id, uint32_t op,
                                             size_t slot, uint64_t deadline, uint64_t stamp,
                                             lean_object *k) {
  if (op == 0 && deadline != DIRECT_NO_DEADLINE && ctx->direct_deadline_n >= MAX_CONN) return 2;
  if (ctx->raw_check && lean_is_scalar(k)) return 2;
  if (!lean_is_scalar(k)) lean_mark_mt(k);
  direct_entry_t *e = &ctx->direct[slot];
  e->k = k;
  e->id = full_id;
  e->stamp = stamp;
  e->deadline = (op == 0 && deadline != DIRECT_NO_DEADLINE) ? deadline : DIRECT_NO_DEADLINE;
  if (e->deadline != DIRECT_NO_DEADLINE) {
    ctx->direct_deadlines[ctx->direct_deadline_n++] = (uint32_t)slot;
  }
  ctx->direct_live_count++;
  __atomic_fetch_add(&ctx->direct_hits, 1, __ATOMIC_RELAXED);
  return 1;
}

/* Clear a direct slot on a refused submission, releasing its callback and armed-deadline entry. */
static void direct_remove_slot_dec(loop_ctx *ctx, size_t slot) {
  direct_entry_t *e = &ctx->direct[slot];
  lean_object *k = e->k;
  if (e->deadline != DIRECT_NO_DEADLINE) direct_deadline_remove(ctx, slot);
  e->k = NULL;
  e->id = 0;
  e->stamp = 0;
  e->deadline = DIRECT_NO_DEADLINE;
  if (ctx->direct_live_count > 0) ctx->direct_live_count--;
  if (k != NULL) lean_dec(k);
}

/* Drop every residual direct callback, free the lazily allocated direct table, and clear every owner-read
   slot under its entry lock. The owner-read array itself is retained until final context storage release in
   `ctx_free_impl`, so an already-admitted foreign take never observes a freed array. Teardown only: the Lean
   owner drains live callbacks through `np_ctx_direct_take_all` first, so this normally finds an empty table. */
static void direct_drain(loop_ctx *ctx) {
  if (ctx->direct != NULL) {
    for (size_t i = 0; i < MAX_DIRECT; i++) {
      if (ctx->direct[i].k != NULL) {
        lean_dec(ctx->direct[i].k);
        ctx->direct[i].k = NULL;
        ctx->direct[i].id = 0;
        ctx->direct[i].stamp = 0;
        ctx->direct[i].deadline = DIRECT_NO_DEADLINE;
      }
    }
    free(ctx->direct);
    ctx->direct = NULL;
  }
  if (ctx->direct_deadlines != NULL) {
    free(ctx->direct_deadlines);
    ctx->direct_deadlines = NULL;
  }
  ctx->direct_deadline_n = 0;
  ctx->direct_live_count = 0;
  owner_read_entry_t *reads = __atomic_load_n(&ctx->owner_reads, __ATOMIC_ACQUIRE);
  if (reads != NULL) {
    for (size_t i = 0; i < MAX_CONN; i++) {
      owner_read_entry_t *e = &reads[i];
      lean_object *k;
      owner_read_lock(e);
      k = e->k;
      if (k != NULL) {
        e->k = NULL;
        e->id = 0;
        e->ticket = 0;
        owner_read_live_dec(ctx);
      }
      owner_read_unlock(e);
      if (k != NULL) lean_dec(k);
    }
  }
}

/* Mint one high-bit direct stamp from the loop's owner-only monotone counter, or 0 when the context cannot be
   admitted by its owner. Direct stamps are disjoint from general tickets (which stay in the low half), so a
   high-bit event can never match a general raw registration and a general event can never match a direct slot. */
LEAN_EXPORT lean_object *np_ctx_direct_stamp(uint64_t handle) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref)) return lean_io_result_mk_ok(lean_box_uint64(0));
  if (!ctx_owner_check(ctx_ref)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box_uint64(0));
  }
  if (!direct_gate_enter(ctx)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box_uint64(0));
  }
  uint64_t stamp = direct_mint_stamp(ctx);
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint64(stamp));
}

/* Register a direct callback for `(full id, direction)` under `stamp`. Returns 1 on acceptance (the table owns
   `k`), 0 when the direction slot is already occupied (`k` released; the caller falls back to the general raw
   path), or 2 on refusal — stopped or unavailable context, out-of-range identity/direction, zero or non-direct
   stamp, table allocation failure, or a scalar callback under `NETUV_RAW_CHECK` (`k` released in every refusal).
   The owner check is the same context admission every export takes; the table itself needs no lock because all
   of its mutators run on that owner thread. */
LEAN_EXPORT lean_object *np_ctx_direct_register(uint64_t handle, uint32_t full_id, uint32_t op,
                                                uint64_t stamp, uint64_t deadline, lean_object *k) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref)) {
    lean_dec(k);
    return lean_io_result_mk_ok(lean_box_uint32(2));
  }
  if (!ctx_owner_check(ctx_ref)) {
    lean_dec(k);
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box_uint32(2));
  }
  if (!direct_gate_enter(ctx)) {
    lean_dec(k);
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box_uint32(2));
  }
  uint32_t status = 2;
  size_t slot = 0;
  if (stamp != 0 && (stamp & DIRECT_STAMP_BIT) != 0) {
    uint32_t check = direct_slot_check(ctx, full_id, op, &slot);
    if (check == 0) {
      status = 0;
    } else if (check == 1) {
      if (direct_insert_checked_locked(ctx, full_id, op, slot, deadline, stamp, k) == 1) {
        status = 1;
      }
    }
  }
  if (status != 1) lean_dec(k);
  direct_validate(ctx);
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* Take one direct slot only when the exact full identity and stamp match. The slot is cleared and its
   callback returned owned; a stale or mismatched event gets `none` and never touches a successor registration. */
LEAN_EXPORT lean_object *np_ctx_direct_take(uint64_t handle, uint32_t full_id, uint32_t op, uint64_t stamp) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref)) return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  if (!ctx_owner_check(ctx_ref)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  }
  if (!direct_gate_enter(ctx)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  }
  lean_object *k = NULL;
  size_t slot = 0;
  if (ctx->direct != NULL && stamp != 0 && direct_index(full_id, op, &slot)) {
    direct_entry_t *e = &ctx->direct[slot];
    if (e->k != NULL && e->id == full_id && e->stamp == stamp) {
      k = e->k;
      if (e->deadline != DIRECT_NO_DEADLINE) direct_deadline_remove(ctx, slot);
      e->k = NULL;
      e->id = 0;
      e->stamp = 0;
      e->deadline = DIRECT_NO_DEADLINE;
      if (ctx->direct_live_count > 0) ctx->direct_live_count--;
    }
  }
  direct_validate(ctx);
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  lean_object *r;
  if (k != NULL) {
    r = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(r, 0, k);
  } else {
    r = lean_alloc_ctor(0, 0, 0);
  }
  return lean_io_result_mk_ok(r);
}

/* Drop one direct slot without resuming it, only when the exact full identity and stamp match. The stored
   callback is released, the armed-deadline list is compacted, and the answer reports whether an entry was
   cleared. Used for rollback of a registration whose native submission was refused. */
LEAN_EXPORT lean_object *np_ctx_direct_clear(uint64_t handle, uint32_t full_id, uint32_t op, uint64_t stamp) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref)) return lean_io_result_mk_ok(lean_box(0));
  if (!ctx_owner_check(ctx_ref)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box(0));
  }
  if (!direct_gate_enter(ctx)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box(0));
  }
  int cleared = 0;
  size_t slot = 0;
  if (ctx->direct != NULL && stamp != 0 && direct_index(full_id, op, &slot)) {
    direct_entry_t *e = &ctx->direct[slot];
    if (e->k != NULL && e->id == full_id && e->stamp == stamp) {
      lean_object *k = e->k;
      if (e->deadline != DIRECT_NO_DEADLINE) direct_deadline_remove(ctx, slot);
      e->k = NULL;
      e->id = 0;
      e->stamp = 0;
      e->deadline = DIRECT_NO_DEADLINE;
      if (ctx->direct_live_count > 0) ctx->direct_live_count--;
      lean_dec(k);
      cleared = 1;
    }
  }
  direct_validate(ctx);
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  return lean_io_result_mk_ok(lean_box(cleared));
}

/* Take every direct callback and owner-lane read callback the context still holds, clearing the direct table,
   its deadline list and live count and every owner-read slot under its entry lock. The array owns the
   callbacks; the caller invokes each with the teardown error. Teardown only: any admitted caller may drain,
   but admission closes here and the drain waits for the owner's in-flight direct-table accesses to retire
   before taking the entries. A second drain of the same closed incarnation owns nothing because the first
   drain takes every entry and closing refuses new admission. */
LEAN_EXPORT lean_object *np_ctx_direct_take_all(uint64_t handle) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref))
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  lean_object **taken = malloc((size_t)(MAX_DIRECT + MAX_CONN) * sizeof(*taken));
  if (taken == NULL) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_error(lean_mk_io_user_error(
      lean_mk_string("Io: the direct slot table could not be drained at teardown")));
  }
  int expected = 0;
  if (!__atomic_compare_exchange_n(&ctx->direct_closing, &expected, 1, 0,
                                   __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
    free(taken);
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  }
  while (__atomic_load_n(&ctx->direct_active, __ATOMIC_SEQ_CST) != 0) sched_yield();
  size_t n = 0;
  if (ctx->direct != NULL) {
    for (size_t i = 0; i < MAX_DIRECT; i++) {
      if (ctx->direct[i].k != NULL) {
        taken[n++] = ctx->direct[i].k;
        ctx->direct[i].k = NULL;
        ctx->direct[i].id = 0;
        ctx->direct[i].stamp = 0;
        ctx->direct[i].deadline = DIRECT_NO_DEADLINE;
      }
    }
  }
  ctx->direct_live_count = 0;
  ctx->direct_deadline_n = 0;
  owner_read_entry_t *reads = __atomic_load_n(&ctx->owner_reads, __ATOMIC_ACQUIRE);
  if (reads != NULL) {
    for (size_t i = 0; i < MAX_CONN; i++) {
      owner_read_entry_t *e = &reads[i];
      owner_read_lock(e);
      if (e->k != NULL) {
        taken[n++] = e->k;
        e->k = NULL;
        e->id = 0;
        e->ticket = 0;
        owner_read_live_dec(ctx);
      }
      owner_read_unlock(e);
    }
  }
  direct_validate(ctx);
  __atomic_store_n(&ctx->direct_drain_done, 1, __ATOMIC_RELEASE);
  ctx_release(ctx_ref);
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(n));
  for (size_t i = 0; i < n; i++) arr = lean_array_push(arr, taken[i]);
  free(taken);
  return lean_io_result_mk_ok(arr);
}

/* Whether the context's direct table has any live slot. Owner-only; a driver's idle test uses it to keep the
   owner pumping while a direct operation is outstanding. */
LEAN_EXPORT lean_object *np_ctx_direct_live(uint64_t handle) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref)) return lean_io_result_mk_ok(lean_box(0));
  if (!ctx_owner_check(ctx_ref)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box(0));
  }
  if (!direct_gate_enter(ctx)) {
    while (__atomic_load_n(&ctx->direct_closing, __ATOMIC_ACQUIRE) &&
           !__atomic_load_n(&ctx->direct_drain_done, __ATOMIC_ACQUIRE)) sched_yield();
    int live = ctx->direct != NULL && ctx->direct_live_count != 0;
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box(live));
  }
  int live = ctx->direct != NULL && ctx->direct_live_count != 0;
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  return lean_io_result_mk_ok(lean_box(live));
}

/* The earliest armed direct read deadline on the loop's wheel clock, or 0 when none is armed. Owner-only. */
LEAN_EXPORT lean_object *np_ctx_direct_next_deadline(uint64_t handle) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref)) return lean_io_result_mk_ok(lean_box_uint64(0));
  if (!ctx_owner_check(ctx_ref)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box_uint64(0));
  }
  if (!direct_gate_enter(ctx)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_box_uint64(0));
  }
  uint64_t min = 0;
  if (ctx->direct != NULL) {
    for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
      uint32_t slot = ctx->direct_deadlines[i];
      if (slot >= MAX_DIRECT) continue;
      direct_entry_t *e = &ctx->direct[slot];
      if (e->k == NULL || e->deadline == DIRECT_NO_DEADLINE) continue;
      if (min == 0 || e->deadline < min) min = e->deadline;
    }
  }
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint64(min));
}

/* Take every direct read whose deadline is due at `now`, clearing those slots and returning their callbacks.
   The loop owner invokes each returned callback with the timeout result on the owner thread. The armed list is
   compacted in place; the caller supplies the loop's own wheel-clock reading. */
LEAN_EXPORT lean_object *np_ctx_direct_sweep(uint64_t handle, uint64_t now) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ctx_ref))
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  if (!ctx_owner_check(ctx_ref)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  }
  if (!direct_gate_enter(ctx)) {
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  }
  if (ctx->direct == NULL || ctx->direct_deadline_n == 0) {
    direct_gate_leave(ctx);
    ctx_release(ctx_ref);
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  }
  size_t cap = ctx->direct_deadline_n;
  lean_object **taken = malloc(cap * sizeof(*taken));
  if (taken == NULL) {
    direct_gate_leave(ctx);
    ctx_release(ctx_ref);
    return lean_io_result_mk_error(lean_mk_io_user_error(
      lean_mk_string("Io: the direct read deadline sweep could not allocate its result")));
  }
  size_t n = 0;
  size_t keep = 0;
  for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
    uint32_t slot = ctx->direct_deadlines[i];
    direct_entry_t *e = (slot < MAX_DIRECT) ? &ctx->direct[slot] : NULL;
    if (e != NULL && e->k != NULL && e->deadline != DIRECT_NO_DEADLINE && e->deadline <= now) {
      taken[n++] = e->k;
      e->k = NULL;
      e->id = 0;
      e->stamp = 0;
      e->deadline = DIRECT_NO_DEADLINE;
      if (ctx->direct_live_count > 0) ctx->direct_live_count--;
    } else if (e != NULL && e->k != NULL && e->deadline != DIRECT_NO_DEADLINE) {
      ctx->direct_deadlines[keep++] = slot;
    }
  }
  ctx->direct_deadline_n = keep;
  direct_validate(ctx);
  direct_gate_leave(ctx);
  ctx_release(ctx_ref);
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(n));
  for (size_t i = 0; i < n; i++) arr = lean_array_push(arr, taken[i]);
  free(taken);
  return lean_io_result_mk_ok(arr);
}

static lean_object *direct_counts_result(uint64_t hits, uint64_t fallbacks) {
  lean_object *payload = lean_alloc_sarray(1, 16, 16);
  unsigned char *p = lean_sarray_cptr(payload);
  for (int i = 0; i < 8; i++) {
    p[i] = (unsigned char)(hits >> (8 * i));
    p[8 + i] = (unsigned char)(fallbacks >> (8 * i));
  }
  return payload;
}

/* Read-only per-loop direct counters, `(directHits, fallbacks)` as sixteen little-endian bytes. Relaxed loads:
   the observation never changes a decision and may be taken from any thread. */
LEAN_EXPORT lean_object *np_ctx_direct_counts(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(direct_counts_result(0, 0));
  uint64_t hits = __atomic_load_n(&ctx->direct_hits, __ATOMIC_RELAXED);
  uint64_t fallbacks = __atomic_load_n(&ctx->direct_fallbacks, __ATOMIC_RELAXED);
  CTX_RETURN(lean_io_result_mk_ok(direct_counts_result(hits, fallbacks)));
}

/* Note one raw-leaf fallback on this loop. May be called from any thread (a cross-thread raw leaf on a direct
   view falls back to the general path); only the relaxed counter is touched. */
LEAN_EXPORT lean_object *np_ctx_direct_note_fallback(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box(0));
  __atomic_fetch_add(&ctx->direct_fallbacks, 1, __ATOMIC_RELAXED);
  CTX_RETURN(lean_io_result_mk_ok(lean_box(0)));
}

/* Admit a direct combined export on a nonzero carrier context owned by the caller. Handle 0 is the default
   context and is never direct. */
static int direct_admit_ctx(uint64_t handle, loop_ctx **out, ctx_entry **ref) {
  *out = NULL;
  *ref = NULL;
  if (handle == 0) return 0;
  if (!ctx_acquire(handle, out, ref)) return 0;
  if (!ctx_owner_check(*ref)) {
    ctx_release(*ref);
    *ref = NULL;
    return 0;
  }
  if (!direct_gate_enter(*out)) {
    ctx_release(*ref);
    *ref = NULL;
    *out = NULL;
    return 0;
  }
  return 1;
}

static void direct_admit_release(loop_ctx *ctx, ctx_entry *ref) {
  direct_gate_leave(ctx);
  ctx_release(ref);
}

/* **Combined direct read registration + submission.** One context admission mints the high-bit stamp, takes
   the free read slot, registers the callback and submits the native read. Statuses: 1 admitted (table owns
   `k`), 0 occupied (fallback; `k` released), 2 registration refused (`k` released; no slot), 3 submission
   refused (slot cleared and `k` released). */
LEAN_EXPORT lean_object *np_ctx_direct_read(uint64_t handle, uint32_t full_id, uint64_t size,
                                            uint64_t deadline, lean_object *k) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ctx_ref)) {
    lean_dec(k);
    return lean_io_result_mk_ok(lean_box_uint32(2));
  }
  uint32_t status = 2;
  size_t slot = 0;
  uint32_t check = direct_slot_check(ctx, full_id, 0, &slot);
  if (check == 0) {
    status = 0;
    lean_dec(k);
  } else if (check == 1) {
    uint64_t stamp = direct_mint_stamp(ctx);
    if (direct_insert_checked_locked(ctx, full_id, 0, slot, deadline, stamp, k) != 1) {
      status = 2;
      lean_dec(k);
    } else {
      size_t want = (size_t)size;
      if (want == 0 || want > MAX_READ) want = MAX_READ;
      if (push_submit(ctx, SUB_READ, full_id, stamp, NULL, 0, want) == 0) {
        direct_remove_slot_dec(ctx, slot);
        status = 3;
      } else {
        status = 1;
      }
    }
  } else {
    status = 2;
    lean_dec(k);
  }
  direct_validate(ctx);
  direct_admit_release(ctx, ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* Copy one write buffer into request-owned memory, reporting failure without touching `k`. */
static int direct_copy_bytes(lean_object *bytes, char **out_p, size_t *out_n) {
  size_t n = lean_sarray_size(bytes);
  char *p = NULL;
  if (n > 0) {
    p = malloc(n);
    if (p == NULL) return 0;
    memcpy(p, lean_sarray_cptr(bytes), n);
  }
  *out_p = p;
  *out_n = n;
  return 1;
}

/* Copy every chunk into one request-owned block, refusing overwrapping sums. */
static int direct_copy_chunks(lean_object *chunks, char **out_p, size_t *out_total) {
  size_t total = 0;
  size_t cnt = lean_array_size(chunks);
  for (size_t i = 0; i < cnt; i++) {
    size_t n = lean_sarray_size(lean_array_get_core(chunks, i));
    if (n > SIZE_MAX - total) return 0;
    total += n;
  }
  char *p = NULL;
  if (total > 0) {
    p = malloc(total);
    if (p == NULL) return 0;
    size_t off = 0;
    for (size_t i = 0; i < cnt; i++) {
      lean_object *b = lean_array_get_core(chunks, i);
      size_t n = lean_sarray_size(b);
      if (n > 0) {
        memcpy(p + off, lean_sarray_cptr(b), n);
        off += n;
      }
    }
  }
  *out_p = p;
  *out_total = total;
  return 1;
}

/* Queue one vectored write under the same queue checks `np_uv_ctx_writev_t` uses; `p` is owned here on every
   path (freed on refusal, transferred to the submission on success). */
static int direct_push_writev(loop_ctx *ctx, uint32_t full_id, uint64_t ticket, char *p, size_t total) {
  if (!ctx->mutex_up) {
    free(p);
    return 0;
  }
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || ctx->stopping) {
    uv_mutex_unlock(&ctx->sub_lock);
    free(p);
    return 0;
  }
  conn_write_pending_inc(ctx, full_id & CONN_IDX_MASK, full_id);
  submit_t *sv = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(sv, 0, sizeof(*sv));
  sv->kind = SUB_WRITEV;
  sv->conn = full_id & CONN_IDX_MASK;
  sv->id = full_id;
  sv->ticket = ticket;
  sv->epoch = ctx->epoch;
  sv->buf = p;
  sv->n = total;
  sv->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

/* **Combined direct write registration + submission** for one buffer. Statuses are those of
   `np_ctx_direct_read`: 1 admitted, 0 occupied, 2 registration refused, 3 submission refused. */
LEAN_EXPORT lean_object *np_ctx_direct_write(uint64_t handle, uint32_t full_id, lean_object *bytes,
                                             lean_object *k) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ctx_ref)) {
    lean_dec(k);
    return lean_io_result_mk_ok(lean_box_uint32(2));
  }
  uint32_t status = 2;
  size_t slot = 0;
  uint32_t check = direct_slot_check(ctx, full_id, 1, &slot);
  if (check == 0) {
    status = 0;
    lean_dec(k);
  } else if (check == 1) {
    char *p = NULL;
    size_t n = 0;
    if (!direct_copy_bytes(bytes, &p, &n)) {
      status = 2;
      lean_dec(k);
    } else {
      uint64_t stamp = direct_mint_stamp(ctx);
      if (direct_insert_checked_locked(ctx, full_id, 1, slot, DIRECT_NO_DEADLINE, stamp, k) != 1) {
        free(p);
        status = 2;
        lean_dec(k);
      } else if (push_submit(ctx, SUB_WRITE, full_id, stamp, p, n, 0) == 0) {
        direct_remove_slot_dec(ctx, slot);
        status = 3;
      } else {
        status = 1;
      }
    }
  } else {
    status = 2;
    lean_dec(k);
  }
  direct_validate(ctx);
  direct_admit_release(ctx, ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* **Combined direct vectored-write registration + submission.** Statuses are those of
   `np_ctx_direct_read`. */
LEAN_EXPORT lean_object *np_ctx_direct_writev(uint64_t handle, uint32_t full_id, lean_object *chunks,
                                              lean_object *k) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ctx_ref)) {
    lean_dec(k);
    return lean_io_result_mk_ok(lean_box_uint32(2));
  }
  uint32_t status = 2;
  size_t slot = 0;
  uint32_t check = direct_slot_check(ctx, full_id, 1, &slot);
  if (check == 0) {
    status = 0;
    lean_dec(k);
  } else if (check == 1) {
    char *p = NULL;
    size_t total = 0;
    if (!direct_copy_chunks(chunks, &p, &total)) {
      status = 2;
      lean_dec(k);
    } else {
      uint64_t stamp = direct_mint_stamp(ctx);
      if (direct_insert_checked_locked(ctx, full_id, 1, slot, DIRECT_NO_DEADLINE, stamp, k) != 1) {
        free(p);
        status = 2;
        lean_dec(k);
      } else if (direct_push_writev(ctx, full_id, stamp, p, total) == 0) {
        direct_remove_slot_dec(ctx, slot);
        status = 3;
      } else {
        status = 1;
      }
    }
  } else {
    status = 2;
    lean_dec(k);
  }
  direct_validate(ctx);
  direct_admit_release(ctx, ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* DirectPoll is `{ due : Option (Array callback), nextDeadline : UInt64, live : Bool }`. Lean places the
   single object field first and the scalar fields after it in declaration order: one object field, an unboxed
   UInt64 at byte offset `sizeof(void*)`, and a Bool byte after it (scalar size 9). */
static lean_object *direct_poll_result(lean_object *due_option, uint64_t next, int live) {
  lean_object *o = lean_alloc_ctor(0, 1, 9);
  lean_ctor_set(o, 0, due_option);
  lean_ctor_set_uint64(o, sizeof(void*) * 1, next);
  lean_ctor_set_uint8(o, sizeof(void*) * 1 + 8, live ? 1 : 0);
  return o;
}

/* **Combined direct poll.** Under one context admission: when no direct slot is live, return `none` as
   `lean_box(0)` with no allocation. Otherwise sweep due direct read deadlines, compact the armed list, and
   report due callbacks, earliest remaining deadline and live state in DirectPoll's scalar layout. `due` is
   `none` (`lean_box(0)`) when no callbacks are due, so a quiet poll allocates no array. */
LEAN_EXPORT lean_object *np_ctx_direct_poll(uint64_t handle, uint64_t now) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ctx_ref)) {
    return lean_io_result_mk_ok(lean_box(0));
  }
  if (ctx->direct == NULL || ctx->direct_live_count == 0) {
    direct_validate(ctx);
    direct_admit_release(ctx, ctx_ref);
    return lean_io_result_mk_ok(lean_box(0));
  }
  lean_object *due_option = lean_box(0);
  if (ctx->direct_deadline_n > 0) {
    size_t due_n = 0;
    for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
      uint32_t slot = ctx->direct_deadlines[i];
      direct_entry_t *e = (slot < MAX_DIRECT) ? &ctx->direct[slot] : NULL;
      if (e != NULL && e->k != NULL && e->deadline != DIRECT_NO_DEADLINE && e->deadline <= now) due_n++;
    }
    if (due_n > 0) {
      lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(due_n));
      size_t keep = 0;
      for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
        uint32_t slot = ctx->direct_deadlines[i];
        direct_entry_t *e = (slot < MAX_DIRECT) ? &ctx->direct[slot] : NULL;
        if (e != NULL && e->k != NULL && e->deadline != DIRECT_NO_DEADLINE && e->deadline <= now) {
          arr = lean_array_push(arr, e->k);
          e->k = NULL;
          e->id = 0;
          e->stamp = 0;
          e->deadline = DIRECT_NO_DEADLINE;
          if (ctx->direct_live_count > 0) ctx->direct_live_count--;
        } else if (e != NULL && e->k != NULL && e->deadline != DIRECT_NO_DEADLINE) {
          ctx->direct_deadlines[keep++] = slot;
        }
      }
      ctx->direct_deadline_n = keep;
      lean_object *some = lean_alloc_ctor(1, 1, 0);
      lean_ctor_set(some, 0, arr);
      due_option = some;
    }
  }
  uint64_t next = 0;
  for (size_t i = 0; i < ctx->direct_deadline_n; i++) {
    uint32_t slot = ctx->direct_deadlines[i];
    if (slot >= MAX_DIRECT) continue;
    direct_entry_t *e = &ctx->direct[slot];
    if (e->k == NULL || e->deadline == DIRECT_NO_DEADLINE) continue;
    if (next == 0 || e->deadline < next) next = e->deadline;
  }
  int live = ctx->direct_live_count != 0;
  direct_validate(ctx);
  lean_object *poll = direct_poll_result(due_option, next, live);
  direct_admit_release(ctx, ctx_ref);
  lean_object *some = lean_alloc_ctor(1, 1, 0);
  lean_ctor_set(some, 0, poll);
  return lean_io_result_mk_ok(some);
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

/* The loop thread's view of a stop request, read from the acquire-published mirror so the poll path takes no
   lifecycle lock. Every write of `ctx->stopping` (stop, start-failure, teardown) also writes the mirror under
   `sub_lock`. */
static int stopping_requested(loop_ctx *ctx) {
  return __atomic_load_n(&ctx->stopping_mirror, __ATOMIC_ACQUIRE);
}

/* Whether the event queue holds a record for the current loop epoch. Records from an earlier incarnation
   are dropped by the drain and do not make the loop event-ready. Read on the loop thread. */
static int events_ready(loop_ctx *ctx) {
  for (int i = 0; i < ctx->ev_n; i++)
    if (ctx->ev[i][4] == ctx->epoch) return 1;
  return 0;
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

static void push_ev(loop_ctx *ctx, uint64_t kind, uint64_t conn, uint64_t arg, uint64_t ticket);

/* Emit one read completion event, choosing the owner-read event kind exactly when this connection's owner-read
   ticket matches the completion's ticket. All other reads keep the general `EV_READ` path. */
static void push_read_event(conn_t *c, uint32_t id, uint64_t arg, uint64_t ticket) {
  loop_ctx *ctx = c->owner;
  uint64_t kind = (c->used && id != 0 && c->id == id && c->owner_read_ticket == ticket)
    ? EV_OWNER_READ : EV_READ;
  push_ev(ctx, kind, (uint64_t)id, arg, ticket);
}

static void push_ev(loop_ctx *ctx, uint64_t kind, uint64_t conn, uint64_t arg, uint64_t ticket) {
  if ((size_t)ctx->ev_n == ctx->ev_cap) {
    size_t cap = ctx->ev_cap ? ctx->ev_cap * 2 : 4096;
    uint64_t (*grown)[5] = realloc(ctx->ev, cap * sizeof(uint64_t[5]));
    if (grown == NULL) {
      /* Out of memory, which is the one failure this queue cannot absorb: reported once, as kind 5, when there is
         room to report it. Nothing else drops an event. */
      ctx->ev_dropped = 1;
      return;
    }
    ctx->ev = grown; ctx->ev_cap = cap;
  }
  ctx->ev[ctx->ev_n][0] = kind; ctx->ev[ctx->ev_n][1] = conn; ctx->ev[ctx->ev_n][2] = arg;
  ctx->ev[ctx->ev_n][3] = ticket; ctx->ev[ctx->ev_n][4] = ctx->epoch;
  ctx->ev_n++;
}

/* The in-flight flag of a move. The loop thread sets and reads it while applying submissions; the caller's
   failed-move release clears it from another thread. Every access is atomic, so the cross-thread clear is not a
   data race with the loop's read; the release/acquire pair publishes the clear to the next queue check. */
static int conn_rehoming(conn_t *c) { return __atomic_load_n(&c->rehoming, __ATOMIC_ACQUIRE); }
static void conn_set_rehoming(conn_t *c, int v) { __atomic_store_n(&c->rehoming, v, __ATOMIC_RELEASE); }
static int conn_reserved(conn_t *c) { return __atomic_load_n(&c->commit_reserved, __ATOMIC_ACQUIRE); }
static void conn_set_reserved(conn_t *c, int v) { __atomic_store_n(&c->commit_reserved, v, __ATOMIC_RELEASE); }

/* **A move's durable outcome record.** The per-connection words are reusable with their slot: a source close, a
   later accept reusing the slot, or the source context's teardown can erase or overwrite them while the caller
   still holds the move's outcome. This record is keyed by the move's own tickets, which no later move reuses, so
   it outlives the connection, the slot and the source context. Admission inserts a pending record, the target's
   commit marks it, and only the move's terminal handoff retires it. A release that finds no record therefore
   means the move is genuinely absent, never that its slot was reused.

   `full_id` and `idx` are not the record's identity: they are kept only so a pre-commit rollback can find the
   live slot it admitted, and they are cleared with the record. */
typedef struct {
  int used;
  int committed;
  uint64_t handle;        /* the source context identity the move was admitted on */
  uint64_t source_ticket; /* the source-side registration ticket, unique for the move */
  uint64_t finish_ticket; /* the source-finish ticket the commit is keyed by, unique for the move */
  uint32_t full_id;       /* the admitted connection identity, kept only for the pre-commit rollback */
  uint32_t idx;           /* the admitted slot index, kept only for the pre-commit rollback */
} move_rec_t;

static move_rec_t g_move_recs[MAX_MOVE_RECS];
static uv_mutex_t g_move_lock;
static int g_move_lock_up;
static uv_once_t g_move_lock_once = UV_ONCE_INIT;

static void init_move_table(void) { g_move_lock_up = (uv_mutex_init(&g_move_lock) == 0); }

/* Take the table lock. Every operation on a record is serialised by it, and the callers also hold the source
   context's `sub_lock` (which is always taken before this one), so a record's state changes atomically with
   the source-side admission it belongs to. Returns 0 when the lock could not be initialised; the caller then
   treats the move as not admitted and allocates no record. */
static int move_lock_acquire(void) {
  uv_once(&g_move_lock_once, init_move_table);
  if (!g_move_lock_up) return 0;
  uv_mutex_lock(&g_move_lock);
  return 1;
}

/* Insert a pending record for a move admitted on `handle`. The caller holds the source `sub_lock` and this
   table's lock, so the record and the source's reservation are published in one step: a commit can never mark
   a move whose admission is still in progress, and a full table leaves no reservation or queued record behind.
   Returns 1 when inserted, 0 when the fixed table has no free record. */
static int move_rec_insert_locked(uint64_t handle, uint64_t source_ticket, uint64_t finish_ticket,
                                  uint32_t full_id, uint32_t idx) {
  for (int i = 0; i < MAX_MOVE_RECS; i++) {
    move_rec_t *r = &g_move_recs[i];
    if (r->used) continue;
    r->used = 1;
    r->committed = 0;
    r->handle = handle;
    r->source_ticket = source_ticket;
    r->finish_ticket = finish_ticket;
    r->full_id = full_id;
    r->idx = idx;
    return 1;
  }
  return 0;
}

/* Mark the move the target is committing. The caller holds the source `sub_lock` and this table's lock, the
   same serialisation as the commit's queue admission, so the outcome is decided exactly once against the
   caller's release. A record absent, already committed, or naming a different finish ticket is not this move,
   and the target must roll back rather than adopt a descriptor whose source commit it cannot hand over. */
static int move_rec_commit_locked(uint64_t handle, uint64_t finish_ticket) {
  for (int i = 0; i < MAX_MOVE_RECS; i++) {
    move_rec_t *r = &g_move_recs[i];
    if (!r->used || r->committed) continue;
    if (r->handle == handle && r->finish_ticket == finish_ticket) {
      r->committed = 1;
      return 1;
    }
  }
  return 0;
}

/* Answer a move's state, roll back its pre-commit slot, and retire its pending record when `terminal` names the
   move's last query. The caller holds the source `sub_lock` (when the context is still live) and this table's
   lock.
   - 2: the commit is admitted. The record stays until the move's terminal handoff: a source teardown and the
     caller's cancellation both query it, and retiring it here would make them see an absent move and settle the
     registrations as a pre-commit refusal.
   - 1: no commit was admitted. The live slot's in-flight mark and reserved commit slot are cleared here, so the
     original connection is usable again and a queued-but-unapplied move duplicates nothing.
   - 0: genuinely absent (never admitted, or already retired by its terminal handoff).
   A pre-commit rollback touches only the slot the record names while it still holds the admitted identity; a
   retired or reused slot has already released whatever it carried. `terminal` retires the record: a committed
   move is retired only by the handoff that delivers or finally refuses it, never by a cancellation or teardown
   query, which still need the committed answer to keep a pending result from being settled as a refusal. */
static uint32_t move_rec_release_locked(loop_ctx *ctx, uint64_t handle, uint64_t source_ticket, int terminal) {
  for (int i = 0; i < MAX_MOVE_RECS; i++) {
    move_rec_t *r = &g_move_recs[i];
    if (!r->used || r->handle != handle || r->source_ticket != source_ticket) continue;
    if (r->committed) {
      if (terminal) {
        r->used = 0;
        r->full_id = 0;
        r->idx = 0;
      }
      return 2;
    }
    if (ctx != NULL && ctx->mutex_up && r->idx < MAX_CONN) {
      conn_t *c = &ctx->conns[r->idx];
      if (c->used && c->id == r->full_id) {
        if (conn_reserved(c)) {
          conn_set_reserved(c, 0);
          if (ctx->sub_reserved > 0) ctx->sub_reserved--;
        }
        if (conn_rehoming(c)) conn_set_rehoming(c, 0);
      }
    }
    if (terminal) {
      r->used = 0;
      r->full_id = 0;
      r->idx = 0;
    }
    return 1;
  }
  return 0;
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
  if (!uv_is_closing(conn_handle(c)))
    uv_close(conn_handle(c), on_close);
}
static void apply_submits(loop_ctx *ctx);
static void close_all(loop_ctx *ctx);
static void discard_server(loop_ctx *ctx);
static int destroy_loop(loop_ctx *ctx);
static void apply_udp_submit(loop_ctx *ctx, submit_t *s);
static void close_udp_all(loop_ctx *ctx);
static void apply_source_submit(loop_ctx *ctx, submit_t *s);
static void close_sources_all(loop_ctx *ctx);
static void src_results_free_all(loop_ctx *ctx);

static conn_t *slot_alloc(loop_ctx *ctx) {
  for (int i = 0; i < MAX_CONN; i++)
    if (!ctx->conns[i].used) {
      uint32_t gen = next_generation();
      uint32_t id = (gen << 12) | (uint32_t)i;
      /* Publication of `used` and the generation-bearing identity is guarded by `sub_lock`, the same lock a
         legacy wrapper takes to snapshot them and the clear paths take to retire a slot, for every context
         including 0. The surrounding peer-snapshot and lifecycle work stays outside it. */
      peer_snapshot_clear(ctx, (uint32_t)i);
      unix_cred_snapshot_clear(ctx, (uint32_t)i);
      if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
      memset(&ctx->conns[i], 0, sizeof(conn_t));
      ctx->conns[i].used = 1;
      ctx->conns[i].idx = i;
      ctx->conns[i].owner = ctx;
      ctx->conns[i].id = id;
      __atomic_store_n(&ctx->conns[i].write_guard, ((uint64_t)id) << 32, __ATOMIC_RELEASE);
      __atomic_store_n(&ctx->conns[i].read_guard, ((uint64_t)id) << 32, __ATOMIC_RELEASE);
      if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
      /* The slot's read/close callbacks may run long after the export that created it returned. */
      ctx_cb_acquire(ctx);
      return &ctx->conns[i];
    }
  return NULL;
}

static void on_close(uv_handle_t *h) {
  conn_t *c = (conn_t *)h->data;
  loop_ctx *ctx = c->owner;
  uint32_t id = c->id;
  uint64_t close_ticket = c->close_ticket;
  free(c->buf);
  c->buf = NULL; c->len = 0; c->cap = 0; c->want = 0;
  /* The pipe handle is this slot's own allocation; libuv is done with it when its close callback runs. */
  free(c->pipe);
  c->pipe = NULL;
  peer_snapshot_clear(ctx, (uint32_t)c->idx);
  unix_cred_snapshot_clear(ctx, (uint32_t)c->idx);
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  /* A slot retired with a move's commit reservation still outstanding releases it here: the commit can no
     longer consume it, so leaving it would shrink the loop's usable queue for good. */
  if (conn_reserved(c) && ctx->sub_reserved > 0) {
    conn_set_reserved(c, 0);
    ctx->sub_reserved--;
  }
  c->used = 0;
  c->reading = 0; c->pending = 0; c->eof = 0; c->rerr = 0;
  c->io = 0;
  /* `rehoming` is deliberately not cleared: a successful move consumed this handle, and a stale submission
     naming it is refused under the queue lock until `slot_alloc` reuses and zeroes the slot. */
  c->read_ticket = 0; c->close_ticket = 0; c->writes = 0; c->shutting = 0;
  c->owner_read_ticket = 0;
  c->delivered_valid = 0; c->delivered_n = 0; c->delivered_ticket = 0;
  __atomic_store_n(&c->write_guard, 0, __ATOMIC_RELEASE);
  __atomic_store_n(&c->read_guard, 0, __ATOMIC_RELEASE);
  c->id = 0;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  push_ev(ctx, EV_CLOSE, id, 0, close_ticket);
  /* The slot is fully retired now; this is the last callback that touches the context for it. */
  ctx_cb_release(ctx);
}

static void on_reject_close(uv_handle_t *h) {
  free(h);
}

/* A target's descriptor could not be opened into its slot. The slot stays reserved until this close finishes,
   so `slot_alloc` cannot hand the same handle out with a close still pending. */
static void on_open_fail_close(uv_handle_t *h) {
  conn_t *c = (conn_t *)h->data;
  loop_ctx *ctx = c->owner;
  free(c->pipe);
  c->pipe = NULL;
  peer_snapshot_clear(ctx, (uint32_t)c->idx);
  unix_cred_snapshot_clear(ctx, (uint32_t)c->idx);
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  c->used = 0;
  c->delivered_valid = 0; c->delivered_n = 0; c->delivered_ticket = 0;
  c->owner_read_ticket = 0;
  c->io = 0; conn_set_rehoming(c, 0);
  __atomic_store_n(&c->write_guard, 0, __ATOMIC_RELEASE);
  __atomic_store_n(&c->read_guard, 0, __ATOMIC_RELEASE);
  c->id = 0;
  c->owner = NULL;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  ctx_cb_release(ctx);
}

/* **A free process slot**, reserved under the same lock that guards the connection slots. Like `slot_alloc` it
   takes one live-use reference for the handle's callbacks, which `on_process_close` releases. Returns NULL when
   the loop already owns `MAX_PROC` live processes. */
static proc_t *proc_slot_alloc(loop_ctx *ctx) {
  for (int i = 0; i < MAX_PROC; i++)
    if (!ctx->procs[i].used) {
      uint32_t gen = next_generation();
      /* Eight low bits name the slot, the rest the generation: a process identity is unequal across reuse and
         across loops, exactly as a connection identity is. */
      uint32_t id = (gen << 8) | (uint32_t)i;
      if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
      memset(&ctx->procs[i], 0, sizeof(proc_t));
      ctx->procs[i].used = 1;
      ctx->procs[i].idx = i;
      ctx->procs[i].owner = ctx;
      ctx->procs[i].id = id;
      if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
      ctx_cb_acquire(ctx);
      return &ctx->procs[i];
    }
  return NULL;
}

/* The process slot carrying `id`, or NULL. The loop thread alone calls this (in `SUB_PROCESS_KILL`), and the
   identity is only cleared by the slot's own close callback, so a stale id never names a successor. */
static proc_t *proc_slot_find(loop_ctx *ctx, uint32_t id) {
  for (int i = 0; i < MAX_PROC; i++) {
    proc_t *p = &ctx->procs[i];
    if (p->used && p->id == id) return p;
  }
  return NULL;
}

/* The result slot reserved for `token`, or NULL. The caller holds `sub_lock`: a spawn submission reserves from
   a carrier while the loop thread fills and takes the same table, so every access is under that lock. */
static proc_result_t *proc_result_find(loop_ctx *ctx, uint32_t token) {
  for (int i = 0; i < MAX_PROC_RESULT; i++)
    if (ctx->proc_results[i].used && ctx->proc_results[i].token == token)
      return &ctx->proc_results[i];
  return NULL;
}

/* Reserve one result slot for `token`. The caller holds `sub_lock`. A refused reservation means the loop has
   more spawn results outstanding than it can hand back, so the export refuses the spawn before any child
   exists. */
static int proc_result_reserve(loop_ctx *ctx, uint32_t token) {
  if (proc_result_find(ctx, token) != NULL) return 0;
  for (int i = 0; i < MAX_PROC_RESULT; i++)
    if (!ctx->proc_results[i].used) {
      memset(&ctx->proc_results[i], 0, sizeof(proc_result_t));
      ctx->proc_results[i].used = 1;
      ctx->proc_results[i].token = token;
      return 1;
    }
  return 0;
}

/* Fill the slot reserved for `token` with the spawn's outcome. Called on the loop thread. A missing slot is a
   shim invariant failure rather than a spawn failure, so nothing is invented here: the event is still pushed and
   the Lean side reports the absent payload loudly. */
static void proc_result_store(loop_ctx *ctx, uint32_t token, int32_t status, uint32_t id, uint32_t pid,
                              uint32_t cin, uint32_t cout, uint32_t cerr, int32_t cleanup_kill) {
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  proc_result_t *r = proc_result_find(ctx, token);
  if (r != NULL) {
    r->status = status;
    r->id = id;
    r->pid = pid;
    r->cin = cin;
    r->cout = cout;
    r->cerr = cerr;
    r->cleanup_kill = cleanup_kill;
  }
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
}

/* Drop the reserved result slot for `token`. The caller holds `sub_lock`. */
static void proc_result_clear_locked(loop_ctx *ctx, uint32_t token) {
  proc_result_t *r = proc_result_find(ctx, token);
  if (r != NULL) r->used = 0;
}

/* Drop a reserved result slot whose event will never be delivered (a submission drained from a retired loop
   epoch). Takes `sub_lock` itself, for the paths that do not already hold it. */
static void proc_result_clear(loop_ctx *ctx, uint32_t token) {
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  proc_result_clear_locked(ctx, token);
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
}

/* Release the C copies a spawn submission owns. Safe on a zeroed record and on one whose payload was already
   consumed. */
static void free_process_payload(submit_t *s) {
  free(s->file);
  s->file = NULL;
  if (s->argv != NULL) {
    for (int i = 0; i < s->argc; i++) free(s->argv[i]);
    free(s->argv);
    s->argv = NULL;
  }
  s->argc = 0;
  if (s->env != NULL) {
    for (int i = 0; i < s->envc; i++) free(s->env[i]);
    free(s->env);
    s->env = NULL;
  }
  s->envc = 0;
  free(s->cwd);
  s->cwd = NULL;
}

static void on_process_close(uv_handle_t *h);

/* **A child exited, and libuv has reaped it.** The exit callback fires after libuv's child reaper ran
   `waitpid`, so this is the first moment the child is terminal and no zombie can be left behind; the handle is
   closed here, and `on_process_close` frees the slot once that close callback runs. The event carries the
   process identity, the terminating signal (0 for a normal exit) and the exit status, which is what keeps a
   normal exit and a signal termination distinct on the Lean side. */
static void on_process_exit(uv_process_t *h, int64_t status, int term) {
  proc_t *p = (proc_t *)h->data;
  loop_ctx *ctx = p->owner;
  p->exited = 1;
  p->exit_status = status;
  p->term_signal = term;
  push_ev(ctx, EV_PROCESS_EXIT, (uint64_t)p->id, (uint64_t)(uint32_t)term, (uint64_t)status);
  if (!uv_is_closing((uv_handle_t *)h)) uv_close((uv_handle_t *)h, on_process_close);
}

/* **A process handle's close completed.** The slot is retired the way `on_close` retires a connection's: the
   public identity is cleared under the slot lock, so a queued kill can no longer reach this handle, and the
   callback reference taken by `proc_slot_alloc` is released. */
static void on_process_close(uv_handle_t *h) {
  proc_t *p = (proc_t *)h->data;
  loop_ctx *ctx = p->owner;
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  p->used = 0;
  p->exited = 0;
  p->closing = 0;
  p->id = 0;
  p->pid = 0;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  ctx_cb_release(ctx);
}

/* Release a process slot whose handle was never initialized to libuv (a failure before `uv_spawn`). */
static void proc_slot_release_uninitialized(loop_ctx *ctx, proc_t *p) {
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  memset(p, 0, sizeof(*p));
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  ctx_cb_release(ctx);
}

/* Release a connection slot whose handle was never initialized to libuv. Mirrors the malloc-failure path in
   `SUB_PIPE_OPEN`: with no initialized handle there is no close callback to release the slot. */
static void conn_slot_release_uninitialized(loop_ctx *ctx, conn_t *c) {
  unix_cred_snapshot_clear(ctx, (uint32_t)c->idx);
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  c->used = 0;
  c->id = 0;
  c->owner = NULL;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  ctx_cb_release(ctx);
}

/* **One parent-side pipe for a child's standard channel.** Allocates the connection slot and initializes the
   `uv_pipe_t` that `uv_spawn` will connect to the child's `stdio[i]`. `child_reads` is the child's direction:
   stdin is readable by the child (the parent writes to it), stdout and stderr are writable by it (the parent
   reads them). Returns 0 with the slot and handle live, or the negative libuv status with nothing left behind.
   When the spawn later fails, the caller closes each live handle with `on_open_fail_close`. */
static int spawn_stdio_pipe(loop_ctx *ctx, uv_stdio_container_t *stdio, int child_reads, uint32_t *id_out) {
  conn_t *c = slot_alloc(ctx);
  if (c == NULL) return UV_ENOMEM;
  uv_pipe_t *p = malloc(sizeof(*p));
  if (p == NULL) {
    conn_slot_release_uninitialized(ctx, c);
    return UV_ENOMEM;
  }
  int r = uv_pipe_init(ctx->loop, p, 0);
  if (r != 0) {
    free(p);
    conn_slot_release_uninitialized(ctx, c);
    return r;
  }
  c->pipe = p;
  p->data = c;
  memset(stdio, 0, sizeof(*stdio));
  stdio->flags = UV_CREATE_PIPE | (child_reads ? UV_READABLE_PIPE : UV_WRITABLE_PIPE);
  stdio->data.stream = (uv_stream_t *)p;
  *id_out = c->id;
  return 0;
}

/* **Wire one child standard channel to a caller-owned descriptor.** `uv_spawn` dups `fd` into the child's slot;
   the shim allocates no connection slot and no pipe, so the descriptor is never the shim's to close and the
   reported connection identity is 0 (the no-connection sentinel). */
static void spawn_stdio_inherit(uv_stdio_container_t *stdio, int fd, uint32_t *id_out) {
  memset(stdio, 0, sizeof(*stdio));
  stdio->flags = UV_INHERIT_FD;
  stdio->data.fd = fd;
  *id_out = 0;
}

/* **Duplicate one standard descriptor for adoption.** Returns a fresh duplicate of `fd` as the Lean `IO`
   result. The duplicate is owned by the caller; `fd` itself is never closed, replaced, or otherwise touched
   here. A non-negative result from `dup` that landed on descriptor 0, 1 or 2 is refused rather than returned:
   those are the standard descriptor slots and would let a later close reach a process descriptor, and a
   negative result is the syscall's failure. A refused standard duplicate is released before the error is
   returned; a failed release is reported in place of the refusal, carrying the close status so a lost
   descriptor is never reported as success. The negative-`fd` check mirrors the other descriptor exports'
   refusal of a caller value that cannot name a descriptor. */
LEAN_EXPORT lean_object *np_uv_stdio_dup(uint32_t fd) {
  int32_t sfd = (int32_t)fd;
  if (sfd < 0) {
    char msg[96];
    snprintf(msg, sizeof msg,
      "np_uv_stdio_dup: descriptor %d is not a valid standard descriptor", (int)sfd);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
  }
  int out = dup((int)sfd);
  if (out >= 0 && out <= 2) {
    int cr = close_owned_fd(out);
    if (cr != 0) {
      char msg[192];
      snprintf(msg, sizeof msg,
        "np_uv_stdio_dup: refusing descriptor %d and releasing it failed: %s (%d)",
        out, uv_err_name(cr), cr);
      return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
    }
    char msg[192];
    snprintf(msg, sizeof msg,
      "np_uv_stdio_dup: refusing a duplicated standard descriptor %d", out);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
  }
  if (out < 0) {
    int status = uv_translate_sys_error(errno);
    char msg[192];
    snprintf(msg, sizeof msg, "np_uv_stdio_dup: %s (%d)", uv_err_name(status), status);
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)out));
}

static void on_server_close(uv_handle_t *h) {
  loop_ctx *ctx = (loop_ctx *)h->data;
  /* Clear the flag before dropping the reference: the free path may be waiting on it and release the storage
     as soon as the count reaches zero. */
  ctx->server_ref = 0;
  ctx_cb_release(ctx);
}

/* A filesystem-path listener's handle is this context's own allocation, so its close callback frees it and
   publishes the absence before dropping the listening reference the bind took. */
static void on_pipe_server_close(uv_handle_t *h) {
  loop_ctx *ctx = (loop_ctx *)h->data;
  ctx->pipe_server = NULL;
  ctx->server_ref = 0;
  ctx_cb_release(ctx);
  free(h);
}

/* Remove the filesystem entry `path` only when it still resolves to the recorded `dev`/`ino` pair. A missing
   entry is already cleaned, and a mismatch or other stat failure means the name is not ours to remove
   (replaced or unstatable). */
static void unlink_if_identity(const char *path, dev_t dev, ino_t ino) {
  struct stat st;
  if (stat(path, &st) != 0) return;
  if (st.st_dev == dev && st.st_ino == ino) unlink(path);
}

/* Apply the inode-conditional removal for this context's recorded bound path, then clear the record so the
   decision is made exactly once and a repeated close is a no-op. */
static void unlink_bound_path_if_ours(loop_ctx *ctx) {
  if (ctx->pipe_path[0] == '\0') return;
  unlink_if_identity(ctx->pipe_path, ctx->pipe_dev, ctx->pipe_ino);
  ctx->pipe_path[0] = '\0';
}

/* Close whichever listening handle this context owns. Both are loop-affine, so the caller is the loop's
   owner. `uv_is_closing` keeps a repeated close request from touching the same handle twice; the pipe
   handle's pointer is cleared only by its close callback, so it stays valid until libuv is done with it.
   For a filesystem listener the close-apply path removes the bound path conditionally, before the handle is
   closed: an entry replaced while the listener was live is left alone. */
static void close_listening_handle(loop_ctx *ctx) {
  if (ctx->pipe_server != NULL) {
    unlink_bound_path_if_ours(ctx);
    if (!uv_is_closing((uv_handle_t *)ctx->pipe_server))
      uv_close((uv_handle_t *)ctx->pipe_server, on_pipe_server_close);
  } else if (!uv_is_closing((uv_handle_t *)&ctx->server)) {
    uv_close((uv_handle_t *)&ctx->server, on_server_close);
  }
}

static void on_signal_close(uv_handle_t *h) {
  loop_ctx *ctx = (loop_ctx *)h->data;
  ctx->signal_ref = 0;
  ctx_cb_release(ctx);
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
  /* A restart advances the epoch so the previous loop's queued events and submissions can never be read as
     the new loop's. The counter is never wrapped: at its limit loop creation is refused and the context stays
     stopped rather than reusing an epoch. */
  if (ctx->epoch == UINT64_MAX) { uv_mutex_unlock(&ctx->sub_lock); return 0; }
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
  ctx->epoch++;
  /* A drop recorded against the previous loop says nothing about the new one, and a resolved slot from it is
     not a result the new loop may hand to a registration. */
  ctx->ev_dropped = 0;
  for (int i = 0; i < MAX_RESOLVE; i++) ctx->resolved[i].used = 0;
  /* A reserved spawn result belongs to the previous loop's submission; the restarted loop's spawn events are
     the only ones its Lean table can answer, so the old reservations are released here. */
  for (int i = 0; i < MAX_PROC_RESULT; i++) ctx->proc_results[i].used = 0;
  ctx->loop = loop;
  ctx->async_up = 1;
  ctx->wheel_timer_up = 1;
  ctx->parked = 0;
  ctx->wake_pending = 0;
  /* Raw and direct admission gates belong to the loop incarnation being retired: a teardown drain may close
     them while no loop exists (a stop before the first bind or a restart), so publishing a fresh loop reopens
     admission for its registrations. A live or partially destroyed loop's gates stay as teardown left them. */
  uv_mutex_lock(&ctx->raw_lock);
  ctx->raw_closed = 0;
  uv_mutex_unlock(&ctx->raw_lock);
  __atomic_store_n(&ctx->direct_drain_done, 0, __ATOMIC_SEQ_CST);
  __atomic_store_n(&ctx->direct_closing, 0, __ATOMIC_SEQ_CST);
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

static void on_accept_tmp_close(uv_handle_t *h) {
  free(h);
}

/* Queue an accepted descriptor to a target context's owner. Returns 1 when the record is queued, 0 when the
   target's loop or queue cannot take it; the caller closes the descriptor on 0. */
static int push_accept_fd(loop_ctx *target, int fd) {
  if (target == NULL || !target->mutex_up) return 0;
  /* The liveness decision, the stopping check, the enqueue, the readiness check and the wake all share
     `sub_lock` with the target's `close_all`: a descriptor is either queued before the async handle closes, or
     refused rather than queued into a loop whose teardown has started. A nonzero target that has already
     published its stop is refused here, before the descriptor becomes queued work; the static default context
     keeps its legacy acceptance-and-restart behavior. The wake uses the parked/pending handshake under the same
     lock, so an unparked loop records a pending wake and a parked loop is woken. */
  uv_mutex_lock(&target->sub_lock);
  if (target->loop == NULL || !submit_room(target) ||
      (target != &g_default_ctx && target->stopping)) {
    uv_mutex_unlock(&target->sub_lock);
    return 0;
  }
  submit_t *s = &target->sub[target->sub_n++];
  sub_publish_locked(target);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_ACCEPT_FD;
  s->fd = fd;
  s->epoch = target->epoch;
  if (!target->stopping) sub_wake_locked(target);
  uv_mutex_unlock(&target->sub_lock);
  return 1;
}

/* Queue a rehomed descriptor to a target context's owner. Returns 1 when the record is queued, 0 when the
   target's loop or queue cannot take it; the caller closes the descriptor and reports the refusal to its own
   loop. The record takes one ordinary queue slot, counted against any commit slot the same loop has reserved
   as a move's source. The accept-side check here is a fast refusal, not the authority: the target applies its
   own check under `sub_lock` and reports `REHOME_TARGET_STOPPED` rather than dropping the descriptor. */
static int push_rehome_fd(loop_ctx *target, int fd, uint64_t ticket, uint64_t source, uint32_t source_id,
                          uint64_t ticket3) {
  if (target == NULL || !target->mutex_up) return 0;
  uv_mutex_lock(&target->sub_lock);
  if (target->loop == NULL || !submit_room(target) || target->stopping) {
    uv_mutex_unlock(&target->sub_lock);
    return 0;
  }
  submit_t *s = &target->sub[target->sub_n++];
  sub_publish_locked(target);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_REHOME_FD;
  s->fd = fd;
  s->ticket = ticket;
  /* Where the source loop is, so the target can hand it the finish of the move once it has decided. */
  s->target = source;
  s->id = source_id;
  s->ticket3 = ticket3;
  s->epoch = target->epoch;
  if (!target->stopping) sub_wake_locked(target);
  uv_mutex_unlock(&target->sub_lock);
  return 1;
}

/* Queue the commit of a successful move on the source loop: the target adopted the descriptor, and the source
   handle is closed here, on its own loop. Tolerates a source loop that has gone or is stopping, in which case
   teardown already owns the slot and there is nothing to commit.

   The move record is the authority for whether this commit belongs to an admitted move: it is marked committed
   under both the source's `sub_lock` and the move table's lock, the same serialisation the caller's release
   takes, so the answer is decided exactly once. The per-slot reservation is still consumed here, because it is
   what makes the commit's queue slot fit after the target has adopted the descriptor. */
static int push_rehome_commit(loop_ctx *source, uint64_t source_handle, uint32_t full_id, uint64_t ticket3) {
  uint32_t idx = full_id & CONN_IDX_MASK;
  if (source == NULL || !source->mutex_up || full_id == 0 || idx >= MAX_CONN) return 0;
  int committed = 0;
  uv_mutex_lock(&source->sub_lock);
  if (source->loop == NULL || (source != &g_default_ctx && source->stopping)) {
    uv_mutex_unlock(&source->sub_lock);
    return 0;
  }
  /* Consume the reservation the source apply took for this move: its slot is already accounted for, so the
     record fits even when ordinary work has filled the queue up to the reservation. A missing reservation means
     this commit does not name the move it claims (a rolled-back or cancelled move), so the target must roll
     back instead of appending work nobody reserved. */
  conn_t *c = &source->conns[idx];
  if (c->used && c->id == full_id && conn_reserved(c) && conn_rehoming(c) &&
      source->sub_n < MAX_SUBMIT && move_lock_acquire()) {
    committed = move_rec_commit_locked(source_handle, ticket3);
    if (committed) {
      conn_set_reserved(c, 0);
      if (source->sub_reserved > 0) source->sub_reserved--;
      conn_write_pending_inc(source, idx, full_id);
      conn_read_pending_inc(source, idx, full_id);
      submit_t *s = &source->sub[source->sub_n++];
      sub_publish_locked(source);
      memset(s, 0, sizeof(*s));
      s->kind = SUB_REHOME_COMMIT;
      s->conn = idx;
      s->id = full_id;
      s->ticket3 = ticket3;
      s->epoch = source->epoch;
      s->fd = -1;
      if (!source->stopping) sub_wake_locked(source);
    }
    uv_mutex_unlock(&g_move_lock);
  }
  uv_mutex_unlock(&source->sub_lock);
  return committed;
}

/* Take one client off the acceptor's backlog and hand its descriptor to a target. The temporary handle is
   closed on this loop after `dup`, so the target loop's `uv_tcp_open` owns the only remaining reference. The
   target set and the round-robin cursor are the owner thread's alone here: registration finishes before the
   listening callback is installed. */
static void on_conn_dispatch(loop_ctx *ctx, uv_stream_t *server, int status) {
  if (status < 0) {
    /* A listener callback reported a negative status before a client could be taken, so there is no connection
       to route. The linked Linux libuv reports an `accept(2)` failure as a zero callback status, so this branch
       is not an `accept(2)` errno report; it forwards whatever negative status the callback did report, so a
       parked accept fails with the cause instead of waiting on a connection that cannot arrive. */
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)status, 0);
    return;
  }
  accept_tmp_t *t = malloc(sizeof(accept_tmp_t));
  if (t == NULL) { push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ENOMEM, 0); return; }
  uv_tcp_init(ctx->loop, &t->handle);
  t->handle.data = NULL;
  int accepted = uv_accept(server, (uv_stream_t *)&t->handle);
  if (accepted != 0) {
    /* The dispatch route applies the descriptor to each registered target, so its own `uv_accept` failure has
       no connection to route and must not be dropped: report the actual status with no connection id and no
       ticket, so a parked public accept fails with the cause. */
    uv_close((uv_handle_t *)&t->handle, on_accept_tmp_close);
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)accepted, 0);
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
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)(dupfd < 0 ? UV_EIO : UV_ECANCELED), 0);
    return;
  }
  int slot = ctx->accept_target_rr;
  ctx->accept_target_rr = (slot + 1) % n;
  /* The stored value is only an opaque identity, never a storage address: resolve it and hold a live
     reference for exactly this dispatch. A stale or sealed target fails closed rather than routing to a
     successor that happens to reuse its allocator slot. */
  loop_ctx *target = NULL;
  ctx_entry *target_ref = NULL;
  if (!ctx_acquire(ctx->accept_target_ids[slot], &target, &target_ref)) {
    close(dupfd);
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ECANCELED, 0);
    return;
  }
  int queued = push_accept_fd(target, dupfd);
  ctx_release(target_ref);
  if (!queued) {
    /* The target could not take the record: close the descriptor and surface the failure on this loop. */
    close(dupfd);
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ENOMEM, 0);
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
    push_ev(ctx, EV_NO_SLOT, 0, 0, 0);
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
  peer_snapshot_capture(ctx, c);
  push_ev(ctx, EV_ACCEPT, (uint64_t)c->id, 0, 0);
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
       size advisory and let a caller that asked for seven bytes receive ten. The ticket stays on the slot until
       `np_uv_ctx_take` consumes exactly the bytes this event names. */
    size_t n = c->len;
    if (c->want != 0 && n > c->want) n = c->want;
    c->pending = 0; c->want = 0;
    c->delivered_valid = 1;
    c->delivered_n = n;
    c->delivered_ticket = c->read_ticket;
    push_read_event(c, c->id, (uint64_t)n, c->read_ticket);
    return;
  }
  if (c->eof) {
    uint64_t ticket = c->read_ticket;
    c->pending = 0; c->want = 0; c->read_ticket = 0;
    push_read_event(c, c->id, 0, ticket);
    return;
  }
  if (c->rerr) {
    int e = c->rerr; c->rerr = 0; c->pending = 0; c->want = 0;
    uint64_t ticket = c->read_ticket;
    c->read_ticket = 0;
    push_read_event(c, c->id, (uint64_t)(int64_t)e, ticket);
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
  /* The slot may already name a successor. Only the connection that queued this write may have its in-flight
     counter adjusted; the completion itself always reports the write's own identity and ticket. */
  if (c->used && c->id == w->id && c->writes > 0) c->writes--;
  if (w->embedded) {
    if (c->emb_write_busy && c->emb_write.id == w->id && c->emb_write.ticket == w->ticket)
      c->emb_write_busy = 0;
  }
  free(w->p);
  push_ev(ctx, EV_WRITE, (uint64_t)w->id, (uint64_t)(int64_t)status, w->ticket);
  if (!w->embedded) free(w);
  ctx_cb_release(ctx);
}

static void cr_release(connect_req_t *cr) {
  if (cr == NULL || --cr->refs != 0) return;
  loop_ctx *ctx = cr->c != NULL ? cr->c->owner : NULL;
  free(cr);
  /* Released only once both the connect callback and the timeout timer are done with the request. */
  ctx_cb_release(ctx);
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
    push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)status, token, cr->ticket);
    cr_release(cr);
    return;
  }
  uv_tcp_nodelay(&c->handle, 1);
  peer_snapshot_capture(ctx, c);
  push_ev(ctx, EV_CONNECT, (uint64_t)c->id, token, cr->ticket);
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
  push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ETIMEDOUT, cr->token, cr->ticket);
}

/* **Accept one filesystem-path connection.** A pipe listener's accepted handle is a `uv_pipe_t` allocated for
   the slot, which `conn_stream`/`conn_handle` already select exactly as they do for an adopted pair end. There
   is no Nagle setting and no peer address for this route, so only the acceptance is recorded. */
static void on_pipe_conn(uv_stream_t *server, int status) {
  loop_ctx *ctx = (loop_ctx *)server->data;
  if (status < 0) {
    /* A client that vanished, or a readiness this callback consumed, leaves nothing to accept and the next
       connection is taken normally, so those two statuses are not reported. Every other native failure is,
       because an accept parked in Lean would otherwise wait on a listener that cannot hand it the connection. */
    if (status == UV_ECONNABORTED || status == UV_EAGAIN) return;
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)status, 0);
    return;
  }
  conn_t *c = slot_alloc(ctx);
  if (c == NULL) {
    /* No free slot. Take the client off the backlog anyway, so the listening pipe does not stay readable and
       spin this callback, and report it so the pending accept fails loudly. A failure to allocate or initialize
       the reject handle, or a native accept failure, is reported as the accept failure it is rather than as a
       full slot table. Transient statuses mean no client reached the reject handle, so they are not reported;
       the listener stays open throughout. */
    uv_pipe_t *r = malloc(sizeof(*r));
    if (r == NULL) {
      push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ENOMEM, 0);
      return;
    }
    int init_status = uv_pipe_init(ctx->loop, r, 0);
    if (init_status != 0) {
      free(r);
      push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)init_status, 0);
      return;
    }
    r->data = NULL;
    int accept_status = uv_accept(server, (uv_stream_t *)r);
    if (accept_status != 0) {
      uv_close((uv_handle_t *)r, on_reject_close);
      if (accept_status != UV_ECONNABORTED && accept_status != UV_EAGAIN)
        push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)accept_status, 0);
      return;
    }
    uv_close((uv_handle_t *)r, on_reject_close);
    push_ev(ctx, EV_NO_SLOT, 0, 0, 0);
    return;
  }
  uv_pipe_t *p = malloc(sizeof(*p));
  if (p == NULL) {
    /* No handle was initialized for this slot, so it is released here rather than through a close callback. */
    unix_cred_snapshot_clear(ctx, (uint32_t)c->idx);
    if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
    c->used = 0; c->id = 0; c->owner = NULL;
    if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
    ctx_cb_release(ctx);
    push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_ENOMEM, 0);
    return;
  }
  uv_pipe_init(ctx->loop, p, 0);
  p->data = c;
  c->pipe = p;
  int r = uv_accept(server, (uv_stream_t *)p);
  if (r != 0) {
    /* The handle was initialized for this slot, so the generic close path frees it and retires the slot. The
       failure event is queued before that close callback runs, so a parked accept sees the cause before reuse. */
    uv_close((uv_handle_t *)p, on_close);
    if (r != UV_ECONNABORTED && r != UV_EAGAIN)
      push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)r, 0);
    return;
  }
  ctx->cnt[CNT_ACCEPT]++;
  unix_cred_snapshot_capture(ctx, c);
  push_ev(ctx, EV_ACCEPT, (uint64_t)c->id, 0, 0);
}

static void pipe_cr_release(pipe_connect_req_t *cr) {
  if (cr == NULL || --cr->refs != 0) return;
  loop_ctx *ctx = cr->c != NULL ? cr->c->owner : NULL;
  free(cr);
  /* Released only once both the connect callback and the timeout timer are done with the request. */
  ctx_cb_release(ctx);
}

static void on_pipe_connect_timer_close(uv_handle_t *h) {
  pipe_cr_release((pipe_connect_req_t *)h->data);
}

/* **A filesystem-path connect completed.** The completion reuses the established connect events, so the Lean
   waiter is resolved by the token and ticket exactly as an IP connect's is. A failure closes the slot through
   the generic pipe close path; a success leaves the connected pipe in the slot. */
static void on_pipe_connect(uv_connect_t *req, int status) {
  pipe_connect_req_t *cr = (pipe_connect_req_t *)req;
  conn_t *c = cr->c;
  loop_ctx *ctx = c->owner;
  uint32_t token = cr->token;
  if (cr->done) { pipe_cr_release(cr); return; }
  cr->done = 1;
  if (cr->timed) {
    uv_timer_stop(&cr->timer);
    uv_close((uv_handle_t *)&cr->timer, on_pipe_connect_timer_close);
  }
  if (status < 0) {
    if (!uv_is_closing(conn_handle(c)))
      uv_close(conn_handle(c), on_close);
    push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)status, token, cr->ticket);
    pipe_cr_release(cr);
    return;
  }
  unix_cred_snapshot_capture(ctx, c);
  push_ev(ctx, EV_CONNECT, (uint64_t)c->id, token, cr->ticket);
  pipe_cr_release(cr);
}

static void on_pipe_connect_timeout(uv_timer_t *h) {
  pipe_connect_req_t *cr = (pipe_connect_req_t *)h->data;
  loop_ctx *ctx = cr->c->owner;
  if (cr->done) return;
  cr->done = 1;
  uv_timer_stop(&cr->timer);
  uv_close((uv_handle_t *)&cr->timer, on_pipe_connect_timer_close);
  conn_t *c = cr->c;
  if (c != NULL && !uv_is_closing(conn_handle(c)))
    uv_close(conn_handle(c), on_close);
  push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ETIMEDOUT, cr->token, cr->ticket);
}

static void on_shutdown(uv_shutdown_t *req, int status) {
  shutdown_req_t *sh = (shutdown_req_t *)req;
  conn_t *c = sh->c;
  loop_ctx *ctx = c->owner;
  /* The completion names the connection that submitted it, even if the slot already names a successor. */
  push_ev(ctx, EV_SHUTDOWN, (uint64_t)sh->id, (uint64_t)(int64_t)status, sh->ticket);
  free(sh);
  ctx_cb_release(ctx);
}

/* Append one submission. `full_id` is a connection's full public identity for a connection operation and 0
   otherwise; the record keeps both its slot and that identity so a stale submission can never be applied to a
   slot's successor. `ticket` is the private registration ticket the operation belongs to, and `epoch` names the
   loop generation it was queued for. Returns 1 when it was queued, 0 when the queue is full or the loop is gone
   -- a caller that sees 0 must fail its operation rather than wait for a completion that was never asked for. */
static int push_submit(loop_ctx *ctx, int kind, uint32_t full_id, uint64_t ticket,
                       char *p, size_t n, size_t want) {
  int conn_op = kind == SUB_READ || kind == SUB_WRITE || kind == SUB_WRITEV ||
                kind == SUB_SHUTDOWN || kind == SUB_CLOSE;
  uint32_t idx = full_id & CONN_IDX_MASK;
  if (!ctx->mutex_up) { free(p); return 0; }
  if (conn_op && (full_id == 0 || idx >= MAX_CONN)) { free(p); return 0; }
  /* The loop's liveness, the enqueue, the stop/readiness checks and the wake are one critical section under
     the lock `close_all` takes to close the async handle. The owner's teardown therefore cannot free the loop
     between this record's readiness decision and its wake, and a record is never queued into a loop that is
     already gone or, for a nonzero context, into a loop whose stop has already been published. The wake uses
     the parked/pending handshake: while the loop is parked the async wake is sent under this lock, and while
     it is not parked a pending bit stops it from entering a blocking poll past this record. The default
     context is the static `g_default_ctx`: it keeps its legacy acceptance after a stop so it can be restarted,
     and only a registered context rejects a post-stop submission. */
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || (ctx != &g_default_ctx && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    free(p);
    return 0;
  }
  /* A connection whose descriptor the owner has already handed to another loop is closing here; refuse the
     operation at the queue instead of applying it to a slot that is on its way out. */
  if (conn_op && idx < MAX_CONN && conn_rehoming(&ctx->conns[idx])) {
    uv_mutex_unlock(&ctx->sub_lock);
    free(p);
    return 0;
  }
  if (conn_op && conn_write_order_kind(kind)) conn_write_pending_inc(ctx, idx, full_id);
  if (conn_op && conn_read_order_kind(kind)) conn_read_pending_inc(ctx, idx, full_id);
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = kind;
  s->conn = conn_op ? idx : 0;
  s->id = conn_op ? full_id : 0;
  s->ticket = ticket;
  s->epoch = ctx->epoch;
  s->p = p; s->n = n; s->want = want;
  s->family = 4; s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

/* Queue one rehome on the source loop. `ticket` names the source-side registration (its refusal event) and
   `ticket2` the target-side registration (the adoption acknowledgement). The source slot and identity are
   checked here under the queue lock for a fast refusal; the applying loop re-checks freshness, which is the
   authority, because a queued read may still be ahead of this record. Admission also reserves this loop's
   submission slot for the commit the target will queue after it adopts, in the same critical section, so the
   answer covers both records the move will need. Returns 1 when queued, 0 when the loop is gone, it has
   stopped, the queue has no room for the record plus its reserved commit, or the handle no longer names a live
   slot, and 2 when the move-record table is exhausted. Admission with 2 changes nothing: no reservation, no
   queued record, and no in-flight mark, so the caller reports the distinct exhaustion failure instead of a
   pre-commit cancellation. */
static int push_rehome(loop_ctx *ctx, uint32_t full_id, uint64_t target, uint64_t ticket, uint64_t ticket2,
                       uint64_t ticket3, uint64_t source_handle) {
  uint32_t idx = full_id & CONN_IDX_MASK;
  if (full_id == 0 || idx >= MAX_CONN || target == 0) return 0;
  if (!ctx->mutex_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  /* Admission and the future commit's reservation are one critical section. The record appended here and the
     commit the target will queue after adopting the descriptor must both fit, so a queue with only one free slot
     refuses the move now — before any descriptor is handed over — rather than admitting a move whose commit
     could never be queued. */
  int refuse = ctx->loop == NULL || (ctx != &g_default_ctx && ctx->stopping) ||
               ctx->sub_n + ctx->sub_reserved + 2 > MAX_SUBMIT;
  if (!refuse) {
    conn_t *c = &ctx->conns[idx];
    if (!c->used || c->id != full_id || conn_rehoming(c)) refuse = 1;
    else {
      /* The durable record and the source capacity reservation are published in this one critical section, so
         a commit cannot mark a move whose admission is still in progress and an exhausted table leaves no
         reservation behind. A full table is reported separately from the ordinary refusals so the caller can
         name exhaustion instead of pretending a pre-commit cancellation. */
      if (!move_lock_acquire()) refuse = 1;
      else {
        if (!move_rec_insert_locked(source_handle, ticket, ticket3, full_id, idx)) {
          uv_mutex_unlock(&g_move_lock);
          uv_mutex_unlock(&ctx->sub_lock);
          return 2;
        }
        uv_mutex_unlock(&g_move_lock);
        ctx->sub_reserved++;
        conn_set_reserved(c, 1);
        conn_set_rehoming(c, 1);
      }
    }
  }
  if (refuse) { uv_mutex_unlock(&ctx->sub_lock); return 0; }
  conn_write_pending_inc(ctx, idx, full_id);
  conn_read_pending_inc(ctx, idx, full_id);
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_REHOME;
  s->conn = idx;
  s->id = full_id;
  s->ticket = ticket;
  s->ticket2 = ticket2;
  s->ticket3 = ticket3;
  s->target = target;
  s->source = source_handle;
  s->epoch = ctx->epoch;
  s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

/* Submit an outbound IPv4 connect. The address and port are host order. The token identifies the Lean
   waiter and the ticket identifies its registration; the loop allocates the slot, so a carrier never touches
   ctx->conns. Returns 1 when queued, 0 when the loop is gone, the submission queue is full, or a nonzero
   context has already been stopped. */
LEAN_EXPORT lean_object *np_uv_ctx_connect_t(uint64_t handle, uint32_t addr, uint32_t port, uint32_t token,
                                             uint32_t timeout_ms, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || (handle != 0 && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_CONNECT; s->n = addr; s->want = port;
  s->token = token; s->timeout = timeout_ms; s->ticket = ticket; s->epoch = ctx->epoch;
  s->family = 4; s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* Submit an outbound IPv6 connect. `addr` is the 16 address bytes in network order; the port is host order. The
   token identifies the Lean waiter exactly as the IPv4 export's does, and the ticket its registration. Returns 1
   when queued, 0 when the loop is gone, the submission queue is full, a nonzero context has already been
   stopped, or the byte array is not 16 bytes. */
LEAN_EXPORT lean_object *np_uv_ctx_connect6_t(uint64_t handle, lean_object *addr, uint32_t port,
                                              uint32_t token, uint32_t timeout_ms, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  if (lean_sarray_size(addr) < 16) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || (handle != 0 && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_CONNECT; s->want = port;
  s->token = token; s->timeout = timeout_ms; s->ticket = ticket; s->epoch = ctx->epoch;
  s->family = 6; memcpy(s->a6, lean_sarray_cptr(addr), 16); s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* Submit an outbound filesystem-path connect. `path` is the pathname bytes, without a trailing NUL; a name
   the filesystem namespace cannot hold is refused here as well as at the public surface, so no truncated name
   ever reaches `uv_pipe_connect`. The token identifies the Lean waiter and the ticket its registration; the
   loop allocates the slot and starts the pipe, so a carrier never touches `ctx->conns`. The name is copied
   into the submission because it outlives this call; libuv copies it again into the handle. Returns 1 when
   queued and 0 when the loop is gone, the submission queue is full, a nonzero context has already been
   stopped, or the bytes are not a usable path. */
LEAN_EXPORT lean_object *np_uv_ctx_pipe_connect(uint64_t handle, lean_object *path, uint32_t token,
                                                uint32_t timeout_ms, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  size_t n = lean_sarray_size(path);
  const char *src = lean_sarray_cptr(path);
  if (n == 0 || n > 107 || memchr(src, 0, n) != NULL)
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  char *copy = malloc(n + 1);
  if (copy == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  memcpy(copy, src, n);
  copy[n] = '\0';
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || ctx->sub_n >= MAX_SUBMIT || (handle != 0 && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    free(copy);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_PIPE_CONNECT; s->p = copy; s->n = n;
  s->token = token; s->timeout = timeout_ms; s->ticket = ticket; s->epoch = ctx->epoch;
  s->family = 0; s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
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
  uv_mutex_lock(&ctx->res_lock);
  ctx->res_live++;
  __atomic_store_n(&ctx->res_live_mirror, ctx->res_live, __ATOMIC_RELEASE);
  uv_mutex_unlock(&ctx->res_lock);
}

static void res_live_dec(loop_ctx *ctx) {
  if (!ctx->res_lock_up) return;
  uv_mutex_lock(&ctx->res_lock);
  if (ctx->res_live > 0) ctx->res_live--;
  __atomic_store_n(&ctx->res_live_mirror, ctx->res_live, __ATOMIC_RELEASE);
  uv_mutex_unlock(&ctx->res_lock);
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
    res_cancel_publish_locked(ctx);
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
    push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)status, rr->ticket);
  } else {
    resolve_slot_t *slot = NULL;
    for (int i = 0; i < MAX_RESOLVE; i++)
      if (!ctx->resolved[i].used) { slot = &ctx->resolved[i]; break; }
    if (slot == NULL) {
      push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOMEM, rr->ticket);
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
        push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOENT, rr->ticket);
      } else if (ai != NULL) {
        /* More records than the slot holds: report the refusal rather than quietly trying a prefix. */
        slot->used = 0;
        push_ev(ctx, EV_RESOLVE_FAIL, token, (uint64_t)(int64_t)UV_ENOBUFS, rr->ticket);
      } else {
        push_ev(ctx, EV_RESOLVE, token, slot->count, rr->ticket);
      }
    }
  }
  if (res != NULL) uv_freeaddrinfo(res);
  free(rr->host);
  free(rr);
  ctx_cb_release(ctx);
}

/* Submit a name resolution. The host is copied before returning, because a Lean string may move. Returns 1 when
   queued, 0 when the loop is gone, the submission queue is full, or the request table is full. */
LEAN_EXPORT lean_object *np_uv_ctx_resolve_t(uint64_t handle, lean_object *host, uint32_t token,
                                             uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  char *h = strdup(lean_string_cstr(host));
  if (h == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  /* Liveness, enqueue and wake are all decided under the lock that publishes `ctx->loop` and the async handle's
     readiness and that serializes the handle's close: a submission either sees the loop live and enqueues
     before teardown can publish it gone, or refuses rather than queueing into a dead loop; and its wake cannot
     race the handle's teardown. */
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || ctx->stopping) {
    uv_mutex_unlock(&ctx->sub_lock); free(h);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  if (!submit_room(ctx)) { uv_mutex_unlock(&ctx->sub_lock); free(h); CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0))); }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_RESOLVE; s->p = h;
  s->token = token; s->ticket = ticket; s->epoch = ctx->epoch;
  s->family = 4; s->fd = -1;
  /* The wake shares the lock with loop publication and async-handle close: a parked loop is woken directly,
     and an unparked loop records the pending bit so it cannot park past this submission. */
  sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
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
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(RES_CANCEL_NOTHING));
  uint32_t status = RES_CANCEL_NOTHING;
  int wake = 0;
  /* The queue mutex's first initialization is serialized by `uv_once`; without it nothing was ever
     initialized, so no submission and no request state can exist. */
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(RES_CANCEL_NOTHING)));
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
      /* Removing the last queued record empties the queue; reset the counters so later queues reuse the array
         from the start and the capacity bound does not leak retired head positions. */
      if (ctx->sub_head >= ctx->sub_n) {
        ctx->sub_n = 0;
        ctx->sub_head = 0;
      }
      sub_publish_locked(ctx);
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
          res_cancel_publish_locked(ctx);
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
  /* The wake decision is made while the queue lock is held: the parked/pending handshake shares that lock with
     the loop's park decision and with the async handle's close, so a parked loop is woken and an unparked loop
     records a pending wake before parking. */
  if (wake && live) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(status)));
}

/* The addresses of one completed resolution, as `count` records of 17 bytes. The slot is released here; a token
   with no slot reports an empty array, which the Lean side treats as a mismatched completion. */
LEAN_EXPORT lean_object *np_uv_ctx_resolved(uint64_t handle, uint32_t token) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  if (!ctx_owner_check(ctx_ref)) CTX_RETURN(ctx_owner_error());
  for (int i = 0; i < MAX_RESOLVE; i++) {
    resolve_slot_t *slot = &ctx->resolved[i];
    if (slot->used && slot->token == token) {
      size_t n = (size_t)slot->count * 17;
      lean_object *arr = lean_alloc_sarray(1, n, n);
      memcpy(lean_sarray_cptr(arr), slot->addr, n);
      slot->used = 0;
      CTX_RETURN(lean_io_result_mk_ok(arr));
    }
  }
  lean_object *arr = lean_alloc_sarray(1, 0, 0);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

/* **Signal-watcher region: per-delivery signal watchers and `np_uv_raise`.**
   This is a separate, additive counterpart to the legacy single-waiter path (`SUB_SIGNAL`/`EV_SIGNAL`, kind 7),
   which stays unchanged. Each delivery uses its own slot holding one `uv_signal_t` armed for exactly one
   delivery; the slot is settled once and released by `np_uv_ctx_signal_watcher_free` (or by teardown). All
   native operations are submissions applied on the loop thread. A small process-wide mutex guards the
   per-context slot tables and the monotonic watcher-token source.

   Event kind 22 (`EV_SIGNAL_WATCHER`) is the watcher family's result record, with the 64-bit watcher token in
   the ticket word so a delivery matches its exact watcher:
     arg = 0: the watcher delivered; conn is the delivered signum (positive), ticket = watcher token.
     arg = 1: `uv_signal_init` failed; conn is the signed negative libuv status, ticket = watcher token.
     arg = 2: `uv_signal_start` failed (or a start was applied to a slot that is not fresh); conn is the signed
              negative libuv status, ticket = watcher token. */
#define EV_SIGNAL_WATCHER 22
#define SUB_SIGNAL_WATCHER 18

#define SW_OP_START 1
#define SW_OP_STOP 2
#define SW_OP_FREE 3

#define SW_STATE_NEW 0
#define SW_STATE_ARMED 1
#define SW_STATE_SETTLED 2
#define SW_STATE_STOPPED 3
#define SW_STATE_FAILED 4

#define SW_MAX_SLOTS 128

typedef struct signal_watcher_handle signal_watcher_handle;
typedef struct signal_watcher_slot signal_watcher_slot;
typedef struct signal_watcher_table signal_watcher_table;

struct signal_watcher_slot {
  int used;
  int state;
  uint64_t token;
  uint32_t signum;
  signal_watcher_handle *handle;
};

struct signal_watcher_table {
  loop_ctx *ctx;
  int live;
  signal_watcher_slot slots[SW_MAX_SLOTS];
  signal_watcher_table *next;
};

struct signal_watcher_handle {
  uv_signal_t handle;
  uint64_t token;
  uint32_t signum;
  loop_ctx *ctx;
  signal_watcher_slot *slot;
};

static uv_once_t g_sw_once = UV_ONCE_INIT;
static uv_mutex_t g_sw_lock;
static int g_sw_lock_up;
static signal_watcher_table *g_sw_tables;
static uint64_t g_sw_next_token = 1;
static int g_sw_tokens_exhausted;

static void sw_init_lock(void) {
  g_sw_lock_up = (uv_mutex_init(&g_sw_lock) == 0);
}

static int sw_ready(void) {
  uv_once(&g_sw_once, sw_init_lock);
  return g_sw_lock_up;
}

static signal_watcher_table *sw_table_find_locked(loop_ctx *ctx) {
  for (signal_watcher_table *t = g_sw_tables; t != NULL; t = t->next)
    if (t->ctx == ctx) return t;
  return NULL;
}

static void sw_table_remove_locked(signal_watcher_table *t) {
  signal_watcher_table **pp = &g_sw_tables;
  while (*pp != NULL && *pp != t) pp = &(*pp)->next;
  if (*pp == t) *pp = t->next;
  free(t);
}

static signal_watcher_slot *sw_slot_find_locked(loop_ctx *ctx, uint64_t token,
                                                signal_watcher_table **out_table) {
  if (token == 0) return NULL;
  signal_watcher_table *t = sw_table_find_locked(ctx);
  if (t == NULL) return NULL;
  for (int i = 0; i < SW_MAX_SLOTS; i++) {
    signal_watcher_slot *s = &t->slots[i];
    if (s->used && s->token == token) {
      if (out_table != NULL) *out_table = t;
      return s;
    }
  }
  return NULL;
}

static void on_signal_watcher_close(uv_handle_t *h);

static void sw_close_handle(signal_watcher_handle *wh) {
  if (wh == NULL) return;
  wh->slot = NULL;
  uv_signal_stop(&wh->handle);
  uv_close((uv_handle_t *)&wh->handle, on_signal_watcher_close);
}

static void on_signal_watcher_close(uv_handle_t *h) {
  signal_watcher_handle *wh = (signal_watcher_handle *)h->data;
  free(wh);
}

static void on_signal_watcher(uv_signal_t *h, int signum) {
  signal_watcher_handle *wh = (signal_watcher_handle *)((uv_handle_t *)h)->data;
  if (wh == NULL) return;
  /* One delivery per slot: stop the watcher here; `free`/teardown closes the stopped handle. */
  uv_signal_stop(h);
  signal_watcher_slot *slot = wh->slot;
  if (slot != NULL && sw_ready()) {
    uv_mutex_lock(&g_sw_lock);
    if (slot->used && slot->token == wh->token && slot->handle == wh) {
      slot->state = SW_STATE_SETTLED;
    }
    uv_mutex_unlock(&g_sw_lock);
  }
  push_ev(wh->ctx, EV_SIGNAL_WATCHER, (uint64_t)signum, 0, wh->token);
}

static void sw_apply_start(loop_ctx *ctx, uint64_t token) {
  signal_watcher_slot *slot = NULL;
  uint32_t signum = 0;
  int bad = 0;
  uv_mutex_lock(&g_sw_lock);
  slot = sw_slot_find_locked(ctx, token, NULL);
  if (slot == NULL) {
    uv_mutex_unlock(&g_sw_lock);
    return;
  }
  if (slot->state != SW_STATE_NEW) bad = 1;
  else signum = slot->signum;
  uv_mutex_unlock(&g_sw_lock);
  if (bad) {
    push_ev(ctx, EV_SIGNAL_WATCHER, (uint64_t)(int64_t)UV_EINVAL, 2, token);
    return;
  }
  signal_watcher_handle *wh = malloc(sizeof(*wh));
  if (wh == NULL) {
    uv_mutex_lock(&g_sw_lock);
    slot = sw_slot_find_locked(ctx, token, NULL);
    if (slot != NULL) slot->state = SW_STATE_FAILED;
    uv_mutex_unlock(&g_sw_lock);
    push_ev(ctx, EV_SIGNAL_WATCHER, (uint64_t)(int64_t)UV_ENOMEM, 1, token);
    return;
  }
  memset(wh, 0, sizeof(*wh));
  int init = uv_signal_init(ctx->loop, &wh->handle);
  if (init < 0) {
    free(wh);
    uv_mutex_lock(&g_sw_lock);
    slot = sw_slot_find_locked(ctx, token, NULL);
    if (slot != NULL) slot->state = SW_STATE_FAILED;
    uv_mutex_unlock(&g_sw_lock);
    push_ev(ctx, EV_SIGNAL_WATCHER, (uint64_t)(int64_t)init, 1, token);
    return;
  }
  wh->handle.data = wh;
  wh->token = token;
  wh->signum = signum;
  wh->ctx = ctx;
  wh->slot = NULL;
  int start = uv_signal_start(&wh->handle, on_signal_watcher, (int)signum);
  if (start < 0) {
    uv_close((uv_handle_t *)&wh->handle, on_signal_watcher_close);
    uv_mutex_lock(&g_sw_lock);
    slot = sw_slot_find_locked(ctx, token, NULL);
    if (slot != NULL) {
      slot->state = SW_STATE_FAILED;
      slot->handle = NULL;
    }
    uv_mutex_unlock(&g_sw_lock);
    push_ev(ctx, EV_SIGNAL_WATCHER, (uint64_t)(int64_t)start, 2, token);
    return;
  }
  int armed = 0;
  uv_mutex_lock(&g_sw_lock);
  slot = sw_slot_find_locked(ctx, token, NULL);
  if (slot != NULL && slot->state == SW_STATE_NEW) {
    slot->handle = wh;
    wh->slot = slot;
    slot->state = SW_STATE_ARMED;
    armed = 1;
  }
  uv_mutex_unlock(&g_sw_lock);
  if (!armed) sw_close_handle(wh);
}

static void sw_apply_stop(loop_ctx *ctx, uint64_t token) {
  signal_watcher_handle *wh = NULL;
  signal_watcher_slot *slot = NULL;
  uv_mutex_lock(&g_sw_lock);
  slot = sw_slot_find_locked(ctx, token, NULL);
  if (slot != NULL) {
    wh = slot->handle;
    slot->handle = NULL;
    if (slot->state == SW_STATE_NEW || slot->state == SW_STATE_ARMED)
      slot->state = SW_STATE_STOPPED;
  }
  uv_mutex_unlock(&g_sw_lock);
  if (slot != NULL && wh != NULL) sw_close_handle(wh);
}

static void sw_apply_free(loop_ctx *ctx, uint64_t token) {
  signal_watcher_handle *wh = NULL;
  signal_watcher_table *t = NULL;
  uv_mutex_lock(&g_sw_lock);
  signal_watcher_slot *slot = sw_slot_find_locked(ctx, token, &t);
  if (slot != NULL) {
    wh = slot->handle;
    slot->handle = NULL;
    slot->used = 0;
    slot->token = 0;
    slot->signum = 0;
    slot->state = 0;
    if (t != NULL) {
      if (t->live > 0) t->live--;
      if (t->live == 0) sw_table_remove_locked(t);
    }
  }
  uv_mutex_unlock(&g_sw_lock);
  if (wh != NULL) sw_close_handle(wh);
}

static void signal_watcher_apply_submit(loop_ctx *ctx, submit_t *s) {
  uint64_t token = s->ticket;
  int op = (int)s->n;
  if (!sw_ready()) return;
  if (op == SW_OP_START) sw_apply_start(ctx, token);
  else if (op == SW_OP_STOP) sw_apply_stop(ctx, token);
  else if (op == SW_OP_FREE) sw_apply_free(ctx, token);
}

/* Close and release every watcher slot of `ctx` during teardown; the close callbacks free the detached handle
   objects, and the table is removed before this returns. The caller is the loop's teardown driver. */
static void signal_watcher_close_all(loop_ctx *ctx) {
  signal_watcher_handle *handles[SW_MAX_SLOTS];
  int n = 0;
  if (!sw_ready()) return;
  uv_mutex_lock(&g_sw_lock);
  signal_watcher_table *t = sw_table_find_locked(ctx);
  if (t != NULL) {
    for (int i = 0; i < SW_MAX_SLOTS; i++) {
      signal_watcher_slot *s = &t->slots[i];
      if (!s->used) continue;
      if (s->handle != NULL && n < SW_MAX_SLOTS) handles[n++] = s->handle;
      s->handle = NULL;
      s->used = 0;
      s->token = 0;
      s->signum = 0;
      s->state = 0;
    }
    sw_table_remove_locked(t);
  }
  uv_mutex_unlock(&g_sw_lock);
  for (int i = 0; i < n; i++) sw_close_handle(handles[i]);
}

/* Create one fresh per-delivery watcher slot for `signum` on this context and return its nonzero token, or 0
   when the context/loop cannot accept it or the table is full. The slot holds no native handle until `start`. */
LEAN_EXPORT lean_object *np_uv_ctx_signal_watcher_new(uint64_t handle, uint32_t signum) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint64(0));
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint64(0)));
  uv_mutex_lock(&ctx->sub_lock);
  int live = ctx->loop != NULL && !(ctx != &g_default_ctx && ctx->stopping);
  uv_mutex_unlock(&ctx->sub_lock);
  if (!live || !sw_ready()) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint64(0)));
  uint64_t token = 0;
  uv_mutex_lock(&g_sw_lock);
  if (!g_sw_tokens_exhausted) {
    signal_watcher_table *t = sw_table_find_locked(ctx);
    if (t == NULL) {
      t = calloc(1, sizeof(*t));
      if (t != NULL) {
        t->ctx = ctx;
        t->next = g_sw_tables;
        g_sw_tables = t;
      }
    }
    if (t != NULL) {
      for (int i = 0; i < SW_MAX_SLOTS; i++) {
        signal_watcher_slot *s = &t->slots[i];
        if (s->used) continue;
        uint64_t next = g_sw_next_token;
        if (next == 0) {
          g_sw_tokens_exhausted = 1;
          break;
        }
        token = next;
        if (next == UINT64_MAX) {
          g_sw_tokens_exhausted = 1;
          g_sw_next_token = 0;
        } else {
          g_sw_next_token = next + 1;
        }
        s->used = 1;
        s->state = SW_STATE_NEW;
        s->token = token;
        s->signum = signum;
        s->handle = NULL;
        t->live++;
        break;
      }
      if (token == 0 && t->live == 0) sw_table_remove_locked(t);
    }
  }
  uv_mutex_unlock(&g_sw_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint64(token)));
}

/* Arm one watcher slot for exactly one delivery; returns 1 when queued, 0 when the token is not this context's
   or the loop refused the submission. Setup failures arrive as event 22 with the slot's token. */
LEAN_EXPORT lean_object *np_uv_ctx_signal_watcher_start(uint64_t handle, uint64_t token) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!sw_ready() || token == 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int found = 0;
  uv_mutex_lock(&g_sw_lock);
  found = sw_slot_find_locked(ctx, token, NULL) != NULL;
  uv_mutex_unlock(&g_sw_lock);
  if (!found) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int queued = push_submit(ctx, SUB_SIGNAL_WATCHER, 0, token, NULL, SW_OP_START, 0);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)queued)));
}

/* Retire one watcher slot's native watcher before a delivery; returns 1 when queued, 0 when refused. */
LEAN_EXPORT lean_object *np_uv_ctx_signal_watcher_stop(uint64_t handle, uint64_t token) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!sw_ready() || token == 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int found = 0;
  uv_mutex_lock(&g_sw_lock);
  found = sw_slot_find_locked(ctx, token, NULL) != NULL;
  uv_mutex_unlock(&g_sw_lock);
  if (!found) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int queued = push_submit(ctx, SUB_SIGNAL_WATCHER, 0, token, NULL, SW_OP_STOP, 0);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)queued)));
}

/* Release one watcher slot and close its stopped handle; returns 1 when queued, 0 when refused. */
LEAN_EXPORT lean_object *np_uv_ctx_signal_watcher_free(uint64_t handle, uint64_t token) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!sw_ready() || token == 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int found = 0;
  uv_mutex_lock(&g_sw_lock);
  found = sw_slot_find_locked(ctx, token, NULL) != NULL;
  uv_mutex_unlock(&g_sw_lock);
  if (!found) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int queued = push_submit(ctx, SUB_SIGNAL_WATCHER, 0, token, NULL, SW_OP_FREE, 0);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)queued)));
}

/* Deliver `signum` to the calling thread through C `raise()`. Returns 0 on success, nonzero when `raise`
   failed. */
LEAN_EXPORT lean_object *np_uv_raise(uint32_t signum) {
  int rc = raise((int)signum);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)rc));
}

/* A signal the Lean side asked to watch: the callback only records it, and the loop thread that drains the
   queue delivers it. Each context has its own watcher handle, so two contexts may watch different signals
   independently; watching a signal that another copy of libuv also handles is the shared-disposition caveat
   at the top of this file. A one-shot watch stops after the first fire; a repeating one stays armed. */
static void on_signal(uv_signal_t *h, int signum) {
  loop_ctx *ctx = (loop_ctx *)h->data;
  push_ev(ctx, EV_SIGNAL, (uint64_t)signum, 0, 0);
  if (!ctx->signal_repeating) uv_signal_stop(h);
}

/* Finish an adopted move. The source loop must accept the commit that closes the old handle *before* success is
   reported: a target that adopted the descriptor but could not hand the source its commit would otherwise report
   a move whose source slot stays marked in flight. A refused commit closes the adopted descriptor here, on the
   target's own owner, so nothing live is left unowned. */
static void rehome_target_adopted(loop_ctx *ctx, submit_t *s, conn_t *c) {
  int committed = 0;
  if (s->id != 0) {
    loop_ctx *source = NULL;
    ctx_entry *source_ref = NULL;
    if (ctx_acquire(s->target, &source, &source_ref)) {
      committed = push_rehome_commit(source, s->target, s->id, s->ticket3);
      ctx_release(source_ref);
    }
  }
  if (!committed) {
    if (!uv_is_closing((uv_handle_t *)&c->handle)) uv_close((uv_handle_t *)&c->handle, on_close);
    push_ev(ctx, EV_REHOME_FAIL, 0, REHOME_FINISH, s->ticket);
    return;
  }
  push_ev(ctx, EV_REHOME, (uint64_t)c->id, 0, s->ticket);
}

/* Report a target's refusal of a rehomed descriptor. The source slot's in-flight mark is cleared by the
   caller's synchronous release, so this only wakes the waiting step with the reason. */
static void rehome_target_refused(loop_ctx *ctx, submit_t *s, uint64_t reason) {
  push_ev(ctx, EV_REHOME_FAIL, 0, reason, s->ticket);
}

static void apply_submit(loop_ctx *ctx, submit_t *s) {
  if (conn_write_order_kind(s->kind))
    conn_write_pending_dec(ctx, s->id & CONN_IDX_MASK, s->id);
  if (conn_read_order_kind(s->kind))
    conn_read_pending_dec(ctx, s->id & CONN_IDX_MASK, s->id);
  /* Signal-watcher region: apply per-delivery signal watcher submissions on the loop thread. */
  if (s->kind == SUB_SIGNAL_WATCHER) { signal_watcher_apply_submit(ctx, s); return; }
  if (s->kind >= SUB_UDP_BIND && s->kind <= SUB_UDP_CLOSE) {
    apply_udp_submit(ctx, s);
    return;
  }
  if (s->kind >= SUB_SRC_OPEN && s->kind <= SUB_SRC_CLOSE) {
    apply_source_submit(ctx, s);
    return;
  }
  if (s->kind == SUB_REHOME_COMMIT) {
    /* The target adopted the descriptor; close the source handle here, on its own loop, and only after the
       target already owns the duplicated socket. A slot that no longer holds this identity has already been
       retired by teardown, so there is nothing to commit. */
    uint32_t idx = s->conn;
    conn_t *c = idx < MAX_CONN ? &ctx->conns[idx] : NULL;
    if (c != NULL && c->used && c->id == s->id) {
      conn_set_rehoming(c, 1);
      if (!uv_is_closing((uv_handle_t *)&c->handle)) uv_close((uv_handle_t *)&c->handle, on_close);
    }
    /* Acknowledge the commit to the registration the move took for it. The event is queued here and dispatched
       after this iteration's poll, so the source handle's descriptor is closed by then and the caller may rely
       on the old handle being consumed. A slot that teardown already retired still answers: the waiter must not
       be left parked on a move whose source is gone. */
    if (s->ticket3 != 0) push_ev(ctx, EV_REHOME_FINISHED, (uint64_t)s->id, 0, s->ticket3);
    return;
  }
  if (s->kind == SUB_REHOME_FD) {
    /* A target adopts a rehomed descriptor. Every refusal is reported to the loop's own event queue with the
       registering ticket: unlike the accept-group route, a stopped target must not close the descriptor and
       leave the caller waiting for an adoption that will never come. */
    int fd = s->fd;
    uv_mutex_lock(&ctx->sub_lock);
    int stopped = ctx->accepts_stopped;
    uv_mutex_unlock(&ctx->sub_lock);
    if (stopped) {
      close(fd);
      rehome_target_refused(ctx, s, REHOME_TARGET_STOPPED);
      return;
    }
    conn_t *c = slot_alloc(ctx);
    if (c == NULL) {
      close(fd);
      rehome_target_refused(ctx, s, REHOME_TARGET_SLOTS);
      return;
    }
    uv_tcp_init(ctx->loop, &c->handle);
    c->handle.data = c;
    if (uv_tcp_open(&c->handle, (uv_os_sock_t)fd) != 0) {
      close(fd);
      uv_close((uv_handle_t *)&c->handle, on_open_fail_close);
      rehome_target_refused(ctx, s, REHOME_TARGET_OPEN);
      return;
    }
    uv_tcp_nodelay(&c->handle, 1);
    peer_snapshot_capture(ctx, c);
    rehome_target_adopted(ctx, s, c);
    return;
  }
  if (s->kind == SUB_REHOME) {
    /* The source loop moves one fresh connection to `s->target`. Everything here runs on the source loop's
       owner thread, so the slot state and the libuv handle are this thread's alone. A refusal is reported on
       this loop with the source registration ticket; a success queues the duplicated descriptor to the
       target, whose owner acknowledges the adoption with `EV_REHOME`. */
    uint32_t idx = s->conn;
    conn_t *c = NULL;
    int reason = REHOME_OK;
    int fd = -1;
    if (idx >= MAX_CONN) reason = REHOME_STALE;
    else {
      c = &ctx->conns[idx];
      if (!c->used || c->id != s->id) reason = REHOME_STALE;
      /* A move the caller's release rolled back is no longer in flight: the slot may be live and usable, but
         this record must not duplicate its descriptor. This apply runs after `apply_submits` has dropped
         `sub_lock`, so the mark is read atomically and is a fast refusal only; whether the move can still
         commit is decided by the durable per-move record at the target's commit, not by this read. */
      else if (!conn_rehoming(c)) reason = REHOME_STALE;
      /* A pipe-pair end or a Unix-domain pipe connection has no TCP handle to duplicate or adopt. */
      else if (c->pipe != NULL) reason = REHOME_UNSUPPORTED;
      /* A close is its own refusal: reporting it as "already performed a read or write" would be inaccurate. */
      else if ((c->io & CONN_IO_CLOSE) != 0 || c->shutting ||
               uv_is_closing((uv_handle_t *)&c->handle))
        reason = REHOME_CLOSED;
      else if (c->io != 0 || c->pending || c->reading || c->eof ||
               c->delivered_valid || c->len != 0)
        reason = REHOME_IO_STARTED;
    }
    if (reason == REHOME_OK && s->target == 0) reason = REHOME_TARGET_GONE;
    /* Admission already inserted the move's durable record and reserved its commit slot, so this apply only
       duplicates the descriptor and queues it to the target. `apply_submits` drops `sub_lock` before calling
       here, so this loop-thread apply is not itself the serialisation point for the outcome: the target's
       commit marks the move committed only when the durable record keyed by this source handle and finish
       ticket is still pending. A release that clears the in-flight mark, or a source close that retires this
       slot, therefore cannot turn an already-admitted commit into a pre-commit refusal. A refusal below clears
       the mark; the record's terminal release clears the reservation. */
    if (reason == REHOME_OK) {
      uv_os_fd_t osfd = (uv_os_fd_t)-1;
      if (uv_fileno((uv_handle_t *)&c->handle, &osfd) != 0 || (int)osfd < 0) reason = REHOME_DUP;
      else if ((fd = dup((int)osfd)) < 0) reason = REHOME_DUP;
    }
    if (reason == REHOME_OK) {
      loop_ctx *target = NULL;
      ctx_entry *target_ref = NULL;
      if (!ctx_acquire(s->target, &target, &target_ref)) reason = REHOME_TARGET_GONE;
      else {
        if (target == ctx) reason = REHOME_SAME_LOOP;
        else if (!push_rehome_fd(target, fd, s->ticket2, s->source, s->id, s->ticket3)) reason = REHOME_TARGET_QUEUE;
        ctx_release(target_ref);
      }
    }
    if (reason != REHOME_OK) {
      if (fd >= 0) close(fd);
      if (c != NULL && c->used && c->id == s->id) conn_set_rehoming(c, 0);
      push_ev(ctx, EV_REHOME_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)reason, s->ticket);
      return;
    }
    /* The move is in flight on the target. The mark stays set: on success the target's commit closes this
       handle, and on a refusal the caller's synchronous release clears it, so the source connection survives a
       refused move either way. */
    return;
  }
  if (s->kind == SUB_ACCEPT_FD) {
    int fd = s->fd;
    uv_mutex_lock(&ctx->sub_lock);
    int stopped = ctx->accepts_stopped;
    uv_mutex_unlock(&ctx->sub_lock);
    if (stopped) { close(fd); return; }
    conn_t *c = slot_alloc(ctx);
    if (c == NULL) {
      close(fd);
      push_ev(ctx, EV_NO_SLOT, 0, 0, 0);
      return;
    }
    uv_tcp_init(ctx->loop, &c->handle);
    c->handle.data = c;
    if (uv_tcp_open(&c->handle, (uv_os_sock_t)fd) != 0) {
      /* The target could not adopt the descriptor. Release the slot only after its handle closes, and report
         the failure so the parked accept learns about it instead of waiting forever. */
      close(fd);
      uv_close((uv_handle_t *)&c->handle, on_open_fail_close);
      push_ev(ctx, EV_ACCEPT_FAIL, 0, (uint64_t)(int64_t)UV_EIO, 0);
      return;
    }
    uv_tcp_nodelay(&c->handle, 1);
    ctx->cnt[CNT_ACCEPT]++;
    peer_snapshot_capture(ctx, c);
    push_ev(ctx, EV_ACCEPT, (uint64_t)c->id, 0, 0);
    return;
  }
  if (s->kind == SUB_PIPE_OPEN) {
    int fd = s->fd;
    uv_mutex_lock(&ctx->sub_lock);
    int stopped = ctx->stopping;
    uv_mutex_unlock(&ctx->sub_lock);
    /* Every branch below is a refusal or a failure, so the descriptor is released here. A failed close takes
       the reported status in place of the nominal reason: the waiter is already being failed either way, and a
       descriptor the shim could not release is the outcome the caller can act on, so it must not be hidden
       behind the reason the adoption was refused. */
    if (stopped) {
      /* An aborting teardown has already settled the waiter with its own refusal, but a stop with no abort
         behind it can leave the waiter parked, so a failed close is recorded rather than dropped. */
      int cr = close_owned_fd(fd);
      if (cr != 0) push_ev(ctx, EV_PIPE_OPEN_FAIL, (uint64_t)(int64_t)cr, s->token, s->ticket);
      return;
    }
    conn_t *c = slot_alloc(ctx);
    if (c == NULL) {
      int cr = close_owned_fd(fd);
      push_ev(ctx, EV_PIPE_OPEN_FAIL, (uint64_t)(int64_t)(cr != 0 ? cr : UV_ENOMEM), s->token, s->ticket);
      return;
    }
    uv_pipe_t *p = malloc(sizeof(*p));
    if (p == NULL) {
      /* No handle was initialized for this slot, so it is released here rather than through a close callback. */
      int cr = close_owned_fd(fd);
      unix_cred_snapshot_clear(ctx, (uint32_t)c->idx);
      if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
      c->used = 0; c->id = 0; c->owner = NULL;
      if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
      ctx_cb_release(ctx);
      push_ev(ctx, EV_PIPE_OPEN_FAIL, (uint64_t)(int64_t)(cr != 0 ? cr : UV_ENOMEM), s->token, s->ticket);
      return;
    }
    uv_pipe_init(ctx->loop, p, 0);
    p->data = c;
    c->pipe = p;
    int r = uv_pipe_open(p, (uv_file)fd);
    if (r != 0) {
      /* A failed `uv_pipe_open` has not adopted the descriptor, so the shim still owns it and closes it once
         here; the initialized handle is closed so the slot's callback reference is released. */
      int cr = close_owned_fd(fd);
      uv_close((uv_handle_t *)p, on_open_fail_close);
      push_ev(ctx, EV_PIPE_OPEN_FAIL, (uint64_t)(int64_t)(cr != 0 ? cr : r), s->token, s->ticket);
      return;
    }
    unix_cred_snapshot_capture(ctx, c);
    push_ev(ctx, EV_PIPE_OPEN, (uint64_t)c->id, s->token, s->ticket);
    return;
  }
  if (s->kind == SUB_SIGNAL) {
    /* A signal watch: registered here, on the loop's own thread, which is the only thread that may touch a
       libuv handle. `s->want` is the signal number, `s->n` the one-shot (0) or repeating (1) flag. Both setup
       calls report acceptance: an init failure publishes no initialized state and closes nothing, while a start
       failure retires the initialized watcher exactly once and releases the reference its initialization took.
       The queued record keeps the established `(kind, conn, arg)` prefix — arg 0 is a fired signum in conn,
       arg 1 an init failure and arg 2 a start failure, with the signed status in conn and ticket 0. */
    if (!ctx->signal_up) {
      int init = uv_signal_init(ctx->loop, &ctx->signal);
      if (init < 0) {
        push_ev(ctx, EV_SIGNAL, (uint64_t)(int64_t)init, 1, 0);
        free(s->p);
        return;
      }
      ctx->signal.data = ctx;
      ctx->signal_up = 1;
      if (!ctx->signal_ref) { ctx->signal_ref = 1; ctx_cb_acquire(ctx); }
    }
    ctx->signal_repeating = (int)s->n;
    int start = uv_signal_start(&ctx->signal, on_signal, (int)s->want);
    if (start < 0) {
      /* The handle is valid but holds no watcher: retire it once; `on_signal_close` clears `signal_ref` and
         balances the reference above. */
      uv_close((uv_handle_t *)&ctx->signal, on_signal_close);
      ctx->signal_up = 0;
      push_ev(ctx, EV_SIGNAL, (uint64_t)(int64_t)start, 2, 0);
      free(s->p);
      return;
    }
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
        res_cancel_publish_locked(ctx);
        ctx->res_claimed = 0; ctx->res_claimed_token = 0;
        uv_mutex_unlock(&ctx->resint_lock);
      }
      uv_mutex_unlock(&ctx->sub_lock);
      push_ev(ctx, EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)UV_ENOMEM, s->ticket);
      return;
    }
    memset(rr, 0, sizeof(resolve_req_t));
    rr->ctx = ctx;
    rr->token = s->token;
    rr->ticket = s->ticket;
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
        res_cancel_publish_locked(ctx);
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
       counted as a start too. The live count covers requests libuv holds until their callback. The callback
       reference keeps the context storage live until `on_resolve` retires. */
    ctx_cb_acquire(ctx);
    res_started_inc(ctx);
    res_live_inc(ctx);
    int r = uv_getaddrinfo(ctx->loop, &rr->req, on_resolve, rr->host, NULL, &hints);
    if (r != 0) {
      res_live_dec(ctx);
      if (ctx->resint_up) {
        uv_mutex_lock(&ctx->resint_lock);
        res_token_remove(ctx->res_intent, &ctx->res_intent_n, s->token);
        res_token_remove(ctx->res_cancel, &ctx->res_cancel_n, s->token);
        res_cancel_publish_locked(ctx);
        ctx->res_claimed = 0; ctx->res_claimed_token = 0;
        uv_mutex_unlock(&ctx->resint_lock);
      }
      uv_mutex_unlock(&ctx->sub_lock);
      free(rr->host);
      free(rr);
      push_ev(ctx, EV_RESOLVE_FAIL, s->token, (uint64_t)(int64_t)r, s->ticket);
      /* No callback will come, so this request retires here. */
      ctx_cb_release(ctx);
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
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token, s->ticket);
      return;
    }
    uv_tcp_init(ctx->loop, &nc->handle);
    nc->handle.data = nc;
    connect_req_t *cr = malloc(sizeof(connect_req_t));
    if (cr == NULL) {
      uv_close((uv_handle_t *)&nc->handle, on_close);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token, s->ticket);
      return;
    }
    cr->c = nc; cr->token = s->token; cr->ticket = s->ticket;
    cr->done = 0; cr->refs = 2; cr->timed = s->timeout > 0;
    if (s->timeout > 0) {
      if (uv_timer_init(ctx->loop, &cr->timer) != 0) {
        free(cr);
        uv_close((uv_handle_t *)&nc->handle, on_close);
        push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_EINVAL, s->token, s->ticket);
        return;
      }
      cr->timer.data = cr;
      uv_timer_start(&cr->timer, on_connect_timeout, (uint64_t)s->timeout, 0);
    } else {
      cr->refs = 1;
    }
    /* The connect callback, or its timeout timer's close, is the last user of this context; both retire
       through `cr_release`. */
    ctx_cb_acquire(ctx);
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
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)r, s->token, s->ticket);
      cr_release(cr);
    }
    return;
  }
  if (s->kind == SUB_PIPE_CONNECT) {
    /* The slot and its pipe handle are allocated here, on the loop that will own both, and the completion is
       the established connect event pair. The name was validated and copied when the submission was queued. */
    conn_t *nc = slot_alloc(ctx);
    if (nc == NULL) {
      free(s->p);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token, s->ticket);
      return;
    }
    uv_pipe_t *p = malloc(sizeof(*p));
    if (p == NULL) {
      free(s->p);
      unix_cred_snapshot_clear(ctx, (uint32_t)nc->idx);
      if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
      nc->used = 0; nc->id = 0; nc->owner = NULL;
      if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
      ctx_cb_release(ctx);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token, s->ticket);
      return;
    }
    int init = uv_pipe_init(ctx->loop, p, 0);
    if (init != 0) {
      free(p);
      free(s->p);
      unix_cred_snapshot_clear(ctx, (uint32_t)nc->idx);
      if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
      nc->used = 0; nc->id = 0; nc->owner = NULL;
      if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
      ctx_cb_release(ctx);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)init, s->token, s->ticket);
      return;
    }
    p->data = nc;
    nc->pipe = p;
    pipe_connect_req_t *cr = malloc(sizeof(pipe_connect_req_t));
    if (cr == NULL) {
      free(s->p);
      uv_close((uv_handle_t *)p, on_close);
      push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_ENOMEM, s->token, s->ticket);
      return;
    }
    cr->c = nc; cr->token = s->token; cr->ticket = s->ticket;
    cr->done = 0; cr->refs = 2; cr->timed = s->timeout > 0;
    if (s->timeout > 0) {
      if (uv_timer_init(ctx->loop, &cr->timer) != 0) {
        free(cr);
        free(s->p);
        uv_close((uv_handle_t *)p, on_close);
        push_ev(ctx, EV_CONNECT_FAIL, (uint64_t)(int64_t)UV_EINVAL, s->token, s->ticket);
        return;
      }
      cr->timer.data = cr;
      uv_timer_start(&cr->timer, on_pipe_connect_timeout, (uint64_t)s->timeout, 0);
    } else {
      cr->refs = 1;
    }
    /* The completion callback, or its timeout timer's close, is the last user of this context; both retire
       through `pipe_cr_release`. */
    ctx_cb_acquire(ctx);
    uv_pipe_connect(&cr->req, p, s->p, on_pipe_connect);
    free(s->p);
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
      close_listening_handle(ctx);
      ctx->listening = 0;
      ctx->listener_mode = 0;
    }
    free(s->p);
    return;
  }
  if (s->kind == SUB_PROCESS_SPAWN) {
    /* The child is started here, on the loop's own thread, because `uv_spawn` initializes a loop handle and
       installs the loop's child watcher. Each of its three standard channels is a pipe whose parent end is a
       connection slot of this context, so the existing read, write and close machinery serves it. */
    proc_t *p = proc_slot_alloc(ctx);
    if (p == NULL) {
      proc_result_store(ctx, s->token, (int32_t)UV_ENOMEM, 0, 0, 0, 0, 0, 0);
      push_ev(ctx, EV_PROCESS_SPAWN, s->token, 0, s->ticket);
      free_process_payload(s);
      return;
    }
    uv_stdio_container_t stdio[3];
    memset(stdio, 0, sizeof stdio);
    uv_pipe_t *pipes[3] = {NULL, NULL, NULL};
    uint32_t conn_ids[3] = {0, 0, 0};
    int sp = 0;
    for (int i = 0; i < 3 && sp == 0; i++) {
      if (s->stdio_fd[i] >= 0) {
        spawn_stdio_inherit(&stdio[i], s->stdio_fd[i], &conn_ids[i]);
      } else {
        sp = spawn_stdio_pipe(ctx, &stdio[i], i == 0, &conn_ids[i]);
        if (sp == 0) pipes[i] = (uv_pipe_t *)stdio[i].data.stream;
      }
    }
    if (sp != 0) {
      /* No child exists yet: close whatever parent ends were initialized and release their slots. */
      for (int i = 0; i < 3; i++)
        if (pipes[i] != NULL) uv_close((uv_handle_t *)pipes[i], on_open_fail_close);
      proc_result_store(ctx, s->token, (int32_t)sp, 0, 0, 0, 0, 0, 0);
      push_ev(ctx, EV_PROCESS_SPAWN, s->token, 0, s->ticket);
      free_process_payload(s);
      proc_slot_release_uninitialized(ctx, p);
      return;
    }
    uv_process_options_t o;
    memset(&o, 0, sizeof o);
    o.exit_cb = on_process_exit;
    o.file = s->file;
    o.args = s->argv;
    o.env = s->env;              /* NULL inherits the calling process's environment */
    o.cwd = s->cwd;              /* NULL inherits the working directory */
    o.stdio_count = 3;
    o.stdio = stdio;
    int r = uv_spawn(ctx->loop, &p->handle, &o);
    /* No process callback can run before `uv_spawn` returns, so publishing the owner pointer afterwards is
       safe and covers the failure path below, whose close callback reads it too. */
    p->handle.data = p;
    if (r != 0) {
      /* `pid == 0` means exec itself failed: no child remains, and the initialized handle is closed here.
         `pid > 0` means the failed launch has a process identity that may still need tracking; keep the handle
         active in the loop's process list. That handle must not be closed (it could leave a zombie libuv cannot
         reap), and this loop thread must not block in `waitpid` either; a `SIGKILL` is attempted, and libuv's own
         child watcher reaps the child if and when it exits, after which the exit callback closes the handle. The
         launch still returns a typed spawn failure with no public Process handle; the process identity and pid
         travel in the result so Lean tracks the child as a cleanup-only entry and a loop release names the cleanup
         pid until it is reaped. The original
         launch status is preserved: a failed cleanup kill leaves the child tracked the same way and is not relabeled
         as the launch error; the handle stays open either way. The parent pipe ends belong to this shim, not libuv's failed
         spawn, and are closed here once so no connection slot outlives a launch that produced no process. */
      for (int i = 0; i < 3; i++)
        if (pipes[i] != NULL && !uv_is_closing((uv_handle_t *)pipes[i]))
          uv_close((uv_handle_t *)pipes[i], on_open_fail_close);
      uint32_t fail_id = 0, fail_pid = 0;
      int32_t cleanup_kill = 0;
      if (p->handle.pid > 0) {
        /* A process identity exists despite launch failure. Keep its handle open for the exit callback: libuv's
           callback is the only reap/close path; identity/pid travel in the result so Lean tracks cleanup-only and
           release refuses until reap. The direct cleanup kill status travels in its own result word and does not
           relabel the launch status. */
        fail_id = p->id;
        fail_pid = (uint32_t)p->handle.pid;
        /* Preserve `r` and the `uv_process_kill` result in separate result words. */
        cleanup_kill = (int32_t)uv_process_kill(&p->handle, SIGKILL);
      } else {
        p->closing = 1;
        uv_close((uv_handle_t *)&p->handle, on_process_close);
      }
      proc_result_store(ctx, s->token, r, fail_id, fail_pid, 0, 0, 0, cleanup_kill);
    } else {
      p->pid = (uint32_t)p->handle.pid;
      for (int i = 0; i < 3; i++)
        if (pipes[i] != NULL)
          unix_cred_snapshot_capture(ctx, (conn_t *)pipes[i]->data);
      proc_result_store(ctx, s->token, 0, p->id, p->pid,
                        conn_ids[0], conn_ids[1], conn_ids[2], 0);
    }
    push_ev(ctx, EV_PROCESS_SPAWN, s->token, 0, s->ticket);
    free_process_payload(s);
    return;
  }
  if (s->kind == SUB_PROCESS_KILL) {
    /* A kill names a process by its generation-bearing identity, never by pid: the handle is touched only on the
       owning loop thread, and a child that has already exited or whose handle is closing is refused with
       `ESRCH` instead of risking a `kill` on a reused pid. `s->token` is the process identity, `s->want` the
       signal number. */
    proc_t *p = proc_slot_find(ctx, s->token);
    int status = UV_ESRCH;
    if (p != NULL && !p->exited && !p->closing) status = uv_process_kill(&p->handle, (int)s->want);
    push_ev(ctx, EV_PROCESS_KILL, (uint64_t)s->token, (uint64_t)(int64_t)status, s->ticket);
    return;
  }
  if (s->conn >= MAX_CONN || s->id == 0) {
    /* No connection identity can be resolved for this record; report the cancellation to the registration that
       submitted it rather than touching whatever now occupies the slot. */
    switch (s->kind) {
      case SUB_READ:    push_ev(ctx, EV_READ, (uint64_t)s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break;
      case SUB_WRITE:
      case SUB_WRITEV:  free(s->buf); free(s->p); push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break;
      case SUB_SHUTDOWN: push_ev(ctx, EV_SHUTDOWN, (uint64_t)s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break;
      case SUB_CLOSE:   push_ev(ctx, EV_CLOSE, (uint64_t)s->id, 0, s->ticket); break;
      default:          free(s->buf); free(s->p); break;
    }
    return;
  }
  conn_t *c = &ctx->conns[s->conn];
  /* Identity is the generation-bearing public id, not the slot: a submission still queued when its connection
     closed and the slot was reused is refused here instead of being applied to the successor. */
  int dead = !c->used || c->id != s->id;
  int closing = !dead && uv_is_closing(conn_handle(c));
  /* A slot whose move is in flight refuses the connection operations a rehome already disqualifies: the mark is
     the same one `push_submit` refuses at the queue, and this covers a record that was queued behind the move
     before the mark was published. The first operation admitted under `sub_lock` wins: a close that races a move
     already admitted is refused with an ordinary error, and a move that races an admitted close is refused with
     `REHOME_CLOSED`; neither retires the connection behind the other. */
  int rehoming = !dead && conn_rehoming(c);
  int gone = dead || closing || rehoming;
  switch (s->kind) {
    case SUB_READ:
      ctx->cnt[CNT_READ]++;
      if (!dead) c->io |= CONN_IO_READ;
      if (gone) { push_read_event(c, s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break; }
      /* A delivery still unconsumed belongs to a read whose consumer is gone (its registration was swept or
         withdrawn). The delivered record names the old ticket, but the bytes are the stream's: clear the record
         and keep the bytes in the buffer so this read, or the next one, delivers them. The same ticket keeps the
         record, which is the duplicate ticket-zero legacy shape. */
      if (c->delivered_valid && c->delivered_ticket != s->ticket) {
        c->delivered_valid = 0; c->delivered_n = 0; c->delivered_ticket = 0;
      }
      c->want = s->want ? s->want : READ_CHUNK;
      c->pending = 1;
      c->read_ticket = s->ticket;
      if (c->len > 0 || c->eof || c->rerr) {
        deliver_read(c);
      } else if (!c->reading) {
        if (uv_read_start(conn_stream(c), alloc_cb, on_read) != 0) {
          c->want = 0; c->pending = 0; c->read_ticket = 0;
          push_read_event(c, s->id, (uint64_t)(int64_t)UV_EIO, s->ticket);
        } else {
          c->reading = 1;
        }
      }
      break;
    case SUB_WRITEV: {
      ctx->cnt[CNT_WRITEV]++;
      if (!dead) c->io |= CONN_IO_WRITE;
      /* one write for several buffers: copied into one block here, so the peer reads one segment rather than one
         per buffer. Two segments would be two writes back to back, which is exactly what Nagle holds back. */
      if (s->buf == NULL || s->n == 0) { free(s->buf); push_ev(ctx, EV_WRITE, (uint64_t)s->id, 0, s->ticket); break; }
      if (gone) { free(s->buf); push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break; }
      if (ctx == &g_default_ctx) {
        /* Queue the whole block on the loop; the request owns the copied bytes and the completion reports the
           actual status. */
        write_req_t *wv = malloc(sizeof(write_req_t));
        if (wv == NULL) { free(s->buf); push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket); break; }
        wv->c = c; wv->p = s->buf; wv->id = s->id; wv->ticket = s->ticket; wv->embedded = 0;
        ctx_cb_acquire(ctx);
        uv_buf_t bv = uv_buf_init(s->buf, (unsigned int)s->n);
        int r = uv_write(&wv->req, conn_stream(c), &bv, 1, on_write);
        if (r != 0) {
          free(wv->p); free(wv);
          push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)r, s->ticket);
          ctx_cb_release(ctx);
        }
        break;
      }
      /* A nonzero context dispatches every writev on its owner loop. With no write already queued or in flight
         and the embedded slot idle, try the whole block before allocating anything: a full try-write completes
         here with no request at all, while a partial prefix, EAGAIN or a non-EAGAIN error never allocates
         either. A partial prefix or EAGAIN hands the remainder to the reserved embedded slot, which is
         guaranteed available, so no byte is sent without a queued completion path. With a prior write queued
         the request is heap-allocated before any byte is sent, so an allocation failure there reports ENOMEM
         without a prefix on the wire. */
      write_req_t *wv = NULL;
      int embedded = 0;
      size_t sent = 0;
      if (c->writes == 0 && !c->emb_write_busy) {
        uv_buf_t bv;
        bv.base = s->buf;
        bv.len = s->n;
        int r = uv_try_write(conn_stream(c), &bv, 1);
        if (r >= 0 && (size_t)r == s->n) {
          free(s->buf);
          push_ev(ctx, EV_WRITE, (uint64_t)s->id, 0, s->ticket);
          break;
        }
        if (r >= 0) {
          sent = (size_t)r;
          wv = &c->emb_write;
          wv->embedded = 1;
          c->emb_write_busy = 1;
          embedded = 1;
        } else if (r == UV_EAGAIN) {
          wv = &c->emb_write;
          wv->embedded = 1;
          c->emb_write_busy = 1;
          embedded = 1;
        } else {
          free(s->buf);
          push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)r, s->ticket);
          break;
        }
      } else {
        wv = malloc(sizeof(write_req_t));
        if (wv == NULL) { free(s->buf); push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket); break; }
        wv->embedded = 0;
      }
      wv->c = c; wv->p = s->buf; wv->id = s->id; wv->ticket = s->ticket;
      ctx_cb_acquire(ctx);
      c->writes++;
      uv_buf_t rem;
      rem.base = s->buf + sent;
      rem.len = s->n - sent;
      int q = uv_write(&wv->req, conn_stream(c), &rem, 1, on_write);
      if (q != 0) {
        c->writes--;
        free(wv->p);
        if (embedded) c->emb_write_busy = 0;
        else free(wv);
        ctx_cb_release(ctx);
        push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)q, s->ticket);
      }
      break;
    }
    case SUB_WRITE: {
      ctx->cnt[CNT_WRITE]++;
      if (!dead) c->io |= CONN_IO_WRITE;
      if (s->n == 0) { free(s->p); push_ev(ctx, EV_WRITE, (uint64_t)s->id, 0, s->ticket); break; }   /* nothing to write is written */
      if (gone) { free(s->p); push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break; }
      write_req_t *w = malloc(sizeof(write_req_t));
      if (w == NULL) { free(s->p); push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket); break; }
      w->c = c; w->p = s->p; w->id = s->id; w->ticket = s->ticket; w->embedded = 0;
      ctx_cb_acquire(ctx);
      /* A nonzero context's writev dispatch avoids `uv_try_write` while any write is queued, so this plain
         write must count as queued: otherwise a later writev in the same dispatch pass could overtake it. */
      int tracked = ctx != &g_default_ctx;
      if (tracked) c->writes++;
      uv_buf_t b = uv_buf_init(s->p, (unsigned int)s->n);
      if (uv_write(&w->req, conn_stream(c), &b, 1, on_write) != 0) {
        if (tracked) c->writes--;
        free(w->p); free(w);
        push_ev(ctx, EV_WRITE, (uint64_t)s->id, (uint64_t)(int64_t)UV_EIO, s->ticket);
        ctx_cb_release(ctx);
      }
      break;
    }
    case SUB_SHUTDOWN: {
      ctx->cnt[CNT_SHUTDOWN]++;
      if (!dead) c->io |= CONN_IO_SHUTDOWN;
      if (gone) { push_ev(ctx, EV_SHUTDOWN, (uint64_t)s->id, (uint64_t)(int64_t)UV_ECANCELED, s->ticket); break; }
      c->shutting = 1;
      shutdown_req_t *sh = malloc(sizeof(shutdown_req_t));
      if (sh == NULL) { push_ev(ctx, EV_SHUTDOWN, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket); break; }
      sh->c = c; sh->id = s->id; sh->ticket = s->ticket;
      ctx_cb_acquire(ctx);
      if (uv_shutdown(&sh->req, conn_stream(c), on_shutdown) != 0) {
        free(sh);
        push_ev(ctx, EV_SHUTDOWN, (uint64_t)s->id, (uint64_t)(int64_t)UV_EIO, s->ticket);
        ctx_cb_release(ctx);
      }
      break;
    }
    case SUB_CLOSE:
      ctx->cnt[CNT_CLOSE]++;
      if (!dead) c->io |= CONN_IO_CLOSE;
      /* A connection whose write side has already been shut down is drained before it is closed, so the peer
         reads a clean end of stream; one that never got that far is closed here and now. An already-closing
         handle gets its acknowledgement here, because its close callback has already been or will be owned by
         the first request.

         A parked read is woken before the handle closes: libuv's `uv__stream_close` stops reading without
         invoking the read callback, so without this event a close would leave the read's owner parked forever.
         The event carries ECANCELED because a close is terminal for the read, the same read ticket it belonged
         to, and the queued data (if any) is dropped with the socket. */
      if (dead) {
        push_ev(ctx, EV_CLOSE, (uint64_t)s->id, 0, s->ticket);
      } else if (!closing) {
        if (c->pending) {
          uint64_t read_ticket = c->read_ticket;
          c->pending = 0; c->want = 0; c->read_ticket = 0;
          push_read_event(c, c->id, (uint64_t)(int64_t)UV_ECANCELED, read_ticket);
        }
        c->close_ticket = s->ticket;
        if (c->shutting) { c->want = 0; uv_read_start(conn_stream(c), alloc_cb, on_drain); }
        else uv_close(conn_handle(c), on_close);
      } else {
        push_ev(ctx, EV_CLOSE, (uint64_t)s->id, 0, s->ticket);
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
  if (__atomic_load_n(&ctx->res_cancel_pending, __ATOMIC_ACQUIRE) == 0) return;
  uint32_t tokens[MAX_RES_CANCEL];
  int n;
  uv_mutex_lock(&ctx->resint_lock);
  n = ctx->res_cancel_n;
  if (n > 0) {
    memcpy(tokens, ctx->res_cancel, (size_t)n * sizeof(uint32_t));
    ctx->res_cancel_n = 0;
    res_cancel_publish_locked(ctx);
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
    if (conn_write_order_kind(ctx->sub[i].kind))
      conn_write_pending_dec(ctx, ctx->sub[i].id & CONN_IDX_MASK, ctx->sub[i].id);
    if (conn_read_order_kind(ctx->sub[i].kind))
      conn_read_pending_dec(ctx, ctx->sub[i].id & CONN_IDX_MASK, ctx->sub[i].id);
    free(ctx->sub[i].p);
    free(ctx->sub[i].buf);
    /* A queued spawn never started a child, so only its C copies and its reserved result remain to release. */
    if (ctx->sub[i].kind == SUB_PROCESS_SPAWN) proc_result_clear_locked(ctx, ctx->sub[i].token);
    free_process_payload(&ctx->sub[i]);
    /* An accepted descriptor is released exactly as before. A queued pipe adoption's failed close is reported
       as an adoption failure for the event drain that follows a stopped iteration; the abort that precedes
       every stop has already failed its waiter, so this reaches only a waiter such a stop left parked. */
    if (ctx->sub[i].kind == SUB_PIPE_OPEN && ctx->sub[i].fd >= 0) {
      int cr = close_owned_fd(ctx->sub[i].fd);
      if (cr != 0)
        push_ev(ctx, EV_PIPE_OPEN_FAIL, (uint64_t)(int64_t)cr, ctx->sub[i].token, ctx->sub[i].ticket);
    } else if (ctx->sub[i].kind == SUB_SRC_OPEN && ctx->sub[i].fd >= 0 && ctx->sub[i].family != 0) {
      int cr = close_owned_fd(ctx->sub[i].fd);
      if (cr != 0)
        push_ev(ctx, EV_SRC_OPEN_FAIL, (uint64_t)(int64_t)cr, ctx->sub[i].token, ctx->sub[i].ticket);
    } else if ((ctx->sub[i].kind == SUB_ACCEPT_FD || ctx->sub[i].kind == SUB_REHOME_FD) &&
               ctx->sub[i].fd >= 0) {
      close(ctx->sub[i].fd);
    }
  }
  ctx->sub_head = 0; ctx->sub_n = 0;
  sub_publish_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
}

/* Release the payload a submission owns without applying it. Used for a record left over from a previous loop
   epoch: its Lean registration belonged to the table that the stop aborted, so it must neither reach the new
   loop nor be reported as a new-epoch completion. A dropped move record also releases the submission capacity
   it reserved, so a restarted loop's queue is not permanently shrunk by work that can never be applied. */
static void drop_submit_payload(loop_ctx *ctx, submit_t *s) {
  if (conn_write_order_kind(s->kind))
    conn_write_pending_dec(ctx, s->id & CONN_IDX_MASK, s->id);
  if (conn_read_order_kind(s->kind))
    conn_read_pending_dec(ctx, s->id & CONN_IDX_MASK, s->id);
  free(s->p);
  free(s->buf);
  /* A spawn from a retired epoch never ran, and its reserved result belongs to a table the current epoch cannot
     answer; both are released here rather than left behind. */
  if (s->kind == SUB_PROCESS_SPAWN) proc_result_clear(ctx, s->token);
  free_process_payload(s);
  if (s->kind == SUB_PIPE_OPEN && s->fd >= 0) {
    /* The record names a registration that belonged to the retired loop epoch, and that loop's teardown already
       failed it. There is no waiter left for this close to report to, and an event queued in the current epoch
       would name a token that epoch's table does not hold, so the status is deliberately discarded here. */
    (void)close_owned_fd(s->fd);
  } else if (s->kind == SUB_SRC_OPEN && s->fd >= 0 && s->family != 0) {
    (void)close_owned_fd(s->fd);
  } else if ((s->kind == SUB_ACCEPT_FD || s->kind == SUB_REHOME_FD) && s->fd >= 0) {
    close(s->fd);
  }
  if (s->kind == SUB_REHOME && ctx->mutex_up) {
    uint32_t idx = s->conn;
    uv_mutex_lock(&ctx->sub_lock);
    conn_t *c = idx < MAX_CONN ? &ctx->conns[idx] : NULL;
    if (c != NULL && c->used && c->id == s->id) {
      if (conn_reserved(c)) {
        conn_set_reserved(c, 0);
        if (ctx->sub_reserved > 0) ctx->sub_reserved--;
      }
      conn_set_rehoming(c, 0);
    }
    uv_mutex_unlock(&ctx->sub_lock);
  }
}

/* The loop thread's half of the queue. Submissions are applied in arrival order, and one arriving while this
   runs is picked up in the same pass: the lock is held only for the take, never across a libuv call. A record
   enqueued for an earlier loop epoch is dropped here: the default context restarts with a new epoch, and no
   prior-epoch work may be applied to the restarted loop or its registrations. The acquire-loaded mirror lets
   an empty queue return without the lock; a stale true only takes it to find the range empty. */
static void apply_submits(loop_ctx *ctx) {
  for (;;) {
    if (__atomic_load_n(&ctx->sub_pending, __ATOMIC_ACQUIRE) == 0) return;
    uv_mutex_lock(&ctx->sub_lock);
    if (ctx->sub_head >= ctx->sub_n) {
      ctx->sub_n = 0;
      ctx->sub_head = 0;
      sub_publish_locked(ctx);
      uv_mutex_unlock(&ctx->sub_lock);
      return;
    }
    submit_t s = ctx->sub[ctx->sub_head++];
    /* Taking the last record empties the queue; reset the ring here, under the lock, because the pending
       mirror is about to report empty and the next pass will return before reaching the empty branch. */
    if (ctx->sub_head >= ctx->sub_n) {
      ctx->sub_n = 0;
      ctx->sub_head = 0;
    }
    sub_publish_locked(ctx);
    if (s.epoch != ctx->epoch) {
      uv_mutex_unlock(&ctx->sub_lock);
      drop_submit_payload(ctx, &s);
      continue;
    }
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
        res_cancel_publish_locked(ctx);
        uv_mutex_unlock(&ctx->resint_lock);
      }
      uv_cancel((uv_req_t *)&ctx->res_requests[i]->req);
      ctx->res_requests[i] = NULL;
    }
  /* A cancellation may be sending on the async handle from another thread; the close and the readiness flag
     are published under the same lock its send holds. */
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    ctx->parked = 0;
    ctx->wake_pending = 0;
    if (ctx->async_up) { uv_close((uv_handle_t *)&ctx->async, NULL); ctx->async_up = 0; }
    uv_mutex_unlock(&ctx->sub_lock);
  } else {
    ctx->parked = 0;
    ctx->wake_pending = 0;
    if (ctx->async_up) { uv_close((uv_handle_t *)&ctx->async, NULL); ctx->async_up = 0; }
  }
  if (ctx->wheel_timer_up) { uv_close((uv_handle_t *)&ctx->wheel_timer, NULL); ctx->wheel_timer_up = 0; }
  if (ctx->signal_up) { uv_close((uv_handle_t *)&ctx->signal, on_signal_close); ctx->signal_up = 0; }
  /* Signal-watcher region: close surviving per-delivery signal watchers on teardown. */
  signal_watcher_close_all(ctx);
  if (ctx->listening) {
    close_listening_handle(ctx);
    ctx->listening = 0;
    ctx->listener_mode = 0;
  }
  for (int i = 0; i < MAX_CONN; i++)
    if (ctx->conns[i].used && !uv_is_closing(conn_handle(&ctx->conns[i])))
      uv_close(conn_handle(&ctx->conns[i]), on_close);
  close_udp_all(ctx);
  close_sources_all(ctx);
  /* Process handles are deliberately not closed here. A live `uv_process_t` must be reaped by libuv before it
     may be closed, and closing it early is a zombie this shim could not reap later. The Lean loop-release guard
     refuses before a stop while a child is live, so a teardown that reaches here owns only handles that are
     already closing (their close callback runs in the drain below); `uv_loop_close` refuses the loop if a live
     process handle did reach it, which is loud and retryable rather than a silent zombie. */
}

/* Returns 1 when the loop was closed, freed and published as gone, 0 when `uv_loop_close` refused: the loop
   still owns live handles or requests, so it is neither freed nor erased. A failed close keeps `ctx->loop`, the
   stop request and the resolver state reachable, which is what lets a later stop iteration retry the close;
   erasing them would lose the only pointer to a loop that is still live. */
static int destroy_loop(loop_ctx *ctx) {
  raw_drain(ctx);
  direct_drain(ctx);
  drain_submissions(ctx);
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    /* Every connection is retired with the loop, so no move's commit reservation can survive it. */
    ctx->sub_reserved = 0;
    ctx->parked = 0;
    ctx->wake_pending = 0;
    uv_mutex_unlock(&ctx->sub_lock);
  } else {
    ctx->sub_reserved = 0;
    ctx->parked = 0;
    ctx->wake_pending = 0;
  }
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
    src_results_free_all(ctx);
    stopping_set_locked(ctx, 0);
    if (ctx->raw_up) {
      uv_mutex_lock(&ctx->raw_lock);
      ctx->raw_closed = 0;
      uv_mutex_unlock(&ctx->raw_lock);
    }
    direct_gate_reset(ctx);
    /* A closed loop has no live request, so every callback that could consume a cancel intent has run;
       anything left belongs to the destroyed loop. */
    if (ctx->resint_up) {
      uv_mutex_lock(&ctx->resint_lock);
      ctx->res_active_n = 0; ctx->res_claimed = 0; ctx->res_claimed_token = 0;
      ctx->res_intent_n = 0; ctx->res_cancel_n = 0;
      res_cancel_publish_locked(ctx);
      uv_mutex_unlock(&ctx->resint_lock);
    }
    uv_mutex_unlock(&ctx->sub_lock);
    return 1;
  }
  ctx->loop = NULL;
  src_results_free_all(ctx);
  stopping_set_locked(ctx, 0);
  if (ctx->raw_up) {
    uv_mutex_lock(&ctx->raw_lock);
    ctx->raw_closed = 0;
    uv_mutex_unlock(&ctx->raw_lock);
  }
  direct_gate_reset(ctx);
  return 1;
}

/* Pack a socket address as `[family][address bytes][port, big endian]`: family 4 with four address bytes, or
   family 6 with sixteen, and an unsupported address as the empty array. `pack_sockaddr` is the one encoding the
   listener bind result and the peer lookup share, so Lean reads both through the same decoder. */
static lean_object *pack_sockaddr(const struct sockaddr *sa) {
  unsigned char p[19];
  size_t n = pack_sockaddr_bytes(sa, p);
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (n != 0) memcpy(lean_sarray_cptr(arr), p, n);
  return arr;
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
  if (!ctx->server_ref) { ctx->server_ref = 1; ctx_cb_acquire(ctx); }
  if (uv_tcp_bind(&ctx->server, sa, flags) != 0 ||
      uv_listen((uv_stream_t *)&ctx->server, 511, on_conn) != 0) {
    ctx->listening = 1;
    uv_mutex_lock(&ctx->sub_lock);
    stopping_set_locked(ctx, 1);
    if (ctx->raw_up) {
      uv_mutex_lock(&ctx->raw_lock);
      ctx->raw_closed = 1;
      uv_mutex_unlock(&ctx->raw_lock);
    }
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
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_box_uint32(0)));
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", (int)port, &addr);
  if (!start_listener(ctx, (const struct sockaddr *)&addr, 0))
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  struct sockaddr_in bound;
  socklen_t len = sizeof(bound);
  if (uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&bound, &len) != 0)
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(port)));
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(bound.sin_port))));
}

/* **Bind an explicit address.** `family` is 4 or 6, and `addr` holds that many address bytes in network order.
   `clear_ipv6_only` applies to IPv6 only: 0 passes `UV_TCP_IPV6ONLY`, 1 passes no flag so the socket accepts
   IPv4-mapped peers. Returns the address the bound handle reports, in `pack_sockaddr`'s encoding, or the empty
   array when the bind or listen failed, the bound address cannot be read, or the context already has a
   listener. */
LEAN_EXPORT lean_object *np_uv_ctx_start_addr(uint64_t handle, uint32_t family, lean_object *addr,
                                              uint32_t port, uint32_t clear_ipv6_only) {
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  struct sockaddr_storage ss;
  memset(&ss, 0, sizeof(ss));
  int flags = 0;
  if (family == 4) {
    if (lean_sarray_size(addr) < 4) CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
    struct sockaddr_in *a = (struct sockaddr_in *)&ss;
    a->sin_family = AF_INET;
    a->sin_port = htons((uint16_t)port);
    memcpy(&a->sin_addr, lean_sarray_cptr(addr), 4);
  } else if (family == 6) {
    if (lean_sarray_size(addr) < 16) CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
    struct sockaddr_in6 *a = (struct sockaddr_in6 *)&ss;
    a->sin6_family = AF_INET6;
    a->sin6_port = htons((uint16_t)port);
    memcpy(&a->sin6_addr, lean_sarray_cptr(addr), 16);
    flags = clear_ipv6_only ? 0 : UV_TCP_IPV6ONLY;
  } else {
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  }
  if (!start_listener(ctx, (const struct sockaddr *)&ss, flags))
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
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
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  }
  CTX_RETURN(lean_io_result_mk_ok(pack_sockaddr((const struct sockaddr *)&bound)));
}

/* Close a listening handle whose bind/listen attempt failed or whose bound address cannot be read, without
   touching the rest of the loop. A failed group bind must leave the context usable: the multi-loop caller
   rolls the failure back and its sibling loops may still need their own contexts. `uv_run` with a zero
   timeout runs the close callback so the handle's memory is reusable; the caller is the loop's owner, so no
   other thread is driving it. */
static void discard_server(loop_ctx *ctx) {
  if (!uv_is_closing((uv_handle_t *)&ctx->server))
    uv_close((uv_handle_t *)&ctx->server, on_server_close);
  int active = 1;
  for (int i = 0; i < 8 && active != 0; i++)
    active = uv_run(ctx->loop, UV_RUN_NOWAIT);
}

/* Bind `name` as a filesystem-namespace listening path and install the pipe accept callback. `name` is
   NUL-terminated and at most 107 bytes, so no truncation can reach the bind. The rule is the same one a TCP
   bind follows: one listener at a time, but a loop created by an earlier connect or timer is reused rather
   than refused.

   The shim creates and binds the socket itself (`socket`/`bind`/`listen`), records the bound entry's
   identity with `stat(name)` after the bind (never `fstat(fd)`, whose sockfs identity does not match the
   directory entry), and hands the listening descriptor to libuv with `uv_pipe_open` followed by `uv_listen`.
   Because the handle was not bound through `uv_pipe_bind`, libuv performs no pathname unlink when it closes
   the handle; the close-apply path removes the path only when it still resolves to the identity recorded at
   bind, so a replacement entry is left alone. The adopted descriptor is not closed here: libuv closes it on
   handle close.

   A refused bind or listen releases only the failed handle and leaves the rest of the loop untouched: an
   occupied pathname is the caller's ordinary failure, and a path we failed to bind is not removed (so the
   caller's file survives). If our own bind succeeded and a later step failed, our just-created entry is
   removed by the same identity check, which keeps a racing replacement safe. */
static int start_pipe_listener(loop_ctx *ctx, const char *name) {
  if (ctx->listening) return 0;
  if (!ensure_loop(ctx)) return 0;
  uv_pipe_t *p = malloc(sizeof(*p));
  if (p == NULL) return 0;
  if (uv_pipe_init(ctx->loop, p, 0) != 0) { free(p); return 0; }
  p->data = ctx;
  if (!ctx->server_ref) { ctx->server_ref = 1; ctx_cb_acquire(ctx); }
  ctx->pipe_server = p;

  int fd = -1;
  int bound = 0;
  int adopted = 0;
  int ok = 0;
  struct stat st;
  int have_identity = 0;
  size_t n = strlen(name);
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  if (n < sizeof addr.sun_path) {
    memcpy(addr.sun_path, name, n + 1);
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd >= 0 && bind(fd, (struct sockaddr *)&addr, sizeof addr) == 0) {
      bound = 1;
      if (listen(fd, 511) == 0) ok = 1;
    }
  }
  if (ok) {
    if (stat(name, &st) == 0) {
      have_identity = 1;
    } else {
      ok = 0;
    }
  }
  if (ok) {
    if (uv_pipe_open(p, fd) != 0) {
      ok = 0;
    } else {
      adopted = 1;
      if (uv_listen((uv_stream_t *)p, 511, on_pipe_conn) != 0) ok = 0;
    }
  }
  if (!ok) {
    if (fd >= 0 && !adopted) close(fd);
    if (bound && have_identity) unlink_if_identity(name, st.st_dev, st.st_ino);
    if (!uv_is_closing((uv_handle_t *)p)) uv_close((uv_handle_t *)p, on_pipe_server_close);
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(ctx->loop, UV_RUN_NOWAIT);
    return 0;
  }
  memcpy(ctx->pipe_path, name, n + 1);
  ctx->pipe_dev = st.st_dev;
  ctx->pipe_ino = st.st_ino;
  ctx->listening = 1;
  ctx->listener_mode = 0;
  return 1;
}

/* **Bind a filesystem-path listener on `ctx`.** The path is a NUL-free name of at most 107 bytes, which the
   public surface already checked; a name outside that shape is refused here as well, so a truncated name is
   never submitted. Returns 1 when the context now owns a listening pipe, 0 on any refusal or bind failure. */
LEAN_EXPORT lean_object *np_uv_ctx_start_pipe(uint64_t handle, lean_object *path) {
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_box_uint32(0)));
  size_t n = lean_sarray_size(path);
  const char *src = lean_sarray_cptr(path);
  if (n == 0 || n > 107 || memchr(src, 0, n) != NULL)
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  char name[108];
  memcpy(name, src, n);
  name[n] = '\0';
  if (!start_pipe_listener(ctx, name)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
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
  if (!ctx->server_ref) { ctx->server_ref = 1; ctx_cb_acquire(ctx); }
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
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_box_uint32(0)));
  if (ctx->listening) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  if (!ensure_loop(ctx)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  int reuse = force_handoff ? 0 : start_reuseport(ctx, port);
  if (reuse == 1) {
    struct sockaddr_in bound_addr;
    int len = sizeof(bound_addr);
    uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&bound_addr, &len);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(bound_addr.sin_port))));
  }
  if (reuse < 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  uv_tcp_init(ctx->loop, &ctx->server);
  ctx->server.data = ctx;
  if (!ctx->server_ref) { ctx->server_ref = 1; ctx_cb_acquire(ctx); }
  struct sockaddr_in addr;
  uv_ip4_addr("127.0.0.1", (int)port, &addr);
  int bound = uv_tcp_bind(&ctx->server, (const struct sockaddr *)&addr, 0);
  if (bound != 0) {
    discard_server(ctx);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  /* The listening callback is installed by `np_uv_ctx_arm_accept` after every target has registered, so no
     accepted socket can arrive before the dispatch set exists. `listening` is set here so the handle is
     closed by the ordinary listener-stop path whether or not the group ever arms it. */
  ctx->listening = 1;
  ctx->listener_mode = 2;
  ctx->accept_dispatch = 1;
  int len = sizeof(addr);
  uv_tcp_getsockname(&ctx->server, (struct sockaddr *)&addr, &len);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(addr.sin_port))));
}

/* **The listener-route reading** for a bound context: 0 none, 1 SO_REUSEPORT, 2 the fallback acceptor. */
LEAN_EXPORT lean_object *np_uv_ctx_listener_mode(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ctx_owner_check(ctx_ref)) CTX_RETURN(ctx_owner_error());
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)ctx->listener_mode)));
}

/* **Register a target for the fallback acceptor.** Each accepted socket's descriptor is queued to one of
   these contexts round-robin. Registration happens before `np_uv_ctx_arm_accept`, so the set is immutable
   while the listening callback runs. Returns 1 on registration, 0 when the acceptor is already armed, its
   loop is gone, or the set is full. */
LEAN_EXPORT lean_object *np_uv_ctx_add_accept_target(uint64_t acceptor, uint64_t target) {
  loop_ctx *a = NULL;
  loop_ctx *t = NULL;
  ctx_entry *a_ref = NULL;
  ctx_entry *t_ref = NULL;
  int target_owner_refused = 0;
  /* Both operands are admitted for the duration of registration, so neither is torn down mid-call. The target
     side is loop-affine and non-claiming: its loop may be created only by the target's already-bound owner, and
     an unbound or wrong-thread target is a distinct owner-affinity failure, not the ordinary "refused" value. */
  if (!ctx_acquire(acceptor, &a, &a_ref)) return lean_io_result_mk_ok(lean_box_uint32(0));
  /* The acceptor's dispatch fields are read and changed only under its `sub_lock`, the same lock its owner's
     arm and teardown take; registration neither claims nor drives the acceptor loop. */
  if (!ctx_admit_affine(target, &t, &t_ref, &target_owner_refused)) {
    ctx_release(a_ref);
    if (target_owner_refused) return ctx_owner_error();
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  ensure_ctx_locks(a);
  int acceptor_live = 0;
  if (a->mutex_up) {
    /* The liveness read shares the acceptor's lifecycle lock with `destroy_loop`/`close_all`, so it is a
       synchronized publication rather than a race with the acceptor owner's teardown; the use reference held
       above already keeps the storage itself alive. */
    uv_mutex_lock(&a->sub_lock);
    acceptor_live = a->loop != NULL;
    uv_mutex_unlock(&a->sub_lock);
  }
  int ok = 0;
  if (acceptor_live) {
    /* The caller registers on the target's own owner thread, so its loop may be created here: a descriptor
       queued after the acceptor is armed needs that loop to apply it. */
    if (ensure_loop(t)) {
      uv_mutex_lock(&a->sub_lock);
      ok = !a->accept_armed && a->accept_target_count < MAX_ACCEPT_TARGETS;
      /* Only the opaque identity is kept; no target pointer or durable target lease outlives this call. */
      if (ok) a->accept_target_ids[a->accept_target_count++] = target;
      uv_mutex_unlock(&a->sub_lock);
    }
  }
  ctx_release(t_ref);
  ctx_release(a_ref);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

/* **Install the fallback acceptor's listening callback.** The bound socket exists from
   `np_uv_ctx_start_group`; this call is made on the acceptor's owner thread after every target registered.
   Returns 1 armed, 0 refused (not a dispatch listener, no targets, already armed, or `uv_listen` failed). */
LEAN_EXPORT lean_object *np_uv_ctx_arm_accept(uint64_t handle) {
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_box_uint32(0)));
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up || ctx->loop == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  uv_mutex_lock(&ctx->sub_lock);
  int ok = ctx->accept_dispatch && !ctx->accept_armed && !ctx->accepts_stopped && ctx->listening &&
           ctx->accept_target_count > 0;
  if (ok) ctx->accept_armed = 1;
  uv_mutex_unlock(&ctx->sub_lock);
  if (!ok) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  if (uv_listen((uv_stream_t *)&ctx->server, 511, on_conn) != 0) {
    uv_mutex_lock(&ctx->sub_lock);
    ctx->accept_armed = 0;
    uv_mutex_unlock(&ctx->sub_lock);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* **Stop a target from adopting queued descriptors.** A descriptor already queued is closed when its owner
   applies it, and no further one is turned into a connection. Returns 1 whether or not the loop remains. */
LEAN_EXPORT lean_object *np_uv_ctx_stop_accepts(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  uv_mutex_lock(&ctx->sub_lock);
  ctx->accepts_stopped = 1;
  /* The wake shares the close lock with the loop's park decision: a parked loop is woken and an unparked loop
     records a pending wake before parking. */
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* **Queue the close of this loop's listening handle.** The close is applied by the loop's owner in
   `apply_submits`, because a libuv handle may be touched only by that thread. A reuseport sibling is an
   independent socket and a fallback target holds no listening handle, so this retires only the caller's
   own accept side. Returns 1 when the request was queued and 0 when the loop is gone. */
LEAN_EXPORT lean_object *np_uv_ctx_stop_listener(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  /* `push_submit` owns the liveness decision under `sub_lock`; an unsynchronized loop check here would be a
     second, racing authority. */
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(
    (uint32_t)push_submit(ctx, SUB_LISTENER_STOP, 0, 0, NULL, 0, 0))));
}

/* One libuv iteration with the wheel timer armed for `timeout_ms` when it is nonzero: the timer ends the
   poll at the wheel deadline and is stopped before returning. `mode` is UV_RUN_ONCE for a parked poll or
   UV_RUN_NOWAIT for an event-ready iteration. */
static int poll_with_wheel(loop_ctx *ctx, uint32_t timeout_ms, uv_run_mode mode) {
  if (timeout_ms > 0) uv_timer_start(&ctx->wheel_timer, on_wheel_timer, timeout_ms, 0);
  int active = uv_run(ctx->loop, mode);
  if (timeout_ms > 0) uv_timer_stop(&ctx->wheel_timer);
  return active;
}

/* One loop iteration with a park timeout, in milliseconds: the wheel timer is armed to fire after `timeout_ms`
   so the loop wakes for a deadline exactly as it wakes for a socket or a submission, and the Lean side fires the
   due timers itself when this returns. A `timeout_ms` of 0 arms no timer -- the loop parks only on I/O and
   submissions, which is the listener's shape. The loop is created on demand (`ensure_loop`) so a timer-only
   program has one without binding a listener. */
LEAN_EXPORT lean_object *np_uv_ctx_run_once_timeout(uint64_t handle, uint32_t timeout_ms) {
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_box_uint32(0)));
  if (!ensure_loop(ctx)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  ctx->cnt[CNT_ITER]++;
  report_counts(ctx);
  apply_submits(ctx);
  drain_resolve_cancels(ctx);
  for (;;) {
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
      if (active == 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(destroy_loop(ctx) ? 2 : 1)));
      CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
    }
    /* Non-blocking iterations while submissions are queued: a submission landing during one is found by the
       next `apply_submits` in this same call, which is what makes skipping its wake safe. The parked poll below
       runs only after the handshake under `sub_lock` confirms there is nothing pending. */
    while (__atomic_load_n(&ctx->sub_pending, __ATOMIC_ACQUIRE)) {
      ctx->loop_running = 1;
      uv_run(ctx->loop, UV_RUN_NOWAIT);
      ctx->loop_running = 0;
      apply_submits(ctx);
      drain_resolve_cancels(ctx);
    }
    if (stopping_requested(ctx)) continue;
    /* The loop thread decides whether to park under `sub_lock`, rechecking stop, pending submissions, pending
       events and the pending-wake bit there. A submission or wake raised while it is not parked sets the bit
       under the same lock and sends no async wake; one raised while it is parked sends the async wake under the
       lock, ending the blocking poll. Submissions that recorded events return event-ready with the wheel timer
       still armed and stopped around a nonblocking iteration, instead of entering a blocking poll that could
       wait out the wheel deadline. */
    uv_mutex_lock(&ctx->sub_lock);
    int ready = 0;
    int retry = 0;
    if (ctx->stopping || __atomic_load_n(&ctx->sub_pending, __ATOMIC_ACQUIRE)) {
      retry = 1;
    } else if (events_ready(ctx) || ctx->wake_pending) {
      ctx->wake_pending = 0;
      ready = 1;
    } else {
      ctx->parked = 1;
    }
    uv_mutex_unlock(&ctx->sub_lock);
    if (retry) continue;
    if (ready) {
      int active = poll_with_wheel(ctx, timeout_ms, UV_RUN_NOWAIT);
      CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0)));
    }
    int active = poll_with_wheel(ctx, timeout_ms, UV_RUN_ONCE);
    uv_mutex_lock(&ctx->sub_lock);
    ctx->parked = 0;
    uv_mutex_unlock(&ctx->sub_lock);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0)));
  }
}

/* Non-blocking drain and poll: apply the queued submissions, run non-blocking iterations until they are all
   applied, then one UV_RUN_NOWAIT poll. Never parks -- the driver calls this when it has just produced work
   itself (a fired timer's continuation is now in the executor's inject) and must harvest socket events without
   sleeping, because the executor's queue is the thing it has to get back to, not the kernel's. */
LEAN_EXPORT lean_object *np_uv_ctx_run_nowait(uint64_t handle) {
  CTX_ADMIT_AFFINE(handle, lean_io_result_mk_ok(lean_box_uint32(0)));
  if (!ensure_loop(ctx)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  apply_submits(ctx);
  drain_resolve_cancels(ctx);
  if (stopping_requested(ctx)) {
    close_all(ctx);
    int active = 1;
    for (int i = 0; i < 8 && active != 0; i++) active = uv_run(ctx->loop, UV_RUN_NOWAIT);
    /* 2 means "the loop is gone for good"; report it only once the close actually succeeded. A refused close
       leaves the loop and the stop request live, so report an active iteration and let a later call retry. */
    if (active == 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(destroy_loop(ctx) ? 2 : 1)));
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
  }
  while (__atomic_load_n(&ctx->sub_pending, __ATOMIC_ACQUIRE)) {
    ctx->loop_running = 1;
    uv_run(ctx->loop, UV_RUN_NOWAIT);
    ctx->loop_running = 0;
    apply_submits(ctx);
    drain_resolve_cancels(ctx);
  }
  int active = uv_run(ctx->loop, UV_RUN_NOWAIT);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(active ? 1 : 0)));
}

/* End the poll the loop is parked in so it re-reads the wheel, and so a cross-thread push — a stock-task
   completion, a `Handle.spawn`, an off-carrier resolution — reaches a driver that has no other reason to wake.
   The wake shares `sub_lock` with loop publication, stop and async-handle teardown: a parked loop receives the
   async wake under that lock, while an unparked loop records a pending wake it rechecks before any blocking
   poll. A wake raised between the park decision and the poll is therefore not lost, and an unparked loop sends
   no async wake. */
LEAN_EXPORT lean_object *np_uv_ctx_wheel_wake(uint64_t handle) {
  CTX_ADMIT(handle) return lean_box(0);
  /* The loop, stop and readiness checks, and the wake handshake, share the lifecycle lock with
     stop/close/teardown, so a wake neither targets a torn-down loop nor races the async handle's close. */
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    if (!ctx->stopping) sub_wake_locked(ctx);
    uv_mutex_unlock(&ctx->sub_lock);
  }
  CTX_RETURN(lean_box(0));
}

/* Watch a signal, as a submission the loop applies on its own thread (the only place a libuv handle may be
   touched): `uv_signal_start` for `signum`, recorded by `on_signal` and delivered by the loop exactly as a
   socket or timer event. `repeating` 0 for one-shot, 1 to stay armed. The signal ends the loop's park itself. */
LEAN_EXPORT lean_object *np_uv_ctx_signal_watch(uint64_t handle, uint32_t signum, uint32_t repeating) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_SIGNAL, 0, 0, NULL, repeating, signum))));
}

/* Drain the event queue. The public form keeps the established `(kind, conn, arg)` record; the private form
   appends a fifth 64-bit word as two words, low then high — the registration ticket, or the child's exit status
   on a process-exit record — so a completion can be matched against the exact registration it belongs to without correlating by key alone. Both drop a record whose epoch is not the current loop's:
   after the default context restarts, a previous loop's results can no longer reach the restarted loop. */
static lean_object *drain_events(loop_ctx *ctx, int ticketed) {
  if (ctx->ev_dropped && ctx->ev_n == 0) { push_ev(ctx, EV_OVERFLOW, 0, 0, 0); ctx->ev_dropped = 0; }
  size_t live = 0;
  for (int i = 0; i < ctx->ev_n; i++)
    if (ctx->ev[i][4] == ctx->epoch) live++;
  size_t stride = ticketed ? 5 : 3;
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(live * stride));
  for (int i = 0; i < ctx->ev_n; i++) {
    if (ctx->ev[i][4] != ctx->epoch) continue;
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][0]));
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][1]));
    arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][2]));
    if (ticketed) {
      arr = lean_array_push(arr, lean_box_uint32((uint32_t)ctx->ev[i][3]));
      arr = lean_array_push(arr, lean_box_uint32((uint32_t)(ctx->ev[i][3] >> 32)));
    }
  }
  ctx->cnt[CNT_EVENTS] += (uint64_t)live;
  ctx->ev_n = 0;
  return arr;
}

LEAN_EXPORT lean_object *np_uv_ctx_events(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  if (!ctx_owner_check(ctx_ref)) CTX_RETURN(ctx_owner_error());
  CTX_RETURN(lean_io_result_mk_ok(drain_events(ctx, 0)));
}

LEAN_EXPORT lean_object *np_uv_ctx_events_ticketed(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  if (!ctx_owner_check(ctx_ref)) CTX_RETURN(ctx_owner_error());
  CTX_RETURN(lean_io_result_mk_ok(drain_events(ctx, 1)));
}

/* **The context a live connection's slot actually belongs to.** Answers with the shim's opaque identity for the
   context whose connection table holds `id`, or 0 when no live slot carries it. The answer is read from the
   slot itself, so a caller that stored a context handle beside a connection cannot make this name a context
   the connection does not live in. Created contexts are registered; the default context has no identity, so a
   connection that lives there answers 0. Each candidate is held by a use reference while its table is read, and
   the queue lock is taken one context at a time outside the registry lock. */
LEAN_EXPORT lean_object *np_uv_conn_context_owner(uint32_t id) {
  if (id == 0) return lean_io_result_mk_ok(lean_box_uint64(0));
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  if (!g_ctx_lock_up) return lean_io_result_mk_ok(lean_box_uint64(0));
  uv_mutex_lock(&g_ctx_lock);
  size_t n = g_ctx_entries_n;
  ctx_entry **snap = (n > 0) ? malloc(n * sizeof(*snap)) : NULL;
  if (n > 0 && snap == NULL) {
    uv_mutex_unlock(&g_ctx_lock);
    return lean_io_result_mk_error(lean_mk_io_user_error(
      lean_mk_string("Io.Conn.nativeContext?: the context snapshot could not be allocated")));
  }
  size_t m = 0;
  for (size_t i = 0; i < n; i++) {
    ctx_entry *e = g_ctx_entries[i];
    if (e != NULL && !__atomic_load_n(&e->sealed, __ATOMIC_ACQUIRE)) {
      __atomic_fetch_add(&e->uses, 1, __ATOMIC_SEQ_CST);
      snap[m++] = e;
    }
  }
  uv_mutex_unlock(&g_ctx_lock);
  uint64_t found = 0;
  for (size_t i = 0; i < m; i++) {
    ctx_entry *e = snap[i];
    loop_ctx *c = e->ctx;
    if (found == 0 && c->mutex_up) {
      uv_mutex_lock(&c->sub_lock);
      for (int s = 0; s < MAX_CONN; s++) {
        if (c->conns[s].used && c->conns[s].id == id) { found = e->id; break; }
      }
      uv_mutex_unlock(&c->sub_lock);
    }
    ctx_release(e);
  }
  free(snap);
  return lean_io_result_mk_ok(lean_box_uint64(found));
}

/* Consume the bytes the named read completion delivered. A nonzero ticket is honoured only when the full
   identity, the current read ticket and the delivered record all agree; a partial take retains the read ticket
   until that record is exhausted, and a mismatch consumes nothing and mutates nothing. Ticket 0 is the legacy
   route: it is open only while no ticketed read owns the slot, consumes a ticket-0 delivered record when one is
   present, and otherwise drains the buffered bytes up to `count` as the base read-ahead behavior did. */
LEAN_EXPORT lean_object *np_uv_ctx_take_t(uint64_t handle, uint32_t full_id, uint64_t count, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  if (!ctx_owner_check(ctx_ref)) CTX_RETURN(ctx_owner_error());
  uint32_t idx = full_id & CONN_IDX_MASK;
  conn_t *c = (idx < MAX_CONN) ? &ctx->conns[idx] : NULL;
  if (c == NULL || !c->used || c->id != full_id)
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  /* The caller must name the registration the native read currently belongs to. Ticket 0 is the legacy route
     and is open only while no ticketed read owns the slot. */
  if (c->read_ticket != ticket)
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  size_t n;
  int from_record = (c->delivered_valid && c->delivered_ticket == ticket);
  if (from_record) {
    /* The delivery this record names is the only thing this take may consume. */
    n = c->delivered_n;
    if (n > c->len) n = c->len;
    if (count < n) n = (size_t)count;
  } else if (ticket == 0 && !c->delivered_valid) {
    /* No delivered record: the legacy take drains the buffered bytes, the base read-ahead behavior. */
    n = c->len;
    if (count < n) n = (size_t)count;
  } else {
    /* A delivered record of another ticket, or a ticketed take with no record, has nothing of its own to
       consume. */
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  }
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (n > 0) memcpy(lean_sarray_cptr(arr), c->buf, n);
  if (n > 0 && n < c->len) memmove(c->buf, c->buf + n, c->len - n);
  c->len -= n;
  if (from_record) {
    c->delivered_n -= n;
    if (c->delivered_n == 0) {
      c->delivered_valid = 0;
      c->delivered_ticket = 0;
      if (ticket != 0) c->read_ticket = 0;
    }
  }
  c->want = 0;
  if (!c->reading && !c->eof && !c->rerr) {
    if (uv_read_start(conn_stream(c), alloc_cb, on_read) == 0) c->reading = 1;
  }
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

LEAN_EXPORT lean_object *np_uv_ctx_read_t(uint64_t handle, uint32_t full_id, uint64_t size, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  /* The cap one read may return, as the caller asked for it: the read is held to `size` bytes at the alloc site,
     which is where holding it costs nothing. A cap of zero or beyond the shim's own limit becomes the limit. */
  size_t want = (size_t)size;
  if (want == 0 || want > MAX_READ) want = MAX_READ;
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_READ, full_id, ticket, NULL, 0, want))));
}

LEAN_EXPORT lean_object *np_uv_ctx_write_t(uint64_t handle, uint32_t full_id, lean_object *bytes,
                                           uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  size_t n = lean_sarray_size(bytes);
  char *p = NULL;
  if (n > 0) {
    p = malloc(n);
    if (p == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    memcpy(p, lean_sarray_cptr(bytes), n);
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_WRITE, full_id, ticket, p, n, 0))));
}

/* One write carrying every buffer of `chunks`, in order. The buffers are copied into one block, so the request
   owns one segment and the caller's array can go away immediately. */
LEAN_EXPORT lean_object *np_uv_ctx_writev_t(uint64_t handle, uint32_t full_id, lean_object *chunks,
                                            uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  uint32_t idx = full_id & CONN_IDX_MASK;
  size_t total = 0;
  size_t k = lean_array_size(chunks);
  for (size_t i = 0; i < k; i++) {
    size_t n = lean_sarray_size(lean_array_get_core(chunks, i));
    /* The aggregate is the size of the one block the buffers are copied into: refuse the write rather than let
       the sum wrap and allocate or copy a short block. A refusal is the API's existing 0, so no bytes are sent. */
    if (n > SIZE_MAX - total) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    total += n;
  }
  char *p = NULL;
  if (total > 0) {
    p = malloc(total);
    if (p == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    size_t off = 0;
    for (size_t i = 0; i < k; i++) {
      lean_object *b = lean_array_get_core(chunks, i);
      size_t n = lean_sarray_size(b);
      if (n > 0) { memcpy(p + off, lean_sarray_cptr(b), n); off += n; }
    }
  }
  if (!ctx->mutex_up) { free(p); CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0))); }
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || (handle != 0 && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    free(p);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  conn_write_pending_inc(ctx, idx, full_id);
  submit_t *sv = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(sv, 0, sizeof(*sv));
  sv->kind = SUB_WRITEV; sv->conn = idx; sv->id = full_id;
  sv->ticket = ticket; sv->epoch = ctx->epoch;
  sv->buf = p; sv->n = total; sv->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* Admit one owner-thread eager write attempt on a nonzero carrier context owned by the calling thread. The
   owner admission and teardown gate are the direct-route ones; the per-connection write-order word is then
   claimed only on the exact live identity with no queued write-order record. Returns 0 for every decline
   without touching the connection or writing bytes. */
static int owner_eager_admit(uint64_t handle, uint32_t full_id, loop_ctx **out_ctx,
                             ctx_entry **out_ref, conn_t **out_c) {
  *out_ctx = NULL;
  *out_ref = NULL;
  *out_c = NULL;
  loop_ctx *ctx = NULL;
  ctx_entry *ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ref)) return 0;
  conn_t *c = NULL;
  if (full_id == 0 || __atomic_load_n(&ctx->stopping_mirror, __ATOMIC_ACQUIRE) ||
      ctx->loop == NULL)
    goto decline;
  uint32_t idx = full_id & CONN_IDX_MASK;
  if (idx >= MAX_CONN) goto decline;
  c = &ctx->conns[idx];
  if (!c->used || c->id != full_id || c->owner != ctx) goto decline;
  if (conn_rehoming(c) || c->shutting) goto decline;
  if (c->writes != 0 || c->emb_write_busy) goto decline;
  if (uv_is_closing(conn_handle(c))) goto decline;
  if (!conn_write_claim(c, full_id)) goto decline;
  *out_ctx = ctx;
  *out_ref = ref;
  *out_c = c;
  return 1;
decline:
  direct_admit_release(ctx, ref);
  return 0;
}

/* **Owner-thread eager single-buffer write.** Borrows the Lean byte array for one synchronous `uv_try_write`
   on the owner thread with no request allocation, copy, queued submission or wake. Returns a 64-bit status:
   `OWNER_WRITE_DECLINE` for no attempt (the caller falls back with the full input), the count written for a
   full or partial prefix, or `OWNER_WRITE_ERR_TAG | (uint32_t)(int32_t)status` for a libuv error. Sets
   `CONN_IO_WRITE` once bytes are accepted (including a coherent empty write). */
LEAN_EXPORT lean_object *np_ctx_owner_try_write(uint64_t handle, uint32_t full_id, lean_object *bytes) {
  loop_ctx *ctx = NULL;
  ctx_entry *ref = NULL;
  conn_t *c = NULL;
  if (!owner_eager_admit(handle, full_id, &ctx, &ref, &c))
    return lean_io_result_mk_ok(lean_box_uint64(OWNER_WRITE_DECLINE));
  uint64_t result = OWNER_WRITE_DECLINE;
  size_t n = lean_sarray_size(bytes);
  if (n == 0) {
    c->io |= CONN_IO_WRITE;
    result = 0;
  } else if (n <= 0xFFFFFFFFu) {
    uv_buf_t bv;
    bv.base = lean_sarray_cptr(bytes);
    bv.len = (unsigned int)n;
    int r = uv_try_write(conn_stream(c), &bv, 1);
    if (r > 0) {
      c->io |= CONN_IO_WRITE;
      result = (uint64_t)(size_t)r;
    } else if (r == 0 || r == UV_EAGAIN) {
      result = OWNER_WRITE_DECLINE;
    } else {
      c->io |= CONN_IO_WRITE;
      result = owner_write_error(r);
    }
  }
  conn_write_unclaim(c);
  direct_admit_release(ctx, ref);
  return lean_io_result_mk_ok(lean_box_uint64(result));
}

/* **Owner-thread eager vectored write.** Builds a bounded stack array of borrowed buffers from the nonzero
   chunks in order and issues one `uv_try_write` with that actual array; zero-length chunks are skipped, and a
   non-empty all-zero-length vector is a coherent success after the same preconditions. Status encoding and
   `CONN_IO_WRITE` handling match the single-buffer export; an over-bound or overflowing shape declines to the
   caller's fallback path without writing. */
LEAN_EXPORT lean_object *np_ctx_owner_try_writev(uint64_t handle, uint32_t full_id, lean_object *chunks) {
  loop_ctx *ctx = NULL;
  ctx_entry *ref = NULL;
  conn_t *c = NULL;
  if (!owner_eager_admit(handle, full_id, &ctx, &ref, &c))
    return lean_io_result_mk_ok(lean_box_uint64(OWNER_WRITE_DECLINE));
  uint64_t result = OWNER_WRITE_DECLINE;
  uv_buf_t bufs[OWNER_WRITE_MAX_IOV];
  unsigned int nbufs = 0;
  size_t total = 0;
  int shape_ok = 1;
  size_t k = lean_array_size(chunks);
  for (size_t i = 0; i < k; i++) {
    lean_object *b = lean_array_get_core(chunks, i);
    size_t n = lean_sarray_size(b);
    if (n == 0) continue;
    if (n > 0xFFFFFFFFu || n > SIZE_MAX - total || total + n > 0xFFFFFFFFu ||
        nbufs >= OWNER_WRITE_MAX_IOV) {
      shape_ok = 0;
      break;
    }
    bufs[nbufs].base = lean_sarray_cptr(b);
    bufs[nbufs].len = (unsigned int)n;
    nbufs++;
    total += n;
  }
  if (shape_ok) {
    if (nbufs == 0) {
      c->io |= CONN_IO_WRITE;
      result = 0;
    } else {
      int r = uv_try_write(conn_stream(c), bufs, nbufs);
      if (r > 0) {
        c->io |= CONN_IO_WRITE;
        result = (uint64_t)(size_t)r;
      } else if (r == 0 || r == UV_EAGAIN) {
        result = OWNER_WRITE_DECLINE;
      } else {
        c->io |= CONN_IO_WRITE;
        result = owner_write_error(r);
      }
    }
  }
  conn_write_unclaim(c);
  direct_admit_release(ctx, ref);
  return lean_io_result_mk_ok(lean_box_uint64(result));
}

/* **Owner-lane direct raw read admission.** One owner-thread call on a nonzero carrier context claims the
   connection's read-order guard on the exact live identity with no queued read-order record, stores the
   callback in the per-context owner-read slot and applies the read directly without taking `sub_lock` or the
   raw registry. Returns 1 when admitted (the slot table owns `k`) and 0 on every decline (`k` is released);
   a decline never touches the connection, so the caller falls back to the existing ticketed read path. */
LEAN_EXPORT lean_object *np_ctx_owner_read(uint64_t handle, uint32_t full_id, uint64_t size,
                                           uint64_t ticket, lean_object *k) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ctx_ref)) {
    lean_dec(k);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  uint32_t status = 0;
  uint32_t idx = full_id & CONN_IDX_MASK;
  conn_t *c = NULL;
  if (full_id != 0 && ticket != 0 && idx < MAX_CONN && ctx->loop != NULL &&
      !__atomic_load_n(&ctx->stopping_mirror, __ATOMIC_ACQUIRE)) {
    c = &ctx->conns[idx];
    if (c->used && c->id == full_id && c->owner == ctx &&
        !conn_rehoming(c) && !c->shutting &&
        !uv_is_closing(conn_handle(c)) && (c->io & CONN_IO_CLOSE) == 0 &&
        !c->pending && c->read_ticket == 0 && !c->delivered_valid) {
      owner_read_entry_t *arr = owner_reads_ensure(ctx);
      if (arr != NULL && conn_read_claim(c, full_id)) {
        /* Recompute the connection checks under the claim: the claim excludes any earlier queued read-order
           record, and the slot fields are owner-thread state with this thread still their only writer. */
        if (!c->used || c->id != full_id || c->owner != ctx ||
            conn_rehoming(c) || c->shutting ||
            uv_is_closing(conn_handle(c)) || (c->io & CONN_IO_CLOSE) != 0 ||
            c->pending || c->read_ticket != 0 || c->delivered_valid) {
          conn_read_unclaim(c);
        } else {
          owner_read_entry_t *e = &arr[idx];
          int stored = 0;
          owner_read_lock(e);
          if (e->k == NULL) {
            if (!lean_is_scalar(k)) lean_mark_mt(k);
            e->k = k;
            e->ticket = ticket;
            e->id = full_id;
            __atomic_fetch_add(&ctx->owner_read_live_mirror, 1, __ATOMIC_ACQ_REL);
            stored = 1;
          }
          owner_read_unlock(e);
          if (stored) {
            c->owner_read_ticket = ticket;
            ctx->cnt[CNT_READ]++;
            c->io |= CONN_IO_READ;
            size_t want = (size_t)size;
            if (want == 0 || want > MAX_READ) want = MAX_READ;
            c->want = want;
            c->pending = 1;
            c->read_ticket = ticket;
            if (c->len > 0 || c->eof || c->rerr) {
              deliver_read(c);
            } else if (!c->reading) {
              if (uv_read_start(conn_stream(c), alloc_cb, on_read) != 0) {
                c->want = 0; c->pending = 0; c->read_ticket = 0;
                push_read_event(c, c->id, (uint64_t)(int64_t)UV_EIO, ticket);
              } else {
                c->reading = 1;
              }
            }
            status = 1;
          }
          conn_read_unclaim(c);
        }
      }
    }
  }
  if (status != 1) lean_dec(k);
  direct_admit_release(ctx, ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint32(status));
}

/* **Take one owner-lane direct raw read callback.** Exact full identity and ticket match under the entry's
   spin lock; usable from the owner thread at completion or from a foreign withdrawal thread, so it takes only
   the context admission and never requires ownership. Leaves the slot empty and returns the callback as a
   Lean `Option`; bytes stay in the connection buffer until the consumer takes them. */
LEAN_EXPORT lean_object *np_ctx_owner_read_take(uint64_t handle, uint32_t full_id, uint64_t ticket) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  lean_object *k = NULL;
  if (ctx_acquire(handle, &ctx, &ctx_ref)) {
    uint32_t idx = full_id & CONN_IDX_MASK;
    owner_read_entry_t *arr = __atomic_load_n(&ctx->owner_reads, __ATOMIC_ACQUIRE);
    if (arr != NULL && full_id != 0 && ticket != 0 && idx < MAX_CONN) {
      owner_read_entry_t *e = &arr[idx];
      owner_read_lock(e);
      if (e->k != NULL && e->id == full_id && e->ticket == ticket) {
        k = e->k;
        e->k = NULL;
        e->id = 0;
        e->ticket = 0;
        owner_read_live_dec(ctx);
      }
      owner_read_unlock(e);
    }
    ctx_release(ctx_ref);
  }
  lean_object *r;
  if (k != NULL) { r = lean_alloc_ctor(1, 1, 0); lean_ctor_set(r, 0, k); }
  else           { r = lean_alloc_ctor(0, 0, 0); }
  return lean_io_result_mk_ok(r);
}

/* **Owner-thread synchronous buffered take.** On the connection's own live carrier context and owner thread,
   copy up to `min(c->len, clamp(size, 0 -> MAX_READ))` buffered bytes in order (shifting the remainder down),
   or report end of stream without clearing `eof` so the end-of-stream result is repeatable. Returns a tagged
   result: constructor 0 = declined (nothing consumed or mutated), constructor 1 = end of stream, constructor 2
   = data carrying the copied ByteArray. Any guard failure declines without consuming bytes or touching the
   connection: a foreign thread, zero/default context or non-owner context; a zero or stale identity, unused
   slot or slot owned by another context; rehoming, shutting, a closing handle or `CONN_IO_CLOSE`; a stopped
   loop; a failed `conn_read_claim` (an earlier queued read-order record); `pending`, nonzero `want`, a live
   `read_ticket` or an unconsumed delivered record; a failed read (`rerr != 0`, left to the existing typed
   close/error path); or neither buffered bytes nor end of stream. Taking bytes sets `CONN_IO_READ` and re-arms
   the read like `np_uv_ctx_take_t` when backpressure had stopped it. */
LEAN_EXPORT lean_object *np_ctx_owner_read_buffered(uint64_t handle, uint32_t full_id, uint64_t size) {
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  if (!direct_admit_ctx(handle, &ctx, &ctx_ref))
    return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  lean_object *result = NULL;
  uint32_t idx = full_id & CONN_IDX_MASK;
  conn_t *c = NULL;
  if (full_id != 0 && idx < MAX_CONN && ctx->loop != NULL &&
      !__atomic_load_n(&ctx->stopping_mirror, __ATOMIC_ACQUIRE)) {
    c = &ctx->conns[idx];
    if (c->used && c->id == full_id && c->owner == ctx &&
        !conn_rehoming(c) && !c->shutting &&
        !uv_is_closing(conn_handle(c)) && (c->io & CONN_IO_CLOSE) == 0 &&
        !c->pending && c->want == 0 && c->read_ticket == 0 && !c->delivered_valid &&
        c->rerr == 0 && (c->len > 0 || c->eof) &&
        conn_read_claim(c, full_id)) {
      /* Recompute the connection checks under the claim: the claim excludes any earlier queued read-order
         record, and the slot fields are owner-thread state with this thread still their only writer. A record
         admitted after the claim is ordered after this synchronous take. */
      if (c->used && c->id == full_id && c->owner == ctx &&
          !conn_rehoming(c) && !c->shutting &&
          !uv_is_closing(conn_handle(c)) && (c->io & CONN_IO_CLOSE) == 0 &&
          !c->pending && c->want == 0 && c->read_ticket == 0 && !c->delivered_valid &&
          c->rerr == 0 && ctx->loop != NULL &&
          !__atomic_load_n(&ctx->stopping_mirror, __ATOMIC_ACQUIRE)) {
        if (c->len > 0) {
          size_t n = c->len;
          size_t want = (size_t)size;
          if (want == 0 || want > MAX_READ) want = MAX_READ;
          if (n > want) n = want;
          lean_object *arr = lean_alloc_sarray(1, n, n);
          memcpy(lean_sarray_cptr(arr), c->buf, n);
          if (n < c->len) memmove(c->buf, c->buf + n, c->len - n);
          c->len -= n;
          c->io |= CONN_IO_READ;
          if (!c->reading && !c->eof && !c->rerr) {
            if (uv_read_start(conn_stream(c), alloc_cb, on_read) == 0) c->reading = 1;
          }
          lean_object *r = lean_alloc_ctor(2, 1, 0);
          lean_ctor_set(r, 0, arr);
          result = lean_io_result_mk_ok(r);
        } else if (c->eof) {
          result = lean_io_result_mk_ok(lean_alloc_ctor(1, 0, 0));
        }
      }
      conn_read_unclaim(c);
    }
  }
  if (result == NULL) result = lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0));
  direct_admit_release(ctx, ctx_ref);
  return result;
}

LEAN_EXPORT lean_object *np_uv_ctx_shutdown_t(uint64_t handle, uint32_t full_id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_SHUTDOWN, full_id, ticket, NULL, 0, 0))));
}

LEAN_EXPORT lean_object *np_uv_ctx_close_t(uint64_t handle, uint32_t full_id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)push_submit(ctx, SUB_CLOSE, full_id, ticket, NULL, 0, 0))));
}

/* Submit one rehome of a fresh connection from this context to `target`. `ticket` is the source-side
   registration whose refusal event this loop will emit; `ticket2` is the target-side registration that the
   adopted connection's `EV_REHOME` (or the target's `EV_REHOME_FAIL`) will carry. The export only enqueues, so
   it is callable from any thread and all connection state stays with the source loop's owner. Returns 1 when
   queued, 0 when the source loop is gone, stopped, or its queue is full, or the handle no longer names a live
   slot, and 2 when the move-record table is exhausted; a caller that sees 0 or 2 must fail the rehome rather
   than wait for a completion, and reports 2 as the distinct table-exhaustion failure. */
LEAN_EXPORT lean_object *np_uv_ctx_rehome(uint64_t handle, uint32_t full_id, uint64_t target,
                                          uint64_t ticket, uint64_t ticket2, uint64_t ticket3) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  ensure_ctx_locks(ctx);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(
    (uint32_t)push_rehome(ctx, full_id, target, ticket, ticket2, ticket3, handle))));
}

/* Answer a move by the tickets it was admitted with, rolling it back or retiring it as asked.
   `np_uv_ctx_rehome` inserted the move's durable record and reserved the source slot's submission capacity in
   one admission; the target's commit marks that record under the same `sub_lock` serialisation. The record,
   not the reusable per-slot words, is the authority, so the answer survives the source connection's close, the
   slot's reuse by a later accept, and the source context's teardown:

   - 2: the commit is already admitted. The move is irreversible: the adopted target stays live, the
     source-finish owns the old descriptor, and the caller must let completion deliver the moved connection. A
     committed record stays until the move's terminal handoff, so a cancellation and a teardown that arrive
     before delivery still see `2` instead of settling a pending result as a refusal.
   - 1: no commit was admitted. The in-flight mark and the reserved commit slot are cleared here, so the
     original connection is usable again and a queued-but-unapplied rehome sees the cleared mark and duplicates
     nothing.
   - 0: genuinely absent: the move was never admitted, or its terminal handoff already retired the record.

   `terminal` names the move's last query: it retires a pending record on the rollback and a committed record at
   the delivery/refusal handoff. `abortAll` passes 0, because a loop's teardown only queries and must leave a
   committed move's record for the delivery that still owns its result.

   The context is resolved only to roll back its slot. A context that is already removed is not an obstacle:
   the record carries the answer, and the live-use admission is skipped rather than turning a committed move
   into an absent one. No libuv handle is touched here. */
LEAN_EXPORT lean_object *np_uv_ctx_rehome_release(uint64_t handle, uint64_t source_ticket, uint32_t terminal) {
  if (source_ticket == 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  loop_ctx *ctx = NULL;
  ctx_entry *ctx_ref = NULL;
  int live = ctx_acquire(handle, &ctx, &ctx_ref);
  if (live) {
    ensure_ctx_locks(ctx);
    if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  }
  uint32_t released = 0;
  if (move_lock_acquire()) {
    released = move_rec_release_locked(live ? ctx : NULL, handle, source_ticket, terminal != 0);
    uv_mutex_unlock(&g_move_lock);
  }
  if (live && ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  if (live) ctx_release(ctx_ref);
  return lean_io_result_mk_ok(lean_box_uint32(released));
}

/* Read a slot's current generation-bearing identity under `sub_lock`, the lock that guards its publication
   and clearing for every context including 0. 0 means the slot is unpublished, or the locks never
   initialised. The caller has already admitted the context. */
static uint32_t legacy_slot_id(loop_ctx *ctx, uint32_t idx) {
  uint32_t id = 0;
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    if (idx < MAX_CONN && ctx->conns[idx].used) id = ctx->conns[idx].id;
    uv_mutex_unlock(&ctx->sub_lock);
  }
  return id;
}

/* A queue-based legacy export names a connection by its slot index. It is admitted by lifetime only — base
   submissions are callable from any thread — and the slot is snapshotted as above. That identity is what the
   ticketed core validates when the queued submission is applied, so work for a retired slot is refused rather
   than applied to its successor. */
static uint32_t legacy_conn_id(uint64_t handle, uint32_t idx) {
  loop_ctx *ctx = NULL;
  ctx_entry *ref = NULL;
  if (!ctx_acquire(handle, &ctx, &ref)) return 0;
  uint32_t id = legacy_slot_id(ctx, idx);
  ctx_release(ref);
  return id;
}

/* The direct-state legacy take reads the connection, so a nonzero context additionally requires the caller to
   be its bound owner before any slot access; the default context keeps its loop-thread-only precondition. */
static uint32_t legacy_conn_id_affine(uint64_t handle, uint32_t idx, int *owner_refused) {
  loop_ctx *ctx = NULL;
  ctx_entry *ref = NULL;
  *owner_refused = 0;
  if (!ctx_admit_affine(handle, &ctx, &ref, owner_refused)) return 0;
  uint32_t id = legacy_slot_id(ctx, idx);
  ctx_release(ref);
  return id;
}

/* **A one-shot socket-buffer bound for the next pipe pair, test-only.** `np_uv_pipe_test_configure_next_pair`
   arms it and `np_uv_pipe_pair` consumes it for the one pair-creation attempt that follows, so a pair created
   without an armed setting keeps the host's own buffer sizes. It is a test control for a bounded-pair premise,
   not library surface: C6 of `LeanIn/Exe/PipeTest.lean` is its only caller.

   Both descriptors are bounded in both directions, because either end of a connected pair can carry either
   direction. Every effective value is read back and compared with the armed maximum, and the pair is refused
   rather than accepted when any set or query fails, an effective value is not positive, or an effective value
   is above that maximum; the refusal closes both descriptors and reports the cause — plus any descriptor whose
   cleanup close failed — as this call's own error. Host defaults are never substituted for a bound that could
   not be applied. */
static struct {
  int armed;
  uint32_t requested;
  uint32_t max_effective;
} g_pipe_pair_bound;
static uv_mutex_t g_pipe_pair_bound_lock;
static int g_pipe_pair_bound_lock_up;
static uv_once_t g_pipe_pair_bound_once = UV_ONCE_INIT;

static void init_pipe_pair_bound(void) {
  g_pipe_pair_bound_lock_up = (uv_mutex_init(&g_pipe_pair_bound_lock) == 0);
}

/* Arm the setting for the next pair-creation attempt. Returns 1 when it was recorded and 0 when its lock could
   not be initialised, in which case the next pair is an ordinary unbounded one. */
static int pipe_pair_bound_arm(uint32_t requested, uint32_t max_effective) {
  uv_once(&g_pipe_pair_bound_once, init_pipe_pair_bound);
  if (!g_pipe_pair_bound_lock_up) return 0;
  uv_mutex_lock(&g_pipe_pair_bound_lock);
  g_pipe_pair_bound.armed = 1;
  g_pipe_pair_bound.requested = requested;
  g_pipe_pair_bound.max_effective = max_effective;
  uv_mutex_unlock(&g_pipe_pair_bound_lock);
  return 1;
}

/* Take the armed setting for the pair about to be created, disarming it in the same critical section so one
   setting can never bound two pairs. Returns 1 when a setting was armed. */
static int pipe_pair_bound_take(uint32_t *requested, uint32_t *max_effective) {
  uv_once(&g_pipe_pair_bound_once, init_pipe_pair_bound);
  if (!g_pipe_pair_bound_lock_up) return 0;
  int armed;
  uv_mutex_lock(&g_pipe_pair_bound_lock);
  armed = g_pipe_pair_bound.armed;
  if (armed) {
    *requested = g_pipe_pair_bound.requested;
    *max_effective = g_pipe_pair_bound.max_effective;
    g_pipe_pair_bound.armed = 0;
  }
  uv_mutex_unlock(&g_pipe_pair_bound_lock);
  return armed;
}

/* Why an armed bound could not be applied to a fresh pair. `which` names the first failing step, `end` the
   descriptor it failed on, `opt` the socket option, and `err`/`effective` what that step reported. */
typedef struct {
  int which;      /* 0 = the request itself is not applicable, 1 = setsockopt, 2 = getsockopt, 3 = above maximum,
                     4 = an effective value that is not positive */
  int end;        /* descriptor index, or -1 when no descriptor was reached */
  int opt;        /* SO_SNDBUF/SO_RCVBUF, or 0 when no option was reached */
  int err;        /* native errno from a failed set or query, 0 otherwise */
  int effective;  /* the value read back when it was nonpositive or above the armed maximum */
} pipe_pair_bound_failure_t;

/* Apply the armed bound to both ends of a fresh pair. On success answer 1; otherwise answer 0 and record the
   first step that refused it in `why`, so the creating call can name the cause instead of falling back to the
   host's defaults. */
static int pipe_pair_bound_apply(int fds[2], uint32_t requested, uint32_t max_effective,
                                 pipe_pair_bound_failure_t *why) {
  memset(why, 0, sizeof *why);
  why->end = -1;
  if (requested == 0 || requested > max_effective || requested > 0x7fffffffU) return 0;
  for (int end = 0; end < 2; end++) {
    for (int opt = 0; opt < 2; opt++) {
      int name = opt == 0 ? SO_SNDBUF : SO_RCVBUF;
      int want = (int)requested;
      int effective = 0;
      socklen_t len = sizeof effective;
      if (setsockopt(fds[end], SOL_SOCKET, name, &want, sizeof want) != 0) {
        why->which = 1; why->end = end; why->opt = name; why->err = errno;
        return 0;
      }
      if (getsockopt(fds[end], SOL_SOCKET, name, &effective, &len) != 0) {
        why->which = 2; why->end = end; why->opt = name; why->err = errno;
        return 0;
      }
      /* A nonpositive report is not a buffer of zero or fewer bytes: the kernel answered something this bound
         cannot reason about, so it is refused as its own cause rather than described as a maximum violation. */
      if (effective <= 0) {
        why->which = 4; why->end = end; why->opt = name; why->effective = effective;
        return 0;
      }
      if ((uint32_t)effective > max_effective) {
        why->which = 3; why->end = end; why->opt = name; why->effective = effective;
        return 0;
      }
    }
  }
  return 1;
}

static const char *pipe_pair_bound_option_name(int opt) {
  return opt == SO_SNDBUF ? "SO_SNDBUF" : "SO_RCVBUF";
}

/* The creating call's failure for a pair an armed bound refused. It names the bound's cause and every
   descriptor whose cleanup close reported a status. Each close is attempted exactly once and never retried, so
   a status here means that descriptor may still be open; no close result is discarded. */
static lean_object *pipe_pair_bound_failure_result(uint32_t requested, uint32_t max_effective,
                                                   const pipe_pair_bound_failure_t *why,
                                                   int close0, int close1) {
  char cause[192];
  char cleanup[192];
  char msg[448];
  if (why->which == 1 || why->which == 2) {
    snprintf(cause, sizeof cause, "%s(%s) on descriptor %d failed: %s (%d)",
             why->which == 1 ? "setsockopt" : "getsockopt",
             pipe_pair_bound_option_name(why->opt), why->end,
             uv_err_name(uv_translate_sys_error(why->err)), why->err);
  } else if (why->which == 3) {
    snprintf(cause, sizeof cause, "%s on descriptor %d reported %d bytes, above the armed maximum %u",
             pipe_pair_bound_option_name(why->opt), why->end, why->effective,
             (unsigned)max_effective);
  } else if (why->which == 4) {
    snprintf(cause, sizeof cause,
             "%s on descriptor %d reported the nonpositive effective value %d",
             pipe_pair_bound_option_name(why->opt), why->end, why->effective);
  } else {
    snprintf(cause, sizeof cause,
             "the armed request of %u bytes is not applicable within the effective maximum of %u bytes",
             (unsigned)requested, (unsigned)max_effective);
  }
  cleanup[0] = '\0';
  size_t at = 0;
  if (close0 != 0 && at < sizeof cleanup) {
    int n = snprintf(cleanup + at, sizeof cleanup - at,
                     " descriptor 0 close: %s (%d);", uv_err_name(close0), close0);
    if (n > 0) at += (size_t)n;
  }
  if (close1 != 0 && at < sizeof cleanup) {
    int n = snprintf(cleanup + at, sizeof cleanup - at,
                     " descriptor 1 close: %s (%d);", uv_err_name(close1), close1);
    if (n > 0) at += (size_t)n;
  }
  if (cleanup[0] != '\0')
    snprintf(msg, sizeof msg,
             "a bounded pipe pair could not be configured: %s; releasing both descriptors failed:%s",
             cause, cleanup);
  else
    snprintf(msg, sizeof msg,
             "a bounded pipe pair could not be configured: %s; both descriptors were released", cause);
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

/* Arm the one-shot bound for the next pipe pair. Exported for the test driver only; it changes no pair's
   behavior unless the pair is the next one created after this call. */
LEAN_EXPORT lean_object *np_uv_pipe_test_configure_next_pair(uint32_t requested, uint32_t max_effective) {
  if (!pipe_pair_bound_arm(requested, max_effective))
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "the next pipe pair's buffer bound could not be armed: its lock is unavailable")));
  return lean_io_result_mk_ok(lean_box(0));
}

/* **A local pipe pair.** `socketpair(AF_UNIX, SOCK_STREAM)` creates one connected byte stream with two ends
   whose descriptors belong to the caller until each end is adopted. The descriptors are returned bare and in
   host order: an empty array reports a refused `socketpair`; an armed test bound that could not be applied is
   reported as this call's own error, naming the cause and any descriptor whose cleanup close failed, and both
   descriptors have then already been released or the error names the one that may still be open. */
LEAN_EXPORT lean_object *np_uv_pipe_pair(void) {
  uint32_t requested = 0, max_effective = 0;
  int bounded = pipe_pair_bound_take(&requested, &max_effective);
  int fds[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0)
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  if (bounded) {
    pipe_pair_bound_failure_t why;
    if (!pipe_pair_bound_apply(fds, requested, max_effective, &why)) {
      /* The pair is refused, so it is never handed out. Both descriptors are released exactly once here, and
         each close result is carried into the failure rather than discarded: a nonzero status means that
         descriptor may still be open, which the caller has to learn. */
      int close0 = close_owned_fd(fds[0]);
      int close1 = close_owned_fd(fds[1]);
      return pipe_pair_bound_failure_result(requested, max_effective, &why, close0, close1);
    }
  }
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(2));
  arr = lean_array_push(arr, lean_box_uint32((uint32_t)fds[0]));
  arr = lean_array_push(arr, lean_box_uint32((uint32_t)fds[1]));
  return lean_io_result_mk_ok(arr);
}

/* A native close failure as the actionable `IO.Error` a Lean caller sees: libuv's name for the negated native
   status, in the shape `libuvError` builds. `what` names the operation that was releasing the descriptor. */
static lean_object *pipe_close_error(const char *what, int status) {
  char msg[192];
  snprintf(msg, sizeof msg, "%s: %s (%d)", what, uv_err_name(status), status);
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

/* Release a descriptor a refused adoption still owns. Answers NULL on success, or the `IO.Error` the caller
   raises when the close itself failed, so a refusal is never reported as a success that leaked the descriptor. */
static lean_object *refused_pipe_close(int fd) {
  int cr = close_owned_fd(fd);
  if (cr == 0) return NULL;
  return pipe_close_error("a refused pipe adoption could not close its descriptor", cr);
}

/* Close a pipe-pair descriptor that will not be adopted. Reached through the internal pipe bindings with a
   descriptor `np_uv_pipe_pair` handed out, and nothing here validates that provenance: any nonnegative
   descriptor is closed, so keeping the descriptor pair-owned is the caller's obligation. A failed close raises
   the native status rather than reporting success; the descriptor is not retried, because its state after the
   failure is unspecified. */
LEAN_EXPORT lean_object *np_uv_pipe_fd_close(uint32_t fd) {
  int32_t sfd = (int32_t)fd;
  if (sfd >= 0) {
    int cr = close_owned_fd(sfd);
    if (cr != 0) return pipe_close_error("closing a pipe-pair descriptor failed", cr);
  }
  return lean_io_result_mk_ok(lean_box(0));
}

/* **Adopt one pipe-pair end into `handle`'s context.** The loop thread allocates the slot, opens the descriptor
   as a `uv_pipe_t`, and reports the completed adoption as EV_PIPE_OPEN under `token`; a failure is
   EV_PIPE_OPEN_FAIL under the same token. The shim owns `fd` in every case: a queued record's descriptor is
   closed by whichever loop drains it, a refused call closes it here, and a failed `uv_pipe_open` leaves it
   unadopted and closes it here. Returns 1 when the record was queued and 0 when the loop refused the call; a
   refused call whose own release of the descriptor fails raises that close failure instead of returning 0, so
   the caller learns the descriptor was not released. The submission is queue-based, so any thread may ask for
   an end to be adopted on a loop it does not own. */
LEAN_EXPORT lean_object *np_uv_ctx_pipe_open(uint64_t handle, uint32_t fd, uint32_t token, uint64_t ticket) {
  int32_t sfd = (int32_t)fd;
  if (sfd < 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  CTX_ADMIT(handle) {
    lean_object *refused = refused_pipe_close(sfd);
    if (refused != NULL) return refused;
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  if (!ctx->mutex_up) {
    lean_object *refused = refused_pipe_close(sfd);
    if (refused != NULL) CTX_RETURN(refused);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || ctx->sub_n >= MAX_SUBMIT || (handle != 0 && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    lean_object *refused = refused_pipe_close(sfd);
    if (refused != NULL) CTX_RETURN(refused);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_PIPE_OPEN; s->fd = sfd; s->token = token; s->ticket = ticket; s->epoch = ctx->epoch;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* Copy one Lean string into C memory. A submission outlives the export's call frame and the Lean runtime may
   move or free the caller's objects after it returns, so the shim keeps its own bytes for as long as the queued
   record exists. NULL on allocation failure. */
static char *dup_lean_string(lean_object *s) {
  const char *p = lean_string_cstr(s);
  size_t n = strlen(p);
  char *out = malloc(n + 1);
  if (out != NULL) memcpy(out, p, n + 1);
  return out;
}

/* **Start a child process on `handle`'s loop.** `file` is the executable, `args` the arguments after the
   program name (the shim builds `argv[0]` from `file`), `cwd` the working directory or the empty string
   to inherit, and `env` either a NUL-terminated vector of `KEY=VALUE` strings (`hasEnv` 1, replacing the inherited
   environment entirely) or inherited (`hasEnv` 0). `stdioIn`/`stdioOut`/`stdioErr` name a caller-owned descriptor
   for the child's standard channel, or `0xFFFFFFFF` for the shim pipe; the caller owns such a descriptor forever
   and the shim creates no connection slot for it. The call only queues a spawn record under the loop's
   submission lock: the calling step only queues the spawn; the loop-driving thread, which may be a carrier
   thread, invokes `uv_spawn` and owns/retires the process handle. A spawn whose result slot cannot be reserved is
   refused before any child exists. Returns 1 when queued and 0 when refused; refusal starts and owns no child. */
LEAN_EXPORT lean_object *np_uv_ctx_process_spawn_t(uint64_t handle, lean_object *file, lean_object *args,
                                                   lean_object *cwd, lean_object *env,
                                                   uint32_t stdinFd, uint32_t stdoutFd, uint32_t stderrFd,
                                                   uint32_t hasEnv, uint32_t token, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  size_t nargs = lean_array_size(args);
  size_t nenv = lean_array_size(env);
  /* `argc` and `envc` are `int`s in the record; a vector that cannot be counted by one is refused rather than
     truncated. */
  if (nargs > 0x7FFFFFFE || nenv > 0x7FFFFFFE) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  submit_t payload;
  memset(&payload, 0, sizeof payload);
  uint32_t stdio_words[3] = { stdinFd, stdoutFd, stderrFd };
  for (int i = 0; i < 3; i++) {
    /* `0xFFFFFFFF` is the none sentinel: that slot keeps the shim's pipe. Anything else is the caller's
       descriptor, wired by `uv_spawn`'s inherit path with no shim connection slot. */
    payload.stdio_fd[i] = stdio_words[i] == 0xFFFFFFFFu ? -1 : (int)(int32_t)stdio_words[i];
  }
  payload.argc = (int)nargs + 1;
  payload.file = dup_lean_string(file);
  payload.argv = calloc((size_t)payload.argc + 1, sizeof(char *));
  if (payload.file == NULL || payload.argv == NULL) {
    free_process_payload(&payload);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  payload.argv[0] = dup_lean_string(file);
  for (int i = 0; i < (int)nargs; i++) {
    lean_object *a = lean_array_get_core(args, (size_t)i);
    payload.argv[i + 1] = lean_is_string(a) ? dup_lean_string(a) : NULL;
    if (payload.argv[i + 1] == NULL) {
      payload.argc = i + 1;
      payload.argv[payload.argc] = NULL;
      free_process_payload(&payload);
      CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    }
  }
  payload.argv[(size_t)payload.argc] = NULL;
  if (payload.argv[0] == NULL) {
    free_process_payload(&payload);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  if (lean_string_cstr(cwd)[0] != '\0') {
    payload.cwd = dup_lean_string(cwd);
    if (payload.cwd == NULL) {
      free_process_payload(&payload);
      CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    }
  }
  if (hasEnv != 0) {
    /* `some #[]` is the empty environment: an allocated vector holding just the terminator. `none` leaves
       `payload.env` NULL, which `uv_spawn` passes through as the inherited environment. */
    payload.env = calloc((size_t)nenv + 1, sizeof(char *));
    if (payload.env == NULL) {
      free_process_payload(&payload);
      CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    }
    payload.envc = (int)nenv;
    payload.env[(size_t)payload.envc] = NULL;
    for (int i = 0; i < (int)nenv; i++) {
      lean_object *e = lean_array_get_core(env, (size_t)i);
      payload.env[i] = lean_is_string(e) ? dup_lean_string(e) : NULL;
      if (payload.env[i] == NULL) {
        /* Only entries 0..i-1 are initialized; shrink the count before releasing so no uninitialized
           pointer is freed. */
        payload.envc = i;
        free_process_payload(&payload);
        CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
      }
    }
  }
  if (!ctx->mutex_up) {
    free_process_payload(&payload);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || ctx->sub_n >= MAX_SUBMIT || (handle != 0 && ctx->stopping) ||
      !proc_result_reserve(ctx, token)) {
    uv_mutex_unlock(&ctx->sub_lock);
    free_process_payload(&payload);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_PROCESS_SPAWN;
  s->token = token;
  s->ticket = ticket;
  s->epoch = ctx->epoch;
  s->file = payload.file;
  s->argv = payload.argv;
  s->argc = payload.argc;
  s->env = payload.env;
  s->envc = payload.envc;
  s->cwd = payload.cwd;
  for (int i = 0; i < 3; i++) s->stdio_fd[i] = payload.stdio_fd[i];
  s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* **One spawn submission's result, by token.** Seven `UInt32` words — the spawn status, process identity, pid,
   stdin, stdout and stderr connection identities, and the direct cleanup kill status — or the empty array when
   the token names no reserved result. The take clears the slot, so one spawn event consumes it exactly once.
   Called by the loop thread's event handler. */
LEAN_EXPORT lean_object *np_uv_ctx_process_result(uint64_t handle, uint32_t token) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  if (!ctx_owner_check(ctx_ref)) CTX_RETURN(ctx_owner_error());
  uint32_t status = 0, id = 0, pid = 0, cin = 0, cout = 0, cerr = 0, cleanup_kill = 0;
  int found = 0;
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  proc_result_t *r = proc_result_find(ctx, token);
  if (r != NULL) {
    status = (uint32_t)r->status;
    id = r->id;
    pid = r->pid;
    cin = r->cin;
    cout = r->cout;
    cerr = r->cerr;
    cleanup_kill = (uint32_t)r->cleanup_kill;
    r->used = 0;
    found = 1;
  }
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  if (!found) CTX_RETURN(lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0))));
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(7));
  arr = lean_array_push(arr, lean_box_uint32(status));
  arr = lean_array_push(arr, lean_box_uint32(id));
  arr = lean_array_push(arr, lean_box_uint32(pid));
  arr = lean_array_push(arr, lean_box_uint32(cin));
  arr = lean_array_push(arr, lean_box_uint32(cout));
  arr = lean_array_push(arr, lean_box_uint32(cerr));
  arr = lean_array_push(arr, lean_box_uint32(cleanup_kill));
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

/* **Signal a child process the loop owns.** `id` is the process's generation-bearing identity and `signal` the
   signal number; the loop's own thread reads the slot and calls `uv_process_kill`, so a carrier never touches a
   process handle and an exited or closing child is refused with `ESRCH` rather than signalled by a possibly
   reused pid. Returns 1 when the kill was queued, 0 when the loop refused the submission. */
LEAN_EXPORT lean_object *np_uv_ctx_process_kill_t(uint64_t handle, uint32_t id, uint32_t signal,
                                                  uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  if (!ctx->mutex_up) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || ctx->sub_n >= MAX_SUBMIT || (handle != 0 && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  memset(s, 0, sizeof(*s));
  s->kind = SUB_PROCESS_KILL;
  s->token = id;
  s->want = signal;
  s->ticket = ticket;
  s->epoch = ctx->epoch;
  s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

/* **The legacy per-context exports.** Each keeps the exact signature and meaning it had before the private
   ticketed path existed. Queue submissions are lifetime-admitted and remain callable from any thread; the
   direct-state take additionally requires the bound owner on a nonzero context, while the default take keeps
   its loop-thread-only precondition. Each resolves the slot to its checked identity first, then hands that
   identity to the ticketed core with ticket 0. Connect and resolve name no slot. */

LEAN_EXPORT lean_object *np_uv_ctx_connect(uint64_t handle, uint32_t addr, uint32_t port, uint32_t token,
                                           uint32_t timeout_ms) {
  return np_uv_ctx_connect_t(handle, addr, port, token, timeout_ms, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_connect6(uint64_t handle, lean_object *addr, uint32_t port, uint32_t token,
                                            uint32_t timeout_ms) {
  return np_uv_ctx_connect6_t(handle, addr, port, token, timeout_ms, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_resolve(uint64_t handle, lean_object *host, uint32_t token) {
  return np_uv_ctx_resolve_t(handle, host, token, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_take(uint64_t handle, uint32_t idx, uint64_t n) {
  int refused = 0;
  uint32_t full_id = legacy_conn_id_affine(handle, idx, &refused);
  if (refused) return ctx_owner_error();
  return np_uv_ctx_take_t(handle, full_id, n, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_read(uint64_t handle, uint32_t idx, uint64_t size) {
  return np_uv_ctx_read_t(handle, legacy_conn_id(handle, idx), size, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_write(uint64_t handle, uint32_t idx, lean_object *bytes) {
  return np_uv_ctx_write_t(handle, legacy_conn_id(handle, idx), bytes, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_writev(uint64_t handle, uint32_t idx, lean_object *chunks) {
  return np_uv_ctx_writev_t(handle, legacy_conn_id(handle, idx), chunks, 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_shutdown(uint64_t handle, uint32_t idx) {
  return np_uv_ctx_shutdown_t(handle, legacy_conn_id(handle, idx), 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_close(uint64_t handle, uint32_t idx) {
  return np_uv_ctx_close_t(handle, legacy_conn_id(handle, idx), 0);
}

LEAN_EXPORT lean_object *np_uv_ctx_stop(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box(0));
  /* The stop flag is published under the same lock a resolve submission checks it under, so once a stop is
     requested no further resolve can be queued for a loop that is about to be torn down. The wake is requested
     under that lock even though stopping is set: a parked loop is woken directly, and an unparked loop records
     a pending wake so it cannot park past the stop. */
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) {
    uv_mutex_lock(&ctx->sub_lock);
    if (ctx->loop != NULL) {
      stopping_set_locked(ctx, 1);
      if (ctx->raw_up) {
        uv_mutex_lock(&ctx->raw_lock);
        ctx->raw_closed = 1;
        uv_mutex_unlock(&ctx->raw_lock);
      }
      sub_wake_locked(ctx);   /* the loop checks stopping before any blocking poll */
    }
    uv_mutex_unlock(&ctx->sub_lock);
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box(0)));
}

/* The peer's address, for the request's RemoteAddr. Family 4 returns its four octets packed in the low 32 bits
 * (network order) so Lean builds the SocketAddress without parsing; family 6 returns the sixteen address bytes.
 * The port is read separately, and a refused lookup is family 0 and port 0, which Lean reports as unavailable.
 * An IPv4 client accepted on a dual-stack socket is AF_INET6 here with its v4-mapped address, not normalized.
 * These four getters read the slot's synchronized peer snapshot: they never touch the live `uv_tcp_t`, the
 * slot's `used` flag or a generation field. They are indexed by slot only, so they do not by themselves
 * validate a retained connection's full identity. */

/* The peer's address family from the cached snapshot: 4 or 6, or 0 when it is unavailable. */
LEAN_EXPORT lean_object *np_uv_ctx_peer_family(uint64_t handle, uint32_t idx) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  peer_snap_t snap;
  if (!peer_snapshot_copy(ctx, idx, &snap)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  if (snap.packed[0] == 4 || snap.packed[0] == 6)
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(snap.packed[0])));
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
}

LEAN_EXPORT lean_object *np_uv_ctx_peer_ipv4(uint64_t handle, uint32_t idx) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box(0));
  peer_snap_t snap;
  if (!peer_snapshot_copy(ctx, idx, &snap) || snap.packed[0] != 4)
    CTX_RETURN(lean_io_result_mk_ok(lean_box(0)));
  uint32_t ip = ((uint32_t)snap.packed[1] << 24) | ((uint32_t)snap.packed[2] << 16) |
                ((uint32_t)snap.packed[3] << 8) | (uint32_t)snap.packed[4];
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(ip)));
}

/* The peer's sixteen IPv6 address bytes, or the empty array when the peer is not AF_INET6. */
LEAN_EXPORT lean_object *np_uv_ctx_peer_ipv6(uint64_t handle, uint32_t idx) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  peer_snap_t snap;
  if (!peer_snapshot_copy(ctx, idx, &snap) || snap.packed[0] != 6)
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  lean_object *arr = lean_alloc_sarray(1, 16, 16);
  memcpy(lean_sarray_cptr(arr), snap.packed + 1, 16);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

LEAN_EXPORT lean_object *np_uv_ctx_peer_port(uint64_t handle, uint32_t idx) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box(0));
  peer_snap_t snap;
  if (!peer_snapshot_copy(ctx, idx, &snap)) CTX_RETURN(lean_io_result_mk_ok(lean_box(0)));
  if (snap.packed[0] == 4)
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(((uint32_t)snap.packed[5] << 8) | snap.packed[6])));
  if (snap.packed[0] == 6)
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(((uint32_t)snap.packed[17] << 8) | snap.packed[18])));
  CTX_RETURN(lean_io_result_mk_ok(lean_box(0)));
}

/* The peer's packed socket address for the connection whose full public identity is `full_id`, or the empty
 * array when the cached record does not name that identity. The lookup decodes only the requested identity and
 * copies the slot's record under its lock: it reads no live `uv_tcp_t`, slot `used` flag or generation field,
 * so a retained connection whose slot was reused cannot disclose the successor's address. */
LEAN_EXPORT lean_object *np_uv_ctx_peer_snapshot(uint64_t handle, uint32_t full_id) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  uint32_t idx = full_id & CONN_IDX_MASK;
  peer_snap_t snap;
  if (!peer_snapshot_copy(ctx, idx, &snap) || snap.full_id != full_id)
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  size_t n = snap.packed[0] == 4 ? 7 : (snap.packed[0] == 6 ? 19 : 0);
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (n != 0) memcpy(lean_sarray_cptr(arr), snap.packed, n);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

/* The encoded peer-credential record: `[0, uid, gid, pid]` with four big-endian bytes per field for a captured
 * identity, `[1]` when the build has no `SO_PEERCRED`, or `[2, reason, errno]` with one reason byte and four
 * big-endian errno bytes when a capture was refused. */
static lean_object *peer_cred_unsupported_bytes(void) {
  lean_object *arr = lean_alloc_sarray(1, 1, 1);
  lean_sarray_cptr(arr)[0] = 1;
  return arr;
}

#if defined(SO_PEERCRED)
static void peer_cred_put_be32(unsigned char *p, uint32_t v) {
  p[0] = (unsigned char)(v >> 24);
  p[1] = (unsigned char)(v >> 16);
  p[2] = (unsigned char)(v >> 8);
  p[3] = (unsigned char)(v & 0xFF);
}

static lean_object *peer_cred_unavailable_bytes(unsigned char reason, uint32_t err) {
  lean_object *arr = lean_alloc_sarray(1, 6, 6);
  unsigned char *p = lean_sarray_cptr(arr);
  p[0] = 2;
  p[1] = reason;
  peer_cred_put_be32(p + 2, err);
  return arr;
}

static lean_object *peer_cred_success_bytes(uint32_t uid, uint32_t gid, uint32_t pid) {
  lean_object *arr = lean_alloc_sarray(1, 13, 13);
  unsigned char *p = lean_sarray_cptr(arr);
  p[0] = 0;
  peer_cred_put_be32(p + 1, uid);
  peer_cred_put_be32(p + 5, gid);
  peer_cred_put_be32(p + 9, pid);
  return arr;
}
#endif

/* The connected socket's captured peer credentials for the connection whose full public identity is `full_id`.
 * The record is written once on the owning loop thread when the connection is established and copied here under
 * `sub_lock`, so a retained identity whose slot was reused cannot read the successor's credentials and no live
 * descriptor is touched. A connection with no captured record answers unavailable with reason 0, never
 * default credentials; a capture that was refused answers with its reason and errno. */
LEAN_EXPORT lean_object *np_uv_ctx_peer_credentials(uint64_t handle, uint32_t full_id) {
#if !defined(SO_PEERCRED)
  (void)handle;
  (void)full_id;
  return lean_io_result_mk_ok(peer_cred_unsupported_bytes());
#else
  CTX_ADMIT(handle) return lean_io_result_mk_ok(peer_cred_unavailable_bytes(0, 0));
  uint32_t idx = full_id & CONN_IDX_MASK;
  unix_cred_snap_t snap;
  lean_object *out;
  if (!unix_cred_snapshot_copy(ctx, idx, &snap) || snap.full_id != full_id)
    out = peer_cred_unavailable_bytes(0, 0);
  else if (snap.status == UNIX_CRED_UNSUPPORTED)
    out = peer_cred_unsupported_bytes();
  else if (snap.status == UNIX_CRED_OK)
    out = peer_cred_success_bytes(snap.uid, snap.gid, snap.pid);
  else
    out = peer_cred_unavailable_bytes((unsigned char)snap.reason, (uint32_t)snap.err);
  CTX_RETURN(lean_io_result_mk_ok(out));
#endif
}

LEAN_EXPORT lean_object *np_uv_err_name(uint32_t code) {
  return lean_io_result_mk_ok(lean_mk_string(uv_err_name(-(int)code)));
}

/* The resolution counters, for a control or a contract to read: `np_uv_resolve_started` is monotone and counts
   every `uv_getaddrinfo` invocation (immediate errors included), `np_uv_resolve_live` counts requests libuv
   still holds, and `np_uv_resolve_late` counts callbacks that ran after a cancellation was requested. */
LEAN_EXPORT lean_object *np_uv_ctx_resolve_started(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  uint64_t started, live, late;
  res_counts_read(ctx, &started, &live, &late);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)started)));
}

LEAN_EXPORT lean_object *np_uv_ctx_resolve_live(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  uint64_t started, live, late;
  res_counts_read(ctx, &started, &live, &late);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)live)));
}

/* **One context's per-poll status, for the runtime driver.** Packs the readings its separate exports return —
   the live resolution count in the low 32 bits, bit 32 for an outstanding ticketed raw registration, bit 33
   for an outstanding legacy raw registration, and bit 34 for an outstanding owner-lane read slot — under one
   context admission, so a driver pass takes one registry lock instead of three. The individual exports stay
   unchanged for their other callers. */
LEAN_EXPORT lean_object *np_uv_ctx_poll_status(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint64(0));
  /* Read the acquire-published mirrors without taking either lock: a stale nonzero only makes the driver take
     its normal work path, while a zero is published under the authoritative lock after the count became zero. */
  uint64_t live = __atomic_load_n(&ctx->res_live_mirror, __ATOMIC_ACQUIRE);
  uint64_t ticketed = __atomic_load_n(&ctx->raw_live_mirror, __ATOMIC_ACQUIRE) != 0 ? 1 : 0;
  uint64_t legacy = __atomic_load_n(&ctx->raw_legacy_mirror, __ATOMIC_ACQUIRE) != 0 ? 1 : 0;
  uint64_t owner_read = __atomic_load_n(&ctx->owner_read_live_mirror, __ATOMIC_ACQUIRE) != 0 ? 1 : 0;
  uint64_t packed = ((uint64_t)(uint32_t)live) | (ticketed << 32) | (legacy << 33) | (owner_read << 34);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint64(packed)));
}

LEAN_EXPORT lean_object *np_uv_ctx_resolve_late(uint64_t handle) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  uint64_t started, live, late;
  res_counts_read(ctx, &started, &live, &late);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)late)));
}

/* **The legacy single-loop exports.** Each one drives the default context with exactly the signature and
   meaning it had before contexts existed, so `Runtime.Io` and every existing contract keep the same binding.
   A caller that wants a context of its own uses the `np_uv_ctx_*` export beside it. */

LEAN_EXPORT lean_object *np_raw_register(uint32_t idx, uint32_t op, lean_object *k) {
  return np_ctx_raw_register(0, idx, op, k);
}
LEAN_EXPORT lean_object *np_raw_count(void) { return np_ctx_raw_count(0); }
LEAN_EXPORT lean_object *np_raw_take(uint32_t idx, uint32_t op) {
  return np_ctx_raw_take(0, idx, op);
}
LEAN_EXPORT lean_object *np_raw_live(void) { return np_ctx_raw_live(0); }

LEAN_EXPORT lean_object *np_raw_register_t(uint32_t conn, uint32_t op, uint64_t ticket, lean_object *k) {
  return np_ctx_raw_register_t(0, conn, op, ticket, k);
}
LEAN_EXPORT lean_object *np_raw_take_t(uint32_t conn, uint32_t op, uint64_t ticket) {
  return np_ctx_raw_take_t(0, conn, op, ticket);
}
LEAN_EXPORT lean_object *np_raw_count_t(void) { return np_ctx_raw_count_t(0); }
LEAN_EXPORT lean_object *np_raw_live_t(void) { return np_ctx_raw_live_t(0); }

LEAN_EXPORT lean_object *np_uv_connect(uint32_t addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  return np_uv_ctx_connect(0, addr, port, token, timeout_ms);
}
LEAN_EXPORT lean_object *np_uv_connect_t(uint32_t addr, uint32_t port, uint32_t token, uint32_t timeout_ms,
                                         uint64_t ticket) {
  return np_uv_ctx_connect_t(0, addr, port, token, timeout_ms, ticket);
}
LEAN_EXPORT lean_object *np_uv_connect6(lean_object *addr, uint32_t port, uint32_t token, uint32_t timeout_ms) {
  return np_uv_ctx_connect6(0, addr, port, token, timeout_ms);
}
LEAN_EXPORT lean_object *np_uv_connect6_t(lean_object *addr, uint32_t port, uint32_t token,
                                          uint32_t timeout_ms, uint64_t ticket) {
  return np_uv_ctx_connect6_t(0, addr, port, token, timeout_ms, ticket);
}
LEAN_EXPORT lean_object *np_uv_resolve(lean_object *host, uint32_t token) {
  return np_uv_ctx_resolve(0, host, token);
}
LEAN_EXPORT lean_object *np_uv_resolve_t(lean_object *host, uint32_t token, uint64_t ticket) {
  return np_uv_ctx_resolve_t(0, host, token, ticket);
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
LEAN_EXPORT lean_object *np_uv_take(uint32_t idx, uint32_t n) {
  return np_uv_ctx_take(0, idx, (uint64_t)n);
}
LEAN_EXPORT lean_object *np_uv_read(uint32_t idx, uint64_t size) {
  return np_uv_ctx_read(0, idx, size);
}
LEAN_EXPORT lean_object *np_uv_read_t(uint32_t idx, uint64_t size, uint64_t ticket) {
  return np_uv_ctx_read_t(0, idx, size, ticket);
}
LEAN_EXPORT lean_object *np_uv_write(uint32_t idx, lean_object *bytes) {
  return np_uv_ctx_write(0, idx, bytes);
}
LEAN_EXPORT lean_object *np_uv_write_t(uint32_t idx, lean_object *bytes, uint64_t ticket) {
  return np_uv_ctx_write_t(0, idx, bytes, ticket);
}
LEAN_EXPORT lean_object *np_uv_writev(uint32_t idx, lean_object *chunks) {
  return np_uv_ctx_writev(0, idx, chunks);
}
LEAN_EXPORT lean_object *np_uv_writev_t(uint32_t idx, lean_object *chunks, uint64_t ticket) {
  return np_uv_ctx_writev_t(0, idx, chunks, ticket);
}
LEAN_EXPORT lean_object *np_uv_shutdown(uint32_t idx) { return np_uv_ctx_shutdown(0, idx); }
LEAN_EXPORT lean_object *np_uv_shutdown_t(uint32_t idx, uint64_t ticket) {
  return np_uv_ctx_shutdown_t(0, idx, ticket);
}
LEAN_EXPORT lean_object *np_uv_close(uint32_t idx) { return np_uv_ctx_close(0, idx); }
LEAN_EXPORT lean_object *np_uv_close_t(uint32_t idx, uint64_t ticket) {
  return np_uv_ctx_close_t(0, idx, ticket);
}
LEAN_EXPORT lean_object *np_uv_stop(void) { return np_uv_ctx_stop(0); }
LEAN_EXPORT lean_object *np_uv_peer_family(uint32_t idx) { return np_uv_ctx_peer_family(0, idx); }
LEAN_EXPORT lean_object *np_uv_peer_ipv4(uint32_t idx) { return np_uv_ctx_peer_ipv4(0, idx); }
LEAN_EXPORT lean_object *np_uv_peer_ipv6(uint32_t idx) { return np_uv_ctx_peer_ipv6(0, idx); }
LEAN_EXPORT lean_object *np_uv_peer_port(uint32_t idx) { return np_uv_ctx_peer_port(0, idx); }
LEAN_EXPORT lean_object *np_uv_resolve_started(void) { return np_uv_ctx_resolve_started(0); }
LEAN_EXPORT lean_object *np_uv_resolve_live(void) { return np_uv_ctx_resolve_live(0); }
LEAN_EXPORT lean_object *np_uv_resolve_late(void) { return np_uv_ctx_resolve_late(0); }

/* **A context of its own.** `np_uv_ctx_new` returns an opaque identity (never 0, which names the default
   context) and `np_uv_ctx_free` releases exactly that context: its handles, requests, event buffer, raw
   registrations and locks. `np_uv_ctx_free_counted` runs the same release and returns its result with the
   context's final resolution counts, read after the teardown's close callbacks and before its storage is
   released; the status-only export keeps the ABI its existing bindings use. A nonzero context is bound to one
   immutable owner thread by the private Lean
   binding's native `np_uv_ctx_bind_owner`; no loop-affine call claims it, and only that owner may drive it or
   release it. The static default context keeps its old multi-thread `DriverLease` behavior. Teardown runs the
   context's own close
   callbacks before `uv_loop_close`, and refuses (0) rather than discarding a loop that close still owns, so a
   partial teardown can be retried. */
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
  uint64_t id = ctx_id_assign(ctx);
  if (id != 0) return lean_io_result_mk_ok(lean_box_uint64(id));
  if (ctx->mutex_up) uv_mutex_destroy(&ctx->sub_lock);
  if (ctx->raw_up) uv_mutex_destroy(&ctx->raw_lock);
  if (ctx->res_lock_up) uv_mutex_destroy(&ctx->res_lock);
  if (ctx->resint_up) uv_mutex_destroy(&ctx->resint_lock);
  free(ctx);
  return lean_io_result_mk_ok(lean_box_uint64(0));
}

/* Bind a nonzero context's immutable owner to the calling thread, publishing its owner record exactly once.
   The registry lock is the linearization point with `np_uv_ctx_free`: a bind that wins makes every off-owner
   free and loop-affine call refuse; a free that wins while the context is unbound removes it, so a later bind
   fails and publishes no Lean ownership. The record is fully built before a release store makes it reachable,
   and a reader acquire-loads it, so a reader never observes a half-published owner. An already-published owner
   is answered from the record without allocating: the same thread rebinds successfully, another thread is
   refused. Handle 0 is never bound and reports 0. */
LEAN_EXPORT lean_object *np_uv_ctx_bind_owner(uint64_t handle) {
  if (handle == 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  if (!g_ctx_lock_up) return lean_io_result_mk_ok(lean_box_uint32(0));
  uv_thread_t self = uv_thread_self();

  /* An entry that is gone or sealed, or that already publishes an owner, is answered here: the record is
     immutable and only a free retires it, so the answer needs neither an allocation nor a second publication. */
  uv_mutex_lock(&g_ctx_lock);
  ctx_entry *e = ctx_entry_find(handle);
  if (e == NULL || __atomic_load_n(&e->sealed, __ATOMIC_ACQUIRE)) {
    uv_mutex_unlock(&g_ctx_lock);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  ctx_owner *cur = __atomic_load_n(&e->owner, __ATOMIC_ACQUIRE);
  if (cur != NULL) {
    int same = uv_thread_equal(&cur->tid, &self) != 0;
    if (same) ctx_tls_put(handle, e);
    uv_mutex_unlock(&g_ctx_lock);
    return lean_io_result_mk_ok(lean_box_uint32((uint32_t)same));
  }
  uv_mutex_unlock(&g_ctx_lock);

  /* The entry published no owner when observed above. Build the record outside the lock, then repeat the
     lookup under it: a concurrent bind either published first, in which case this call answers from that
     record, or it loses and frees its own; a concurrent free either removed or sealed the entry, which refuses
     this call. Only the critical section that still finds no owner stores a record, so a context publishes
     exactly once. */
  ctx_owner *record = (ctx_owner *)malloc(sizeof(*record));
  if (record == NULL) return lean_io_result_mk_ok(lean_box_uint32(0));
  int ok = 0;
  int published = 0;
  uv_mutex_lock(&g_ctx_lock);
  e = ctx_entry_find(handle);
  if (e != NULL && !__atomic_load_n(&e->sealed, __ATOMIC_ACQUIRE)) {
    cur = __atomic_load_n(&e->owner, __ATOMIC_ACQUIRE);
    if (cur == NULL) {
      record->tid = self;
      record->reg = e;
      /* The record's own context reference, counted before the release store: while the record is published
         the storage it names cannot be released. */
      record->uses = 1;
      __atomic_fetch_add(&e->uses, 1, __ATOMIC_SEQ_CST);
      __atomic_store_n(&e->owner, record, __ATOMIC_RELEASE);
      published = 1;
      ok = 1;
    } else if (uv_thread_equal(&cur->tid, &self)) {
      ok = 1;
    }
  }
  uv_mutex_unlock(&g_ctx_lock);
  if (!published) free(record);
  if (ok) ctx_tls_put(handle, e);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

/* The counted release payload: three little-endian 64-bit words — the release result, then the context's final
   resolution `started` and `late` counts. The words are written byte by byte, so the Lean side reads one layout
   on any host. */
static void put_u64le(unsigned char *p, uint64_t v) {
  for (int i = 0; i < 8; i++) p[i] = (unsigned char)(v >> (8 * i));
}

static lean_object *ctx_free_counted_result(uint32_t result, uint64_t started, uint64_t late) {
  lean_object *payload = lean_alloc_sarray(1, 24, 24);
  unsigned char *p = lean_sarray_cptr(payload);
  put_u64le(p, (uint64_t)result);
  put_u64le(p + 8, started);
  put_u64le(p + 16, late);
  return payload;
}

/* Release one context and report its result and, on a complete teardown, the context's final resolution counts.
   The counts are read after every close callback the teardown ran and before the context's locks and storage are
   released, so a callback that only ran while the loop was being closed is included. A refusal or a partial
   teardown retires nothing, so its counts are zero. */
static uint32_t ctx_free_impl(uint64_t handle, uint64_t *final_started, uint64_t *final_late) {
  *final_started = 0;
  *final_late = 0;
  /* Handle 0 names the static default context, which is never released. */
  if (handle == 0) return 0;
  uv_once(&g_ctx_lock_once, init_ctx_registry);
  if (!g_ctx_lock_up || !g_ctx_cond_up) return 0;

  /* Check the owner and seal in one critical section. A bound context may only be freed by its owner, and that
     refusal happens before the seal, the stop/wake, the use drain or any other mutation, so the owner can still
     retry. The owner is read from the published record, which is immutable while published; a truly unbound
     context may be freed by any thread, and the same critical section then decides whether that free or a
     racing bind wins. A concurrent free finds the entry sealed and reports 0 without touching the storage. */
  uv_thread_t self = uv_thread_self();
  uv_mutex_lock(&g_ctx_lock);
  ctx_entry *e = ctx_entry_find(handle);
  if (e == NULL || __atomic_load_n(&e->sealed, __ATOMIC_ACQUIRE)) {
    uv_mutex_unlock(&g_ctx_lock);
    return 0;
  }
  ctx_owner *owner = __atomic_load_n(&e->owner, __ATOMIC_ACQUIRE);
  if (owner != NULL && !uv_thread_equal(&owner->tid, &self)) {
    uv_mutex_unlock(&g_ctx_lock);
    return 0;
  }
  __atomic_store_n(&e->sealed, 1, __ATOMIC_SEQ_CST);
  /* Drain the calls admitted before the seal. The condition releases the registry lock while it waits, so a
     finishing caller can drop its reference; no storage is released here yet. The published record's own
     reference is not an admitted call and does not hold the drain open, so a partial teardown below can still
     be retried with the record in place. */
  while (!ctx_uses_retired(e)) uv_cond_wait(&g_ctx_cond, &g_ctx_lock);
  /* No new use can be admitted after the seal and no new release can begin once the uses are retired, so only
     releases already in flight remain. They lower the gate as their last touch of the entry; release the
     registry lock while waiting so an in-flight release that is taking it to broadcast can finish. */
  loop_ctx *ctx = e->ctx;
  uv_mutex_unlock(&g_ctx_lock);
  while (__atomic_load_n(&e->release_gate, __ATOMIC_ACQUIRE) != 0) sched_yield();

  if (ctx->loop != NULL) {
    /* With no admitted call running, this thread is the loop's only driver. Retire the loop; every asynchronous
       operation referenced it and its callback runs before the loop can close. */
    ensure_ctx_locks(ctx);
    if (ctx->mutex_up) {
      uv_mutex_lock(&ctx->sub_lock);
      stopping_set_locked(ctx, 1);
      if (ctx->raw_up) {
        uv_mutex_lock(&ctx->raw_lock);
        ctx->raw_closed = 1;
        uv_mutex_unlock(&ctx->raw_lock);
      }
      sub_wake_locked(ctx);
      uv_mutex_unlock(&ctx->sub_lock);
    }
    close_all(ctx);
    int active = 1;
    for (int i = 0; i < 64 && active != 0; i++) active = uv_run(ctx->loop, UV_RUN_NOWAIT);
    if (active != 0 || !destroy_loop(ctx)) {
      /* A partial teardown keeps the loop, the stop request and the storage reachable so the owner can retry.
         The seal is withdrawn because this attempt released nothing. */
      uv_mutex_lock(&g_ctx_lock);
      __atomic_store_n(&e->sealed, 0, __ATOMIC_SEQ_CST);
      uv_mutex_unlock(&g_ctx_lock);
      return 0;
    }
  } else {
    raw_drain(ctx);
    direct_drain(ctx);
    drain_submissions(ctx);
  }

  /* A successful loop close has run every close callback. Under the owner discipline this free is the only
     driver, so a surviving callback reference cannot be produced by the paired acquire/release sites; if one is
     observed anyway it is a permanent fail-closed retention, not a retryable teardown. The loop is already gone,
     nothing can retire the missing reference, and unsealing would admit new users into storage that must not be
     reused. Keep the entry sealed and report 0; a later free likewise refuses without freeing storage. */
  uv_mutex_lock(&g_ctx_lock);
  if (!ctx_uses_retired(e) || e->callbacks != 0) {
    uv_mutex_unlock(&g_ctx_lock);
    return 0;
  }
  owner = __atomic_load_n(&e->owner, __ATOMIC_ACQUIRE);
  ctx_entry *removed = ctx_entry_remove(handle, ctx);
  if (removed != NULL && owner != NULL) {
    /* Retire the record: the entry leaves the registry in this same critical section, so no reader can reach
       the record after this, and the context reference it carried is released with it. */
    owner->uses = 0;
    __atomic_fetch_sub(&owner->reg->uses, 1, __ATOMIC_SEQ_CST);
  }
  uv_mutex_unlock(&g_ctx_lock);
  if (removed == NULL) return 0;
  /* Complete teardown: drop this thread's cache entries for the retiring entry before its storage is freed. A
     partial teardown returns above and keeps both the entry and the cache entry. */
  ctx_tls_remove(removed);

  /* Every close callback the teardown owned has run, and the owner discipline admits no new resolver call, so
     the counts read now are the context's final ones. Read them before the lock that guards them is destroyed. */
  uint64_t res_live_final;
  res_counts_read(ctx, final_started, &res_live_final, final_late);
  (void)res_live_final;
  free(ctx->ev);
  ctx->ev = NULL; ctx->ev_n = 0; ctx->ev_cap = 0;
  if (ctx->mutex_up) uv_mutex_destroy(&ctx->sub_lock);
  if (ctx->raw_up) uv_mutex_destroy(&ctx->raw_lock);
  if (ctx->res_lock_up) uv_mutex_destroy(&ctx->res_lock);
  if (ctx->resint_up) uv_mutex_destroy(&ctx->resint_lock);
  owner_read_entry_t *owner_reads = __atomic_load_n(&ctx->owner_reads, __ATOMIC_ACQUIRE);
  __atomic_store_n(&ctx->owner_reads, NULL, __ATOMIC_RELEASE);
  free(owner_reads);
  free(ctx);
  free(owner);
  free(removed);
  return 1;
}

/* The status-only release keeps the ABI its existing bindings use; a caller that also needs the final counters
   uses the counted form, whose payload `npUvCtxFreeNative` decodes. */
LEAN_EXPORT lean_object *np_uv_ctx_free(uint64_t handle) {
  uint64_t started, late;
  uint32_t result = ctx_free_impl(handle, &started, &late);
  (void)started;
  (void)late;
  return lean_io_result_mk_ok(lean_box_uint32(result));
}

LEAN_EXPORT lean_object *np_uv_ctx_free_counted(uint64_t handle) {
  uint64_t started, late;
  uint32_t result = ctx_free_impl(handle, &started, &late);
  return lean_io_result_mk_ok(ctx_free_counted_result(result, started, late));
}

/* **Per-thread CPU affinity.** `sched_setaffinity(0, ...)` and `sched_getaffinity(0, ...)` act on the calling
   thread, so the verb and the start hook both reach the mask of the thread that calls the shim. The set export
   takes CPU indices and reports 0 applied, 1 when the platform has no affinity syscall, or 1000 + errno when a
   syscall fails; an empty set is not special-cased, so it reaches the syscall and fails with EINVAL. The get
   export reports the applied set as ascending CPU indices, or the empty array when the platform cannot report it
   (a live mask is never empty, so the empty array is the unavailable marker Lean decodes into its typed refusal).
   Everything below is guarded; the unsupported branch keeps the same ABI and reports status 1 / empty. */
#if defined(__linux__)
#include <sched.h>

LEAN_EXPORT lean_object *np_uv_affinity_set(lean_object *cpus) {
  cpu_set_t set;
  CPU_ZERO(&set);
  size_t n = lean_array_size(cpus);
  for (size_t i = 0; i < n; i++) {
    uint32_t cpu = lean_unbox_uint32(lean_array_get_core(cpus, i));
    if (cpu >= (uint32_t)CPU_SETSIZE)
      return lean_io_result_mk_ok(lean_box_uint32(1000u + (uint32_t)EINVAL));
    CPU_SET(cpu, &set);
  }
  if (sched_setaffinity(0, sizeof(set), &set) != 0)
    return lean_io_result_mk_ok(lean_box_uint32(1000u + (uint32_t)errno));
  return lean_io_result_mk_ok(lean_box_uint32(0));
}

LEAN_EXPORT lean_object *np_uv_affinity_get(void) {
  cpu_set_t set;
  CPU_ZERO(&set);
  if (sched_getaffinity(0, sizeof(set), &set) != 0)
    return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
  lean_object *arr = lean_mk_empty_array_with_capacity(lean_box(0));
  for (int i = 0; i < CPU_SETSIZE; i++) {
    if (CPU_ISSET(i, &set))
      arr = lean_array_push(arr, lean_box_uint32((uint32_t)i));
  }
  return lean_io_result_mk_ok(arr);
}
#else
LEAN_EXPORT lean_object *np_uv_affinity_set(lean_object *cpus) {
  (void)cpus;
  return lean_io_result_mk_ok(lean_box_uint32(1));
}

LEAN_EXPORT lean_object *np_uv_affinity_get(void) {
  return lean_io_result_mk_ok(lean_mk_empty_array_with_capacity(lean_box(0)));
}
#endif

/* ====================================================================================================
 * UDP datagram family (`np_uv_udp_*`)
 *
 * Only the new UDP family lives in this appended section (plus its two hooks in `apply_submit` and
 * `close_all` and its `udps` table field in `loop_ctx`). Event kinds 23..28 and submission kinds 19..21 and
 * 22 are disjoint from every existing kind in this file (shifted +1 against the item tree: the signal
 * family, merged first, holds event kind 22 and submission kind 18). A UDP handle is a POSIX nonblocking datagram socket owned
 * by the loop thread and watched with a `uv_poll_t`: sends copy the payload into a request the shim owns
 * (the `np_uv_write` discipline), and each submitted receive arms exactly one datagram with a buffer sized to
 * the caller's `maxSize`, stops on delivery and reports the sender's actual datagram size and the truncation
 * flag. The receive syscall passes `MSG_TRUNC` on Linux, where `recvmsg` returns the real datagram length even
 * when the buffer is shorter (`UV_UDP_PARTIAL`-class honesty); on a platform without `MSG_TRUNC` the fallback
 * arms a cap-sized buffer and computes the sender's actual size and truncation honestly from the full receive,
 * clamping only the delivered payload to the caller's `maxSize`. No libuv `uv_udp_t` callback is used because
 * libuv reports only the truncated length, not the sender's size.
 * ==================================================================================================== */

struct udp_send {
  udp_send_t *next;
  char *p;
  size_t n;
  struct sockaddr_storage addr;
  socklen_t alen;
  uint64_t ticket;
};

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

static void on_udp_poll(uv_poll_t *h, int status, int events);
static void on_udp_close(uv_handle_t *h);

static void udp_update_poll(udp_t *u) {
  int events = 0;
  if (u->recv_armed) events |= UV_READABLE;
  if (u->send_head != NULL) events |= UV_WRITABLE;
  if (events == 0) {
    if (u->poll_active) { uv_poll_stop(&u->poll); u->poll_active = 0; }
  } else {
    int status = uv_poll_start(&u->poll, events, on_udp_poll);
    if (status == 0) {
      u->poll_active = 1;
    } else if (u->recv_armed) {
      /* A failed poll start must not leave the armed receive parked forever: settle it with the native
         poll-start failure through the same error-event path the submit arms use. */
      uint64_t ticket = u->recv_ticket;
      u->recv_armed = 0;
      u->recv_ticket = 0;
      u->recv_want = 0;
      free(u->recv_buf);
      u->recv_buf = NULL;
      u->recv_buf_len = 0;
      push_ev(u->owner, EV_UDP_RECV, (uint64_t)u->id, (uint64_t)(int64_t)status, ticket);
    }
  }
}

/* Deliver one queued send when the socket accepts it. A short datagram send is reported as an I/O failure:
   a UDP send either carries the whole datagram or reports an error. */
static void udp_do_sends(udp_t *u) {
  loop_ctx *ctx = u->owner;
  while (u->send_head != NULL) {
    udp_send_t *req = u->send_head;
    const char *base = req->p != NULL ? req->p : "";
    ssize_t r;
    do {
      r = sendto(u->fd, base, req->n, MSG_DONTWAIT | MSG_NOSIGNAL, (const struct sockaddr *)&req->addr,
                 req->alen);
    } while (r < 0 && errno == EINTR);
    if (r < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK) break;
      int status = uv_translate_sys_error(errno);
      u->send_head = req->next;
      if (u->send_head == NULL) u->send_tail = NULL;
      free(req->p);
      push_ev(ctx, EV_UDP_SEND, (uint64_t)u->id, (uint64_t)(int64_t)status, req->ticket);
      free(req);
      continue;
    }
    u->send_head = req->next;
    if (u->send_head == NULL) u->send_tail = NULL;
    int status = ((size_t)r == req->n) ? 0 : (int)UV_EIO;
    free(req->p);
    push_ev(ctx, EV_UDP_SEND, (uint64_t)u->id, (uint64_t)(int64_t)status, req->ticket);
    free(req);
  }
}

/* Read one datagram into the armed receive's buffer, sized to the caller's `maxSize`. With Linux `MSG_TRUNC`
   the return value is the sender's actual datagram length even when only `want` bytes were copied, and
   `truncated` is true whenever the datagram exceeded `want`; a zero-length datagram is a legitimate delivery.
   Without `MSG_TRUNC` the fallback arms a cap-sized buffer, so `n` is the sender's actual length and the same
   `actual`/`truncated` facts are computed honestly from the full receive. */
static void udp_do_recv(udp_t *u) {
  loop_ctx *ctx = u->owner;
  size_t want = u->recv_want;
  struct iovec iov;
  iov.iov_base = u->recv_buf;
#ifdef MSG_TRUNC
  iov.iov_len = want;
#else
  /* The buffer is cap-sized above the largest UDP payload, so the full datagram is received and `n` is the
     sender's actual length; the payload copy below is clamped to `want`. */
  iov.iov_len = u->recv_buf_len;
#endif
  struct msghdr msg;
  memset(&msg, 0, sizeof msg);
  struct sockaddr_storage ss;
  memset(&ss, 0, sizeof ss);
  msg.msg_name = &ss;
  msg.msg_namelen = sizeof ss;
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  ssize_t n;
  int rflags = 0;
#ifdef MSG_TRUNC
  rflags |= MSG_TRUNC;
#endif
  do {
    n = recvmsg(u->fd, &msg, rflags | MSG_DONTWAIT);
  } while (n < 0 && errno == EINTR);
  if (n < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return; /* spurious readiness: stay armed */
    int status = uv_translate_sys_error(errno);
    uint64_t ticket = u->recv_ticket;
    free(u->recv_buf);
    u->recv_buf = NULL;
    u->recv_buf_len = 0;
    u->recv_want = 0;
    u->recv_armed = 0;
    u->recv_ticket = 0;
    push_ev(ctx, EV_UDP_RECV, (uint64_t)u->id, (uint64_t)(int64_t)status, ticket);
    return;
  }
  size_t copied = (size_t)n;
  if (copied > want) copied = want;
#ifdef MSG_TRUNC
  uint64_t actual = (uint64_t)n;
  int truncated = (n > (ssize_t)want) ? 1 : 0;
#else
  /* The buffer is cap-sized, so `n` is the sender's actual datagram length; `copied` stays clamped to the
     caller's `maxSize` above and feeds `rec_len`. */
  uint64_t actual = (uint64_t)n;
  int truncated = (n > (ssize_t)want) ? 1 : 0;
#endif
  uint64_t ticket = u->recv_ticket;
  unsigned char src[19];
  memset(src, 0, sizeof src);
  size_t srclen = 0;
  if (msg.msg_namelen > 0)
    srclen = pack_sockaddr_bytes((const struct sockaddr *)&ss, src);
  if (u->rec_valid) {
    free(u->rec_payload);
    u->rec_payload = NULL;
    u->rec_valid = 0;
    u->rec_len = 0;
  }
  u->rec_payload = u->recv_buf;
  u->rec_len = copied;
  u->recv_buf = NULL;
  u->recv_buf_len = 0;
  u->recv_want = 0;
  u->rec_valid = 1;
  u->rec_valid_ticket = ticket;
  u->rec_datagram_size = actual;
  u->rec_truncated = truncated;
  memcpy(u->rec_src, src, sizeof src);
  u->rec_src_len = srclen;
  u->recv_armed = 0;
  u->recv_ticket = 0;
  push_ev(ctx, EV_UDP_RECV, (uint64_t)u->id, 0, ticket);
}

static void on_udp_poll(uv_poll_t *h, int status, int events) {
  udp_t *u = (udp_t *)h->data;
  if (u == NULL || !u->used) return;
  loop_ctx *ctx = u->owner;
  if (status < 0) {
    if (u->recv_armed) {
      uint64_t ticket = u->recv_ticket;
      free(u->recv_buf);
      u->recv_buf = NULL;
      u->recv_buf_len = 0;
      u->recv_want = 0;
      u->recv_armed = 0;
      u->recv_ticket = 0;
      push_ev(ctx, EV_UDP_RECV, (uint64_t)u->id, (uint64_t)(int64_t)status, ticket);
    }
    while (u->send_head != NULL) {
      udp_send_t *req = u->send_head;
      u->send_head = req->next;
      if (u->send_head == NULL) u->send_tail = NULL;
      free(req->p);
      push_ev(ctx, EV_UDP_SEND, (uint64_t)u->id, (uint64_t)(int64_t)status, req->ticket);
      free(req);
    }
    if (u->used && !u->closing) udp_update_poll(u);
    return;
  }
  if ((events & UV_READABLE) && u->recv_armed) udp_do_recv(u);
  if ((events & UV_WRITABLE) && u->send_head != NULL) udp_do_sends(u);
  if (u->used && !u->closing) udp_update_poll(u);
}

static udp_t *udp_slot_alloc(loop_ctx *ctx) {
  for (int i = 0; i < MAX_UDP; i++) {
    udp_t *u = &ctx->udps[i];
    if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
    int free_slot = !u->used;
    if (free_slot) {
      uint32_t gen = next_generation();
      uint32_t id = (gen << 12) | (uint32_t)i;
      memset(u, 0, sizeof(*u));
      u->used = 1;
      u->id = id;
      u->fd = -1;
      u->owner = ctx;
      u->poll.data = u;
    }
    if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
    if (free_slot) return u;
  }
  return NULL;
}

static void udp_slot_release_uninitialized(loop_ctx *ctx, udp_t *u) {
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  u->used = 0;
  u->id = 0;
  u->owner = NULL;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
}

static void on_udp_close(uv_handle_t *h) {
  uv_poll_t *p = (uv_poll_t *)h;
  udp_t *u = (udp_t *)p->data;
  loop_ctx *ctx = u->owner;
  uint32_t id = u->id;
  uint64_t ticket = u->close_ticket;
  free(u->recv_buf);
  u->recv_buf = NULL;
  u->recv_buf_len = 0;
  if (u->rec_valid) {
    free(u->rec_payload);
    u->rec_payload = NULL;
    u->rec_valid = 0;
    u->rec_len = 0;
  }
  while (u->send_head != NULL) {
    udp_send_t *req = u->send_head;
    u->send_head = req->next;
    free(req->p);
    free(req);
  }
  u->send_tail = NULL;
  if (u->fd >= 0) {
    close(u->fd);
    u->fd = -1;
  }
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  u->used = 0;
  u->closing = 0;
  u->id = 0;
  u->owner = NULL;
  u->close_ticket = 0;
  u->bound_len = 0;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  push_ev(ctx, EV_UDP_CLOSE, (uint64_t)id, 0, ticket);
  ctx_cb_release(ctx);
}

static void udp_start_close(loop_ctx *ctx, udp_t *u, uint64_t ticket) {
  if (u->closing) {
    push_ev(ctx, EV_UDP_CLOSE, (uint64_t)u->id, 0, ticket);
    return;
  }
  u->closing = 1;
  u->close_ticket = ticket;
  if (u->recv_armed) {
    uint64_t rt = u->recv_ticket;
    u->recv_armed = 0;
    u->recv_ticket = 0;
    u->recv_want = 0;
    free(u->recv_buf);
    u->recv_buf = NULL;
    u->recv_buf_len = 0;
    push_ev(ctx, EV_UDP_RECV_NONE, (uint64_t)u->id, 0, rt);
  }
  if (u->rec_valid) {
    free(u->rec_payload);
    u->rec_payload = NULL;
    u->rec_valid = 0;
    u->rec_len = 0;
  }
  while (u->send_head != NULL) {
    udp_send_t *req = u->send_head;
    u->send_head = req->next;
    free(req->p);
    push_ev(ctx, EV_UDP_SEND, (uint64_t)u->id, (uint64_t)(int64_t)UV_ECANCELED, req->ticket);
    free(req);
  }
  u->send_tail = NULL;
  if (u->poll_active) {
    uv_poll_stop(&u->poll);
    u->poll_active = 0;
  }
  if (u->fd >= 0) {
    close(u->fd);
    u->fd = -1;
  }
  uv_close((uv_handle_t *)&u->poll, on_udp_close);
}

static void close_udp_all(loop_ctx *ctx) {
  for (int i = 0; i < MAX_UDP; i++) {
    udp_t *u = &ctx->udps[i];
    if (u->used && !uv_is_closing((uv_handle_t *)&u->poll))
      udp_start_close(ctx, u, 0);
  }
}

static void udp_apply_bind(loop_ctx *ctx, submit_t *s) {
  int family = s->family;
  if ((family != 4 && family != 6) || s->ticket == 0) {
    push_ev(ctx, EV_UDP_BIND_FAIL, s->token, (uint64_t)(int64_t)UV_EINVAL, s->ticket);
    return;
  }
  int fd = socket(family == 6 ? AF_INET6 : AF_INET, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) {
    push_ev(ctx, EV_UDP_BIND_FAIL, s->token, (uint64_t)(int64_t)uv_translate_sys_error(errno), s->ticket);
    return;
  }
  int br;
  if (family == 6) {
    struct sockaddr_in6 a;
    memset(&a, 0, sizeof a);
    a.sin6_family = AF_INET6;
    a.sin6_port = htons((uint16_t)s->want);
    memcpy(&a.sin6_addr, s->a6, 16);
    int one = 1;
    (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof one);
    br = bind(fd, (const struct sockaddr *)&a, sizeof a);
  } else {
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)s->want);
    memcpy(&a.sin_addr, s->a6, 4);
    br = bind(fd, (const struct sockaddr *)&a, sizeof a);
  }
  if (br != 0) {
    int status = uv_translate_sys_error(errno);
    close(fd);
    push_ev(ctx, EV_UDP_BIND_FAIL, s->token, (uint64_t)(int64_t)status, s->ticket);
    return;
  }
  struct sockaddr_storage bound;
  memset(&bound, 0, sizeof bound);
  socklen_t blen = sizeof bound;
  unsigned char packed[19];
  memset(packed, 0, sizeof packed);
  size_t pn = 0;
  if (getsockname(fd, (struct sockaddr *)&bound, &blen) == 0)
    pn = pack_sockaddr_bytes((const struct sockaddr *)&bound, packed);
  udp_t *u = udp_slot_alloc(ctx);
  if (u == NULL) {
    close(fd);
    push_ev(ctx, EV_UDP_BIND_FAIL, s->token, (uint64_t)(int64_t)UV_ENOMEM, s->ticket);
    return;
  }
  int init = uv_poll_init(ctx->loop, &u->poll, fd);
  if (init != 0) {
    close(fd);
    udp_slot_release_uninitialized(ctx, u);
    push_ev(ctx, EV_UDP_BIND_FAIL, s->token, (uint64_t)(int64_t)init, s->ticket);
    return;
  }
  u->poll.data = u;
  u->fd = fd;
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  memcpy(u->bound, packed, pn);
  u->bound_len = pn;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  ctx_cb_acquire(ctx);
  push_ev(ctx, EV_UDP_BIND, (uint64_t)u->id, s->token, s->ticket);
}

static void udp_apply_send(loop_ctx *ctx, submit_t *s) {
  uint32_t idx = s->conn;
  udp_t *u = idx < MAX_UDP ? &ctx->udps[idx] : NULL;
  int live = u != NULL && u->used && u->id == s->id && !u->closing && u->fd >= 0;
  if (!live || (s->family != 4 && s->family != 6)) {
    int status = live ? (int)UV_EINVAL : (int)UV_ECANCELED;
    free(s->p);
    push_ev(ctx, EV_UDP_SEND, (uint64_t)s->id, (uint64_t)(int64_t)status, s->ticket);
    return;
  }
  udp_send_t *req = (udp_send_t *)malloc(sizeof(*req));
  if (req == NULL) {
    free(s->p);
    push_ev(ctx, EV_UDP_SEND, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket);
    return;
  }
  memset(req, 0, sizeof(*req));
  req->p = s->p;
  req->n = s->n;
  req->ticket = s->ticket;
  if (s->family == 6) {
    struct sockaddr_in6 *a = (struct sockaddr_in6 *)&req->addr;
    a->sin6_family = AF_INET6;
    a->sin6_port = htons((uint16_t)s->want);
    memcpy(&a->sin6_addr, s->a6, 16);
    req->alen = sizeof(*a);
  } else {
    struct sockaddr_in *a = (struct sockaddr_in *)&req->addr;
    a->sin_family = AF_INET;
    a->sin_port = htons((uint16_t)s->want);
    memcpy(&a->sin_addr, s->a6, 4);
    req->alen = sizeof(*a);
  }
  if (u->send_tail != NULL) u->send_tail->next = req;
  else u->send_head = req;
  u->send_tail = req;
  udp_do_sends(u);
  if (u->used && !u->closing) udp_update_poll(u);
}

static void udp_apply_recv(loop_ctx *ctx, submit_t *s) {
  uint32_t idx = s->conn;
  udp_t *u = idx < MAX_UDP ? &ctx->udps[idx] : NULL;
  int live = u != NULL && u->used && u->id == s->id && !u->closing && u->fd >= 0;
  if (!live) {
    /* A receive submitted to a closing or already-closed handle is settled as `none`, the socket's terminal
       state; a receive already armed when close is applied is settled by `udp_start_close` the same way. */
    push_ev(ctx, EV_UDP_RECV_NONE, (uint64_t)s->id, 0, s->ticket);
    return;
  }
  if (u->recv_armed) {
    push_ev(ctx, EV_UDP_RECV, (uint64_t)u->id, (uint64_t)(int64_t)UV_EBUSY, s->ticket);
    return;
  }
  if (u->rec_valid) {
    free(u->rec_payload);
    u->rec_payload = NULL;
    u->rec_valid = 0;
    u->rec_len = 0;
  }
  size_t max_size = s->want;
  size_t want = max_size > 65536 ? 65536 : max_size;
#ifdef MSG_TRUNC
  size_t alloc_len = want == 0 ? 1 : want;
#else
  /* Without MSG_TRUNC the kernel cannot report the datagram's true length into a short buffer, so the
     fallback arms the cap-sized buffer for every `maxSize` including 0 (above the largest UDP payload the
     kernel can deliver), so `n` is always the sender's actual length; a zero-length datagram still yields
     `n = 0`, `truncated = false` honestly. `u->recv_want = want` stays the caller's `maxSize` clamp. */
  size_t alloc_len = 65536;
#endif
  char *buf = (char *)malloc(alloc_len);
  if (buf == NULL) {
    push_ev(ctx, EV_UDP_RECV, (uint64_t)u->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket);
    return;
  }
  u->recv_buf = buf;
  u->recv_buf_len = alloc_len;
  u->recv_want = want;
  u->recv_ticket = s->ticket;
  u->recv_armed = 1;
  udp_update_poll(u);
}

static void udp_apply_close(loop_ctx *ctx, submit_t *s) {
  uint32_t idx = s->conn;
  udp_t *u = idx < MAX_UDP ? &ctx->udps[idx] : NULL;
  if (u != NULL && u->used && u->id == s->id) udp_start_close(ctx, u, s->ticket);
  else push_ev(ctx, EV_UDP_CLOSE, (uint64_t)s->id, 0, s->ticket);
}

static void apply_udp_submit(loop_ctx *ctx, submit_t *s) {
  switch (s->kind) {
    case SUB_UDP_BIND:      udp_apply_bind(ctx, s); break;
    case SUB_UDP_SEND:      udp_apply_send(ctx, s); break;
    case SUB_UDP_RECV:      udp_apply_recv(ctx, s); break;
    case SUB_UDP_CLOSE:     udp_apply_close(ctx, s); break;
    default: break;
  }
}

/* Queue one already-built UDP submission. The prototype's payload pointer (if any) moves into the queue on
   success; on refusal this returns 0 and the caller frees it. */
static int udp_queue(loop_ctx *ctx, const submit_t *proto) {
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || (ctx != &g_default_ctx && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    return 0;
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  *s = *proto;
  s->epoch = ctx->epoch;
  s->fd = -1;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

static int udp_copy_addr(lean_object *addr, uint32_t family, unsigned char out[16]) {
  size_t n = lean_sarray_size(addr);
  if (family == 4) {
    if (n != 4) return 0;
    memcpy(out, lean_sarray_cptr(addr), 4);
    return 1;
  }
  if (family == 6) {
    if (n != 16) return 0;
    memcpy(out, lean_sarray_cptr(addr), 16);
    return 1;
  }
  return 0;
}

LEAN_EXPORT lean_object *np_uv_udp_bind_t(uint64_t handle, uint32_t family, lean_object *addr,
                                          uint32_t port, uint32_t token, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  if (!udp_copy_addr(addr, family, proto.a6)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  proto.kind = SUB_UDP_BIND;
  proto.family = (int)family;
  proto.want = (size_t)port;
  proto.token = token;
  proto.ticket = ticket;
  int ok = udp_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_udp_bind(uint64_t handle, uint32_t family, lean_object *addr,
                                        uint32_t port, uint32_t token) {
  return np_uv_udp_bind_t(handle, family, addr, port, token, 0);
}

LEAN_EXPORT lean_object *np_uv_udp_send_t(uint64_t handle, uint32_t id, lean_object *bytes,
                                          uint32_t family, lean_object *addr, uint32_t port,
                                          uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  if (!udp_copy_addr(addr, family, proto.a6)) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  size_t n = lean_sarray_size(bytes);
  char *p = NULL;
  if (n > 0) {
    p = (char *)malloc(n);
    if (p == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    memcpy(p, lean_sarray_cptr(bytes), n);
  }
  proto.kind = SUB_UDP_SEND;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.ticket = ticket;
  proto.family = (int)family;
  proto.want = (size_t)port;
  proto.p = p;
  proto.n = n;
  int ok = udp_queue(ctx, &proto);
  if (!ok) free(p);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_udp_send(uint64_t handle, uint32_t id, lean_object *bytes,
                                        uint32_t family, lean_object *addr, uint32_t port) {
  return np_uv_udp_send_t(handle, id, bytes, family, addr, port, 0);
}

LEAN_EXPORT lean_object *np_uv_udp_recv_t(uint64_t handle, uint32_t id, uint64_t max_size,
                                          uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_UDP_RECV;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.ticket = ticket;
  proto.want = (size_t)max_size;
  int ok = udp_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_udp_recv(uint64_t handle, uint32_t id, uint64_t max_size) {
  return np_uv_udp_recv_t(handle, id, max_size, 0);
}

LEAN_EXPORT lean_object *np_uv_udp_close_t(uint64_t handle, uint32_t id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_UDP_CLOSE;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.ticket = ticket;
  int ok = udp_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_udp_close(uint64_t handle, uint32_t id) {
  return np_uv_udp_close_t(handle, id, 0);
}

LEAN_EXPORT lean_object *np_uv_udp_bound(uint64_t handle, uint32_t id) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  unsigned char packed[19];
  memset(packed, 0, sizeof packed);
  size_t n = 0;
  uint32_t idx = id & CONN_IDX_MASK;
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  udp_t *u = idx < MAX_UDP ? &ctx->udps[idx] : NULL;
  if (u != NULL && u->used && u->id == id && u->bound_len != 0 && u->bound_len <= sizeof packed) {
    n = u->bound_len;
    memcpy(packed, u->bound, n);
  }
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (n != 0) memcpy(lean_sarray_cptr(arr), packed, n);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

/* Take the completed receive for `(id, ticket)` and pack it for Lean: an 8-byte little-endian sender datagram
   size, a truncation byte, a packed-source length byte, the packed source address (7 or 19 bytes), then the
   copied payload bytes. The result is cleared and its native buffer released here; an absent or mismatched
   result is the empty array. */
LEAN_EXPORT lean_object *np_uv_udp_recv_result(uint64_t handle, uint32_t id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  uint64_t dsize = 0;
  int truncated = 0;
  unsigned char src[19];
  memset(src, 0, sizeof src);
  size_t srclen = 0;
  char *payload = NULL;
  size_t plen = 0;
  int found = 0;
  uint32_t idx = id & CONN_IDX_MASK;
  ensure_ctx_locks(ctx);
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  udp_t *u = idx < MAX_UDP ? &ctx->udps[idx] : NULL;
  if (u != NULL && u->used && u->id == id && u->rec_valid && u->rec_valid_ticket == ticket) {
    found = 1;
    dsize = u->rec_datagram_size;
    truncated = u->rec_truncated;
    srclen = u->rec_src_len;
    if (srclen > sizeof src) srclen = sizeof src;
    memcpy(src, u->rec_src, srclen);
    payload = u->rec_payload;
    plen = u->rec_len;
    u->rec_payload = NULL;
    u->rec_len = 0;
    u->rec_valid = 0;
    u->rec_valid_ticket = 0;
  }
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  if (!found) {
    free(payload);
    CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  }
  size_t total = 10 + srclen + plen;
  lean_object *arr = lean_alloc_sarray(1, total, total);
  unsigned char *dst = lean_sarray_cptr(arr);
  put_u64le(dst, dsize);
  dst[8] = (unsigned char)(truncated ? 1 : 0);
  dst[9] = (unsigned char)srclen;
  if (srclen != 0) memcpy(dst + 10, src, srclen);
  if (plen != 0 && payload != NULL) memcpy(dst + 10 + srclen, payload, plen);
  free(payload);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

/* ====================================================================================================
 * Pollable descriptor source family (`np_uv_ctx_io_*`)
 *
 * Only the new source family lives in this appended section (plus its hooks in `apply_submit`, `close_all`,
 * `drain_submissions`/`drop_submit_payload`, `destroy_loop` and its `srcs`/`src_results` fields in `loop_ctx`).
 * A source is a POSIX descriptor watched by a `uv_poll_t`: open sets `O_NONBLOCK` on the shared open-file-
 * description, one outstanding wait/read/write is recorded per slot, close is separate and may carry several
 * tickets, and a delivered read result record is taken on the loop thread during dispatch.
 * ==================================================================================================== */

static void on_src_poll(uv_poll_t *h, int status, int events);
static void on_src_close(uv_handle_t *h);

static void src_clear_pending(src_t *s) {
  s->pending_kind = 0;
  s->pending_ticket = 0;
  s->pending_mask = 0;
  free(s->read_buf);
  s->read_buf = NULL;
  s->read_cap = 0;
  s->read_size = 0;
  free(s->write_buf);
  s->write_buf = NULL;
  s->write_len = 0;
}

/* Arm the poll watcher for exactly the pending operation's interest, or stop it when nothing is pending or the
   source is closing. A level-triggered uv_poll callback would fire again on every iteration for an unstopped
   one-shot result, so every completed operation leaves pending_kind 0 and stops here. */
static void src_update_poll(src_t *s) {
  if (s->closing || s->pending_kind == 0) {
    if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
    return;
  }
  int events = 0;
  if (s->pending_kind == 1) events = (int)(s->pending_mask & (UV_READABLE | UV_WRITABLE));
  else if (s->pending_kind == 2) events = UV_READABLE;
  else if (s->pending_kind == 3) events = UV_WRITABLE;
  if (events == 0) {
    if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
    return;
  }
  int status = uv_poll_start(&s->poll, events, on_src_poll);
  if (status == 0) {
    s->poll_active = 1;
    return;
  }
  uint64_t ticket = s->pending_ticket;
  src_clear_pending(s);
  if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
  push_ev(s->owner, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)status, ticket);
}

static void src_close_enqueue(loop_ctx *ctx, src_t *s, uint64_t ticket) {
  if (ticket == 0) return;
  src_close_waiter_t *w = (src_close_waiter_t *)malloc(sizeof(*w));
  if (w == NULL) {
    push_ev(ctx, EV_SRC_CLOSE, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, ticket);
    return;
  }
  w->ticket = ticket;
  w->next = s->close_waiters;
  s->close_waiters = w;
}

/* Mark a live source closing: stop the watcher, settle a pending operation with the local closed status (no
   syscall), queue this close ticket, and close the poll handle once. A later close ticket on an already
   closing slot is queued for the same close callback. */
static void src_start_close(loop_ctx *ctx, src_t *s, uint64_t ticket) {
  if (s->closing) {
    src_close_enqueue(ctx, s, ticket);
    return;
  }
  s->closing = 1;
  if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
  if (s->pending_kind != 0) {
    uint64_t pt = s->pending_ticket;
    src_clear_pending(s);
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)SRC_STATUS_CLOSED, pt);
  }
  src_close_enqueue(ctx, s, ticket);
  if (!uv_is_closing((uv_handle_t *)&s->poll))
    uv_close((uv_handle_t *)&s->poll, on_src_close);
}

static void on_src_poll(uv_poll_t *h, int status, int events) {
  src_t *s = (src_t *)h->data;
  if (s == NULL || !s->used) return;
  loop_ctx *ctx = s->owner;
  if (status < 0) {
    if (s->pending_kind != 0) {
      uint64_t ticket = s->pending_ticket;
      src_clear_pending(s);
      if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
      push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)status, ticket);
    } else if (s->poll_active) {
      uv_poll_stop(&s->poll);
      s->poll_active = 0;
    }
    return;
  }
  if (s->pending_kind == 1) {
    if ((events & (int)(s->pending_mask | UV_DISCONNECT)) != 0) {
      uint64_t ticket = s->pending_ticket;
      unsigned int mask = (unsigned int)events &
        (UV_READABLE | UV_WRITABLE | UV_DISCONNECT | UV_PRIORITIZED);
      s->pending_kind = 0;
      s->pending_ticket = 0;
      s->pending_mask = 0;
      push_ev(ctx, EV_SRC_READY, (uint64_t)s->id, (uint64_t)mask, ticket);
    }
  } else if (s->pending_kind == 2) {
    if (events & UV_READABLE) {
      ssize_t n;
      do {
        n = read(s->fd, s->read_buf, s->read_cap);
      } while (n < 0 && errno == EINTR);
      if (n < 0) {
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
          int st = uv_translate_sys_error(errno);
          uint64_t ticket = s->pending_ticket;
          char *buf = s->read_buf;
          s->pending_kind = 0;
          s->pending_ticket = 0;
          s->pending_mask = 0;
          s->read_buf = NULL;
          s->read_cap = 0;
          s->read_size = 0;
          if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
          free(buf);
          push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)st, ticket);
        }
      } else {
        uint64_t ticket = s->pending_ticket;
        char *buf = s->read_buf;
        s->pending_kind = 0;
        s->pending_ticket = 0;
        s->pending_mask = 0;
        s->read_buf = NULL;
        s->read_cap = 0;
        s->read_size = 0;
        if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
        if (n == 0) {
          free(buf);
          push_ev(ctx, EV_SRC_READ, (uint64_t)s->id, 0xFFFFFFFFu, ticket);
        } else {
          src_result_t *rec = (src_result_t *)malloc(sizeof(*rec));
          if (rec == NULL) {
            free(buf);
            push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, ticket);
          } else {
            rec->next = ctx->src_results;
            ctx->src_results = rec;
            rec->id = s->id;
            rec->ticket = ticket;
            rec->bytes = buf;
            rec->len = (size_t)n;
            push_ev(ctx, EV_SRC_READ, (uint64_t)s->id, (uint64_t)n, ticket);
          }
        }
      }
    }
  } else if (s->pending_kind == 3) {
    if (events & UV_WRITABLE) {
      const char *base = s->write_buf != NULL ? s->write_buf : "";
      size_t len = s->write_len;
      ssize_t n;
      if (s->is_socket) {
        do {
          n = send(s->fd, base, len, MSG_NOSIGNAL | MSG_DONTWAIT);
        } while (n < 0 && errno == EINTR);
      } else {
        sigset_t block, old, pend;
        sigemptyset(&block);
        sigaddset(&block, SIGPIPE);
        pthread_sigmask(SIG_BLOCK, &block, &old);
        int had_pipe = 0;
        if (sigpending(&pend) == 0) had_pipe = sigismember(&pend, SIGPIPE);
        do {
          n = write(s->fd, base, len);
        } while (n < 0 && errno == EINTR);
        int saved = errno;
        if (n < 0 && saved == EPIPE && !had_pipe) {
          struct timespec zero = {0, 0};
          int got;
          do {
            got = sigtimedwait(&block, NULL, &zero);
          } while (got < 0 && errno == EINTR);
        }
        pthread_sigmask(SIG_SETMASK, &old, NULL);
        if (n < 0) errno = saved;
      }
      if (n < 0) {
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
          int st = uv_translate_sys_error(errno);
          uint64_t ticket = s->pending_ticket;
          char *buf = s->write_buf;
          s->pending_kind = 0;
          s->pending_ticket = 0;
          s->pending_mask = 0;
          s->write_buf = NULL;
          s->write_len = 0;
          if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
          free(buf);
          push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)st, ticket);
        }
      } else {
        uint64_t ticket = s->pending_ticket;
        char *buf = s->write_buf;
        s->pending_kind = 0;
        s->pending_ticket = 0;
        s->pending_mask = 0;
        s->write_buf = NULL;
        s->write_len = 0;
        if (s->poll_active) { uv_poll_stop(&s->poll); s->poll_active = 0; }
        free(buf);
        push_ev(ctx, EV_SRC_WRITE, (uint64_t)s->id, (uint64_t)n, ticket);
      }
    }
  }
  if (s->used && !s->closing) src_update_poll(s);
}

static void on_src_close(uv_handle_t *h) {
  uv_poll_t *p = (uv_poll_t *)h;
  src_t *s = (src_t *)p->data;
  loop_ctx *ctx = s->owner;
  uint32_t id = s->id;
  int status = 0;
  if (s->owned && s->fd >= 0)
    status = close_owned_fd(s->fd);
  s->fd = -1;
  src_clear_pending(s);
  src_close_waiter_t *ws = s->close_waiters;
  s->close_waiters = NULL;
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  s->used = 0;
  s->closing = 0;
  s->id = 0;
  s->owner = NULL;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  while (ws != NULL) {
    src_close_waiter_t *next = ws->next;
    if (ws->ticket != 0)
      push_ev(ctx, EV_SRC_CLOSE, (uint64_t)id, (uint64_t)(int64_t)status, ws->ticket);
    free(ws);
    ws = next;
  }
  ctx_cb_release(ctx);
}

static void src_results_free_all(loop_ctx *ctx) {
  src_result_t *r = ctx->src_results;
  ctx->src_results = NULL;
  while (r != NULL) {
    src_result_t *next = r->next;
    free(r->bytes);
    free(r);
    r = next;
  }
}

static src_t *src_slot_alloc(loop_ctx *ctx) {
  for (int i = 0; i < MAX_IO_SOURCE; i++) {
    src_t *s = &ctx->srcs[i];
    if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
    int free_slot = !s->used;
    if (free_slot) {
      uint32_t gen = next_generation();
      uint32_t id = (gen << 12) | (uint32_t)i;
      memset(s, 0, sizeof(*s));
      s->used = 1;
      s->id = id;
      s->fd = -1;
      s->owner = ctx;
      s->poll.data = s;
    }
    if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
    if (free_slot) return s;
  }
  return NULL;
}

static void src_slot_release_uninitialized(loop_ctx *ctx, src_t *s) {
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  s->used = 0;
  s->id = 0;
  s->owner = NULL;
  s->fd = -1;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
}

/* Report a failed open's descriptor release: close an owned descriptor once and report a close failure status
   when the close itself failed; a borrowed descriptor stays untouched. */
static int src_open_failure_status(int owned, int fd, int status) {
  if (owned && fd >= 0) {
    int cr = close_owned_fd(fd);
    if (cr != 0) status = cr;
  }
  return status;
}

static void src_apply_open(loop_ctx *ctx, submit_t *s) {
  int fd = s->fd;
  int owned = s->family != 0 ? 1 : 0;
  int status = 0;
  if (s->token == 0 || s->ticket == 0) status = UV_EINVAL;
  else if (fd < 0) status = UV_EBADF;
  src_t *slot = NULL;
  if (status == 0) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) status = uv_translate_sys_error(errno);
    else if (fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) status = uv_translate_sys_error(errno);
  }
  if (status == 0) {
    slot = src_slot_alloc(ctx);
    if (slot == NULL) status = UV_ENOMEM;
  }
  if (status == 0) {
    int init = uv_poll_init(ctx->loop, &slot->poll, fd);
    if (init != 0) {
      src_slot_release_uninitialized(ctx, slot);
      slot = NULL;
      status = init;
    }
  }
  if (status != 0) {
    status = src_open_failure_status(owned, fd, status);
    push_ev(ctx, EV_SRC_OPEN_FAIL, (uint64_t)(int64_t)status, s->token, s->ticket);
    return;
  }
  slot->fd = fd;
  slot->owned = owned;
  int sock_type = 0;
  socklen_t slen = sizeof(sock_type);
  slot->is_socket = (getsockopt(fd, SOL_SOCKET, SO_TYPE, &sock_type, &slen) == 0) ? 1 : 0;
  ctx_cb_acquire(ctx);
  push_ev(ctx, EV_SRC_OPEN, (uint64_t)slot->id, s->token, s->ticket);
}

static src_t *src_live_slot(loop_ctx *ctx, uint32_t id, int *closing) {
  uint32_t idx = id & CONN_IDX_MASK;
  src_t *s = idx < MAX_IO_SOURCE ? &ctx->srcs[idx] : NULL;
  if (s == NULL || !s->used || s->id != id) {
    if (closing != NULL) *closing = 0;
    return NULL;
  }
  if (s->closing || s->fd < 0) {
    if (closing != NULL) *closing = 1;
    return NULL;
  }
  return s;
}

static void src_apply_wait(loop_ctx *ctx, submit_t *s) {
  int closing = 0;
  src_t *slot = src_live_slot(ctx, s->id, &closing);
  if (slot == NULL) {
    int status = closing ? SRC_STATUS_CLOSED : (int)UV_EBADF;
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)status, s->ticket);
    return;
  }
  if (slot->pending_kind != 0) {
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_EBUSY, s->ticket);
    return;
  }
  unsigned int mask = (unsigned int)s->want &
    (UV_READABLE | UV_WRITABLE | UV_DISCONNECT | UV_PRIORITIZED);
  if ((mask & (UV_READABLE | UV_WRITABLE)) == 0) {
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_EINVAL, s->ticket);
    return;
  }
  slot->pending_kind = 1;
  slot->pending_ticket = s->ticket;
  slot->pending_mask = mask;
  src_update_poll(slot);
}

static void src_apply_read(loop_ctx *ctx, submit_t *s) {
  int closing = 0;
  src_t *slot = src_live_slot(ctx, s->id, &closing);
  if (slot == NULL) {
    int status = closing ? SRC_STATUS_CLOSED : (int)UV_EBADF;
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)status, s->ticket);
    return;
  }
  if (slot->pending_kind != 0) {
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_EBUSY, s->ticket);
    return;
  }
  if (s->want == 0 || s->want > MAX_SRC_READ) {
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_EINVAL, s->ticket);
    return;
  }
  char *buf = (char *)malloc(s->want);
  if (buf == NULL) {
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_ENOMEM, s->ticket);
    return;
  }
  slot->read_buf = buf;
  slot->read_cap = s->want;
  slot->read_size = s->want;
  slot->pending_kind = 2;
  slot->pending_ticket = s->ticket;
  src_update_poll(slot);
}

static void src_apply_write(loop_ctx *ctx, submit_t *s) {
  int closing = 0;
  src_t *slot = src_live_slot(ctx, s->id, &closing);
  if (slot == NULL) {
    free(s->p);
    int status = closing ? SRC_STATUS_CLOSED : (int)UV_EBADF;
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)status, s->ticket);
    return;
  }
  if (slot->pending_kind != 0) {
    free(s->p);
    push_ev(ctx, EV_SRC_FAIL, (uint64_t)s->id, (uint64_t)(int64_t)UV_EBUSY, s->ticket);
    return;
  }
  if (s->n == 0) {
    free(s->p);
    push_ev(ctx, EV_SRC_WRITE, (uint64_t)s->id, 0, s->ticket);
    return;
  }
  slot->write_buf = s->p;
  slot->write_len = s->n;
  slot->pending_kind = 3;
  slot->pending_ticket = s->ticket;
  src_update_poll(slot);
}

static void src_apply_cancel(loop_ctx *ctx, submit_t *s) {
  (void)ctx;
  uint32_t idx = s->id & CONN_IDX_MASK;
  src_t *slot = idx < MAX_IO_SOURCE ? &ctx->srcs[idx] : NULL;
  if (slot == NULL || !slot->used || slot->id != s->id || slot->closing) return;
  if (slot->pending_kind == 0 || slot->pending_ticket != s->ticket) return;
  src_clear_pending(slot);
  if (slot->poll_active) {
    uv_poll_stop(&slot->poll);
    slot->poll_active = 0;
  }
}

static void src_apply_close(loop_ctx *ctx, submit_t *s) {
  uint32_t idx = s->id & CONN_IDX_MASK;
  src_t *slot = idx < MAX_IO_SOURCE ? &ctx->srcs[idx] : NULL;
  if (slot != NULL && slot->used && slot->id == s->id)
    src_start_close(ctx, slot, s->ticket);
  else
    push_ev(ctx, EV_SRC_CLOSE, (uint64_t)s->id, 0, s->ticket);
}

static void apply_source_submit(loop_ctx *ctx, submit_t *s) {
  switch (s->kind) {
    case SUB_SRC_OPEN:   src_apply_open(ctx, s); break;
    case SUB_SRC_WAIT:   src_apply_wait(ctx, s); break;
    case SUB_SRC_READ:   src_apply_read(ctx, s); break;
    case SUB_SRC_WRITE:  src_apply_write(ctx, s); break;
    case SUB_SRC_CANCEL: src_apply_cancel(ctx, s); break;
    case SUB_SRC_CLOSE:  src_apply_close(ctx, s); break;
    default: break;
  }
}

static void close_sources_all(loop_ctx *ctx) {
  for (int i = 0; i < MAX_IO_SOURCE; i++) {
    src_t *s = &ctx->srcs[i];
    if (s->used && !uv_is_closing((uv_handle_t *)&s->poll))
      src_start_close(ctx, s, 0);
  }
}

/* Queue one already-built source submission. The prototype's payload pointer (if any) moves into the queue on
   success; on refusal this returns 0 and the caller releases it. */
static int src_queue(loop_ctx *ctx, const submit_t *proto) {
  ensure_ctx_locks(ctx);
  if (!ctx->mutex_up) return 0;
  uv_mutex_lock(&ctx->sub_lock);
  if (ctx->loop == NULL || !submit_room(ctx) || (ctx != &g_default_ctx && ctx->stopping)) {
    uv_mutex_unlock(&ctx->sub_lock);
    return 0;
  }
  submit_t *s = &ctx->sub[ctx->sub_n++];
  sub_publish_locked(ctx);
  *s = *proto;
  s->epoch = ctx->epoch;
  if (!ctx->stopping) sub_wake_locked(ctx);
  uv_mutex_unlock(&ctx->sub_lock);
  return 1;
}

/* Release a descriptor a refused source adoption still owns. NULL on success, or the `IO.Error` the caller
   raises when the close itself failed, so a refusal is never reported as a success that leaked the descriptor. */
static lean_object *refused_source_close(int fd) {
  int cr = close_owned_fd(fd);
  if (cr == 0) return NULL;
  return pipe_close_error("a refused source adoption could not close its descriptor", cr);
}

LEAN_EXPORT lean_object *np_uv_ctx_io_open(uint64_t handle, uint32_t fd, uint32_t owned,
                                            uint32_t token, uint64_t ticket) {
  int32_t sfd = (int32_t)fd;
  int is_owned = owned != 0 ? 1 : 0;
  CTX_ADMIT(handle) {
    if (is_owned && sfd >= 0) {
      lean_object *refused = refused_source_close(sfd);
      if (refused != NULL) return refused;
    }
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  if (sfd < 0) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_SRC_OPEN;
  proto.fd = sfd;
  proto.family = is_owned;
  proto.token = token;
  proto.ticket = ticket;
  if (!src_queue(ctx, &proto)) {
    if (is_owned) {
      lean_object *refused = refused_source_close(sfd);
      if (refused != NULL) CTX_RETURN(refused);
    }
    CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
  }
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(1)));
}

LEAN_EXPORT lean_object *np_uv_ctx_io_wait(uint64_t handle, uint32_t id, uint32_t mask,
                                            uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_SRC_WAIT;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.want = (size_t)mask;
  proto.ticket = ticket;
  int ok = src_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_ctx_io_read(uint64_t handle, uint32_t id, uint64_t size,
                                            uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_SRC_READ;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.want = (size_t)size;
  proto.ticket = ticket;
  int ok = src_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_ctx_io_write(uint64_t handle, uint32_t id, lean_object *bytes,
                                             uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  size_t n = lean_sarray_size(bytes);
  char *p = NULL;
  if (n > 0) {
    p = (char *)malloc(n);
    if (p == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(0)));
    memcpy(p, lean_sarray_cptr(bytes), n);
  }
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_SRC_WRITE;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.p = p;
  proto.n = n;
  proto.ticket = ticket;
  int ok = src_queue(ctx, &proto);
  if (!ok) free(p);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_ctx_io_cancel(uint64_t handle, uint32_t id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_SRC_CANCEL;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.ticket = ticket;
  int ok = src_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

LEAN_EXPORT lean_object *np_uv_ctx_io_close(uint64_t handle, uint32_t id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0));
  submit_t proto;
  memset(&proto, 0, sizeof proto);
  proto.kind = SUB_SRC_CLOSE;
  proto.conn = id & CONN_IDX_MASK;
  proto.id = id;
  proto.ticket = ticket;
  int ok = src_queue(ctx, &proto);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32((uint32_t)(ok ? 1 : 0))));
}

/* Take the completed source read for `(id, ticket)` on the loop thread and copy it into a fresh ByteArray.
   The recorded buffer is released here; an absent or mismatched record is the empty array. */
LEAN_EXPORT lean_object *np_uv_ctx_io_take(uint64_t handle, uint32_t id, uint64_t ticket) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
  src_result_t **link = &ctx->src_results;
  src_result_t *found = NULL;
  while (*link != NULL) {
    if ((*link)->id == id && (*link)->ticket == ticket) {
      found = *link;
      *link = found->next;
      found->next = NULL;
      break;
    }
    link = &(*link)->next;
  }
  if (found == NULL) CTX_RETURN(lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0)));
  size_t n = found->len;
  lean_object *arr = lean_alloc_sarray(1, n, n);
  if (n != 0 && found->bytes != NULL) memcpy(lean_sarray_cptr(arr), found->bytes, n);
  free(found->bytes);
  free(found);
  CTX_RETURN(lean_io_result_mk_ok(arr));
}

/* The live descriptor of a source, or 0xFFFFFFFF when the slot is absent, closing, released or has no
   descriptor. */
LEAN_EXPORT lean_object *np_uv_ctx_io_fd(uint64_t handle, uint32_t id) {
  CTX_ADMIT(handle) return lean_io_result_mk_ok(lean_box_uint32(0xFFFFFFFFu));
  ensure_ctx_locks(ctx);
  uint32_t out = 0xFFFFFFFFu;
  uint32_t idx = id & CONN_IDX_MASK;
  if (ctx->mutex_up) uv_mutex_lock(&ctx->sub_lock);
  src_t *s = idx < MAX_IO_SOURCE ? &ctx->srcs[idx] : NULL;
  if (s != NULL && s->used && s->id == id && !s->closing && s->fd >= 0)
    out = (uint32_t)s->fd;
  if (ctx->mutex_up) uv_mutex_unlock(&ctx->sub_lock);
  CTX_RETURN(lean_io_result_mk_ok(lean_box_uint32(out)));
}

/* **The calling thread's runtime lane binding.** The scheduler's owner checks consult this binding, which names
   the executor instance and normalized worker index whose lane the calling thread is running. It lives in a
   trivial thread-local slot beside a presence flag: a thread reads or writes only its own binding, so no lock,
   allocation or OS thread id is involved, and a thread that exits leaves no binding behind. The instance and
   index are stored as 64-bit words; the runtime's executor serials and worker counts stay far below that bound,
   while a Lean `Nat` above it is compared through its low 64 bits. */
static _Thread_local uint64_t thread_lane_inst = 0;
static _Thread_local uint64_t thread_lane_index = 0;
static _Thread_local uint8_t thread_lane_bound = 0;

/* Bind the calling thread to lane `(inst, index)`. */
LEAN_EXPORT lean_object *np_lane_set(uint64_t inst, uint64_t index) {
  thread_lane_inst = inst;
  thread_lane_index = index;
  thread_lane_bound = 1;
  return lean_box(0);
}

/* Remove the calling thread's lane binding. */
LEAN_EXPORT lean_object *np_lane_clear(void) {
  thread_lane_inst = 0;
  thread_lane_index = 0;
  thread_lane_bound = 0;
  return lean_box(0);
}

/* Whether the calling thread is bound to a lane. */
LEAN_EXPORT uint8_t np_lane_bound(void) {
  return thread_lane_bound;
}

/* The bound executor instance, valid only while `np_lane_bound` is nonzero. */
LEAN_EXPORT uint64_t np_lane_inst(void) {
  return thread_lane_inst;
}

/* The bound normalized worker index, valid only while `np_lane_bound` is nonzero. */
LEAN_EXPORT uint64_t np_lane_index(void) {
  return thread_lane_index;
}

/* Whether the calling thread is bound to exactly `(inst, index)`. */
LEAN_EXPORT uint8_t np_lane_is(uint64_t inst, uint64_t index) {
  return (thread_lane_bound && thread_lane_inst == inst && thread_lane_index == index) ? 1u : 0u;
}

/* Whether the calling thread is bound to `inst`, on any worker. */
LEAN_EXPORT uint8_t np_lane_is_instance(uint64_t inst) {
  return (thread_lane_bound && thread_lane_inst == inst) ? 1u : 0u;
}

/* Classify the calling thread's binding against `(inst, index)`: 0 unbound, 1 another executor, 2 another
   worker of `inst`, 3 exactly `(inst, index)`. */
LEAN_EXPORT uint8_t np_lane_classify(uint64_t inst, uint64_t index) {
  if (!thread_lane_bound) return 0u;
  if (thread_lane_inst != inst) return 1u;
  if (thread_lane_index != index) return 2u;
  return 3u;
}
