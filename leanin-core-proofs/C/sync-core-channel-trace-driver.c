/* Test-only C trace driver for the native sync_core channel operations.
 *
 * The driver is called from a temporary Lean differential harness through `c265_trace_script`.
 * It parses one line-based script, executes each operation against the real exported
 * `np_sync_chan_*` / `np_sync_node_*` C ABI linked from a temporary `-DNATIVE_SYNC_TEST` build of
 * `c/sync_core.c`, observes state through the read-only `np_sync_test_*` probes, and returns one
 * canonical `trace|...` line per step as a Lean `String` (or an `IO.userError` for an invalid script
 * or an unexpected runtime result).
 *
 * Assumptions and limits:
 *   - single-threaded and serialized: the script order is the sole operation order; a channel's own
 *     `pthread_mutex_t` provides the same mutual exclusion the concrete model treats as its atomic
 *     transition premise. No concurrency, fairness, weak-memory or progress property is tested;
 *   - payload values and waiter descriptors are scalar Lean `Nat` values bounded by
 *     `LEAN_MAX_SMALL_NAT`, constructed and decoded through the pinned Lean C API; no boxed
 *     ownership/finalizer/GC behaviour is claimed here (covered by NS1/NS2);
 *   - tested on Linux x86_64 with the repository's pinned Lean toolchain and headers; no other
 *     platform, compiler or ABI compatibility is claimed;
 *   - wake batches are normalized to a sorted multiset of waiter ids, channel buffer payloads are
 *     read in logical head-to-tail order through `np_sync_test_chan_buffer_at`, and nodes are emitted
 *     in ascending logical node-id order;
 *   - no threads, clocks, entropy, file I/O or network are used.
 *   - scripts and traces are bounded: at most 512 script steps, 16 nodes, 63-byte tokens and 8
 *     tokens per line; scalar payload, waiter, credit and notice ids have at most 19 decimal
 *     digits (bounded by `LEAN_MAX_SMALL_NAT`), while channel geometry and node ids are u64
 *     fields of at most 20 digits; one channel observation carries at most 128 wake descriptors
 *     and 128 buffered payload entries. The total emitted trace is bounded by 4 MiB
 *     (`512 * 8192` bytes, with 8192 bytes the maximum record bound). Any per-record formatter
 *     truncation or total trace overflow fails as a setup error returned through
 *     `IO.userError` (harness exit 2); it is never silently truncated or treated as a pass.
 *
 * This driver supplies empirical C-to-concrete-model trace conformance evidence on bounded scripts
 * under the stated assumptions only. It is not a C-source proof, not a refinement from C semantics
 * or Lean ABI/compiler correspondence, not a weak-memory proof, not a linearizability, progress or
 * fairness proof, not concurrent or interleaved-schedule coverage, not semaphore or mutex model
 * coverage, and it discharges none of the eight obligations (all remain undischarged).
 */

#include <lean/lean.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Real exported operations from the test-native build of c/sync_core.c. */
extern lean_object *np_sync_chan_new(lean_obj_arg capacity_nat);
extern lean_object *np_sync_chan_destroy(b_lean_obj_arg chan_arg);
extern lean_object *np_sync_chan_try_send(b_lean_obj_arg chan_arg, b_lean_obj_arg value_arg);
extern lean_object *np_sync_chan_try_recv(b_lean_obj_arg chan_arg);
extern lean_object *np_sync_chan_close(b_lean_obj_arg chan_arg);
extern lean_object *np_sync_chan_lock(b_lean_obj_arg chan_arg);
extern lean_object *np_sync_chan_unlock(b_lean_obj_arg chan_arg);
extern uint8_t np_sync_chan_send_ready_locked(b_lean_obj_arg chan_arg);
extern uint8_t np_sync_chan_recv_ready_locked(b_lean_obj_arg chan_arg);
extern uint8_t np_sync_chan_park_send_locked(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg);
extern uint8_t np_sync_chan_park_recv_locked(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg);
extern uint8_t np_sync_chan_attach_node(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg,
                                        lean_object *waiter);
extern lean_object *np_sync_chan_cancel_node(b_lean_obj_arg chan_arg, b_lean_obj_arg node_arg);
extern lean_object *np_sync_node_new(void);
extern lean_object *np_sync_node_destroy(b_lean_obj_arg node_arg);

