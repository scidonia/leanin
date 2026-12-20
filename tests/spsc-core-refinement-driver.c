/* Test-only C trace driver for the native lane-handoff SPSC ring operations.
 *
 * The driver is called from a temporary Lean differential harness through
 * `spsc_spr_trace_script`. It parses one line-based script, executes each operation against the
 * real exported `np_spsc_*` C ABI linked from a temporary `-DNATIVE_SYNC_TEST` build of
 * `c/lane_handoff_spsc.c`, observes ring state through public queries and the read-only
 * `np_spsc_test_*` probes, and returns one canonical `trace|...` line per step as a Lean `String`
 * (or an `IO.userError` for an invalid script or an unexpected runtime result).
 *
 * Assumptions and limits:
 *   - single-threaded and serialized: the script order is the sole operation order, under the
 *     ordered-atomic operations as written in `c/lane_handoff_spsc.c`; no concurrency, weak
 *     memory, linearizability, progress or fairness property is tested;
 *   - payload values are scalar Lean `Nat` values bounded by `LEAN_MAX_SMALL_NAT`, constructed
 *     and decoded through the pinned Lean C API; no boxed ownership, mark, reference-count or
 *     finalizer behaviour is claimed here;
 *   - the driver does not inject eventfd faults; `offer`, `close` and `cancel` use the delivered
 *     kick path and `drainWake` uses the real nonblocking eventfd read, so the model's `.failed`
 *     kick and read fault transitions are not exercised by this driver;
 *   - tested on Linux x86_64 with the repository's pinned Lean toolchain and headers; no other
 *     platform, compiler or ABI compatibility is claimed;
 *   - queued payload ids are read in logical head-to-tail order through `np_spsc_test_slot_at`,
 *     endpoint owners through `np_spsc_test_ep_owner`, and geometry through the read-only probes;
 *   - no threads, clocks, entropy, file I/O or network are used;
 *   - scripts and traces are bounded: at most 512 script steps, 8 tokens per line of at most 63
 *     bytes, scalar payload ids of at most 19 decimal digits, capacity and owner u64 tokens of
 *     at most 20 decimal digits, and at most 256 queued ids in one observation. One record is at
 *     most 8192 bytes and the whole trace at most 4 MiB (`512 * 8192` bytes). Any malformed
 *     formatter value, overflow or truncation fails as a setup error returned through
 *     `IO.userError`; it is never silently truncated or treated as a pass.
 *
 * The driver supplies empirical C-to-concrete-model trace conformance evidence on bounded scripts
 * under the stated assumptions only. It is not a C-source proof, not a refinement from C semantics
 * or Lean ABI/compiler correspondence, not a weak-memory proof, not a linearizability, progress or
 * fairness proof, not concurrent or interleaved-schedule coverage, and it discharges none of the
 * eight obligations (all remain undischarged).
 */

#include <lean/lean.h>

#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Real exported operations from the test-native build of c/lane_handoff_spsc.c. */
extern lean_object *np_spsc_new(uint64_t capacity);
extern lean_object *np_spsc_attach_producer(b_lean_obj_arg ring_arg, uint64_t owner);
extern lean_object *np_spsc_attach_consumer(b_lean_obj_arg ring_arg, uint64_t owner);
extern uint8_t np_spsc_phase(b_lean_obj_arg ring_arg);
extern uint64_t np_spsc_queued(b_lean_obj_arg ring_arg);
extern uint8_t np_spsc_cancelled(b_lean_obj_arg ring_arg);
extern uint8_t np_spsc_wake_failed(b_lean_obj_arg ring_arg);
extern uint8_t np_spsc_try_offer(b_lean_obj_arg producer_arg, uint64_t owner,
                                 b_lean_obj_arg item_arg);
extern uint8_t np_spsc_close(b_lean_obj_arg producer_arg, uint64_t owner);
extern uint8_t np_spsc_cancel(b_lean_obj_arg producer_arg, uint64_t owner);
extern lean_object *np_spsc_try_take(b_lean_obj_arg consumer_arg, uint64_t owner);
extern uint8_t np_spsc_arm(b_lean_obj_arg consumer_arg, uint64_t owner);
extern uint8_t np_spsc_try_drain_wake(b_lean_obj_arg consumer_arg, uint64_t owner);

