/* Test-only C trace driver for the native sync_core semaphore and waiter operations.
 *
 * The driver is called from a temporary Lean differential harness through
 * `c266_sem_trace_script`. It parses one line-based script, executes each operation against the
 * real exported `np_sync_sem_*` / `np_sync_node_*` C ABI linked from a temporary
 * `-DNATIVE_SYNC_TEST` build of `c/sync_core.c`, observes state through the read-only
 * `np_sync_test_*` probes, and returns one canonical `trace|...` line per step as a Lean `String`
 * (or an `IO.userError` for an invalid script or an unexpected runtime result).
 *
 * Assumptions and limits:
 *   - single-threaded and serialized: the script order is the sole operation order; a semaphore's
 *     own `pthread_mutex_t` provides the same mutual exclusion the concrete model treats as its
 *     single-mutex atomic transition premise. No concurrency, fairness, weak-memory or progress
 *     property is tested;
 *   - waiter descriptors are scalar Lean `Nat` values bounded by `LEAN_MAX_SMALL_NAT`, constructed
 *     and decoded through the pinned Lean C API; permit counts are full-width Lean `Nat` values
 *     bounded by `2^256 - 1` constructed through the pinned Lean C API and observed through the
 *     existing permit probes; no boxed ownership/finalizer/GC behaviour is claimed here;
 *   - tested on Linux x86_64 with the repository's pinned Lean toolchain and headers; no other
 *     platform, compiler or ABI compatibility is claimed;
 *   - wake batches are normalized to a sorted multiset of waiter ids, cold permit limbs are read
 *     little-endian base-2^32 above the fast word, and nodes are emitted in ascending logical
 *     node-id order;
 *   - no threads, clocks, entropy, file I/O or network are used;
 *   - scripts and traces are bounded: at most 512 script steps, 16 nodes, 8 tokens per line and 80
 *     bytes per token; node ids are u64 fields of at most 20 digits, waiter ids are scalar ids of
 *     at most 19 digits (bounded by `LEAN_MAX_SMALL_NAT`), and permit counts are decimal values of
 *     at most 78 digits bounded by `2^256 - 1`; cold limb counts above 7 are a setup failure.
 *     The total emitted trace is bounded by 4 MiB (`512 * 8192` bytes, with 8192 bytes the maximum
 *     record bound). Any per-record formatter truncation or total trace overflow fails as a setup
 *     error returned through `IO.userError` (harness exit 2); it is never silently truncated or
 *     treated as a pass.
 *
 * This driver supplies empirical C-to-concrete-model trace conformance evidence on bounded scripts
 * under the stated assumptions only. It is not a C-source proof, not a refinement from C semantics
 * or Lean ABI/compiler correspondence, not a weak-memory proof, not a linearizability, progress or
 * fairness proof, not concurrent or interleaved-schedule coverage, and it discharges none of the
 * eight obligations (all eight obligations remain undischarged).
 */

#include <lean/lean.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Real exported operations from the test-native build of c/sync_core.c. */
extern lean_object *np_sync_sem_new(lean_obj_arg permits_nat);
extern lean_object *np_sync_sem_destroy(b_lean_obj_arg sem_arg);
extern uint8_t np_sync_sem_try_acquire(b_lean_obj_arg sem_arg);
extern lean_object *np_sync_sem_release(b_lean_obj_arg sem_arg);
extern lean_object *np_sync_sem_lock(b_lean_obj_arg sem_arg);
extern lean_object *np_sync_sem_unlock(b_lean_obj_arg sem_arg);
extern uint8_t np_sync_sem_try_acquire_locked(b_lean_obj_arg sem_arg);
extern uint8_t np_sync_sem_park_locked(b_lean_obj_arg sem_arg, b_lean_obj_arg node_arg);
extern uint8_t np_sync_sem_attach_node(b_lean_obj_arg sem_arg, b_lean_obj_arg node_arg,
                                       lean_object *waiter);
extern lean_object *np_sync_sem_cancel_node(b_lean_obj_arg sem_arg, b_lean_obj_arg node_arg);
extern lean_object *np_sync_node_new(void);
extern lean_object *np_sync_node_destroy(b_lean_obj_arg node_arg);