/* Test-only read-only probes available only under -DNATIVE_SYNC_TEST. */
extern uint64_t np_sync_test_chan_cap_low(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_cap_unbounded(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_ring_cap(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_size(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_head(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_tail(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_closed(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_destroyed(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_senders(b_lean_obj_arg chan_arg);
extern uint64_t np_sync_test_chan_receivers(b_lean_obj_arg chan_arg);
extern lean_object *np_sync_test_chan_buffer_at(b_lean_obj_arg chan_arg, uint64_t index);
extern uint64_t np_sync_test_node_state(b_lean_obj_arg node_arg);
extern uint64_t np_sync_test_node_has_waiter(b_lean_obj_arg node_arg);
extern uint64_t np_sync_test_node_list_kind(b_lean_obj_arg node_arg);
extern uint64_t np_sync_test_node_linked(b_lean_obj_arg node_arg);
extern lean_object *np_sync_test_node_waiter(b_lean_obj_arg node_arg);

#define C265_MAX_NODES 16
#define C265_MAX_STEPS 512
#define C265_MAX_WAKES 128
#define C265_MAX_BUFFER 128
#define C265_MAX_TOKENS 8
#define C265_MAX_TOKEN_LEN 64
/* 10 channel fields * (20 digits + ':') = 210, plus 128 * 19 digits + 127 commas = 2559, + NUL. */
#define C265_FMT_CHAN_BYTES 2770
/* 128 wake ids * 19 digits + 127 commas = 2559, + NUL. */
#define C265_FMT_WAKES_BYTES 2560
/* 16 nodes * 54 bytes + 15 commas = 879, + NUL. */
#define C265_FMT_NODES_BYTES 880
#define C265_FMT_SCALAR_BYTES 32
#define C265_MAX_TRACE_LINE_BYTES 8192
#define C265_MAX_TRACE_BYTES ((size_t)C265_MAX_STEPS * (size_t)C265_MAX_TRACE_LINE_BYTES)
#define C265_MAX_ID ((uint64_t)(LEAN_MAX_SMALL_NAT))
_Static_assert(C265_FMT_SCALAR_BYTES >= 20, "scalar formatting buffer must hold 19 digits + NUL");
/* Constructor index of `IO.Error.userError` in the pinned Lean ABI. */
#define C265_IO_ERROR_USER_ERROR_TAG 18u

typedef enum {
  OP_NEW,
  OP_NEW_NODE,
  OP_DESTROY_NODE,
  OP_DESTROY_CHAN,
  OP_SEND,
  OP_RECV,
  OP_CLOSE,
  OP_READY_SEND,
  OP_READY_RECV,
  OP_PARK_SEND,
  OP_PARK_RECV,
  OP_ATTACH_NODE,
  OP_CANCEL_NODE
} OpKind;

static const char *op_name(OpKind kind) {
  switch (kind) {
  case OP_NEW: return "new";
  case OP_NEW_NODE: return "newNode";
  case OP_DESTROY_NODE: return "destroyNode";
  case OP_DESTROY_CHAN: return "destroyChan";
  case OP_SEND: return "send";
  case OP_RECV: return "recv";
  case OP_CLOSE: return "close";
  case OP_READY_SEND: return "readySend";
  case OP_READY_RECV: return "readyRecv";
  case OP_PARK_SEND: return "parkSend";
  case OP_PARK_RECV: return "parkRecv";
  case OP_ATTACH_NODE: return "attachNode";
  case OP_CANCEL_NODE: return "cancelNode";
  }
  return "?";
}

typedef struct {
  OpKind kind;
  int line;
  int unbounded;
  uint64_t a;
  uint64_t b;
  uint64_t c;
} ParsedOp;

typedef struct {
  uint64_t id;
  lean_object *shell;
} NodeRec;

typedef struct {
  lean_object *chan;
  NodeRec nodes[C265_MAX_NODES];
  int node_count;
  char err[256];
} Driver;

typedef struct {
  char *data;
  size_t len;
  size_t cap;
  int failed;
} TraceBuf;

typedef struct {
  char *data;
  size_t cap;
  size_t len;
  int failed;
} FmtBuf;

static lean_object *driver_io_error(const char *msg) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

static void set_err(Driver *d, const char *fmt, ...) {
  if (d->err[0] != '\0') return;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(d->err, sizeof(d->err), fmt, ap);
  va_end(ap);
}

static void tb_init(TraceBuf *tb) {
  tb->cap = C265_MAX_TRACE_BYTES;
  tb->data = (char *)malloc(tb->cap + 1);
  tb->len = 0;
  tb->failed = 0;
  if (tb->data != NULL) tb->data[0] = '\0';
}

static void tb_free(TraceBuf *tb) {
  free(tb->data);
  tb->data = NULL;
}

static void tb_appendf(TraceBuf *tb, const char *fmt, ...) {
  if (tb->failed || tb->data == NULL) return;
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(tb->data + tb->len, tb->cap - tb->len + 1, fmt, ap);
  va_end(ap);
  if (n < 0 || (size_t)n > tb->cap - tb->len) {
    tb->failed = 1;
    return;
  }
  tb->len += (size_t)n;
}

static void fb_init(FmtBuf *b, char *data, size_t cap) {
  b->data = data;
  b->cap = cap;
  b->len = 0;
  b->failed = (data == NULL || cap == 0);
  if (!b->failed) data[0] = '\0';
}

static void fb_appendf(FmtBuf *b, const char *fmt, ...) {
  if (b->failed) return;
  if (b->len >= b->cap) {
    b->failed = 1;
    return;
  }
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(b->data + b->len, b->cap - b->len, fmt, ap);
  va_end(ap);
  if (n < 0 || (size_t)n >= b->cap - b->len) {
    b->failed = 1;
    return;
  }
  b->len += (size_t)n;
}

static int parse_u64(const char *s, uint64_t *out) {
  if (s == NULL || *s == '\0') return 0;
  uint64_t v = 0;
  for (const char *p = s; *p != '\0'; p++) {
    if (*p < '0' || *p > '9') return 0;
    uint64_t digit = (uint64_t)(*p - '0');
    if (v > (UINT64_MAX - digit) / 10) return 0;
    v = v * 10 + digit;
  }
  *out = v;
  return 1;
}

static int parse_id(const char *s, uint64_t *out) {
  if (!parse_u64(s, out)) return 0;
  return *out <= C265_MAX_ID;
}

static int is_space_char(char c) {
  return c == ' ' || c == '\t' || c == '\r';
}

/* Split one line into whitespace-separated tokens; 0 ok, -1 error (message in err). */
static int tokenize_line(const char *line, size_t len, int line_no,
                         char tokens[C265_MAX_TOKENS][C265_MAX_TOKEN_LEN], int *nt_out,
                         char *err, size_t errcap) {
  int nt = 0;
  size_t i = 0;
  while (i < len) {
    while (i < len && is_space_char(line[i])) i++;
    if (i >= len) break;
    size_t start = i;
    while (i < len && !is_space_char(line[i])) {
      if (line[i] == '\0') {
        snprintf(err, errcap, "line %d: NUL byte in script", line_no);
        return -1;
      }
      i++;
    }
    size_t tlen = i - start;
    if (tlen == 0) continue;
    if (tlen >= C265_MAX_TOKEN_LEN) {
      snprintf(err, errcap, "line %d: token exceeds %d bytes", line_no, C265_MAX_TOKEN_LEN - 1);
      return -1;
    }
    if (nt >= C265_MAX_TOKENS) {
      snprintf(err, errcap, "line %d: too many tokens", line_no);
      return -1;
    }
    memcpy(tokens[nt], line + start, tlen);
    tokens[nt][tlen] = '\0';
    nt++;
  }
  *nt_out = nt;
  return 0;
}

static int node_id_in(const uint64_t *ids, int count, uint64_t id) {
  for (int i = 0; i < count; i++) {
    if (ids[i] == id) return 1;
  }
  return 0;
}

static int parse_script(const char *script, size_t len, ParsedOp *ops, int *n_out,
                        char *err, size_t errcap) {
  int n = 0;
  int new_seen = 0;
  int new_ok = 0;
  uint64_t node_ids[C265_MAX_NODES];
  int node_count = 0;
  size_t pos = 0;
  int line_no = 1;
  while (pos < len) {
    size_t end = pos;
    while (end < len && script[end] != '\n') end++;
    size_t line_start = pos;
    size_t line_len = end - line_start;
    /* Ignore blank and whole-line comment records. */
    size_t first = 0;
    while (first < line_len && is_space_char(script[line_start + first])) first++;
    if (first < line_len && script[line_start + first] != '#') {
      char tokens[C265_MAX_TOKENS][C265_MAX_TOKEN_LEN];
      int nt = 0;
      if (tokenize_line(script + line_start, line_len, line_no, tokens, &nt, err, errcap) != 0)
        return -1;
      char *op = tokens[0];
      OpKind kind;
      if (strcmp(op, "new") == 0) kind = OP_NEW;
      else if (strcmp(op, "newNode") == 0) kind = OP_NEW_NODE;
      else if (strcmp(op, "destroyNode") == 0) kind = OP_DESTROY_NODE;
      else if (strcmp(op, "destroyChan") == 0) kind = OP_DESTROY_CHAN;
      else if (strcmp(op, "send") == 0) kind = OP_SEND;
      else if (strcmp(op, "recv") == 0) kind = OP_RECV;
      else if (strcmp(op, "close") == 0) kind = OP_CLOSE;
      else if (strcmp(op, "readySend") == 0) kind = OP_READY_SEND;
      else if (strcmp(op, "readyRecv") == 0) kind = OP_READY_RECV;
      else if (strcmp(op, "parkSend") == 0) kind = OP_PARK_SEND;
      else if (strcmp(op, "parkRecv") == 0) kind = OP_PARK_RECV;
      else if (strcmp(op, "attachNode") == 0) kind = OP_ATTACH_NODE;
      else if (strcmp(op, "cancelNode") == 0) kind = OP_CANCEL_NODE;
      else {
        snprintf(err, errcap, "line %d: unknown op '%s'", line_no, op);
        return -1;
      }
      if (n >= C265_MAX_STEPS) {
        snprintf(err, errcap, "line %d: script step overflow (max %d)", line_no, C265_MAX_STEPS);
        return -1;
      }
      ParsedOp *p = &ops[n];
      memset(p, 0, sizeof(*p));
      p->kind = kind;
      p->line = line_no;

      if (kind == OP_NEW) {
        if (nt != 2) {
          snprintf(err, errcap, "line %d: new expects exactly one capacity token", line_no);
          return -1;
        }
        if (new_seen) {
          snprintf(err, errcap, "line %d: duplicate new (one channel per script)", line_no);
          return -1;
        }
        if (n != 0) {
          snprintf(err, errcap, "line %d: new must be the first operation", line_no);
          return -1;
        }
        if (strcmp(tokens[1], "unbounded") == 0) {
          p->unbounded = 1;
          p->a = 0;
        } else {
          if (!parse_u64(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing capacity '%s'", line_no, tokens[1]);
            return -1;
          }
          p->unbounded = 0;
        }
        new_seen = 1;
        new_ok = p->unbounded || p->a != 0;
      } else {
        if (!new_seen) {
          snprintf(err, errcap, "line %d: first operation must be new", line_no);
          return -1;
        }
        if (!new_ok) {
          snprintf(err, errcap, "line %d: operation after failed new 0", line_no);
          return -1;
        }
        switch (kind) {
        case OP_NEW_NODE:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: newNode expects one node id", line_no);
            return -1;
          }
          if (!parse_u64(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed node id '%s'", line_no, tokens[1]);
            return -1;
          }
          if (node_count >= C265_MAX_NODES) {
            snprintf(err, errcap, "line %d: node table overflow (max %d)", line_no, C265_MAX_NODES);
            return -1;
          }
          if (node_id_in(node_ids, node_count, p->a)) {
            snprintf(err, errcap, "line %d: duplicate node id %llu", line_no,
                     (unsigned long long)p->a);
            return -1;
          }
          node_ids[node_count++] = p->a;
          break;
        case OP_DESTROY_NODE:
        case OP_PARK_SEND:
        case OP_PARK_RECV:
        case OP_CANCEL_NODE:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: %s expects one node id", line_no, op);
            return -1;
          }
          if (!parse_u64(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed node id '%s'", line_no, tokens[1]);
            return -1;
          }
          if (!node_id_in(node_ids, node_count, p->a)) {
            snprintf(err, errcap, "line %d: missing node handle %llu", line_no,
                     (unsigned long long)p->a);
            return -1;
          }
          break;
        case OP_ATTACH_NODE:
          if (nt != 3) {
            snprintf(err, errcap, "line %d: attachNode expects one node id and one waiter id",
                     line_no);
            return -1;
          }
          if (!parse_u64(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed node id '%s'", line_no, tokens[1]);
            return -1;
          }
          if (!node_id_in(node_ids, node_count, p->a)) {
            snprintf(err, errcap, "line %d: missing node handle %llu", line_no,
                     (unsigned long long)p->a);
            return -1;
          }
          if (!parse_id(tokens[2], &p->b)) {
            snprintf(err, errcap, "line %d: malformed or overflowing waiter id '%s'", line_no,
                     tokens[2]);
            return -1;
          }
          break;
        case OP_SEND:
          if (nt != 4) {
            snprintf(err, errcap, "line %d: send expects payload, credit and notice ids", line_no);
            return -1;
          }
          if (!parse_id(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing payload id '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          if (!parse_id(tokens[2], &p->b)) {
            snprintf(err, errcap, "line %d: malformed or overflowing credit id '%s'", line_no,
                     tokens[2]);
            return -1;
          }
          if (!parse_id(tokens[3], &p->c)) {
            snprintf(err, errcap, "line %d: malformed or overflowing notice id '%s'", line_no,
                     tokens[3]);
            return -1;
          }
          break;
        case OP_RECV:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: recv expects one waiter id", line_no);
            return -1;
          }
          if (!parse_id(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing waiter id '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          break;
        case OP_CLOSE:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: close expects one notice id", line_no);
            return -1;
          }
          if (!parse_id(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing notice id '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          break;
        case OP_DESTROY_CHAN:
        case OP_READY_SEND:
        case OP_READY_RECV:
          if (nt != 1) {
            snprintf(err, errcap, "line %d: %s takes no arguments", line_no, op);
            return -1;
          }
          break;
        case OP_NEW:
          break;
        }
      }
      n++;
    }
    pos = end;
    if (pos < len && script[pos] == '\n') {
      pos++;
      line_no++;
    }
  }
  if (n == 0) {
    snprintf(err, errcap, "empty script");
    return -1;
  }
  *n_out = n;
  return 0;
}

static NodeRec *find_node(Driver *d, uint64_t id) {
  for (int i = 0; i < d->node_count; i++) {
    if (d->nodes[i].id == id) return &d->nodes[i];
  }
  return NULL;
}

static int decode_scalar_nat(lean_object *o, uint64_t *out) {
  if (o == NULL || !lean_is_scalar(o)) return 0;
  *out = (uint64_t)lean_unbox(o);
  return 1;
}

static void sort_u64(uint64_t *xs, int n) {
  for (int i = 1; i < n; i++) {
    uint64_t v = xs[i];
    int j = i - 1;
    while (j >= 0 && xs[j] > v) {
      xs[j + 1] = xs[j];
      j--;
    }
    xs[j + 1] = v;
  }
}

static int collect_wake_list(lean_object *list, uint64_t *wakes, int *nw, Driver *d) {
  while (1) {
    unsigned tag = lean_obj_tag(list);
    if (tag == 0) return 0;
    if (tag != 1) {
      set_err(d, "unexpected List Waiter constructor tag %u", tag);
      return -1;
    }
    if (*nw >= C265_MAX_WAKES) {
      set_err(d, "wake list overflow (max %d)", C265_MAX_WAKES);
      return -1;
    }
    lean_object *head = lean_ctor_get(list, 0);
    uint64_t id = 0;
    if (!decode_scalar_nat(head, &id)) {
      set_err(d, "non-scalar waiter descriptor in returned wake list");
      return -1;
    }
    wakes[(*nw)++] = id;
    list = lean_ctor_get(list, 1);
  }
}

static const char *node_state_name(uint64_t state) {
  switch (state) {
  case 0: return "preparing";
  case 1: return "parked";
  case 2: return "taken";
  case 3: return "cancelled";
  case 4: return "done";
  default: return NULL;
  }
}

static int format_chan(Driver *d, FmtBuf *b) {
  if (d->chan == NULL) {
    fb_appendf(b, "-");
    return b->failed ? -1 : 0;
  }
  uint64_t cap_low = np_sync_test_chan_cap_low(d->chan);
  uint64_t cap_unbounded = np_sync_test_chan_cap_unbounded(d->chan);
  uint64_t ring_cap = np_sync_test_chan_ring_cap(d->chan);
  uint64_t size = np_sync_test_chan_size(d->chan);
  uint64_t head = np_sync_test_chan_head(d->chan);
  uint64_t tail = np_sync_test_chan_tail(d->chan);
  uint64_t closed = np_sync_test_chan_closed(d->chan);
  uint64_t destroyed = np_sync_test_chan_destroyed(d->chan);
  uint64_t senders = np_sync_test_chan_senders(d->chan);
  uint64_t receivers = np_sync_test_chan_receivers(d->chan);
  fb_appendf(b, "%llu:%llu:%llu:%llu:%llu:%llu:%llu:%llu:%llu:%llu:",
             (unsigned long long)cap_low, (unsigned long long)cap_unbounded,
             (unsigned long long)ring_cap, (unsigned long long)size,
             (unsigned long long)head, (unsigned long long)tail,
             (unsigned long long)closed, (unsigned long long)destroyed,
             (unsigned long long)senders, (unsigned long long)receivers);
  if (size > C265_MAX_BUFFER) {
    set_err(d, "buffer probe overflow: size=%llu exceeds %d", (unsigned long long)size,
            C265_MAX_BUFFER);
    return -1;
  }
  if (size == 0) {
    fb_appendf(b, "-");
  } else {
    for (uint64_t i = 0; i < size; i++) {
      lean_object *o = np_sync_test_chan_buffer_at(d->chan, i);
      if (o == NULL) {
        set_err(d, "buffer probe returned NULL for occupied logical slot %llu",
                (unsigned long long)i);
        return -1;
      }
      uint64_t pid = 0;
      if (!decode_scalar_nat(o, &pid)) {
        set_err(d, "non-scalar payload in channel buffer at logical slot %llu",
                (unsigned long long)i);
        return -1;
      }
      fb_appendf(b, "%s%llu", i == 0 ? "" : ",", (unsigned long long)pid);
    }
  }
  if (b->failed) {
    set_err(d, "channel trace formatting overflow");
    return -1;
  }
  return 0;
}

static int format_nodes(Driver *d, FmtBuf *b) {
  if (d->node_count == 0) {
    fb_appendf(b, "-");
    return b->failed ? -1 : 0;
  }
  int order[C265_MAX_NODES];
  for (int i = 0; i < d->node_count; i++) order[i] = i;
  for (int i = 1; i < d->node_count; i++) {
    int v = order[i];
    int j = i - 1;
    while (j >= 0 && d->nodes[order[j]].id > d->nodes[v].id) {
      order[j + 1] = order[j];
      j--;
    }
    order[j + 1] = v;
  }
  for (int k = 0; k < d->node_count; k++) {
    NodeRec *n = &d->nodes[order[k]];
    uint64_t state = np_sync_test_node_state(n->shell);
    const char *sname = node_state_name(state);
    if (sname == NULL) {
      set_err(d, "node %llu has unknown state %llu", (unsigned long long)n->id,
              (unsigned long long)state);
      return -1;
    }
    uint64_t has_waiter = np_sync_test_node_has_waiter(n->shell);
    lean_object *w = np_sync_test_node_waiter(n->shell);
    if ((has_waiter != 0) != (w != NULL)) {
      set_err(d, "node %llu waiter probes disagree (has_waiter=%llu)",
              (unsigned long long)n->id, (unsigned long long)has_waiter);
      return -1;
    }
    char waiter_buf[C265_FMT_SCALAR_BYTES];
    if (w != NULL) {
      uint64_t wid = 0;
      if (!decode_scalar_nat(w, &wid)) {
        set_err(d, "node %llu carries a non-scalar waiter descriptor",
                (unsigned long long)n->id);
        return -1;
      }
      snprintf(waiter_buf, sizeof(waiter_buf), "%llu", (unsigned long long)wid);
    } else {
      snprintf(waiter_buf, sizeof(waiter_buf), "none");
    }
    uint64_t linked = np_sync_test_node_linked(n->shell);
    uint64_t list_kind = np_sync_test_node_list_kind(n->shell);
    if (linked > 1) {
      set_err(d, "node %llu linked probe returned %llu", (unsigned long long)n->id,
              (unsigned long long)linked);
      return -1;
    }
    if (list_kind > 3) {
      set_err(d, "node %llu list_kind probe returned %llu", (unsigned long long)n->id,
              (unsigned long long)list_kind);
      return -1;
    }
    fb_appendf(b, "%s%llu@%s:%s:%llu:%llu", k == 0 ? "" : ",",
               (unsigned long long)n->id, sname, waiter_buf,
               (unsigned long long)linked, (unsigned long long)list_kind);
  }
  if (b->failed) {
    set_err(d, "node trace formatting overflow");
    return -1;
  }
  return 0;
}

static void cleanup_driver(Driver *d) {
  if (d->chan != NULL) {
    np_sync_chan_destroy(d->chan);
  }
  for (int i = 0; i < d->node_count; i++) {
    if (d->nodes[i].shell != NULL) {
      np_sync_node_destroy(d->nodes[i].shell);
    }
  }
  for (int i = 0; i < d->node_count; i++) {
    if (d->nodes[i].shell != NULL) {
      lean_dec(d->nodes[i].shell);
      d->nodes[i].shell = NULL;
    }
  }
  if (d->chan != NULL) {
    lean_dec(d->chan);
    d->chan = NULL;
  }
  d->node_count = 0;
}

/* Decode the capacity token into an owned Lean Nat: `unbounded` maps to 2^64. */
static lean_object *make_capacity_nat(const ParsedOp *p) {
  if (p->unbounded) {
    lean_object *max = lean_uint64_to_nat(UINT64_MAX);
    lean_object *above = lean_nat_succ(max);
    lean_dec(max);
    return above;
  }
  return lean_uint64_to_nat(p->a);
}

static int run_driver(const ParsedOp *ops, int n, TraceBuf *tb, char *err, size_t errcap) {
  Driver d;
  memset(&d, 0, sizeof(d));
  int failed = 0;
  for (int i = 0; i < n && !failed; i++) {
    const ParsedOp *p = &ops[i];
    int step = i + 1;
    const char *outcome = "ok";
    char outcome_buf[C265_FMT_SCALAR_BYTES];
    int has_value = 0;
    uint64_t value = 0;
    uint64_t wakes[C265_MAX_WAKES];
    int nw = 0;

    switch (p->kind) {
    case OP_NEW: {
      lean_object *cap = make_capacity_nat(p);
      lean_object *r = np_sync_chan_new(cap);
      if (lean_io_result_is_ok(r)) {
        d.chan = lean_io_result_take_value(r);
        outcome = "ok";
      } else {
        lean_object *e = lean_io_result_get_error(r);
        if (e == NULL || lean_is_scalar(e) || lean_ptr_tag(e) != C265_IO_ERROR_USER_ERROR_TAG) {
          set_err(&d, "new capacity refused with an unexpected IO error class");
          lean_dec(r);
          failed = 1;
          break;
        }
        lean_dec(r);
        outcome = "err";
      }
      break;
    }
    case OP_NEW_NODE: {
      lean_object *r = np_sync_node_new();
      if (!lean_io_result_is_ok(r)) {
        set_err(&d, "newNode failed with an IO error");
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_object *shell = lean_io_result_take_value(r);
      if (d.node_count >= C265_MAX_NODES) {
        set_err(&d, "node table overflow");
        lean_dec(shell);
        failed = 1;
        break;
      }
      d.nodes[d.node_count].id = p->a;
      d.nodes[d.node_count].shell = shell;
      d.node_count++;
      outcome = "ok";
      break;
    }
    case OP_DESTROY_NODE: {
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      np_sync_node_destroy(node->shell);
      outcome = "ok";
      break;
    }
    case OP_DESTROY_CHAN: {
      if (d.chan == NULL) {
        set_err(&d, "internal: destroyChan without channel");
        failed = 1;
        break;
      }
      np_sync_chan_destroy(d.chan);
      outcome = "ok";
      break;
    }
    case OP_SEND: {
      lean_object *v = lean_uint64_to_nat(p->a);
      lean_object *r = np_sync_chan_try_send(d.chan, v);
      lean_dec(v);
      unsigned tag = lean_obj_tag(r);
      if (tag == 0) {
        outcome = "closed";
      } else if (tag == 2) {
        outcome = "full";
      } else if (tag == 1) {
        outcome = "sent";
      } else if (tag == 3) {
        outcome = "sent";
        lean_object *wakees = lean_ctor_get(r, 0);
        if (collect_wake_list(wakees, wakes, &nw, &d) != 0) {
          lean_dec(r);
          failed = 1;
          break;
        }
      } else {
        set_err(&d, "unexpected send result tag %u", tag);
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_dec(r);
      break;
    }
    case OP_RECV: {
      lean_object *r = np_sync_chan_try_recv(d.chan);
      unsigned tag = lean_obj_tag(r);
      if (tag == 0) {
        outcome = "value";
        lean_object *v = lean_ctor_get(r, 0);
        if (!decode_scalar_nat(v, &value)) {
          set_err(&d, "non-scalar received payload");
          lean_dec(r);
          failed = 1;
          break;
        }
        has_value = 1;
      } else if (tag == 1) {
        outcome = "value";
        lean_object *v = lean_ctor_get(r, 0);
        if (!decode_scalar_nat(v, &value)) {
          set_err(&d, "non-scalar received payload");
          lean_dec(r);
          failed = 1;
          break;
        }
        has_value = 1;
        lean_object *wakees = lean_ctor_get(r, 1);
        if (collect_wake_list(wakees, wakes, &nw, &d) != 0) {
          lean_dec(r);
          failed = 1;
          break;
        }
      } else if (tag == 2) {
        outcome = "empty";
      } else if (tag == 3) {
        outcome = "closed";
      } else {
        set_err(&d, "unexpected recv result tag %u", tag);
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_dec(r);
      break;
    }
    case OP_CLOSE: {
      lean_object *r = np_sync_chan_close(d.chan);
      if (collect_wake_list(r, wakes, &nw, &d) != 0) {
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_dec(r);
      outcome = "ok";
      break;
    }
    case OP_READY_SEND: {
      np_sync_chan_lock(d.chan);
      uint8_t v = np_sync_chan_send_ready_locked(d.chan);
      np_sync_chan_unlock(d.chan);
      if (v > 2) {
        set_err(&d, "unexpected readySend code %u", (unsigned)v);
        failed = 1;
        break;
      }
      snprintf(outcome_buf, sizeof(outcome_buf), "%u", (unsigned)v);
      outcome = outcome_buf;
      break;
    }
    case OP_READY_RECV: {
      np_sync_chan_lock(d.chan);
      uint8_t v = np_sync_chan_recv_ready_locked(d.chan);
      np_sync_chan_unlock(d.chan);
      if (v > 2) {
        set_err(&d, "unexpected readyRecv code %u", (unsigned)v);
        failed = 1;
        break;
      }
      snprintf(outcome_buf, sizeof(outcome_buf), "%u", (unsigned)v);
      outcome = outcome_buf;
      break;
    }
    case OP_PARK_SEND:
    case OP_PARK_RECV: {
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      np_sync_chan_lock(d.chan);
      uint8_t v = p->kind == OP_PARK_SEND
                      ? np_sync_chan_park_send_locked(d.chan, node->shell)
                      : np_sync_chan_park_recv_locked(d.chan, node->shell);
      np_sync_chan_unlock(d.chan);
      if (v == 0) outcome = "parked";
      else if (v == 1) outcome = "refused";
      else if (v == 2) outcome = "closed";
      else {
        set_err(&d, "unexpected park code %u", (unsigned)v);
        failed = 1;
        break;
      }
      break;
    }
    case OP_ATTACH_NODE: {
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      lean_object *waiter = lean_uint64_to_nat(p->b);
      uint8_t v = np_sync_chan_attach_node(d.chan, node->shell, waiter);
      if (v == 1) outcome = "stored";
      else if (v == 0) outcome = "dropped";
      else {
        set_err(&d, "unexpected attach code %u", (unsigned)v);
        failed = 1;
        break;
      }
      break;
    }
    case OP_CANCEL_NODE: {
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      lean_object *r = np_sync_chan_cancel_node(d.chan, node->shell);
      unsigned tag = lean_obj_tag(r);
      if (tag == 0) {
        outcome = "none";
      } else if (tag == 1) {
        lean_object *w = lean_ctor_get(r, 0);
        uint64_t wid = 0;
        if (!decode_scalar_nat(w, &wid)) {
          set_err(&d, "cancelNode returned a non-scalar waiter descriptor");
          lean_dec(r);
          failed = 1;
          break;
        }
        snprintf(outcome_buf, sizeof(outcome_buf), "%llu", (unsigned long long)wid);
        outcome = outcome_buf;
      } else {
        set_err(&d, "unexpected cancelNode option tag %u", tag);
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_dec(r);
      break;
    }
    }

    if (failed) break;

    sort_u64(wakes, nw);
    char wakes_buf[C265_FMT_WAKES_BYTES];
    if (nw == 0) {
      snprintf(wakes_buf, sizeof(wakes_buf), "-");
    } else {
      size_t off = 0;
      for (int k = 0; k < nw; k++) {
        int wrote = snprintf(wakes_buf + off, sizeof(wakes_buf) - off, "%s%llu",
                             k == 0 ? "" : ",", (unsigned long long)wakes[k]);
        if (wrote < 0 || (size_t)wrote >= sizeof(wakes_buf) - off) {
          set_err(&d, "wake list trace formatting overflow");
          failed = 1;
          break;
        }
        off += (size_t)wrote;
      }
      if (failed) break;
    }

    char chan_data[C265_FMT_CHAN_BYTES];
    FmtBuf chan_buf;
    fb_init(&chan_buf, chan_data, sizeof(chan_data));
    if (format_chan(&d, &chan_buf) != 0) {
      failed = 1;
      break;
    }
    char nodes_data[C265_FMT_NODES_BYTES];
    FmtBuf nodes_buf;
    fb_init(&nodes_buf, nodes_data, sizeof(nodes_data));
    if (format_nodes(&d, &nodes_buf) != 0) {
      failed = 1;
      break;
    }
    char value_buf[C265_FMT_SCALAR_BYTES];
    if (has_value) snprintf(value_buf, sizeof(value_buf), "%llu", (unsigned long long)value);
    else snprintf(value_buf, sizeof(value_buf), "-");
    size_t record_start = tb->len;
    tb_appendf(tb, "trace|step=%d|op=%s|outcome=%s|value=%s|wakes=%s|chan=%s|nodes=%s\n",
               step, op_name(p->kind), outcome, value_buf, wakes_buf,
               chan_buf.data, nodes_buf.data);
    if (tb->failed) {
      set_err(&d, "trace buffer overflow");
      failed = 1;
      break;
    }
    if (tb->len - record_start > C265_MAX_TRACE_LINE_BYTES) {
      set_err(&d, "trace record overflow (exceeds %d bytes)", C265_MAX_TRACE_LINE_BYTES);
      failed = 1;
      break;
    }
  }
  if (failed) {
    size_t ncopy = sizeof(d.err) - 1;
    memcpy(err, d.err, ncopy);
    err[ncopy] = '\0';
    if (err[0] == '\0') snprintf(err, errcap, "driver setup failure");
  }
  cleanup_driver(&d);
  return failed ? -1 : 0;
}

/* Called from the temporary Lean harness: `c265TraceScript : String -> IO String`. */
LEAN_EXPORT lean_object *c265_trace_script(b_lean_obj_arg script_arg) {
  size_t len = lean_string_size(script_arg);
  if (len == 0) return driver_io_error("c265 setup: empty Lean String object");
  len -= 1; /* exclude the terminating NUL */
  const char *script = lean_string_cstr(script_arg);

  ParsedOp ops[C265_MAX_STEPS];
  int n = 0;
  char parse_err[256];
  parse_err[0] = '\0';
  if (parse_script(script, len, ops, &n, parse_err, sizeof(parse_err)) != 0) {
    char msg[512];
    snprintf(msg, sizeof(msg), "c265 script setup error: %s", parse_err);
    return driver_io_error(msg);
  }

  TraceBuf tb;
  tb_init(&tb);
  if (tb.data == NULL) return driver_io_error("c265 setup: trace buffer allocation failed");

  char run_err[256];
  run_err[0] = '\0';
  if (run_driver(ops, n, &tb, run_err, sizeof(run_err)) != 0) {
    tb_free(&tb);
    char msg[512];
    snprintf(msg, sizeof(msg), "c265 driver setup error: %s", run_err);
    return driver_io_error(msg);
  }
  if (tb.failed || tb.data == NULL) {
    tb_free(&tb);
    return driver_io_error("c265 driver setup error: trace buffer overflow");
  }
  lean_object *out = lean_mk_string(tb.data);
  tb_free(&tb);
  return lean_io_result_mk_ok(out);
}