/* Test-only read-only probes available only under -DNATIVE_SYNC_TEST. */
extern uint64_t np_spsc_test_capacity(b_lean_obj_arg ring_arg);
extern uint64_t np_spsc_test_head(b_lean_obj_arg ring_arg);
extern uint64_t np_spsc_test_tail(b_lean_obj_arg ring_arg);
extern uint64_t np_spsc_test_armed(b_lean_obj_arg ring_arg);
extern lean_object *np_spsc_test_slot_at(b_lean_obj_arg ring_arg, uint64_t logical_index);
extern uint64_t np_spsc_test_ep_owner(b_lean_obj_arg ep_arg);

#define SPR_MAX_STEPS 512
#define SPR_MAX_TOKENS 8
#define SPR_MAX_TOKEN_LEN 64
#define SPR_MAX_QUEUED 256
#define SPR_MAX_U64_DIGITS 20
#define SPR_MAX_SCALAR_DIGITS 19
#define SPR_MAX_ID ((uint64_t)(LEAN_MAX_SMALL_NAT))
/* 7 spsc fields plus up to 256 queued ids (256 * 19 digits + 255 commas). */
#define SPR_FMT_SPSC_BYTES 5400
#define SPR_FMT_OWNERS_BYTES 64
#define SPR_FMT_SCALAR_BYTES 32
#define SPR_MAX_TRACE_LINE_BYTES 8192
#define SPR_MAX_TRACE_BYTES ((size_t)SPR_MAX_STEPS * (size_t)SPR_MAX_TRACE_LINE_BYTES)
/* Constructor index of `IO.Error.userError` in the pinned Lean ABI. */
#define SPR_IO_ERROR_USER_ERROR_TAG 18u

typedef enum {
  OP_NEW,
  OP_ATTACH_PRODUCER,
  OP_ATTACH_CONSUMER,
  OP_OFFER,
  OP_TAKE,
  OP_ARM,
  OP_DRAIN_WAKE,
  OP_CLOSE,
  OP_CANCEL
} OpKind;

static const char *op_name(OpKind kind) {
  switch (kind) {
  case OP_NEW: return "new";
  case OP_ATTACH_PRODUCER: return "attachProducer";
  case OP_ATTACH_CONSUMER: return "attachConsumer";
  case OP_OFFER: return "offer";
  case OP_TAKE: return "take";
  case OP_ARM: return "arm";
  case OP_DRAIN_WAKE: return "drainWake";
  case OP_CLOSE: return "close";
  case OP_CANCEL: return "cancel";
  }
  return "?";
}

typedef struct {
  OpKind kind;
  int line;
  uint64_t a;
  uint64_t b;
} ParsedOp;