/* Test-only read-only probes available only under -DNATIVE_SYNC_TEST. */
extern uint64_t np_sync_test_sem_destroyed(b_lean_obj_arg sem_arg);
extern uint64_t np_sync_test_sem_waiters(b_lean_obj_arg sem_arg);
extern uint64_t np_sync_test_sem_permits_low(b_lean_obj_arg sem_arg);
extern uint64_t np_sync_test_sem_permits_zero(b_lean_obj_arg sem_arg);
extern uint64_t np_sync_test_sem_permits_limbs(b_lean_obj_arg sem_arg);
extern uint64_t np_sync_test_sem_permits_limb(b_lean_obj_arg sem_arg, uint64_t index);
extern uint64_t np_sync_test_node_state(b_lean_obj_arg node_arg);
extern uint64_t np_sync_test_node_has_waiter(b_lean_obj_arg node_arg);
extern uint64_t np_sync_test_node_list_kind(b_lean_obj_arg node_arg);
extern uint64_t np_sync_test_node_linked(b_lean_obj_arg node_arg);
extern lean_object *np_sync_test_node_waiter(b_lean_obj_arg node_arg);

#define C266_MAX_NODES 16
#define C266_MAX_STEPS 512
#define C266_MAX_WAKES 128
#define C266_MAX_LIMBS 7
#define C266_MAX_TOKENS 8
/* 80-byte token maximum plus NUL. */
#define C266_MAX_TOKEN_LEN 81
/* 6 semaphore fields * (20 digits + ':') + 7 limbs * (10 digits + ',') + NUL. */
#define C266_FMT_SEM_BYTES 256
/* 16 nodes * 60 bytes + 15 commas + NUL. */
#define C266_FMT_NODES_BYTES 1024
/* 128 wake ids * 19 digits + 127 commas + NUL. */
#define C266_FMT_WAKES_BYTES 2560
#define C266_FMT_SCALAR_BYTES 32
#define C266_MAX_TRACE_LINE_BYTES 8192
#define C266_MAX_TRACE_BYTES ((size_t)C266_MAX_STEPS * (size_t)C266_MAX_TRACE_LINE_BYTES)
#define C266_MAX_ID ((uint64_t)(LEAN_MAX_SMALL_NAT))
#define C266_MAX_PERMIT_DIGITS 78
#define C266_MAX_PERMIT_DEC \
  "115792089237316195423570985008687907853269984665640564039457584007913129639935"
/* Constructor index of `IO.Error.userError` in the pinned Lean ABI. */
#define C266_IO_ERROR_USER_ERROR_TAG 18u

_Static_assert(C266_FMT_SCALAR_BYTES >= 20, "scalar formatting buffer must hold 19 digits + NUL");
_Static_assert(C266_FMT_SEM_BYTES >= 6 * 24 + C266_MAX_LIMBS * 12 + 1,
               "semaphore formatting buffer too small");
_Static_assert(C266_FMT_NODES_BYTES >= C266_MAX_NODES * 60 + 16,
               "node formatting buffer too small");

typedef enum {
  OP_NEW,
  OP_DESTROY_SEM,
  OP_TRY_ACQUIRE,
  OP_TRY_ACQUIRE_LOCKED,
  OP_RELEASE,
  OP_NEW_NODE,
  OP_DESTROY_NODE,
  OP_ATTACH_NODE,
  OP_PARK_NODE,
  OP_CANCEL_NODE
} OpKind;

static const char *op_name(OpKind kind) {
  switch (kind) {
  case OP_NEW: return "new";
  case OP_DESTROY_SEM: return "destroySem";
  case OP_TRY_ACQUIRE: return "tryAcquire";
  case OP_TRY_ACQUIRE_LOCKED: return "tryAcquireLocked";
  case OP_RELEASE: return "release";
  case OP_NEW_NODE: return "newNode";
  case OP_DESTROY_NODE: return "destroyNode";
  case OP_ATTACH_NODE: return "attachNode";
  case OP_PARK_NODE: return "parkNode";
  case OP_CANCEL_NODE: return "cancelNode";
  }
  return "?";
}

typedef struct {
  OpKind kind;
  int line;
  uint64_t a;
  uint64_t b;
  char permit[C266_MAX_PERMIT_DIGITS + 2];
} ParsedOp;

typedef struct {
  uint64_t id;
  lean_object *shell;
} NodeRec;

