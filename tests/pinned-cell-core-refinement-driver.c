/* Test-only C trace and lifecycle driver for the private pinned cell.
 *
 * Called from a temporary Lean harness through `pcc_trace_script` and `pcc_lifecycle_case`.
 * The driver executes scripts against the real exported `np_pinned_cell_*` operations linked
 * from a temporary `-DPINNED_CELL_TEST` build of `c/pinned_cell.c`, reads the read-only
 * `np_pinned_test_*` probes, and uses a driver-owned counted external payload class whose
 * finalizer increments an atomic count.
 *
 * Assumptions and limits: single-threaded and serialized execution; Linux x86_64 with the pinned
 * Lean C ABI; no network, clock, entropy or file I/O. Trace scripts use fresh unique u64 tags
 * and no retained aliases; PCC2 uses explicit `lean_inc` aliases as ownership controls. Bounds:
 * 256 steps, 8 tokens per line, 63-byte tokens, 256-byte lines, 20-digit u64 ids and values,
 * 256 live items, 16384-byte canonical record and 4 MiB total trace. Overflow or truncation is a
 * setup error returned through `IO.userError` (harness exit 2), never a partial record or pass.
 */

#include <lean/lean.h>

#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern lean_object *np_pinned_cell_new(void);
extern lean_object *np_pinned_cell_push_owner(b_lean_obj_arg cell_arg, lean_object *item);
extern uint64_t np_pinned_cell_try_push_foreign(b_lean_obj_arg cell_arg, lean_object *item);
extern lean_object *np_pinned_cell_push_after_close(b_lean_obj_arg cell_arg, lean_object *item);
extern lean_object *np_pinned_cell_take(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_depth(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_taken(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_ready(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_prefer(b_lean_obj_arg cell_arg);
extern lean_object *np_pinned_cell_set_prefer(b_lean_obj_arg cell_arg, uint64_t value);
extern lean_object *np_pinned_cell_close(b_lean_obj_arg cell_arg);
extern lean_object *np_pinned_cell_destroy(b_lean_obj_arg cell_arg);

extern uint64_t np_pinned_test_closed(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_test_destroyed(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_test_owner_len(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_test_foreign_len(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_test_backlog_len(b_lean_obj_arg cell_arg);
extern lean_object *np_pinned_test_owner_at(b_lean_obj_arg cell_arg, uint64_t index);
extern lean_object *np_pinned_test_foreign_at(b_lean_obj_arg cell_arg, uint64_t index);
extern lean_object *np_pinned_test_backlog_at(b_lean_obj_arg cell_arg, uint64_t index);

#define PCC_MAX_STEPS 256
#define PCC_MAX_TOKENS 8
#define PCC_MAX_TOKEN_LEN 64
#define PCC_MAX_LINE_LEN 256
#define PCC_MAX_ITEMS 256
#define PCC_MAX_TRACE_LINE 16384
#define PCC_MAX_TRACE_BYTES ((size_t)PCC_MAX_STEPS * (size_t)PCC_MAX_TRACE_LINE)

typedef struct {
  uint64_t tag;
} pinned_trace_payload_t;

static _Atomic(uint64_t) g_pinned_trace_payload_finalizers;
static lean_external_class *g_pinned_trace_payload_class;
static pthread_once_t g_pinned_trace_payload_once = PTHREAD_ONCE_INIT;

static void payload_finalize(void *data) {
  atomic_fetch_add_explicit(&g_pinned_trace_payload_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void payload_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_payload_class(void) {
  g_pinned_trace_payload_class = lean_register_external_class(payload_finalize, payload_foreach);
}

static uint64_t payload_finalizer_count(void) {
  return atomic_load_explicit(&g_pinned_trace_payload_finalizers, memory_order_relaxed);
}

static void payload_reset_finalizers(void) {
  atomic_store_explicit(&g_pinned_trace_payload_finalizers, 0, memory_order_relaxed);
}

static lean_object *payload_new(uint64_t tag) {
  pthread_once(&g_pinned_trace_payload_once, init_payload_class);
  pinned_trace_payload_t *p = (pinned_trace_payload_t *)malloc(sizeof(pinned_trace_payload_t));
  if (p == NULL) return NULL;
  p->tag = tag;
  lean_object *o = lean_alloc_external(g_pinned_trace_payload_class, p);
  if (o == NULL) free(p);
  return o;
}

static uint64_t payload_tag(b_lean_obj_arg o) {
  return ((pinned_trace_payload_t *)lean_get_external_data(o))->tag;
}

static uint64_t payload_mt_bit(b_lean_obj_arg o) {
  return lean_is_mt(o) ? 1 : 0;
}

static uint64_t payload_rc(b_lean_obj_arg o) {
  int rc = lean_internal_get_rc(o);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

static lean_object *driver_io_error(const char *msg) {
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
}

typedef enum {
  OP_NEW,
  OP_PUSH_OWNER,
  OP_TRY_PUSH_FOREIGN,
  OP_PUSH_AFTER_CLOSE,
  OP_TAKE,
  OP_DROP_HELD,
  OP_CLOSE_ADMISSION,
  OP_SET_PREFER,
  OP_DESTROY,
  OP_FINALIZE
} OpKind;

static const char *op_name(OpKind kind) {
  switch (kind) {
  case OP_NEW: return "new";
  case OP_PUSH_OWNER: return "pushOwner";
  case OP_TRY_PUSH_FOREIGN: return "tryPushForeign";
  case OP_PUSH_AFTER_CLOSE: return "pushAfterClose";
  case OP_TAKE: return "take";
  case OP_DROP_HELD: return "dropHeld";
  case OP_CLOSE_ADMISSION: return "closeAdmission";
  case OP_SET_PREFER: return "setPrefer";
  case OP_DESTROY: return "destroy";
  case OP_FINALIZE: return "finalize";
  }
  return "?";
}

typedef struct {
  OpKind kind;
  int line;
  uint64_t a;
} ParsedOp;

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

static void tb_init(TraceBuf *tb) {
  tb->cap = PCC_MAX_TRACE_BYTES;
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

/* 0 ok, -1 malformed, -2 exceeds u64 bound or >20 digits. */
static int parse_u64_bounded(const char *s, uint64_t *out) {
  if (s == NULL || *s == '\0') return -1;
  size_t n = strlen(s);
  if (n > 20) return -2;
  uint64_t v = 0;
  for (const char *p = s; *p != '\0'; p++) {
    if (*p < '0' || *p > '9') return -1;
    uint64_t d = (uint64_t)(*p - '0');
    if (v > (UINT64_MAX - d) / 10) return -2;
    v = v * 10 + d;
  }
  *out = v;
  return 0;
}

static int parse_decimal_field(int line_no, const char *label, const char *s, uint64_t *out,
                               char *err, size_t errcap) {
  int r = parse_u64_bounded(s, out);
  if (r == 0) return 0;
  if (r == -2)
    snprintf(err, errcap, "line %d: decimal '%s' exceeds u64 bound for %s", line_no,
             s == NULL ? "" : s, label);
  else
    snprintf(err, errcap, "line %d: malformed decimal '%s' for %s", line_no,
             s == NULL ? "" : s, label);
  return -1;
}

static int tokenize_line(const char *line, size_t len, int line_no,
                         char tokens[PCC_MAX_TOKENS][PCC_MAX_TOKEN_LEN], int *nt_out,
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
    if (tlen > 63) {
      snprintf(err, errcap, "line %d: token exceeds 63 bytes", line_no);
      return -1;
    }
    if (nt >= PCC_MAX_TOKENS) {
      snprintf(err, errcap, "line %d: too many tokens (max %d)", line_no, PCC_MAX_TOKENS);
      return -1;
    }
    memcpy(tokens[nt], line + start, tlen);
    tokens[nt][tlen] = '\0';
    nt++;
  }
  *nt_out = nt;
  return 0;
}

static int item_id_in(const uint64_t *ids, int count, uint64_t id) {
  for (int i = 0; i < count; i++) {
    if (ids[i] == id) return 1;
  }
  return 0;
}

static int parse_script(const char *script, size_t len, ParsedOp *ops, int *n_out,
                        char *err, size_t errcap) {
  for (size_t i = 0; i < len; i++) {
    if (script[i] == '\0') {
      snprintf(err, errcap, "NUL byte in script");
      return -1;
    }
  }
  int n = 0;
  int new_seen = 0;
  int finalized = 0;
  uint64_t seen_ids[PCC_MAX_ITEMS];
  int seen_count = 0;
  size_t pos = 0;
  int line_no = 1;
  while (pos < len) {
    size_t end = pos;
    while (end < len && script[end] != '\n') end++;
    size_t line_len = end - pos;
    if (line_len > PCC_MAX_LINE_LEN) {
      snprintf(err, errcap, "line %d: line exceeds 256 bytes", line_no);
      return -1;
    }
    const char *line = script + pos;
    size_t first = 0;
    while (first < line_len && is_space_char(line[first])) first++;
    if (first < line_len && line[first] != '#') {
      char tokens[PCC_MAX_TOKENS][PCC_MAX_TOKEN_LEN];
      int nt = 0;
      if (tokenize_line(line, line_len, line_no, tokens, &nt, err, errcap) != 0) return -1;
      if (nt == 0) goto next_line;
      const char *op = tokens[0];
      OpKind kind;
      if (strcmp(op, "new") == 0) kind = OP_NEW;
      else if (strcmp(op, "pushOwner") == 0) kind = OP_PUSH_OWNER;
      else if (strcmp(op, "tryPushForeign") == 0) kind = OP_TRY_PUSH_FOREIGN;
      else if (strcmp(op, "pushAfterClose") == 0) kind = OP_PUSH_AFTER_CLOSE;
      else if (strcmp(op, "take") == 0) kind = OP_TAKE;
      else if (strcmp(op, "dropHeld") == 0) kind = OP_DROP_HELD;
      else if (strcmp(op, "closeAdmission") == 0) kind = OP_CLOSE_ADMISSION;
      else if (strcmp(op, "setPrefer") == 0) kind = OP_SET_PREFER;
      else if (strcmp(op, "destroy") == 0) kind = OP_DESTROY;
      else if (strcmp(op, "finalize") == 0) kind = OP_FINALIZE;
      else {
        snprintf(err, errcap, "line %d: unknown op '%s'", line_no, op);
        return -1;
      }
      if (finalized) {
        snprintf(err, errcap, "line %d: operation after finalize", line_no);
        return -1;
      }
      if (n >= PCC_MAX_STEPS) {
        snprintf(err, errcap, "line %d: script step overflow (max %d)", line_no, PCC_MAX_STEPS);
        return -1;
      }
      ParsedOp *p = &ops[n];
      memset(p, 0, sizeof(*p));
      p->kind = kind;
      p->line = line_no;
      if (kind == OP_NEW) {
        if (new_seen) {
          snprintf(err, errcap, "line %d: duplicate new (one cell per script)", line_no);
          return -1;
        }
        if (n != 0) {
          snprintf(err, errcap, "line %d: first operation must be new", line_no);
          return -1;
        }
        if (nt != 1) {
          snprintf(err, errcap, "line %d: new expects no arguments", line_no);
          return -1;
        }
        new_seen = 1;
        p->a = 0;
      } else {
        if (!new_seen) {
          snprintf(err, errcap, "line %d: first operation must be new", line_no);
          return -1;
        }
        switch (kind) {
        case OP_PUSH_OWNER:
        case OP_TRY_PUSH_FOREIGN:
        case OP_PUSH_AFTER_CLOSE:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: %s expects one item id", line_no, op);
            return -1;
          }
          if (parse_decimal_field(line_no, "item id", tokens[1], &p->a, err, errcap) != 0)
            return -1;
          if (item_id_in(seen_ids, seen_count, p->a)) {
            snprintf(err, errcap, "line %d: duplicate item id %llu", line_no,
                     (unsigned long long)p->a);
            return -1;
          }
          if (seen_count >= PCC_MAX_ITEMS) {
            snprintf(err, errcap, "line %d: live item overflow (max %d)", line_no, PCC_MAX_ITEMS);
            return -1;
          }
          seen_ids[seen_count++] = p->a;
          break;
        case OP_DROP_HELD:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: dropHeld expects one item id", line_no);
            return -1;
          }
          if (parse_decimal_field(line_no, "held item id", tokens[1], &p->a, err, errcap) != 0)
            return -1;
          break;
        case OP_SET_PREFER:
          if (nt != 2) {
            snprintf(err, errcap, "line %d: setPrefer expects one value", line_no);
            return -1;
          }
          if (parse_decimal_field(line_no, "preference value", tokens[1], &p->a, err, errcap) != 0)
            return -1;
          break;
        case OP_TAKE:
        case OP_CLOSE_ADMISSION:
        case OP_DESTROY:
        case OP_FINALIZE:
          if (nt != 1) {
            snprintf(err, errcap, "line %d: %s takes no arguments", line_no, op);
            return -1;
          }
          break;
        case OP_NEW:
          break;
        }
        if (kind == OP_FINALIZE) finalized = 1;
      }
      n++;
    }
  next_line:
    pos = end;
    if (pos < len && script[pos] == '\n') {
      pos++;
      line_no++;
    }
  }
  if (n == 0) {
    snprintf(err, errcap, "empty script: first operation must be new");
    return -1;
  }
  *n_out = n;
  return 0;
}

typedef struct {
  uint64_t tag;
  lean_object *some;
} HeldRec;

typedef struct {
  lean_object *cell;
  HeldRec held[PCC_MAX_ITEMS];
  int held_count;
} DriverState;

static int held_find(DriverState *d, uint64_t tag) {
  for (int i = 0; i < d->held_count; i++) {
    if (d->held[i].tag == tag) return i;
  }
  return -1;
}

static void held_remove_at(DriverState *d, int index) {
  if (index < 0 || index >= d->held_count) return;
  for (int i = index; i + 1 < d->held_count; i++) d->held[i] = d->held[i + 1];
  d->held_count--;
}

static void cleanup_driver(DriverState *d) {
  for (int i = 0; i < d->held_count; i++) {
    if (d->held[i].some != NULL) lean_dec(d->held[i].some);
    d->held[i].some = NULL;
  }
  d->held_count = 0;
  if (d->cell != NULL) {
    lean_dec(d->cell);
    d->cell = NULL;
  }
}

static void set_err(char *err, size_t errcap, const char *fmt, ...) {
  if (err[0] != '\0') return;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(err, errcap, fmt, ap);
  va_end(ap);
}

typedef uint64_t (*ListLenFn)(b_lean_obj_arg);
typedef lean_object *(*ListAtFn)(b_lean_obj_arg, uint64_t);

static int collect_queue_tags(b_lean_obj_arg cell, ListLenFn len_fn, ListAtFn at_fn,
                              uint64_t *tags, int *count, int cap,
                              uint64_t *marked, int *nmarked, int mcap,
                              char *err, size_t errcap) {
  uint64_t n = len_fn(cell);
  if (n > (uint64_t)cap) {
    set_err(err, errcap, "queue probe length %llu exceeds %d", (unsigned long long)n, cap);
    return -1;
  }
  for (uint64_t i = 0; i < n; i++) {
    lean_object *o = at_fn(cell, i);
    if (o == NULL) {
      set_err(err, errcap, "queue probe returned NULL at index %llu", (unsigned long long)i);
      return -1;
    }
    uint64_t tag = payload_tag(o);
    tags[(*count)++] = tag;
    if (lean_is_mt(o)) {
      if (*nmarked >= mcap) {
        set_err(err, errcap, "marked table overflow");
        return -1;
      }
      marked[(*nmarked)++] = tag;
    }
  }
  return 0;
}

static int append_tag_list(TraceBuf *tb, const uint64_t *tags, int count) {
  if (count == 0) {
    tb_appendf(tb, "-");
  } else {
    for (int i = 0; i < count; i++) {
      tb_appendf(tb, "%s%llu", i == 0 ? "" : ",", (unsigned long long)tags[i]);
    }
  }
  return tb->failed ? -1 : 0;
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

static int format_cell_fields(DriverState *d, TraceBuf *tb, uint64_t *held_tags, int *nheld,
                              uint64_t *marked_tags, int *nmarked,
                              char *err, size_t errcap) {
  uint64_t owner_tags[PCC_MAX_ITEMS];
  uint64_t foreign_tags[PCC_MAX_ITEMS];
  uint64_t backlog_tags[PCC_MAX_ITEMS];
  int nowner = 0, nforeign = 0, nbacklog = 0;
  *nmarked = 0;
  if (d->cell == NULL) {
    tb_appendf(tb, "-");
    return tb->failed ? -1 : 0;
  }
  if (collect_queue_tags(d->cell, np_pinned_test_owner_len, np_pinned_test_owner_at,
                         owner_tags, &nowner, PCC_MAX_ITEMS,
                         marked_tags, nmarked, PCC_MAX_ITEMS, err, errcap) != 0)
    return -1;
  if (collect_queue_tags(d->cell, np_pinned_test_foreign_len, np_pinned_test_foreign_at,
                         foreign_tags, &nforeign, PCC_MAX_ITEMS,
                         marked_tags, nmarked, PCC_MAX_ITEMS, err, errcap) != 0)
    return -1;
  if (collect_queue_tags(d->cell, np_pinned_test_backlog_len, np_pinned_test_backlog_at,
                         backlog_tags, &nbacklog, PCC_MAX_ITEMS,
                         marked_tags, nmarked, PCC_MAX_ITEMS, err, errcap) != 0)
    return -1;
  *nheld = 0;
  for (int i = 0; i < d->held_count; i++) {
    held_tags[(*nheld)++] = d->held[i].tag;
    lean_object *item = lean_ctor_get(d->held[i].some, 0);
    if (lean_is_mt(item)) {
      if (*nmarked >= PCC_MAX_ITEMS) {
        set_err(err, errcap, "marked table overflow");
        return -1;
      }
      marked_tags[(*nmarked)++] = d->held[i].tag;
    }
  }
  if (append_tag_list(tb, owner_tags, nowner) != 0) {
    set_err(err, errcap, "owner trace formatting overflow");
    return -1;
  }
  tb_appendf(tb, ":");
  if (append_tag_list(tb, foreign_tags, nforeign) != 0) {
    set_err(err, errcap, "foreign trace formatting overflow");
    return -1;
  }
  tb_appendf(tb, ":");
  if (append_tag_list(tb, backlog_tags, nbacklog) != 0) {
    set_err(err, errcap, "backlog trace formatting overflow");
    return -1;
  }
  uint64_t ready = np_pinned_cell_ready(d->cell);
  uint64_t depth = np_pinned_cell_depth(d->cell);
  uint64_t taken = np_pinned_cell_taken(d->cell);
  uint64_t prefer = np_pinned_cell_prefer(d->cell);
  uint64_t closed = np_pinned_test_closed(d->cell);
  uint64_t destroyed = np_pinned_test_destroyed(d->cell);
  tb_appendf(tb, ":%llu:%llu:%llu:%llu:%llu:%llu",
             (unsigned long long)ready, (unsigned long long)depth,
             (unsigned long long)taken, (unsigned long long)prefer,
             (unsigned long long)closed, (unsigned long long)destroyed);
  if (tb->failed) {
    set_err(err, errcap, "cell trace formatting overflow");
    return -1;
  }
  return 0;
}

static int run_trace(const ParsedOp *ops, int n, TraceBuf *tb, char *err, size_t errcap) {
  DriverState d;
  memset(&d, 0, sizeof(d));
  int failed = 0;
  for (int i = 0; i < n && !failed; i++) {
    const ParsedOp *p = &ops[i];
    int step = i + 1;
    const char *outcome = "unit";
    char outcome_buf[32];
    int has_value = 0;
    uint64_t value = 0;
    int is_finalize = 0;

    switch (p->kind) {
    case OP_NEW: {
      lean_object *r = np_pinned_cell_new();
      if (lean_io_result_is_ok(r)) {
        d.cell = lean_io_result_take_value(r);
        if (d.cell == NULL) {
          set_err(err, errcap, "new returned a null cell");
          failed = 1;
          break;
        }
        outcome = "ok";
      } else {
        lean_dec(r);
        set_err(err, errcap, "new allocation failed");
        failed = 1;
        break;
      }
      break;
    }
    case OP_PUSH_OWNER: {
      if (d.cell == NULL) {
        set_err(err, errcap, "pushOwner without a cell");
        failed = 1;
        break;
      }
      lean_object *item = payload_new(p->a);
      if (item == NULL) {
        set_err(err, errcap, "payload allocation failed");
        failed = 1;
        break;
      }
      np_pinned_cell_push_owner(d.cell, item);
      int found = 0;
      uint64_t len = np_pinned_test_owner_len(d.cell);
      for (uint64_t k = 0; k < len; k++) {
        lean_object *o = np_pinned_test_owner_at(d.cell, k);
        if (o != NULL && payload_tag(o) == p->a) {
          found = 1;
          break;
        }
      }
      outcome = found ? "accepted" : "refused";
      break;
    }
    case OP_TRY_PUSH_FOREIGN: {
      if (d.cell == NULL) {
        set_err(err, errcap, "tryPushForeign without a cell");
        failed = 1;
        break;
      }
      lean_object *item = payload_new(p->a);
      if (item == NULL) {
        set_err(err, errcap, "payload allocation failed");
        failed = 1;
        break;
      }
      uint64_t admitted = np_pinned_cell_try_push_foreign(d.cell, item);
      outcome = admitted != 0 ? "accepted" : "refused";
      break;
    }
    case OP_PUSH_AFTER_CLOSE: {
      if (d.cell == NULL) {
        set_err(err, errcap, "pushAfterClose without a cell");
        failed = 1;
        break;
      }
      lean_object *item = payload_new(p->a);
      if (item == NULL) {
        set_err(err, errcap, "payload allocation failed");
        failed = 1;
        break;
      }
      np_pinned_cell_push_after_close(d.cell, item);
      int found = 0;
      uint64_t len = np_pinned_test_foreign_len(d.cell);
      for (uint64_t k = 0; k < len; k++) {
        lean_object *o = np_pinned_test_foreign_at(d.cell, k);
        if (o != NULL && payload_tag(o) == p->a) {
          found = 1;
          break;
        }
      }
      outcome = found ? "accepted" : "refused";
      break;
    }
    case OP_TAKE: {
      if (d.cell == NULL) {
        set_err(err, errcap, "take without a cell");
        failed = 1;
        break;
      }
      lean_object *r = np_pinned_cell_take(d.cell);
      if (lean_is_scalar(r)) {
        uint64_t code = lean_unbox(r);
        if (code != 0) {
          set_err(err, errcap, "take returned unexpected scalar %llu", (unsigned long long)code);
          failed = 1;
          break;
        }
        outcome = "none";
      } else if (lean_obj_tag(r) == 1) {
        lean_object *item = lean_ctor_get(r, 0);
        uint64_t tag = payload_tag(item);
        if (d.held_count >= PCC_MAX_ITEMS) {
          set_err(err, errcap, "held table overflow");
          lean_dec(r);
          failed = 1;
          break;
        }
        d.held[d.held_count].tag = tag;
        d.held[d.held_count].some = r;
        d.held_count++;
        outcome = "some";
        has_value = 1;
        value = tag;
      } else {
        set_err(err, errcap, "take returned unexpected Option tag %u", lean_obj_tag(r));
        lean_dec(r);
        failed = 1;
        break;
      }
      break;
    }
    case OP_DROP_HELD: {
      int idx = held_find(&d, p->a);
      if (idx < 0) {
        set_err(err, errcap, "dropHeld item %llu is not held", (unsigned long long)p->a);
        failed = 1;
        break;
      }
      lean_object *some = d.held[idx].some;
      held_remove_at(&d, idx);
      lean_dec(some);
      outcome = "unit";
      break;
    }
    case OP_CLOSE_ADMISSION: {
      if (d.cell == NULL) {
        set_err(err, errcap, "closeAdmission without a cell");
        failed = 1;
        break;
      }
      np_pinned_cell_close(d.cell);
      outcome = "unit";
      break;
    }
    case OP_SET_PREFER: {
      if (d.cell == NULL) {
        set_err(err, errcap, "setPrefer without a cell");
        failed = 1;
        break;
      }
      np_pinned_cell_set_prefer(d.cell, p->a);
      outcome = "unit";
      break;
    }
    case OP_DESTROY: {
      if (d.cell == NULL) {
        set_err(err, errcap, "destroy without a cell");
        failed = 1;
        break;
      }
      np_pinned_cell_destroy(d.cell);
      outcome = "unit";
      break;
    }
    case OP_FINALIZE: {
      if (d.cell == NULL) {
        set_err(err, errcap, "finalize without a cell");
        failed = 1;
        break;
      }
      lean_object *cell = d.cell;
      d.cell = NULL;
      lean_dec(cell);
      outcome = "unit";
      is_finalize = 1;
      break;
    }
    }
    if (failed) break;

    uint64_t held_tags[PCC_MAX_ITEMS];
    uint64_t marked_tags[PCC_MAX_ITEMS];
    int nheld = 0, nmarked = 0;
    if (has_value) snprintf(outcome_buf, sizeof(outcome_buf), "%llu", (unsigned long long)value);
    else snprintf(outcome_buf, sizeof(outcome_buf), "-");
    size_t record_start = tb->len;
    tb_appendf(tb, "trace|step=%d|op=%s|outcome=%s|value=%s|cell=",
               step, op_name(p->kind), outcome, outcome_buf);
    if (is_finalize) {
      tb_appendf(tb, "-");
      nheld = 0;
      nmarked = 0;
      for (int k = 0; k < d.held_count; k++) {
        held_tags[nheld++] = d.held[k].tag;
        lean_object *item = lean_ctor_get(d.held[k].some, 0);
        if (lean_is_mt(item)) marked_tags[nmarked++] = d.held[k].tag;
      }
    } else {
      if (d.cell == NULL) {
        set_err(err, errcap, "cell became null before finalize");
        failed = 1;
        break;
      }
      if (format_cell_fields(&d, tb, held_tags, &nheld, marked_tags, &nmarked, err, errcap) != 0) {
        failed = 1;
        break;
      }
    }
    sort_u64(held_tags, nheld);
    sort_u64(marked_tags, nmarked);
    tb_appendf(tb, "|held=");
    if (append_tag_list(tb, held_tags, nheld) != 0) {
      set_err(err, errcap, "held trace formatting overflow");
      failed = 1;
      break;
    }
    tb_appendf(tb, "|marked=");
    if (append_tag_list(tb, marked_tags, nmarked) != 0) {
      set_err(err, errcap, "marked trace formatting overflow");
      failed = 1;
      break;
    }
    tb_appendf(tb, "|finalized=%llu\n",
               (unsigned long long)payload_finalizer_count());
    if (tb->failed) {
      set_err(err, errcap, "trace buffer overflow");
      failed = 1;
      break;
    }
    if (tb->len - record_start > PCC_MAX_TRACE_LINE) {
      set_err(err, errcap, "trace record exceeds %d bytes", PCC_MAX_TRACE_LINE);
      failed = 1;
      break;
    }
  }
  if (failed) {
    char copy[512];
    snprintf(copy, sizeof(copy), "%s", err[0] != '\0' ? err : "driver setup failure");
    snprintf(err, errcap, "%s", copy);
  }
  cleanup_driver(&d);
  return failed ? -1 : 0;
}

LEAN_EXPORT lean_object *pcc_trace_script(lean_object *script_arg) {
  size_t len = lean_string_size(script_arg);
  if (len == 0) return driver_io_error("pcc setup: empty Lean String object");
  len -= 1;
  const char *script = lean_string_cstr(script_arg);
  payload_reset_finalizers();
  ParsedOp ops[PCC_MAX_STEPS];
  int n = 0;
  char parse_err[512];
  parse_err[0] = '\0';
  if (parse_script(script, len, ops, &n, parse_err, sizeof(parse_err)) != 0) {
    char msg[768];
    snprintf(msg, sizeof(msg), "pcc script setup error: %s", parse_err);
    return driver_io_error(msg);
  }
  TraceBuf tb;
  tb_init(&tb);
  if (tb.data == NULL) return driver_io_error("pcc setup: trace buffer allocation failed");
  char run_err[512];
  run_err[0] = '\0';
  if (run_trace(ops, n, &tb, run_err, sizeof(run_err)) != 0 || tb.failed) {
    tb_free(&tb);
    char msg[768];
    snprintf(msg, sizeof(msg), "pcc driver setup error: %s",
             run_err[0] != '\0' ? run_err : "trace buffer overflow");
    return driver_io_error(msg);
  }
  lean_object *out = lean_mk_string(tb.data);
  tb_free(&tb);
  return lean_io_result_mk_ok(out);
}

/* ---------------------------------------------------------------------------------------------------
   PCC2 ownership and lifecycle controls
   --------------------------------------------------------------------------------------------------- */

typedef struct {
  char *data;
  size_t cap;
  size_t len;
  int failed;
} LineBuf;

static void line_init(LineBuf *b, char *data, size_t cap) {
  b->data = data;
  b->cap = cap;
  b->len = 0;
  b->failed = 0;
  if (data == NULL || cap == 0) b->failed = 1;
  else data[0] = '\0';
}

static void line_add(LineBuf *b, const char *fmt, ...) {
  if (b->failed) return;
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

static int queue_to_buf(b_lean_obj_arg cell, ListLenFn len_fn, ListAtFn at_fn,
                        char *out, size_t outcap, char *err, size_t errcap) {
  uint64_t n = len_fn(cell);
  if (n == 0) {
    snprintf(out, outcap, "-");
    return 0;
  }
  size_t off = 0;
  for (uint64_t i = 0; i < n; i++) {
    lean_object *o = at_fn(cell, i);
    if (o == NULL) {
      set_err(err, errcap, "queue probe returned NULL at index %llu", (unsigned long long)i);
      return -1;
    }
    int w = snprintf(out + off, outcap - off, "%s%llu", i == 0 ? "" : ",",
                     (unsigned long long)payload_tag(o));
    if (w < 0 || (size_t)w >= outcap - off) {
      set_err(err, errcap, "queue list formatting overflow");
      return -1;
    }
    off += (size_t)w;
  }
  return 0;
}

static lean_object *cell_new_or_error(char *err, size_t errcap) {
  lean_object *r = np_pinned_cell_new();
  if (lean_io_result_is_ok(r)) return lean_io_result_take_value(r);
  lean_dec(r);
  set_err(err, errcap, "new allocation failed");
  return NULL;
}

LEAN_EXPORT lean_object *pcc_lifecycle_case(lean_object *case_arg) {
  size_t len = lean_string_size(case_arg);
  if (len == 0) return driver_io_error("pcc lifecycle: empty Lean String object");
  len -= 1;
  const char *name = lean_string_cstr(case_arg);
  char out[8192];
  char err[512];
  err[0] = '\0';
  LineBuf b;
  line_init(&b, out, sizeof(out));
  payload_reset_finalizers();

  if (strcmp(name, "control-drop") == 0) {
    lean_object *p = payload_new(900);
    if (p == NULL) return driver_io_error("pcc lifecycle: payload allocation failed");
    uint64_t tag = payload_tag(p);
    uint64_t mt = payload_mt_bit(p);
    uint64_t rc = payload_rc(p);
    uint64_t before = payload_finalizer_count();
    lean_dec(p);
    uint64_t after = payload_finalizer_count();
    line_add(&b,
      "lifecycle|role=ownership|case=control-drop|controlTag=%llu|controlMt=%llu|controlRc=%llu|finalizedBeforeControl=%llu|finalizedAfterControl=%llu|done=1",
      (unsigned long long)tag, (unsigned long long)mt, (unsigned long long)rc,
      (unsigned long long)before, (unsigned long long)after);
  } else if (strcmp(name, "retained-alias-refusal-unmarked") == 0) {
    lean_object *cell = cell_new_or_error(err, sizeof(err));
    if (cell == NULL) return driver_io_error(err);
    np_pinned_cell_close(cell);
    lean_object *p = payload_new(3);
    if (p == NULL) {
      lean_dec(cell);
      return driver_io_error("pcc lifecycle: payload allocation failed");
    }
    lean_inc(p);
    uint64_t finalized_before = payload_finalizer_count();
    uint64_t mt_before = payload_mt_bit(p);
    uint64_t rc_before = payload_rc(p);
    uint64_t admitted = np_pinned_cell_try_push_foreign(cell, p);
    uint64_t mt_after = payload_mt_bit(p);
    uint64_t rc_after = payload_rc(p);
    uint64_t tag = payload_tag(p);
    uint64_t readable = tag == 3 ? 1 : 0;
    uint64_t finalized_after_refusal = payload_finalizer_count();
    uint64_t closed_after = np_pinned_test_closed(cell);
    uint64_t destroyed_after = np_pinned_test_destroyed(cell);
    uint64_t depth_after = np_pinned_cell_depth(cell);
    uint64_t ready_after = np_pinned_cell_ready(cell);
    char owner[512], foreign[512], backlog[512];
    if (queue_to_buf(cell, np_pinned_test_owner_len, np_pinned_test_owner_at, owner, sizeof(owner), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_foreign_len, np_pinned_test_foreign_at, foreign, sizeof(foreign), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_backlog_len, np_pinned_test_backlog_at, backlog, sizeof(backlog), err, sizeof(err)) != 0) {
      lean_dec(p); lean_dec(cell);
      return driver_io_error(err);
    }
    lean_dec(p);
    uint64_t finalized_after_alias_drop = payload_finalizer_count();
    lean_dec(cell);
    line_add(&b,
      "lifecycle|role=ownership|case=retained-alias-refusal-unmarked|retainedAdmitted=%llu|retainedMtBefore=%llu|retainedMtAfter=%llu|retainedRcBefore=%llu|retainedRcAfter=%llu|retainedTag=%llu|retainedReadable=%llu|retainedFinalizedBefore=%llu|retainedFinalizedAfterRefusal=%llu|retainedFinalizedAfterAliasDrop=%llu|retainedClosedAfter=%llu|retainedDestroyedAfter=%llu|retainedDepthAfter=%llu|retainedReadyAfter=%llu|retainedOwnerAfter=%s|retainedForeignAfter=%s|retainedBacklogAfter=%s|done=1",
      (unsigned long long)admitted, (unsigned long long)mt_before, (unsigned long long)mt_after,
      (unsigned long long)rc_before, (unsigned long long)rc_after, (unsigned long long)tag,
      (unsigned long long)readable, (unsigned long long)finalized_before,
      (unsigned long long)finalized_after_refusal,
      (unsigned long long)finalized_after_alias_drop,
      (unsigned long long)closed_after, (unsigned long long)destroyed_after,
      (unsigned long long)depth_after, (unsigned long long)ready_after,
      owner, foreign, backlog);
  } else if (strcmp(name, "accepted-marked-destroy-once") == 0) {
    lean_object *cell = cell_new_or_error(err, sizeof(err));
    if (cell == NULL) return driver_io_error(err);
    lean_object *p = payload_new(7);
    if (p == NULL) { lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    uint64_t admitted = np_pinned_cell_try_push_foreign(cell, p);
    const char *accepted_outcome = admitted != 0 ? "accepted" : "refused";
    lean_object *borrowed = np_pinned_test_foreign_at(cell, 0);
    uint64_t accepted_mt = borrowed != NULL ? payload_mt_bit(borrowed) : 0;
    uint64_t accepted_rc = borrowed != NULL ? payload_rc(borrowed) : 0;
    uint64_t finalized_before = payload_finalizer_count();
    np_pinned_cell_destroy(cell);
    uint64_t finalized_after_destroy = payload_finalizer_count();
    np_pinned_cell_destroy(cell);
    uint64_t finalized_after_second = payload_finalizer_count();
    uint64_t closed_after = np_pinned_test_closed(cell);
    uint64_t destroyed_after = np_pinned_test_destroyed(cell);
    uint64_t depth_after = np_pinned_cell_depth(cell);
    uint64_t ready_after = np_pinned_cell_ready(cell);
    char owner[512], foreign[512], backlog[512];
    if (queue_to_buf(cell, np_pinned_test_owner_len, np_pinned_test_owner_at, owner, sizeof(owner), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_foreign_len, np_pinned_test_foreign_at, foreign, sizeof(foreign), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_backlog_len, np_pinned_test_backlog_at, backlog, sizeof(backlog), err, sizeof(err)) != 0) {
      lean_dec(cell);
      return driver_io_error(err);
    }
    lean_dec(cell);
    uint64_t finalized_after_shell = payload_finalizer_count();
    line_add(&b,
      "lifecycle|role=ownership|case=accepted-marked-destroy-once|acceptedOutcome=%s|acceptedMt=%llu|acceptedRc=%llu|acceptedFinalizedBefore=%llu|acceptedFinalizedAfterDestroy=%llu|acceptedFinalizedAfterSecondDestroy=%llu|acceptedFinalizedAfterShellDrop=%llu|destroyClosedAfter=%llu|destroyDestroyedAfter=%llu|destroyDepthAfter=%llu|destroyReadyAfter=%llu|destroyOwnerAfter=%s|destroyForeignAfter=%s|destroyBacklogAfter=%s|done=1",
      accepted_outcome, (unsigned long long)accepted_mt, (unsigned long long)accepted_rc,
      (unsigned long long)finalized_before, (unsigned long long)finalized_after_destroy,
      (unsigned long long)finalized_after_second, (unsigned long long)finalized_after_shell,
      (unsigned long long)closed_after, (unsigned long long)destroyed_after,
      (unsigned long long)depth_after, (unsigned long long)ready_after,
      owner, foreign, backlog);
  } else if (strcmp(name, "taken-held-survives-destroy") == 0) {
    lean_object *cell = cell_new_or_error(err, sizeof(err));
    if (cell == NULL) return driver_io_error(err);
    lean_object *p = payload_new(8);
    if (p == NULL) { lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    np_pinned_cell_try_push_foreign(cell, p);
    np_pinned_cell_set_prefer(cell, 5);
    lean_object *some = np_pinned_cell_take(cell);
    const char *held_outcome = "none";
    uint64_t held_value = 0, held_mt = 0, held_rc = 0;
    if (!lean_is_scalar(some)) {
      if (lean_obj_tag(some) == 1) {
        lean_object *item = lean_ctor_get(some, 0);
        held_outcome = "some";
        held_value = payload_tag(item);
        held_mt = payload_mt_bit(item);
        held_rc = payload_rc(item);
      } else {
        lean_dec(some); lean_dec(cell);
        return driver_io_error("pcc lifecycle: take returned unexpected Option tag");
      }
    }
    uint64_t prefer_after_take = np_pinned_cell_prefer(cell);
    uint64_t finalized_before = payload_finalizer_count();
    np_pinned_cell_destroy(cell);
    uint64_t finalized_after_destroy = payload_finalizer_count();
    uint64_t taken_after = np_pinned_cell_taken(cell);
    uint64_t depth_after = np_pinned_cell_depth(cell);
    uint64_t destroyed_after = np_pinned_test_destroyed(cell);
    uint64_t closed_after = np_pinned_test_closed(cell);
    uint64_t prefer_after_destroy = np_pinned_cell_prefer(cell);
    uint64_t finalized_after_drop = finalized_after_destroy;
    if (!lean_is_scalar(some)) {
      lean_dec(some);
      finalized_after_drop = payload_finalizer_count();
    }
    lean_dec(cell);
    line_add(&b,
      "lifecycle|role=ownership|case=taken-held-survives-destroy|heldOutcome=%s|heldValue=%llu|heldMt=%llu|heldRc=%llu|heldFinalizedBeforeDestroy=%llu|heldFinalizedAfterDestroy=%llu|heldFinalizedAfterDrop=%llu|cellTakenAfterDestroy=%llu|cellDepthAfterDestroy=%llu|cellDestroyedAfterDestroy=%llu|cellClosedAfterDestroy=%llu|cellPreferAfterTake=%llu|cellPreferAfterDestroy=%llu|done=1",
      held_outcome, (unsigned long long)held_value, (unsigned long long)held_mt,
      (unsigned long long)held_rc, (unsigned long long)finalized_before,
      (unsigned long long)finalized_after_destroy, (unsigned long long)finalized_after_drop,
      (unsigned long long)taken_after, (unsigned long long)depth_after,
      (unsigned long long)destroyed_after, (unsigned long long)closed_after,
      (unsigned long long)prefer_after_take, (unsigned long long)prefer_after_destroy);
  } else if (strcmp(name, "shell-finalize-releases-queues-once") == 0) {
    lean_object *cell = cell_new_or_error(err, sizeof(err));
    if (cell == NULL) return driver_io_error(err);
    lean_object *p1 = payload_new(1);
    if (p1 == NULL) { lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    np_pinned_cell_push_owner(cell, p1);
    lean_object *some = np_pinned_cell_take(cell);
    if (lean_is_scalar(some)) {
      lean_dec(cell);
      return driver_io_error("pcc lifecycle: held take returned none");
    }
    lean_object *held_item = lean_ctor_get(some, 0);
    uint64_t held_value = payload_tag(held_item);
    uint64_t held_mt = payload_mt_bit(held_item);
    uint64_t held_rc = payload_rc(held_item);
    lean_object *p2 = payload_new(2);
    if (p2 == NULL) { lean_dec(some); lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    np_pinned_cell_push_owner(cell, p2);
    lean_object *p3 = payload_new(3);
    if (p3 == NULL) { lean_dec(some); lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    np_pinned_cell_try_push_foreign(cell, p3);
    char owner[512], foreign[512], backlog[512];
    if (queue_to_buf(cell, np_pinned_test_owner_len, np_pinned_test_owner_at, owner, sizeof(owner), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_foreign_len, np_pinned_test_foreign_at, foreign, sizeof(foreign), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_backlog_len, np_pinned_test_backlog_at, backlog, sizeof(backlog), err, sizeof(err)) != 0) {
      lean_dec(some); lean_dec(cell);
      return driver_io_error(err);
    }
    uint64_t ready_before = np_pinned_cell_ready(cell);
    uint64_t depth_before = np_pinned_cell_depth(cell);
    uint64_t taken_before = np_pinned_cell_taken(cell);
    uint64_t prefer_before = np_pinned_cell_prefer(cell);
    uint64_t closed_before = np_pinned_test_closed(cell);
    uint64_t destroyed_before = np_pinned_test_destroyed(cell);
    uint64_t finalized_before = payload_finalizer_count();
    lean_dec(cell);
    cell = NULL;
    uint64_t finalized_after_drop = payload_finalizer_count();
    lean_dec(some);
    uint64_t finalized_after_held_drop = payload_finalizer_count();
    line_add(&b,
      "lifecycle|role=ownership|case=shell-finalize-releases-queues-once|shellOwnerBefore=%s|shellForeignBefore=%s|shellBacklogBefore=%s|shellReadyBefore=%llu|shellDepthBefore=%llu|shellTakenBefore=%llu|shellPreferBefore=%llu|shellClosedBefore=%llu|shellDestroyedBefore=%llu|shellHeldValue=%llu|shellHeldMt=%llu|shellHeldRc=%llu|shellFinalizedBeforeDrop=%llu|shellFinalizedAfterDrop=%llu|shellFinalizedAfterHeldDrop=%llu|done=1",
      owner, foreign, backlog, (unsigned long long)ready_before,
      (unsigned long long)depth_before, (unsigned long long)taken_before,
      (unsigned long long)prefer_before, (unsigned long long)closed_before,
      (unsigned long long)destroyed_before, (unsigned long long)held_value,
      (unsigned long long)held_mt, (unsigned long long)held_rc,
      (unsigned long long)finalized_before, (unsigned long long)finalized_after_drop,
      (unsigned long long)finalized_after_held_drop);
  } else if (strcmp(name, "tombstone-late-push-refusals") == 0) {
    lean_object *cell = cell_new_or_error(err, sizeof(err));
    if (cell == NULL) return driver_io_error(err);
    np_pinned_cell_destroy(cell);
    uint64_t destroyed_before = np_pinned_test_destroyed(cell);
    char owner_before[512], foreign_before[512], backlog_before[512];
    if (queue_to_buf(cell, np_pinned_test_owner_len, np_pinned_test_owner_at, owner_before, sizeof(owner_before), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_foreign_len, np_pinned_test_foreign_at, foreign_before, sizeof(foreign_before), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_backlog_len, np_pinned_test_backlog_at, backlog_before, sizeof(backlog_before), err, sizeof(err)) != 0) {
      lean_dec(cell);
      return driver_io_error(err);
    }
    uint64_t depth_before = np_pinned_cell_depth(cell);
    uint64_t ready_before = np_pinned_cell_ready(cell);
    uint64_t taken_before = np_pinned_cell_taken(cell);
    uint64_t prefer_before = np_pinned_cell_prefer(cell);
    uint64_t closed_before = np_pinned_test_closed(cell);

    lean_object *p9 = payload_new(9);
    if (p9 == NULL) { lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    lean_inc(p9);
    uint64_t owner_rc_before = payload_rc(p9);
    uint64_t owner_mt_before = payload_mt_bit(p9);
    uint64_t owner_fin_before = payload_finalizer_count();
    np_pinned_cell_push_owner(cell, p9);
    uint64_t owner_rc_after = payload_rc(p9);
    uint64_t owner_mt_after = payload_mt_bit(p9);
    uint64_t owner_tag = payload_tag(p9);
    uint64_t owner_readable = owner_tag == 9 ? 1 : 0;
    lean_dec(p9);
    uint64_t owner_fin_after = payload_finalizer_count();

    lean_object *p10 = payload_new(10);
    if (p10 == NULL) { lean_dec(cell); return driver_io_error("pcc lifecycle: payload allocation failed"); }
    lean_inc(p10);
    uint64_t after_rc_before = payload_rc(p10);
    uint64_t after_mt_before = payload_mt_bit(p10);
    np_pinned_cell_push_after_close(cell, p10);
    uint64_t after_rc_after = payload_rc(p10);
    uint64_t after_mt_after = payload_mt_bit(p10);
    uint64_t after_tag = payload_tag(p10);
    uint64_t after_readable = after_tag == 10 ? 1 : 0;
    lean_dec(p10);
    uint64_t after_fin_after = payload_finalizer_count();

    uint64_t depth_after = np_pinned_cell_depth(cell);
    uint64_t ready_after = np_pinned_cell_ready(cell);
    char owner_after[512], foreign_after[512], backlog_after[512];
    if (queue_to_buf(cell, np_pinned_test_owner_len, np_pinned_test_owner_at, owner_after, sizeof(owner_after), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_foreign_len, np_pinned_test_foreign_at, foreign_after, sizeof(foreign_after), err, sizeof(err)) != 0 ||
        queue_to_buf(cell, np_pinned_test_backlog_len, np_pinned_test_backlog_at, backlog_after, sizeof(backlog_after), err, sizeof(err)) != 0) {
      lean_dec(cell);
      return driver_io_error(err);
    }
    lean_dec(cell);
    line_add(&b,
      "lifecycle|role=ownership|case=tombstone-late-push-refusals|lateDestroyedBefore=%llu|lateOwnerBefore=%s|lateForeignBefore=%s|lateBacklogBefore=%s|lateDepthBefore=%llu|lateReadyBefore=%llu|lateTakenBefore=%llu|latePreferBefore=%llu|lateClosedBefore=%llu|lateOwnerRcBefore=%llu|lateOwnerRcAfter=%llu|lateOwnerMtBefore=%llu|lateOwnerMtAfter=%llu|lateOwnerTag=%llu|lateOwnerReadable=%llu|lateOwnerFinalizedBefore=%llu|lateOwnerFinalizedAfterDrop=%llu|lateAfterRcBefore=%llu|lateAfterRcAfter=%llu|lateAfterMtBefore=%llu|lateAfterMtAfter=%llu|lateAfterTag=%llu|lateAfterReadable=%llu|lateAfterFinalizedAfterDrop=%llu|lateDepthAfter=%llu|lateReadyAfter=%llu|lateOwnerAfter=%s|lateForeignAfter=%s|lateBacklogAfter=%s|done=1",
      (unsigned long long)destroyed_before, owner_before, foreign_before, backlog_before,
      (unsigned long long)depth_before, (unsigned long long)ready_before,
      (unsigned long long)taken_before, (unsigned long long)prefer_before,
      (unsigned long long)closed_before, (unsigned long long)owner_rc_before,
      (unsigned long long)owner_rc_after, (unsigned long long)owner_mt_before,
      (unsigned long long)owner_mt_after, (unsigned long long)owner_tag,
      (unsigned long long)owner_readable, (unsigned long long)owner_fin_before,
      (unsigned long long)owner_fin_after, (unsigned long long)after_rc_before,
      (unsigned long long)after_rc_after, (unsigned long long)after_mt_before,
      (unsigned long long)after_mt_after, (unsigned long long)after_tag,
      (unsigned long long)after_readable, (unsigned long long)after_fin_after,
      (unsigned long long)depth_after, (unsigned long long)ready_after,
      owner_after, foreign_after, backlog_after);
  } else {
    return driver_io_error("pcc lifecycle: unknown case name");
  }
  if (b.failed) return driver_io_error("pcc lifecycle: record formatting overflow");
  return lean_io_result_mk_ok(lean_mk_string(out));
}