typedef struct {
  lean_object *ring;
  lean_object *producer;
  lean_object *consumer;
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
  tb->cap = SPR_MAX_TRACE_BYTES;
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

static int is_space_char(char c) {
  return c == ' ' || c == '\t' || c == '\r';
}

static int all_digits(const char *s, size_t max_digits) {
  if (s == NULL || *s == '\0') return 0;
  size_t n = 0;
  for (const char *p = s; *p != '\0'; p++) {
    if (*p < '0' || *p > '9') return 0;
    n++;
  }
  if (n == 0 || n > max_digits) return 0;
  return 1;
}

static int parse_u64_digits(const char *s, size_t max_digits, uint64_t *out) {
  if (!all_digits(s, max_digits)) return 0;
  uint64_t v = 0;
  for (const char *p = s; *p != '\0'; p++) {
    uint64_t digit = (uint64_t)(*p - '0');
    if (v > (UINT64_MAX - digit) / 10) return 0;
    v = v * 10 + digit;
  }
  *out = v;
  return 1;
}

static int parse_id(const char *s, uint64_t *out) {
  if (!parse_u64_digits(s, SPR_MAX_SCALAR_DIGITS, out)) return 0;
  return *out <= SPR_MAX_ID;
}

static int spsc_capacity_ok(uint64_t capacity) {
  return capacity > 0 && capacity < ((uint64_t)1 << 62) &&
         (capacity & (capacity - 1)) == 0;
}

/* Split one line into whitespace-separated tokens; 0 ok, -1 error (message in err). */
static int tokenize_line(const char *line, size_t len, int line_no,
                         char tokens[SPR_MAX_TOKENS][SPR_MAX_TOKEN_LEN], int *nt_out,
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
    if (tlen >= SPR_MAX_TOKEN_LEN) {
      snprintf(err, errcap, "line %d: token exceeds %d bytes", line_no, SPR_MAX_TOKEN_LEN - 1);
      return -1;
    }
    if (nt >= SPR_MAX_TOKENS) {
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

typedef struct {
  int new_seen;
  int new_ok;
  int producer_attached;
  int consumer_attached;
  uint64_t producer_owner;
  int phase_open;
  int steps;
} ParseState;

static int parse_script(const char *script, size_t len, ParsedOp *ops, int *n_out,
                        char *err, size_t errcap) {
  ParseState st;
  memset(&st, 0, sizeof(st));
  st.new_seen = 0;
  st.new_ok = 0;
  st.producer_attached = 0;
  st.consumer_attached = 0;
  st.producer_owner = 0;
  st.phase_open = 1;
  st.steps = 0;

  size_t pos = 0;
  int line_no = 1;
  while (pos < len) {
    size_t end = pos;
    while (end < len && script[end] != '\n') end++;
    size_t line_start = pos;
    size_t line_len = end - line_start;
    size_t first = 0;
    while (first < line_len && is_space_char(script[line_start + first])) first++;
    if (first < line_len && script[line_start + first] != '#') {
      char tokens[SPR_MAX_TOKENS][SPR_MAX_TOKEN_LEN];
      int nt = 0;
      if (tokenize_line(script + line_start, line_len, line_no, tokens, &nt, err, errcap) != 0)
        return -1;
      if (nt == 0) {
        snprintf(err, errcap, "line %d: empty operation", line_no);
        return -1;
      }
      char *op = tokens[0];
      OpKind kind;
      if (strcmp(op, "new") == 0) kind = OP_NEW;
      else if (strcmp(op, "attachProducer") == 0) kind = OP_ATTACH_PRODUCER;
      else if (strcmp(op, "attachConsumer") == 0) kind = OP_ATTACH_CONSUMER;
      else if (strcmp(op, "offer") == 0) kind = OP_OFFER;
      else if (strcmp(op, "take") == 0) kind = OP_TAKE;
      else if (strcmp(op, "arm") == 0) kind = OP_ARM;
      else if (strcmp(op, "drainWake") == 0) kind = OP_DRAIN_WAKE;
      else if (strcmp(op, "close") == 0) kind = OP_CLOSE;
      else if (strcmp(op, "cancel") == 0) kind = OP_CANCEL;
      else {
        snprintf(err, errcap, "line %d: unknown op '%s'", line_no, op);
        return -1;
      }
      if (st.steps >= SPR_MAX_STEPS) {
        snprintf(err, errcap, "line %d: script step overflow (max %d)", line_no, SPR_MAX_STEPS);
        return -1;
      }
      ParsedOp *p = &ops[st.steps];
      memset(p, 0, sizeof(*p));
      p->kind = kind;
      p->line = line_no;

      if (kind == OP_NEW) {
        if (nt != 2) {
          snprintf(err, errcap, "line %d: new expects exactly one capacity token", line_no);
          return -1;
        }
        if (st.new_seen) {
          snprintf(err, errcap, "line %d: duplicate new (one ring per script)", line_no);
          return -1;
        }
        if (st.steps != 0) {
          snprintf(err, errcap, "line %d: new must be the first operation", line_no);
          return -1;
        }
        if (!parse_u64_digits(tokens[1], SPR_MAX_U64_DIGITS, &p->a)) {
          snprintf(err, errcap, "line %d: malformed or overflowing capacity '%s'", line_no,
                   tokens[1]);
          return -1;
        }
        st.new_seen = 1;
        st.new_ok = spsc_capacity_ok(p->a);
      } else {
        if (!st.new_seen) {
          snprintf(err, errcap, "line %d: first operation must be new", line_no);
          return -1;
        }
        if (!st.new_ok) {
          snprintf(err, errcap, "line %d: operation after failed new", line_no);
          return -1;
        }
        switch (kind) {
        case OP_ATTACH_PRODUCER:
        case OP_ATTACH_CONSUMER: {
          if (nt != 2) {
            snprintf(err, errcap, "line %d: %s expects one owner", line_no, op);
            return -1;
          }
          if (!parse_u64_digits(tokens[1], SPR_MAX_U64_DIGITS, &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing owner '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          if (kind == OP_ATTACH_PRODUCER) {
            if (st.phase_open && !st.producer_attached) {
              st.producer_attached = 1;
              st.producer_owner = p->a;
            }
          } else {
            if (st.phase_open && !st.consumer_attached) {
              st.consumer_attached = 1;
            }
          }
          break;
        }
        case OP_OFFER: {
          if (nt != 3) {
            snprintf(err, errcap, "line %d: offer expects one payload id and one owner", line_no);
            return -1;
          }
          if (!parse_id(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing payload id '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          if (!parse_u64_digits(tokens[2], SPR_MAX_U64_DIGITS, &p->b)) {
            snprintf(err, errcap, "line %d: malformed or overflowing owner '%s'", line_no,
                     tokens[2]);
            return -1;
          }
          if (!st.producer_attached) {
            snprintf(err, errcap, "line %d: missing producer attach handle", line_no);
            return -1;
          }
          break;
        }
        case OP_TAKE:
        case OP_ARM:
        case OP_DRAIN_WAKE: {
          if (nt != 2) {
            snprintf(err, errcap, "line %d: %s expects one owner", line_no, op);
            return -1;
          }
          if (!parse_u64_digits(tokens[1], SPR_MAX_U64_DIGITS, &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing owner '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          if (!st.consumer_attached) {
            snprintf(err, errcap, "line %d: missing consumer attach handle", line_no);
            return -1;
          }
          break;
        }
        case OP_CLOSE:
        case OP_CANCEL: {
          if (nt != 2) {
            snprintf(err, errcap, "line %d: %s expects one owner", line_no, op);
            return -1;
          }
          if (!parse_u64_digits(tokens[1], SPR_MAX_U64_DIGITS, &p->a)) {
            snprintf(err, errcap, "line %d: malformed or overflowing owner '%s'", line_no,
                     tokens[1]);
            return -1;
          }
          if (!st.producer_attached) {
            snprintf(err, errcap, "line %d: missing producer attach handle", line_no);
            return -1;
          }
          if (st.phase_open && p->a == st.producer_owner) st.phase_open = 0;
          break;
        }
        case OP_NEW:
          break;
        }
      }
      st.steps++;
    }
    pos = end;
    if (pos < len && script[pos] == '\n') {
      pos++;
      line_no++;
    }
  }
  if (st.steps == 0) {
    snprintf(err, errcap, "empty script");
    return -1;
  }
  *n_out = st.steps;
  return 0;
}

static int decode_scalar_nat(lean_object *o, uint64_t *out) {
  if (o == NULL || !lean_is_scalar(o)) return 0;
  *out = (uint64_t)lean_unbox(o);
  return 1;
}

static const char *phase_name(uint8_t phase) {
  switch (phase) {
  case 0: return "open";
  case 1: return "closing";
  case 2: return "closed";
  default: return NULL;
  }
}

static int format_spsc(Driver *d, FmtBuf *b) {
  if (d->ring == NULL) {
    fb_appendf(b, "-");
    return b->failed ? -1 : 0;
  }
  uint64_t capacity = np_spsc_test_capacity(d->ring);
  uint64_t head = np_spsc_test_head(d->ring);
  uint64_t tail = np_spsc_test_tail(d->ring);
  uint64_t armed = np_spsc_test_armed(d->ring);
  uint8_t phase = np_spsc_phase(d->ring);
  uint8_t cancelled = np_spsc_cancelled(d->ring);
  uint8_t wake_failed = np_spsc_wake_failed(d->ring);
  uint64_t queued = np_spsc_queued(d->ring);
  const char *pname = phase_name(phase);
  if (pname == NULL) {
    set_err(d, "ring phase probe returned unknown code %u", (unsigned)phase);
    return -1;
  }
  if (armed > 1) {
    set_err(d, "ring armed probe returned %llu", (unsigned long long)armed);
    return -1;
  }
  if (cancelled > 1 || wake_failed > 1) {
    set_err(d, "ring flag probe returned cancelled=%u wakeFailed=%u", (unsigned)cancelled,
            (unsigned)wake_failed);
    return -1;
  }
  if (queued > capacity) {
    set_err(d, "queued probe %llu exceeds capacity %llu", (unsigned long long)queued,
            (unsigned long long)capacity);
    return -1;
  }
  if (queued > SPR_MAX_QUEUED) {
    set_err(d, "queued observation %llu exceeds trace bound %d", (unsigned long long)queued,
            SPR_MAX_QUEUED);
    return -1;
  }
  fb_appendf(b, "%llu:%llu:%llu:%llu:%s:%u:%u:", (unsigned long long)capacity,
             (unsigned long long)head, (unsigned long long)tail, (unsigned long long)armed,
             pname, (unsigned)cancelled, (unsigned)wake_failed);
  if (queued == 0) {
    fb_appendf(b, "-");
  } else {
    for (uint64_t i = 0; i < queued; i++) {
      lean_object *slot = np_spsc_test_slot_at(d->ring, i);
      if (slot == NULL) {
        set_err(d, "slot probe returned NULL for occupied logical index %llu",
                (unsigned long long)i);
        return -1;
      }
      uint64_t pid = 0;
      if (!decode_scalar_nat(slot, &pid)) {
        set_err(d, "non-scalar payload in slot at logical index %llu", (unsigned long long)i);
        return -1;
      }
      fb_appendf(b, "%s%llu", i == 0 ? "" : ",", (unsigned long long)pid);
    }
  }
  if (b->failed) {
    set_err(d, "spsc trace formatting overflow");
    return -1;
  }
  return 0;
}

static int format_owners(Driver *d, FmtBuf *b) {
  char prod[SPR_FMT_SCALAR_BYTES];
  char cons[SPR_FMT_SCALAR_BYTES];
  if (d->producer != NULL) {
    uint64_t owner = np_spsc_test_ep_owner(d->producer);
    snprintf(prod, sizeof(prod), "%llu", (unsigned long long)owner);
  } else {
    snprintf(prod, sizeof(prod), "none");
  }
  if (d->consumer != NULL) {
    uint64_t owner = np_spsc_test_ep_owner(d->consumer);
    snprintf(cons, sizeof(cons), "%llu", (unsigned long long)owner);
  } else {
    snprintf(cons, sizeof(cons), "none");
  }
  fb_appendf(b, "%s:%s", prod, cons);
  if (b->failed) {
    set_err(d, "owners trace formatting overflow");
    return -1;
  }
  return 0;
}

static void cleanup_driver(Driver *d) {
  if (d->producer != NULL) {
    lean_dec(d->producer);
    d->producer = NULL;
  }
  if (d->consumer != NULL) {
    lean_dec(d->consumer);
    d->consumer = NULL;
  }
  if (d->ring != NULL) {
    lean_dec(d->ring);
    d->ring = NULL;
  }
}

/* Attach one endpoint, keeping an owned endpoint shell on the attached outcome. */
static int attach_endpoint(Driver *d, bool producer, uint64_t owner, const char **outcome) {
  lean_object *r = producer ? np_spsc_attach_producer(d->ring, owner)
                            : np_spsc_attach_consumer(d->ring, owner);
  if (!lean_io_result_is_ok(r)) {
    set_err(d, "attach returned an IO error");
    lean_dec(r);
    return -1;
  }
  lean_object *v = lean_io_result_take_value(r);
  unsigned tag = lean_obj_tag(v);
  if (tag == 0) {
    lean_object *ep = lean_ctor_get(v, 0);
    if (ep == NULL) {
      set_err(d, "attached result carries a NULL endpoint");
      lean_dec(v);
      return -1;
    }
    lean_inc(ep);
    lean_dec(v);
    if (producer) {
      if (d->producer != NULL) {
        set_err(d, "duplicate producer endpoint attach");
        lean_dec(ep);
        return -1;
      }
      d->producer = ep;
    } else {
      if (d->consumer != NULL) {
        set_err(d, "duplicate consumer endpoint attach");
        lean_dec(ep);
        return -1;
      }
      d->consumer = ep;
    }
    *outcome = "attached";
    return 0;
  }
  lean_dec(v);
  if (tag == 1) {
    *outcome = "alreadyAttached";
    return 0;
  }
  if (tag == 2) {
    *outcome = "closed";
    return 0;
  }
  set_err(d, "unexpected attach result tag %u", tag);
  return -1;
}

static int run_driver(const ParsedOp *ops, int n, TraceBuf *tb, char *err, size_t errcap) {
  Driver d;
  memset(&d, 0, sizeof(d));
  int failed = 0;
  for (int i = 0; i < n && !failed; i++) {
    const ParsedOp *p = &ops[i];
    int step = i + 1;
    const char *outcome = "ok";
    int has_value = 0;
    uint64_t value = 0;

    switch (p->kind) {
    case OP_NEW: {
      lean_object *r = np_spsc_new(p->a);
      if (lean_io_result_is_ok(r)) {
        d.ring = lean_io_result_take_value(r);
        outcome = "ok";
      } else {
        lean_object *e = lean_io_result_get_error(r);
        if (e == NULL || lean_is_scalar(e) || lean_ptr_tag(e) != SPR_IO_ERROR_USER_ERROR_TAG) {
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
    case OP_ATTACH_PRODUCER: {
      if (attach_endpoint(&d, true, p->a, &outcome) != 0) {
        failed = 1;
        break;
      }
      break;
    }
    case OP_ATTACH_CONSUMER: {
      if (attach_endpoint(&d, false, p->a, &outcome) != 0) {
        failed = 1;
        break;
      }
      break;
    }
    case OP_OFFER: {
      lean_object *item = lean_uint64_to_nat(p->a);
      uint8_t tag = np_spsc_try_offer(d.producer, p->b, item);
      lean_dec(item);
      switch (tag) {
      case 0: outcome = "accepted"; break;
      case 1: outcome = "full"; break;
      case 2: outcome = "closed"; break;
      case 3: outcome = "wrongOwner"; break;
      case 4: outcome = "wakeFailed"; break;
      default:
        set_err(&d, "unexpected offer result tag %u", (unsigned)tag);
        failed = 1;
        break;
      }
      break;
    }
    case OP_TAKE: {
      lean_object *r = np_spsc_try_take(d.consumer, p->a);
      unsigned tag = lean_obj_tag(r);
      if (tag == 0) {
        lean_object *v = lean_ctor_get(r, 0);
        if (!decode_scalar_nat(v, &value)) {
          set_err(&d, "non-scalar received payload");
          lean_dec(r);
          failed = 1;
          break;
        }
        has_value = 1;
        outcome = "item";
      } else if (tag == 1) {
        outcome = "empty";
      } else if (tag == 2) {
        outcome = "closed";
      } else if (tag == 3) {
        outcome = "wrongOwner";
      } else {
        set_err(&d, "unexpected take result tag %u", tag);
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_dec(r);
      break;
    }
    case OP_ARM: {
      uint8_t tag = np_spsc_arm(d.consumer, p->a);
      switch (tag) {
      case 0: outcome = "armed"; break;
      case 1: outcome = "drain"; break;
      case 2: outcome = "closed"; break;
      case 3: outcome = "wrongOwner"; break;
      case 4: outcome = "wakeFailed"; break;
      default:
        set_err(&d, "unexpected arm result tag %u", (unsigned)tag);
        failed = 1;
        break;
      }
      break;
    }
    case OP_DRAIN_WAKE: {
      uint8_t tag = np_spsc_try_drain_wake(d.consumer, p->a);
      switch (tag) {
      case 0: outcome = "noWake"; break;
      case 1: outcome = "woke"; break;
      case 2: outcome = "wrongOwner"; break;
      case 3: outcome = "wakeFailed"; break;
      default:
        set_err(&d, "unexpected drainWake result tag %u", (unsigned)tag);
        failed = 1;
        break;
      }
      break;
    }
    case OP_CLOSE:
    case OP_CANCEL: {
      uint8_t tag = p->kind == OP_CLOSE ? np_spsc_close(d.producer, p->a)
                                        : np_spsc_cancel(d.producer, p->a);
      switch (tag) {
      case 0: outcome = "cut"; break;
      case 1: outcome = "alreadyCut"; break;
      case 2: outcome = "wrongOwner"; break;
      case 3: outcome = "wakeFailed"; break;
      default:
        set_err(&d, "unexpected cut result tag %u", (unsigned)tag);
        failed = 1;
        break;
      }
      break;
    }
    }

    if (failed) break;

    char spsc_data[SPR_FMT_SPSC_BYTES];
    FmtBuf spsc_buf;
    fb_init(&spsc_buf, spsc_data, sizeof(spsc_data));
    if (format_spsc(&d, &spsc_buf) != 0) {
      failed = 1;
      break;
    }
    char owners_data[SPR_FMT_OWNERS_BYTES];
    FmtBuf owners_buf;
    fb_init(&owners_buf, owners_data, sizeof(owners_data));
    if (format_owners(&d, &owners_buf) != 0) {
      failed = 1;
      break;
    }
    char value_buf[SPR_FMT_SCALAR_BYTES];
    if (has_value) {
      snprintf(value_buf, sizeof(value_buf), "%llu", (unsigned long long)value);
    } else {
      snprintf(value_buf, sizeof(value_buf), "-");
    }
    size_t record_start = tb->len;
    tb_appendf(tb,
               "trace|step=%d|op=%s|outcome=%s|value=%s|spsc=%s|owners=%s|done=1\n",
               step, op_name(p->kind), outcome, value_buf, spsc_buf.data, owners_buf.data);
    if (tb->failed) {
      set_err(&d, "trace buffer overflow");
      failed = 1;
      break;
    }
    if (tb->len - record_start > SPR_MAX_TRACE_LINE_BYTES) {
      set_err(&d, "trace record overflow (exceeds %d bytes)", SPR_MAX_TRACE_LINE_BYTES);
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

/* Called from the temporary Lean harness: `spsc_spr_trace_script : String -> IO String`. */
LEAN_EXPORT lean_object *spsc_spr_trace_script(b_lean_obj_arg script_arg) {
  size_t len = lean_string_size(script_arg);
  if (len == 0) return driver_io_error("spsc setup: empty Lean String object");
  len -= 1;
  const char *script = lean_string_cstr(script_arg);

  ParsedOp ops[SPR_MAX_STEPS];
  int n = 0;
  char parse_err[256];
  parse_err[0] = '\0';
  if (parse_script(script, len, ops, &n, parse_err, sizeof(parse_err)) != 0) {
    char msg[512];
    snprintf(msg, sizeof(msg), "spsc script setup error: %s", parse_err);
    return driver_io_error(msg);
  }

  TraceBuf tb;
  tb_init(&tb);
  if (tb.data == NULL) return driver_io_error("spsc setup: trace buffer allocation failed");

  char run_err[256];
  run_err[0] = '\0';
  if (run_driver(ops, n, &tb, run_err, sizeof(run_err)) != 0) {
    tb_free(&tb);
    char msg[512];
    snprintf(msg, sizeof(msg), "spsc driver setup error: %s", run_err);
    return driver_io_error(msg);
  }
  if (tb.failed || tb.data == NULL) {
    tb_free(&tb);
    return driver_io_error("spsc driver setup error: trace buffer overflow");
  }
  lean_object *out = lean_mk_string(tb.data);
  tb_free(&tb);
  return lean_io_result_mk_ok(out);
}