typedef struct {
  lean_object *sem;
  NodeRec nodes[C266_MAX_NODES];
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
  tb->cap = C266_MAX_TRACE_BYTES;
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

static int token_has_digits_only(const char *s, size_t *len_out) {
  if (s == NULL || *s == '\0') return 0;
  size_t len = 0;
  for (const char *p = s; *p != '\0'; p++) {
    if (*p < '0' || *p > '9') return 0;
    len++;
  }
  if (len_out != NULL) *len_out = len;
  return 1;
}

static int parse_node_id(const char *s, uint64_t *out) {
  size_t len = 0;
  if (!token_has_digits_only(s, &len)) return 0;
  if (len < 1 || len > 20) return 0;
  return parse_u64(s, out);
}

static int parse_scalar_id(const char *s, uint64_t *out) {
  size_t len = 0;
  if (!token_has_digits_only(s, &len)) return 0;
  if (len < 1 || len > 19) return 0;
  if (!parse_u64(s, out)) return 0;
  return *out <= C266_MAX_ID;
}

static int parse_permit_token(const char *s, int line_no, char *out, size_t out_cap,
                              char *err, size_t errcap) {
  size_t len = 0;
  if (!token_has_digits_only(s, &len)) {
    snprintf(err, errcap, "line %d: malformed permit '%s'", line_no, s);
    return -1;
  }
  if (len > C266_MAX_PERMIT_DIGITS) {
    snprintf(err, errcap, "line %d: permit overflow '%s'", line_no, s);
    return -1;
  }
  if (len == C266_MAX_PERMIT_DIGITS && strcmp(s, C266_MAX_PERMIT_DEC) > 0) {
    snprintf(err, errcap, "line %d: permit overflow '%s'", line_no, s);
    return -1;
  }
  if (out_cap <= len) {
    snprintf(err, errcap, "line %d: permit token too long", line_no);
    return -1;
  }
  memcpy(out, s, len);
  out[len] = '\0';
  return 0;
}

static int is_space_char(char c) {
  return c == ' ' || c == '\t' || c == '\r';
}

/* Split one line into whitespace-separated tokens; 0 ok, -1 error (message in err). */
static int tokenize_line(const char *line, size_t len, int line_no,
                         char tokens[C266_MAX_TOKENS][C266_MAX_TOKEN_LEN], int *nt_out,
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
    if (tlen >= C266_MAX_TOKEN_LEN) {
      snprintf(err, errcap, "line %d: token exceeds %d bytes", line_no,
               C266_MAX_TOKEN_LEN - 1);
      return -1;
    }
    if (nt >= C266_MAX_TOKENS) {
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
  uint64_t node_ids[C266_MAX_NODES];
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
      char tokens[C266_MAX_TOKENS][C266_MAX_TOKEN_LEN];
      int nt = 0;
      if (tokenize_line(script + line_start, line_len, line_no, tokens, &nt, err, errcap) != 0)
        return -1;
      char *op = tokens[0];
      OpKind kind;
      if (strcmp(op, "new") == 0) kind = OP_NEW;
      else if (strcmp(op, "destroySem") == 0) kind = OP_DESTROY_SEM;
      else if (strcmp(op, "tryAcquire") == 0) kind = OP_TRY_ACQUIRE;
      else if (strcmp(op, "tryAcquireLocked") == 0) kind = OP_TRY_ACQUIRE_LOCKED;
      else if (strcmp(op, "release") == 0) kind = OP_RELEASE;
      else if (strcmp(op, "newNode") == 0) kind = OP_NEW_NODE;
      else if (strcmp(op, "destroyNode") == 0) kind = OP_DESTROY_NODE;
      else if (strcmp(op, "attachNode") == 0) kind = OP_ATTACH_NODE;
      else if (strcmp(op, "parkNode") == 0) kind = OP_PARK_NODE;
      else if (strcmp(op, "cancelNode") == 0) kind = OP_CANCEL_NODE;
      else {
        snprintf(err, errcap, "line %d: unknown op '%s'", line_no, op);
        return -1;
      }
      if (n >= C266_MAX_STEPS) {
        snprintf(err, errcap, "line %d: script step overflow (max %d)", line_no, C266_MAX_STEPS);
        return -1;
      }
      ParsedOp *p = &ops[n];
      memset(p, 0, sizeof(*p));
      p->kind = kind;
      p->line = line_no;

      if (kind == OP_NEW) {
        if (nt != 2) {
          snprintf(err, errcap, "line %d: new expects exactly one permit token", line_no);
          return -1;
        }
        if (new_seen) {
          snprintf(err, errcap, "line %d: duplicate new (one semaphore per script)", line_no);
          return -1;
        }
        if (n != 0) {
          snprintf(err, errcap, "line %d: new must be the first operation", line_no);
          return -1;
        }
        if (parse_permit_token(tokens[1], line_no, p->permit, sizeof(p->permit),
                               err, errcap) != 0)
          return -1;
        new_seen = 1;
      } else {
        if (!new_seen) {
          snprintf(err, errcap, "line %d: first operation must be new", line_no);
          return -1;
        }
        switch (kind) {
        case OP_DESTROY_SEM:
        case OP_TRY_ACQUIRE:
        case OP_TRY_ACQUIRE_LOCKED:
        case OP_RELEASE:
          if (nt != 1) {
            snprintf(err, errcap, "line %d: %s takes no arguments", line_no, op);
            return -1;
          }
          break;
        case OP_NEW_NODE:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: newNode expects one node id", line_no);
            return -1;
          }
          if (!parse_node_id(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed node id '%s'", line_no, tokens[1]);
            return -1;
          }
          if (node_count >= C266_MAX_NODES) {
            snprintf(err, errcap, "line %d: node table overflow (max %d)", line_no,
                     C266_MAX_NODES);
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
        case OP_PARK_NODE:
        case OP_CANCEL_NODE:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: %s expects one node id", line_no, op);
            return -1;
          }
          if (!parse_node_id(tokens[1], &p->a)) {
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
          if (!parse_node_id(tokens[1], &p->a)) {
            snprintf(err, errcap, "line %d: malformed node id '%s'", line_no, tokens[1]);
            return -1;
          }
          if (!node_id_in(node_ids, node_count, p->a)) {
            snprintf(err, errcap, "line %d: missing node handle %llu", line_no,
                     (unsigned long long)p->a);
            return -1;
          }
          if (!parse_scalar_id(tokens[2], &p->b)) {
            snprintf(err, errcap, "line %d: malformed or overflowing waiter id '%s'", line_no,
                     tokens[2]);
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
    if (*nw >= C266_MAX_WAKES) {
      set_err(d, "wake list overflow (max %d)", C266_MAX_WAKES);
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

static int format_sem(Driver *d, FmtBuf *b) {
  if (d->sem == NULL) {
    fb_appendf(b, "-");
    return b->failed ? -1 : 0;
  }
  uint64_t destroyed = np_sync_test_sem_destroyed(d->sem);
  uint64_t waiters = np_sync_test_sem_waiters(d->sem);
  uint64_t low = np_sync_test_sem_permits_low(d->sem);
  uint64_t zero = np_sync_test_sem_permits_zero(d->sem);
  uint64_t limbs = np_sync_test_sem_permits_limbs(d->sem);
  if (destroyed > 1) {
    set_err(d, "sem destroyed probe returned %llu", (unsigned long long)destroyed);
    return -1;
  }
  if (waiters > C266_MAX_NODES) {
    set_err(d, "sem waiter probe returned %llu exceeds %d", (unsigned long long)waiters,
            C266_MAX_NODES);
    return -1;
  }
  if (zero > 1) {
    set_err(d, "sem zero probe returned %llu", (unsigned long long)zero);
    return -1;
  }
  if (limbs > C266_MAX_LIMBS) {
    set_err(d, "limb probe overflow: %llu exceeds %d", (unsigned long long)limbs,
            C266_MAX_LIMBS);
    return -1;
  }
  fb_appendf(b, "%llu:%llu:%llu:%llu:%llu:", (unsigned long long)destroyed,
             (unsigned long long)waiters, (unsigned long long)low,
             (unsigned long long)zero, (unsigned long long)limbs);
  if (limbs == 0) {
    fb_appendf(b, "-");
  } else {
    for (uint64_t i = 0; i < limbs; i++) {
      uint64_t limb = np_sync_test_sem_permits_limb(d->sem, i);
      if (limb > UINT32_MAX) {
        set_err(d, "limb %llu value %llu exceeds 32 bits", (unsigned long long)i,
                (unsigned long long)limb);
        return -1;
      }
      fb_appendf(b, "%s%llu", i == 0 ? "" : ",", (unsigned long long)limb);
    }
  }
  if (b->failed) {
    set_err(d, "semaphore trace formatting overflow");
    return -1;
  }
  return 0;
}

static int format_nodes(Driver *d, FmtBuf *b) {
  if (d->node_count == 0) {
    fb_appendf(b, "-");
    return b->failed ? -1 : 0;
  }
  int order[C266_MAX_NODES];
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
    char waiter_buf[C266_FMT_SCALAR_BYTES];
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
  if (d->sem != NULL) {
    np_sync_sem_destroy(d->sem);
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
  if (d->sem != NULL) {
    lean_dec(d->sem);
    d->sem = NULL;
  }
  d->node_count = 0;
}

/* Decode the bounded decimal permit token into an owned Lean Nat. */
static lean_object *make_permit_nat(const char *s) {
  lean_object *cur = lean_box(0);
  for (const char *p = s; *p != '\0'; p++) {
    lean_object *prod = lean_nat_mul(cur, lean_box(10));
    lean_object *next = lean_nat_add(prod, lean_box((uint64_t)(*p - '0')));
    lean_dec(prod);
    cur = next;
  }
  return cur;
}

static int run_driver(const ParsedOp *ops, int n, TraceBuf *tb, char *err, size_t errcap) {
  Driver d;
  memset(&d, 0, sizeof(d));
  int failed = 0;
  for (int i = 0; i < n && !failed; i++) {
    const ParsedOp *p = &ops[i];
    int step = i + 1;
    const char *outcome = "ok";
    char outcome_buf[C266_FMT_SCALAR_BYTES];
    int has_value = 0;
    uint64_t value = 0;
    uint64_t wakes[C266_MAX_WAKES];
    int nw = 0;

    switch (p->kind) {
    case OP_NEW: {
      lean_object *permits = make_permit_nat(p->permit);
      lean_object *r = np_sync_sem_new(permits);
      if (!lean_io_result_is_ok(r)) {
        set_err(&d, "new failed with an IO error");
        lean_dec(r);
        failed = 1;
        break;
      }
      d.sem = lean_io_result_take_value(r);
      outcome = "ok";
      break;
    }
    case OP_DESTROY_SEM: {
      if (d.sem == NULL) {
        set_err(&d, "internal: destroySem without semaphore");
        failed = 1;
        break;
      }
      np_sync_sem_destroy(d.sem);
      outcome = "ok";
      break;
    }
    case OP_TRY_ACQUIRE: {
      if (d.sem == NULL) {
        set_err(&d, "internal: tryAcquire without semaphore");
        failed = 1;
        break;
      }
      uint8_t v = np_sync_sem_try_acquire(d.sem);
      if (v == 1) outcome = "acquired";
      else if (v == 0) outcome = "none";
      else {
        set_err(&d, "unexpected tryAcquire code %u", (unsigned)v);
        failed = 1;
        break;
      }
      break;
    }
    case OP_TRY_ACQUIRE_LOCKED: {
      if (d.sem == NULL) {
        set_err(&d, "internal: tryAcquireLocked without semaphore");
        failed = 1;
        break;
      }
      np_sync_sem_lock(d.sem);
      uint8_t v = np_sync_sem_try_acquire_locked(d.sem);
      np_sync_sem_unlock(d.sem);
      if (v == 1) outcome = "acquired";
      else if (v == 0) outcome = "none";
      else {
        set_err(&d, "unexpected tryAcquireLocked code %u", (unsigned)v);
        failed = 1;
        break;
      }
      break;
    }
    case OP_RELEASE: {
      if (d.sem == NULL) {
        set_err(&d, "internal: release without semaphore");
        failed = 1;
        break;
      }
      lean_object *r = np_sync_sem_release(d.sem);
      if (collect_wake_list(r, wakes, &nw, &d) != 0) {
        lean_dec(r);
        failed = 1;
        break;
      }
      lean_dec(r);
      outcome = "ok";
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
      if (d.node_count >= C266_MAX_NODES) {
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
    case OP_ATTACH_NODE: {
      if (d.sem == NULL) {
        set_err(&d, "internal: attachNode without semaphore");
        failed = 1;
        break;
      }
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      lean_object *waiter = lean_uint64_to_nat(p->b);
      uint8_t v = np_sync_sem_attach_node(d.sem, node->shell, waiter);
      if (v == 1) outcome = "stored";
      else if (v == 0) outcome = "dropped";
      else {
        set_err(&d, "unexpected attach code %u", (unsigned)v);
        failed = 1;
        break;
      }
      break;
    }
    case OP_PARK_NODE: {
      if (d.sem == NULL) {
        set_err(&d, "internal: parkNode without semaphore");
        failed = 1;
        break;
      }
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      np_sync_sem_lock(d.sem);
      uint8_t v = np_sync_sem_park_locked(d.sem, node->shell);
      np_sync_sem_unlock(d.sem);
      if (v == 0) outcome = "parked";
      else if (v == 1) outcome = "refused";
      else if (v == 2) outcome = "served";
      else {
        set_err(&d, "unexpected park code %u", (unsigned)v);
        failed = 1;
        break;
      }
      break;
    }
    case OP_CANCEL_NODE: {
      if (d.sem == NULL) {
        set_err(&d, "internal: cancelNode without semaphore");
        failed = 1;
        break;
      }
      NodeRec *node = find_node(&d, p->a);
      if (node == NULL) {
        set_err(&d, "internal: missing node %llu", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      lean_object *r = np_sync_sem_cancel_node(d.sem, node->shell);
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
        has_value = 1;
        value = wid;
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
    char wakes_buf[C266_FMT_WAKES_BYTES];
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

    char sem_data[C266_FMT_SEM_BYTES];
    FmtBuf sem_buf;
    fb_init(&sem_buf, sem_data, sizeof(sem_data));
    if (format_sem(&d, &sem_buf) != 0) {
      failed = 1;
      break;
    }
    char nodes_data[C266_FMT_NODES_BYTES];
    FmtBuf nodes_buf;
    fb_init(&nodes_buf, nodes_data, sizeof(nodes_data));
    if (format_nodes(&d, &nodes_buf) != 0) {
      failed = 1;
      break;
    }
    char value_buf[C266_FMT_SCALAR_BYTES];
    if (has_value) snprintf(value_buf, sizeof(value_buf), "%llu", (unsigned long long)value);
    else snprintf(value_buf, sizeof(value_buf), "-");
    size_t record_start = tb->len;
    tb_appendf(tb, "trace|step=%d|op=%s|outcome=%s|value=%s|wakes=%s|sem=%s|nodes=%s\n",
               step, op_name(p->kind), outcome, value_buf, wakes_buf,
               sem_buf.data, nodes_buf.data);
    if (tb->failed) {
      set_err(&d, "trace buffer overflow");
      failed = 1;
      break;
    }
    if (tb->len - record_start > C266_MAX_TRACE_LINE_BYTES) {
      set_err(&d, "trace record overflow (exceeds %d bytes)", C266_MAX_TRACE_LINE_BYTES);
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

/* Called from the temporary Lean harness: `c266_sem_trace_script : String -> IO String`. */
LEAN_EXPORT lean_object *c266_sem_trace_script(b_lean_obj_arg script_arg) {
  size_t len = lean_string_size(script_arg);
  if (len == 0) return driver_io_error("c266 setup: empty Lean String object");
  len -= 1; /* exclude the terminating NUL */
  const char *script = lean_string_cstr(script_arg);

  ParsedOp ops[C266_MAX_STEPS];
  int n = 0;
  char parse_err[256];
  parse_err[0] = '\0';
  if (parse_script(script, len, ops, &n, parse_err, sizeof(parse_err)) != 0) {
    char msg[512];
    snprintf(msg, sizeof(msg), "c266 script setup error: %s", parse_err);
    return driver_io_error(msg);
  }

  TraceBuf tb;
  tb_init(&tb);
  if (tb.data == NULL) return driver_io_error("c266 setup: trace buffer allocation failed");

  char run_err[256];
  run_err[0] = '\0';
  if (run_driver(ops, n, &tb, run_err, sizeof(run_err)) != 0) {
    tb_free(&tb);
    char msg[512];
    snprintf(msg, sizeof(msg), "c266 driver setup error: %s", run_err);
    return driver_io_error(msg);
  }
  if (tb.failed || tb.data == NULL) {
    tb_free(&tb);
    return driver_io_error("c266 driver setup error: trace buffer overflow");
  }
  lean_object *out = lean_mk_string(tb.data);
  tb_free(&tb);
  return lean_io_result_mk_ok(out);
}
