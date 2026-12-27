/* Native owner-close wait-slot state-machine probe for FP5, see
 * tests/pinned-recv-fastpath-contract.md.
 *
 * Standalone C main compiled in scratch with a temporary -DPINNED_CELL_TEST object of c/pinned_cell.c and
 * linked by leanc against libuv. It calls only the production np_owner_wait_* exports, the np_pinned_cell_*
 * cell operations and the read-only np_owner_wait_test_* / np_pinned_test_* probes. One probe-owned counted
 * external payload class supplies payload tags and finalizer counts; for one sentinel tag its finalizer calls
 * np_pinned_cell_close on the live cell to prove release runs without the submission mutex held.
 */
#define _GNU_SOURCE
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void lean_initialize_runtime_module(void);

extern lean_object *np_pinned_cell_new(void);
extern lean_object *np_pinned_cell_push_owner(b_lean_obj_arg cell_arg, lean_object *item);
extern lean_object *np_pinned_cell_push_after_close(b_lean_obj_arg cell_arg, lean_object *item);
extern lean_object *np_pinned_cell_take(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_depth(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_taken(b_lean_obj_arg cell_arg);
extern uint64_t np_pinned_cell_ready(b_lean_obj_arg cell_arg);
extern lean_object *np_pinned_cell_close(b_lean_obj_arg cell_arg);
extern lean_object *np_pinned_cell_destroy(b_lean_obj_arg cell_arg);

extern uint64_t np_owner_wait_register(b_lean_obj_arg cell_arg, lean_object *payload);
extern uint64_t np_owner_wait_commit(b_lean_obj_arg cell_arg, uint64_t id, lean_object *item,
                                     uint64_t ownerOrigin);
extern uint64_t np_owner_wait_cancel(b_lean_obj_arg cell_arg, uint64_t id);
extern uint64_t np_owner_wait_seal(b_lean_obj_arg cell_arg);

extern uint64_t np_pinned_test_closed(b_lean_obj_arg cell_arg);
extern uint64_t np_owner_wait_test_capacity(void);
extern uint64_t np_owner_wait_test_state(b_lean_obj_arg cell_arg, uint64_t index);
extern uint64_t np_owner_wait_test_phase(b_lean_obj_arg cell_arg, uint64_t index);
extern uint64_t np_owner_wait_test_generation(b_lean_obj_arg cell_arg, uint64_t index);
extern uint64_t np_owner_wait_test_closing(b_lean_obj_arg cell_arg);
extern uint64_t np_owner_wait_test_destroyed(b_lean_obj_arg cell_arg);
extern uint64_t np_owner_wait_test_residual(b_lean_obj_arg cell_arg);

#define FP5_GEN_MASK ((1ULL << 59) - 1)

static void fail(const char *message) {
  fprintf(stderr, "pinned-owner-wait probe setup error: %s\n", message);
  exit(2);
}

typedef struct {
  uint64_t tag;
} probe_payload_t;

static _Atomic(uint64_t) g_finalized;
static lean_external_class *g_payload_class;
static pthread_once_t g_payload_class_once = PTHREAD_ONCE_INIT;
static _Atomic(lean_object *) g_sentinel_cell;
static _Atomic(uint64_t) g_sentinel_tag;

static void payload_finalize(void *data) {
  probe_payload_t *payload = (probe_payload_t *)data;
  uint64_t tag = payload->tag;
  atomic_fetch_add_explicit(&g_finalized, 1, memory_order_relaxed);
  if (tag != 0) {
    uint64_t sentinel = atomic_load_explicit(&g_sentinel_tag, memory_order_acquire);
    if (sentinel == tag) {
      lean_object *cell = atomic_load_explicit(&g_sentinel_cell, memory_order_acquire);
      if (cell != NULL) (void)np_pinned_cell_close(cell);
    }
  }
  free(payload);
}

static void payload_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_payload_class(void) {
  g_payload_class = lean_register_external_class(payload_finalize, payload_foreach);
}

static lean_object *payload_alloc(uint64_t tag) {
  pthread_once(&g_payload_class_once, init_payload_class);
  probe_payload_t *payload = (probe_payload_t *)malloc(sizeof(probe_payload_t));
  if (payload == NULL) fail("payload allocation failed");
  payload->tag = tag;
  return lean_alloc_external(g_payload_class, payload);
}

static uint64_t payload_tag(lean_object *o) {
  return ((probe_payload_t *)lean_get_external_data(o))->tag;
}

static uint64_t payload_is_mt(lean_object *o) {
  return lean_is_mt(o) ? 1 : 0;
}

static uint64_t payload_rc(lean_object *o) {
  int rc = lean_internal_get_rc(o);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

static uint64_t fin(void) {
  return atomic_load_explicit(&g_finalized, memory_order_relaxed);
}

static lean_object *cell_new(void) {
  lean_object *r = np_pinned_cell_new();
  if (r == NULL || lean_is_scalar(r) || !lean_io_result_is_ok(r)) {
    if (r != NULL) lean_dec(r);
    fail("np_pinned_cell_new did not return an ok IO result");
  }
  lean_object *cell = (lean_object *)lean_io_result_take_value(r);
  if (cell == NULL) fail("np_pinned_cell_new returned a null cell");
  return cell;
}

/* Returns the owned Option value holding the taken payload, or NULL for none. */
static lean_object *take_option(lean_object *cell, uint64_t *out_tag) {
  lean_object *r = np_pinned_cell_take(cell);
  if (lean_is_scalar(r)) {
    if (lean_unbox(r) != 0) fail("np_pinned_cell_take returned a nonzero scalar");
    return NULL;
  }
  lean_object *item = lean_ctor_get(r, 0);
  if (out_tag != NULL) *out_tag = payload_tag(item);
  return r;
}

/* Takes one item, reads its tag and drops the taken reference; returns 1 if one was present. */
static int take_tag(lean_object *cell, uint64_t *out_tag) {
  lean_object *o = take_option(cell, out_tag);
  if (o == NULL) return 0;
  lean_dec(o);
  return 1;
}

static int count_unique_sorted(uint64_t *values, int n) {
  if (n <= 0) return 0;
  /* Insertion sort is enough for the bounded probe sizes. */
  for (int i = 1; i < n; i++) {
    uint64_t v = values[i];
    int j = i - 1;
    while (j >= 0 && values[j] > v) {
      values[j + 1] = values[j];
      j--;
    }
    values[j + 1] = v;
  }
  int unique = 1;
  for (int i = 1; i < n; i++) {
    if (values[i] != values[i - 1]) unique++;
  }
  return unique;
}

static int count_distinct_in_set(const uint64_t *taken, int n, const uint64_t *allowed, int m) {
  uint64_t distinct[64];
  int nd = 0;
  for (int i = 0; i < n; i++) {
    int in_allowed = 0;
    for (int j = 0; j < m; j++) {
      if (taken[i] == allowed[j]) {
        in_allowed = 1;
        break;
      }
    }
    if (!in_allowed) continue;
    int seen = 0;
    for (int k = 0; k < nd; k++) {
      if (distinct[k] == taken[i]) {
        seen = 1;
        break;
      }
    }
    if (!seen) {
      if (nd >= 64) fail("distinct tag set overflow");
      distinct[nd++] = taken[i];
    }
  }
  return nd;
}

typedef struct {
  lean_object *cell;
  uint64_t id;
  lean_object *item;
  uint64_t result;
  pthread_barrier_t *barrier;
} commit_arg_t;

static void *commit_thread(void *p) {
  commit_arg_t *a = (commit_arg_t *)p;
  pthread_barrier_wait(a->barrier);
  a->result = np_owner_wait_commit(a->cell, a->id, a->item, 0);
  return NULL;
}

typedef struct {
  lean_object *cell;
  uint64_t id;
  uint64_t result;
  pthread_barrier_t *barrier;
} cancel_arg_t;

static void *cancel_thread(void *p) {
  cancel_arg_t *a = (cancel_arg_t *)p;
  pthread_barrier_wait(a->barrier);
  a->result = np_owner_wait_cancel(a->cell, a->id);
  return NULL;
}

typedef struct {
  lean_object *cell;
  uint64_t result;
  pthread_barrier_t *barrier;
} seal_arg_t;

static void *seal_thread(void *p) {
  seal_arg_t *a = (seal_arg_t *)p;
  pthread_barrier_wait(a->barrier);
  a->result = np_owner_wait_seal(a->cell);
  return NULL;
}

typedef struct {
  lean_object *cell;
  int thread_index;
  pthread_barrier_t *barrier;
  _Atomic(uint64_t) *registered;
  _Atomic(uint64_t) *failures;
  _Atomic(uint64_t) *commits;
  _Atomic(uint64_t) *cancels;
  _Atomic(uint64_t) *left_registered;
  _Atomic(uint64_t) *refusals_untouched;
} stress_arg_t;

#define STRESS_THREADS 4
#define STRESS_ROUNDS 256

static void *stress_thread(void *p) {
  stress_arg_t *a = (stress_arg_t *)p;
  pthread_barrier_wait(a->barrier);
  for (uint64_t round = 0; round < STRESS_ROUNDS; round++) {
    uint64_t idx = (uint64_t)a->thread_index * STRESS_ROUNDS + round;
    lean_object *R = payload_alloc(700000 + idx);
    uint64_t id = np_owner_wait_register(a->cell, R);
    if (id == 0) {
      if (!(payload_rc(R) == 1 && payload_is_mt(R) == 0)) {
        atomic_store_explicit(a->refusals_untouched, 0, memory_order_relaxed);
      }
      atomic_fetch_add_explicit(a->failures, 1, memory_order_relaxed);
      lean_dec(R);
      continue;
    }
    atomic_fetch_add_explicit(a->registered, 1, memory_order_relaxed);
    lean_dec(R);
    uint64_t action = (round + (uint64_t)a->thread_index) % 3;
    if (action == 0) {
      lean_object *N = payload_alloc(800000 + idx);
      uint64_t result = np_owner_wait_commit(a->cell, id, N, 0);
      if (result == 2) atomic_fetch_add_explicit(a->commits, 1, memory_order_relaxed);
      lean_dec(N);
    } else if (action == 1) {
      uint64_t result = np_owner_wait_cancel(a->cell, id);
      if (result == 1) atomic_fetch_add_explicit(a->cancels, 1, memory_order_relaxed);
    } else {
      atomic_fetch_add_explicit(a->left_registered, 1, memory_order_relaxed);
    }
  }
  return NULL;
}

/* Record schema in exact field order. Every field is a bit (0/1) or a decimal nat; the loader enforces the
   classes, and the probe only ever writes 0/1 for the bit fields below. */
#define FP5_FIELDS(X) \
  X(ctlPinnedCellNew) X(ctlPinnedCellQueue) X(ctlFinalizerCounter) X(probeCapacity) X(probeOobMax) \
  X(regIdOk) X(regSlot) X(regGen) X(regPhase) X(regResidual) X(regMt) X(regRc) \
  X(regFinalizedBeforeDrop) X(cancelResult) X(cancelResidual) X(cancelPhase) X(cancelGenKept) \
  X(cancelRcAfterCell) X(cancelFinalizedBeforeCallerDrop) X(cancelFinalizedAfterCallerDrop) \
  X(repeatCancel) X(repeatCancelResidual) X(reuseSameSlot) X(reuseGenDelta) X(staleCommitRefused) \
  X(staleCancelRefused) X(reusePhase) X(reuseRc) X(reuseMt) X(reuseCancelResult) X(decodeRefusedCount) \
  X(decodeSlotUnchanged) X(decodeAfterCancelCommit) X(decodeCancelResult) X(commitOwnerResult) \
  X(commitOwnerDepth) X(commitOwnerReady) X(commitOwnerPhase) X(commitOwnerResidual) \
  X(commitOldFinalizedBefore) X(commitOldFinalizedAfter) X(commitNewMt) X(commitNewRc) \
  X(commitNewFinalizedBeforeTake) X(commitRepeatResult) X(commitRepeatRc) X(commitRepeatMt) \
  X(commitTakenCount) X(commitTakenTagMatches) X(commitSecondTakeNone) X(commitNewFinalizedDelta) \
  X(commitForeignResult) X(commitForeignReady) X(commitForeignDepth) X(commitForeignPhase) \
  X(commitForeignOldFinalizedDelta) X(commitForeignNewMt) X(commitForeignNewRc) \
  X(commitForeignTakenTagMatches) X(commitForeignFinalizedDelta) X(sealResultCount) X(sealClosing) \
  X(sealResidual) X(sealAllEmpty) X(sealReady) X(sealDepth) X(sealRepeatCount) X(sealRepeatDepth) \
  X(sealRefuseRegister) X(sealRefusePayloadMt) X(sealRefusePayloadRc) X(sealCommitOld) X(sealCancelOld) \
  X(sealTakenCount) X(sealTakenBothTags) X(sealThirdTakeNone) X(sealFinalizedDelta) X(fullRegistered) \
  X(fullDistinctSlots) X(fullResidual) X(fullExtraResult) X(fullExtraMt) X(fullExtraRc) \
  X(fullExtraFinalizedBeforeDrop) X(fullCancelAccepted) X(fullResidualAfterCancel) \
  X(fullFinalizedAfterCancel) X(fullExtraFinalizedAfterDrop) X(fullReuseResultNonzero) \
  X(fullReuseCancel) X(fullReuseFinalized) X(teardownLiveRegistered) X(teardownDestroyed) \
  X(teardownClosing) X(teardownResidual) X(teardownTombstones) X(teardownFinalizedBeforeDestroy) \
  X(teardownFinalizedAfterDestroy) X(teardownLateRegister) X(teardownLateRegisterMt) \
  X(teardownLateRegisterRc) X(teardownLateCommit) X(teardownLateCancel) X(teardownLateSeal) \
  X(teardownRepeatDestroyDelta) X(teardownShellDropDelta) X(shellLiveRegisterOk) \
  X(shellDropFinalizedDelta) X(reentrantCommitClose) X(reentrantTakenNewTag) X(raceCommitWinnerCount) \
  X(raceCommitLoserResult) X(raceCommitDepth) X(raceCommitLoserMt) X(raceCommitLoserRc) \
  X(raceCommitTakenMatchesWinner) X(raceCommitSecondTakeNone) X(raceCommitFinalizedDelta) \
  X(raceCancelCommitResult) X(raceCancelCancelResult) X(raceCancelDepth) X(raceCancelTakenMatches) \
  X(raceCancelNewRc) X(raceCancelNewMt) X(raceCancelRegisteredFinalizedDelta) X(raceCancelFinalizedDelta) \
  X(raceSealRounds) X(raceSealRegisteredTotal) X(raceSealCommitWinsTotal) X(raceSealSealWinsTotal) \
  X(raceSealQueueTotal) X(raceSealTakenTotal) X(raceSealUniqueTaken) X(raceSealAllocatedTotal) \
  X(raceSealFinalizedTotal) X(raceSealLosersUntouched) X(raceSealBadRounds) X(raceSealHangFree) \
  X(dualSealSum) X(dualSealDepth) X(dualSealTakenCount) X(dualSealUniqueTags) X(dualSealFinalized) \
  X(dualSealResidual) X(dualSealClosing) X(dualSealThirdTakeNone) X(stressRounds) X(stressRegistered) \
  X(stressRegisterFailures) X(stressCommits) X(stressCancels) X(stressLeftRegistered) X(stressSealed) \
  X(stressQueued) X(stressTaken) X(stressUniqueTaken) X(stressAllocated) X(stressFinalized) \
  X(stressRefusalsUntouched) X(stressHangFree)

typedef struct {
#define X(name) uint64_t name;
  FP5_FIELDS(X)
#undef X
} fp5_record_t;

int main(void) {
  lean_initialize_runtime_module();
  atomic_init(&g_finalized, 0);
  atomic_init(&g_sentinel_cell, NULL);
  atomic_init(&g_sentinel_tag, 0);

  fp5_record_t r;
  memset(&r, 0, sizeof(r));

  /* 1. Controls and capacity. */
  {
    lean_object *cell = cell_new();
    r.ctlPinnedCellNew = 1;
    lean_object *q = payload_alloc(7001);
    (void)np_pinned_cell_push_owner(cell, q);
    uint64_t d1 = np_pinned_cell_depth(cell);
    uint64_t tag = 0;
    int has = take_tag(cell, &tag);
    uint64_t d2 = np_pinned_cell_depth(cell);
    uint64_t tk = np_pinned_cell_taken(cell);
    r.ctlPinnedCellQueue = (d1 == 1 && has == 1 && tag == 7001 && d2 == 0 && tk == 1) ? 1 : 0;
    uint64_t f0 = fin();
    lean_object *p = payload_alloc(7002);
    lean_dec(p);
    r.ctlFinalizerCounter = (fin() == f0 + 1) ? 1 : 0;
    r.probeCapacity = np_owner_wait_test_capacity();
    uint64_t oob_state = np_owner_wait_test_state(cell, 16);
    uint64_t oob_phase = np_owner_wait_test_phase(cell, 16);
    uint64_t oob_gen = np_owner_wait_test_generation(cell, 16);
    r.probeOobMax = (oob_state == UINT64_MAX && oob_phase == UINT64_MAX &&
                     oob_gen == UINT64_MAX) ? 1 : 0;
    lean_dec(cell);
  }

  /* 2. Register / cancel / ABA slot reuse. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *A = payload_alloc(101);
    uint64_t id = np_owner_wait_register(cell, A);
    uint64_t slot = id & 0xFULL;
    uint64_t gen = (id >> 4) & FP5_GEN_MASK;
    r.regIdOk = (id != 0 && (id >> 63) == 1 && slot < 16 && gen >= 1) ? 1 : 0;
    r.regSlot = slot;
    r.regGen = gen;
    r.regPhase = np_owner_wait_test_phase(cell, slot);
    r.regResidual = np_owner_wait_test_residual(cell);
    r.regMt = payload_is_mt(A);
    r.regRc = payload_rc(A);
    r.regFinalizedBeforeDrop = fin() - base;
    r.cancelResult = np_owner_wait_cancel(cell, id);
    r.cancelResidual = np_owner_wait_test_residual(cell);
    r.cancelPhase = np_owner_wait_test_phase(cell, slot);
    r.cancelGenKept = (np_owner_wait_test_generation(cell, slot) == gen) ? 1 : 0;
    r.cancelRcAfterCell = payload_rc(A);
    r.cancelFinalizedBeforeCallerDrop = fin() - base;
    lean_dec(A);
    r.cancelFinalizedAfterCallerDrop = fin() - base;
    r.repeatCancel = np_owner_wait_cancel(cell, id);
    r.repeatCancelResidual = np_owner_wait_test_residual(cell);
    lean_object *B = payload_alloc(102);
    uint64_t idB = np_owner_wait_register(cell, B);
    uint64_t slotB = idB & 0xFULL;
    uint64_t genB = (idB >> 4) & FP5_GEN_MASK;
    r.reuseSameSlot = (idB != 0 && slotB == slot) ? 1 : 0;
    r.reuseGenDelta = (idB != 0) ? (genB - gen) : 0;
    r.staleCommitRefused = np_owner_wait_commit(cell, id, B, 0);
    r.staleCancelRefused = np_owner_wait_cancel(cell, id);
    r.reusePhase = np_owner_wait_test_phase(cell, slotB);
    r.reuseRc = payload_rc(B);
    r.reuseMt = payload_is_mt(B);
    r.reuseCancelResult = np_owner_wait_cancel(cell, idB);
    lean_dec(B);
    lean_dec(cell);
  }

  /* 3. Decode refusals and post-cancel commit refusal. */
  {
    lean_object *cell = cell_new();
    lean_object *C = payload_alloc(103);
    uint64_t id = np_owner_wait_register(cell, C);
    uint64_t slot = id & 0xFULL;
    uint64_t gen = (id >> 4) & FP5_GEN_MASK;
    uint64_t cleared = id & ~(1ULL << 63);
    uint64_t gen0 = (1ULL << 63) | slot;
    uint64_t genplus = (1ULL << 63) | (((gen + 1) & FP5_GEN_MASK) << 4) | slot;
    uint64_t refused = 0;
    refused += (np_owner_wait_commit(cell, 0, C, 0) == 0);
    refused += (np_owner_wait_cancel(cell, 0) == 0);
    refused += (np_owner_wait_commit(cell, cleared, C, 0) == 0);
    refused += (np_owner_wait_cancel(cell, cleared) == 0);
    refused += (np_owner_wait_commit(cell, gen0, C, 0) == 0);
    refused += (np_owner_wait_cancel(cell, gen0) == 0);
    refused += (np_owner_wait_commit(cell, genplus, C, 0) == 0);
    refused += (np_owner_wait_cancel(cell, genplus) == 0);
    r.decodeRefusedCount = refused;
    r.decodeSlotUnchanged =
        (np_owner_wait_test_phase(cell, slot) == 2 && np_owner_wait_test_residual(cell) == 1 &&
         payload_rc(C) == 2 && payload_is_mt(C) == 1)
            ? 1
            : 0;
    r.decodeCancelResult = np_owner_wait_cancel(cell, id);
    r.decodeAfterCancelCommit = np_owner_wait_commit(cell, id, C, 0);
    lean_dec(C);
    lean_dec(cell);
  }

  /* 4. Owner-origin commit. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *P = payload_alloc(104);
    uint64_t id = np_owner_wait_register(cell, P);
    uint64_t slot = id & 0xFULL;
    lean_dec(P);
    r.commitOldFinalizedBefore = fin() - base;
    lean_object *N = payload_alloc(204);
    r.commitOwnerResult = np_owner_wait_commit(cell, id, N, 1);
    r.commitOldFinalizedAfter = fin() - base;
    r.commitOwnerDepth = np_pinned_cell_depth(cell);
    r.commitOwnerReady = np_pinned_cell_ready(cell);
    r.commitOwnerPhase = np_owner_wait_test_phase(cell, slot);
    r.commitOwnerResidual = np_owner_wait_test_residual(cell);
    r.commitNewMt = payload_is_mt(N);
    r.commitNewRc = payload_rc(N);
    uint64_t base2 = fin();
    r.commitRepeatResult = np_owner_wait_commit(cell, id, N, 1);
    r.commitRepeatRc = payload_rc(N);
    r.commitRepeatMt = payload_is_mt(N);
    r.commitNewFinalizedBeforeTake = fin() - base2;
    uint64_t tag1 = 0, tag2 = 0;
    int has1 = take_tag(cell, &tag1);
    int has2 = take_tag(cell, &tag2);
    r.commitTakenCount = (uint64_t)((has1 ? 1 : 0) + (has2 ? 1 : 0));
    r.commitTakenTagMatches = (has1 && tag1 == 204) ? 1 : 0;
    r.commitSecondTakeNone = (has2 == 0) ? 1 : 0;
    lean_dec(N);
    r.commitNewFinalizedDelta = fin() - base2;
    lean_dec(cell);
  }

  /* 5. Foreign-origin commit. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *P2 = payload_alloc(105);
    uint64_t id = np_owner_wait_register(cell, P2);
    uint64_t slot = id & 0xFULL;
    lean_dec(P2);
    lean_object *N2 = payload_alloc(205);
    r.commitForeignResult = np_owner_wait_commit(cell, id, N2, 0);
    r.commitForeignOldFinalizedDelta = fin() - base;
    r.commitForeignReady = np_pinned_cell_ready(cell);
    r.commitForeignDepth = np_pinned_cell_depth(cell);
    r.commitForeignPhase = np_owner_wait_test_phase(cell, slot);
    r.commitForeignNewMt = payload_is_mt(N2);
    r.commitForeignNewRc = payload_rc(N2);
    uint64_t base2 = fin();
    uint64_t tag = 0;
    int has = take_tag(cell, &tag);
    r.commitForeignTakenTagMatches = (has && tag == 205) ? 1 : 0;
    lean_dec(N2);
    r.commitForeignFinalizedDelta = fin() - base2;
    lean_dec(cell);
  }

  /* 6. Seal. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *S1 = payload_alloc(106);
    uint64_t id1 = np_owner_wait_register(cell, S1);
    lean_object *S2 = payload_alloc(107);
    (void)np_owner_wait_register(cell, S2);
    lean_dec(S1);
    lean_dec(S2);
    r.sealResultCount = np_owner_wait_seal(cell);
    r.sealClosing = np_owner_wait_test_closing(cell);
    r.sealResidual = np_owner_wait_test_residual(cell);
    int all_empty = 1;
    for (uint64_t i = 0; i < 16; i++) {
      if (np_owner_wait_test_phase(cell, i) != 0) all_empty = 0;
    }
    r.sealAllEmpty = all_empty ? 1 : 0;
    r.sealReady = np_pinned_cell_ready(cell);
    r.sealDepth = np_pinned_cell_depth(cell);
    r.sealRepeatCount = np_owner_wait_seal(cell);
    r.sealRepeatDepth = np_pinned_cell_depth(cell);
    lean_object *S3 = payload_alloc(108);
    r.sealRefuseRegister = np_owner_wait_register(cell, S3);
    r.sealRefusePayloadMt = payload_is_mt(S3);
    r.sealRefusePayloadRc = payload_rc(S3);
    r.sealCommitOld = np_owner_wait_commit(cell, id1, S3, 1);
    r.sealCancelOld = np_owner_wait_cancel(cell, id1);
    uint64_t tagA = 0, tagB = 0, dummy = 0;
    int ha = take_tag(cell, &tagA);
    int hb = take_tag(cell, &tagB);
    int hc = take_tag(cell, &dummy);
    r.sealTakenCount = (uint64_t)((ha ? 1 : 0) + (hb ? 1 : 0));
    r.sealTakenBothTags =
        (ha && hb && ((tagA == 106 && tagB == 107) || (tagA == 107 && tagB == 106))) ? 1 : 0;
    r.sealThirdTakeNone = (hc == 0) ? 1 : 0;
    r.sealFinalizedDelta = fin() - base;
    lean_dec(S3);
    lean_dec(cell);
  }

  /* 7. Table full. */
  {
    lean_object *cell = cell_new();
    lean_object *payloads[16];
    uint64_t ids[16];
    int seen[16];
    memset(seen, 0, sizeof(seen));
    uint64_t registered = 0;
    int distinct = 0;
    for (int i = 0; i < 16; i++) {
      payloads[i] = payload_alloc(1700 + (uint64_t)i);
      ids[i] = np_owner_wait_register(cell, payloads[i]);
      if (ids[i] != 0) {
        registered++;
        uint64_t slot = ids[i] & 0xFULL;
        if (slot < 16 && !seen[slot]) {
          seen[slot] = 1;
          distinct++;
        }
      }
    }
    r.fullRegistered = registered;
    r.fullDistinctSlots = (uint64_t)distinct;
    r.fullResidual = np_owner_wait_test_residual(cell);
    uint64_t extra_base = fin();
    lean_object *extra = payload_alloc(1799);
    r.fullExtraResult = np_owner_wait_register(cell, extra);
    r.fullExtraMt = payload_is_mt(extra);
    r.fullExtraRc = payload_rc(extra);
    r.fullExtraFinalizedBeforeDrop = fin() - extra_base;
    for (int i = 0; i < 16; i++) lean_dec(payloads[i]);
    uint64_t cancel_base = fin();
    uint64_t accepted = 0;
    for (int i = 0; i < 16; i++) accepted += (np_owner_wait_cancel(cell, ids[i]) == 1);
    r.fullCancelAccepted = accepted;
    r.fullResidualAfterCancel = np_owner_wait_test_residual(cell);
    r.fullFinalizedAfterCancel = fin() - cancel_base;
    uint64_t drop_base = fin();
    lean_dec(extra);
    r.fullExtraFinalizedAfterDrop = fin() - drop_base;
    lean_object *reuse = payload_alloc(1800);
    uint64_t reuse_base = fin();
    uint64_t rid = np_owner_wait_register(cell, reuse);
    r.fullReuseResultNonzero = (rid != 0) ? 1 : 0;
    r.fullReuseCancel = np_owner_wait_cancel(cell, rid);
    lean_dec(reuse);
    r.fullReuseFinalized = fin() - reuse_base;
    lean_dec(cell);
  }

  /* 8. Explicit destroy teardown/tombstone. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *P1 = payload_alloc(181);
    uint64_t id1 = np_owner_wait_register(cell, P1);
    lean_object *P2 = payload_alloc(182);
    uint64_t id2 = np_owner_wait_register(cell, P2);
    lean_dec(P1);
    lean_dec(P2);
    r.teardownLiveRegistered = np_owner_wait_test_residual(cell);
    r.teardownFinalizedBeforeDestroy = fin() - base;
    (void)np_pinned_cell_destroy(cell);
    r.teardownDestroyed = np_owner_wait_test_destroyed(cell);
    r.teardownClosing = np_owner_wait_test_closing(cell);
    r.teardownResidual = np_owner_wait_test_residual(cell);
    uint64_t tombstones = 0;
    for (uint64_t i = 0; i < 16; i++) {
      if (np_owner_wait_test_phase(cell, i) == 6) tombstones++;
    }
    r.teardownTombstones = tombstones;
    r.teardownFinalizedAfterDestroy = fin() - base;
    lean_object *late = payload_alloc(183);
    r.teardownLateRegister = np_owner_wait_register(cell, late);
    r.teardownLateRegisterMt = payload_is_mt(late);
    r.teardownLateRegisterRc = payload_rc(late);
    uint64_t lc1 = np_owner_wait_commit(cell, id1, late, 0);
    uint64_t lc2 = np_owner_wait_commit(cell, id2, late, 1);
    r.teardownLateCommit = (lc1 == 0 && lc2 == 0) ? 0 : (lc1 != 0 ? lc1 : lc2);
    uint64_t lx1 = np_owner_wait_cancel(cell, id1);
    uint64_t lx2 = np_owner_wait_cancel(cell, id2);
    r.teardownLateCancel = (lx1 == 0 && lx2 == 0) ? 0 : (lx1 != 0 ? lx1 : lx2);
    r.teardownLateSeal = np_owner_wait_seal(cell);
    uint64_t repeat_base = fin();
    (void)np_pinned_cell_destroy(cell);
    r.teardownRepeatDestroyDelta = fin() - repeat_base;
    uint64_t shell_base = fin();
    lean_dec(cell);
    r.teardownShellDropDelta = fin() - shell_base;
    lean_dec(late);
  }

  /* 9. Shell-finalizer teardown. */
  {
    lean_object *cell = cell_new();
    lean_object *P = payload_alloc(191);
    uint64_t id = np_owner_wait_register(cell, P);
    lean_dec(P);
    r.shellLiveRegisterOk = (id != 0 && np_owner_wait_test_residual(cell) == 1) ? 1 : 0;
    uint64_t before = fin();
    lean_dec(cell);
    r.shellDropFinalizedDelta = fin() - before;
  }

  /* 10. Reentrant release outside the submission mutex. */
  {
    lean_object *cell = cell_new();
    lean_object *R = payload_alloc(1901);
    atomic_store_explicit(&g_sentinel_tag, 1901, memory_order_release);
    atomic_store_explicit(&g_sentinel_cell, cell, memory_order_release);
    uint64_t id = np_owner_wait_register(cell, R);
    lean_dec(R);
    lean_object *N3 = payload_alloc(2003);
    uint64_t result = np_owner_wait_commit(cell, id, N3, 1);
    atomic_store_explicit(&g_sentinel_cell, (lean_object *)NULL, memory_order_release);
    atomic_store_explicit(&g_sentinel_tag, 0, memory_order_release);
    r.reentrantCommitClose =
        (result == 1 && np_pinned_test_closed(cell) == 1) ? 1 : 0;
    uint64_t tag = 0;
    int has = take_tag(cell, &tag);
    r.reentrantTakenNewTag = (has && tag == 2003) ? 1 : 0;
    lean_dec(N3);
    lean_dec(cell);
  }

  /* 11. Commit-vs-commit race. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *P = payload_alloc(1111);
    uint64_t id = np_owner_wait_register(cell, P);
    lean_dec(P);
    lean_object *N1 = payload_alloc(2111);
    lean_object *N2 = payload_alloc(2112);
    pthread_barrier_t bar;
    if (pthread_barrier_init(&bar, NULL, 2) != 0) fail("pthread_barrier_init failed");
    commit_arg_t a1 = {cell, id, N1, 0, &bar};
    commit_arg_t a2 = {cell, id, N2, 0, &bar};
    pthread_t t1, t2;
    if (pthread_create(&t1, NULL, commit_thread, &a1) != 0) fail("pthread_create failed");
    if (pthread_create(&t2, NULL, commit_thread, &a2) != 0) fail("pthread_create failed");
    if (pthread_join(t1, NULL) != 0) fail("pthread_join failed");
    if (pthread_join(t2, NULL) != 0) fail("pthread_join failed");
    pthread_barrier_destroy(&bar);
    r.raceCommitWinnerCount = (uint64_t)((a1.result == 2 ? 1 : 0) + (a2.result == 2 ? 1 : 0));
    r.raceCommitLoserResult = (a1.result == 2) ? a2.result : a1.result;
    lean_object *loser = (a1.result == 2) ? N2 : N1;
    lean_object *winner_item = (a1.result == 2) ? N1 : N2;
    r.raceCommitDepth = np_pinned_cell_depth(cell);
    r.raceCommitLoserMt = payload_is_mt(loser);
    r.raceCommitLoserRc = payload_rc(loser);
    uint64_t tag = 0, dummy = 0;
    int has = take_tag(cell, &tag);
    r.raceCommitTakenMatchesWinner = (has && tag == payload_tag(winner_item)) ? 1 : 0;
    int has2 = take_tag(cell, &dummy);
    r.raceCommitSecondTakeNone = (has2 == 0) ? 1 : 0;
    lean_dec(N1);
    lean_dec(N2);
    r.raceCommitFinalizedDelta = fin() - base;
    lean_dec(cell);
  }

  /* 12. Commit-vs-cancel race. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    lean_object *P = payload_alloc(1212);
    uint64_t id = np_owner_wait_register(cell, P);
    lean_dec(P);
    lean_object *N = payload_alloc(2212);
    pthread_barrier_t bar;
    if (pthread_barrier_init(&bar, NULL, 2) != 0) fail("pthread_barrier_init failed");
    commit_arg_t ca = {cell, id, N, 0, &bar};
    cancel_arg_t xa = {cell, id, 0, &bar};
    pthread_t t1, t2;
    if (pthread_create(&t1, NULL, commit_thread, &ca) != 0) fail("pthread_create failed");
    if (pthread_create(&t2, NULL, cancel_thread, &xa) != 0) fail("pthread_create failed");
    if (pthread_join(t1, NULL) != 0) fail("pthread_join failed");
    if (pthread_join(t2, NULL) != 0) fail("pthread_join failed");
    pthread_barrier_destroy(&bar);
    r.raceCancelCommitResult = (ca.result == 2) ? 1 : 0;
    r.raceCancelCancelResult = (xa.result == 1) ? 1 : 0;
    r.raceCancelDepth = np_pinned_cell_depth(cell);
    uint64_t tag = 0;
    lean_object *taken = take_option(cell, &tag);
    if (r.raceCancelCommitResult == 1) {
      r.raceCancelTakenMatches = (taken != NULL && tag == payload_tag(N)) ? 1 : 0;
    } else {
      r.raceCancelTakenMatches = (taken == NULL) ? 1 : 0;
    }
    r.raceCancelRegisteredFinalizedDelta = fin() - base;
    r.raceCancelNewRc = payload_rc(N);
    r.raceCancelNewMt = payload_is_mt(N);
    if (taken != NULL) lean_dec(taken);
    lean_dec(N);
    r.raceCancelFinalizedDelta = fin() - base;
    lean_dec(cell);
  }

  /* 13. Commit-vs-seal rounds. */
  {
    const int rounds = 64;
    uint64_t registered_total = 0, commit_wins_total = 0, seal_wins_total = 0;
    uint64_t queue_total = 0, taken_total = 0, unique_total = 0;
    uint64_t allocated_total = 0, finalized_total = 0, bad_rounds = 0;
    int losers_untouched = 1;
    for (int round = 0; round < rounds; round++) {
      uint64_t base = fin();
      lean_object *cell = cell_new();
      int bad = 0;
      uint64_t ptags[16], ntags[16], ids[16];
      lean_object *Ps[16], *Ns[16];
      for (int i = 0; i < 16; i++) {
        ptags[i] = 30000 + (uint64_t)round * 100 + (uint64_t)i;
        Ps[i] = payload_alloc(ptags[i]);
        ids[i] = np_owner_wait_register(cell, Ps[i]);
        if (ids[i] == 0) bad = 1;
      }
      for (int i = 0; i < 16; i++) lean_dec(Ps[i]);
      for (int i = 0; i < 16; i++) {
        ntags[i] = 40000 + (uint64_t)round * 100 + (uint64_t)i;
        Ns[i] = payload_alloc(ntags[i]);
      }
      pthread_barrier_t bar;
      if (pthread_barrier_init(&bar, NULL, 17) != 0) fail("pthread_barrier_init failed");
      commit_arg_t cargs[16];
      pthread_t cthreads[16];
      for (int i = 0; i < 16; i++) {
        cargs[i] = (commit_arg_t){cell, ids[i], Ns[i], 0, &bar};
        if (pthread_create(&cthreads[i], NULL, commit_thread, &cargs[i]) != 0)
          fail("pthread_create failed");
      }
      seal_arg_t sarg = {cell, 0, &bar};
      pthread_t sthread;
      if (pthread_create(&sthread, NULL, seal_thread, &sarg) != 0)
        fail("pthread_create failed");
      for (int i = 0; i < 16; i++) {
        if (pthread_join(cthreads[i], NULL) != 0) fail("pthread_join failed");
      }
      if (pthread_join(sthread, NULL) != 0) fail("pthread_join failed");
      pthread_barrier_destroy(&bar);
      uint64_t commit_wins = 0;
      for (int i = 0; i < 16; i++) {
        if (cargs[i].result == 2) {
          commit_wins++;
        } else if (cargs[i].result == 0) {
          if (payload_is_mt(Ns[i]) != 0 || payload_rc(Ns[i]) != 1) losers_untouched = 0;
        } else {
          bad = 1;
        }
      }
      uint64_t seal_count = sarg.result;
      if (commit_wins + seal_count != 16) bad = 1;
      uint64_t dep = np_pinned_cell_depth(cell);
      if (dep != 16) bad = 1;
      if (np_pinned_cell_ready(cell) != 1) bad = 1;
      uint64_t taken[16];
      int taken_count = 0;
      for (int i = 0; i < 16; i++) {
        uint64_t tag = 0;
        if (take_tag(cell, &tag)) {
          taken[taken_count++] = tag;
        } else {
          break;
        }
      }
      if (taken_count != 16) bad = 1;
      uint64_t dummy = 0;
      if (take_tag(cell, &dummy)) bad = 1;
      uint64_t allowed[32];
      for (int i = 0; i < 16; i++) {
        allowed[i] = ptags[i];
        allowed[16 + i] = ntags[i];
      }
      uint64_t unique = (uint64_t)count_distinct_in_set(taken, taken_count, allowed, 32);
      if ((int)unique != taken_count) bad = 1;
      for (int i = 0; i < 16; i++) lean_dec(Ns[i]);
      uint64_t delta = fin() - base;
      if (delta != 32) bad = 1;
      if (bad) bad_rounds++;
      registered_total += 16;
      commit_wins_total += commit_wins;
      seal_wins_total += seal_count;
      queue_total += dep;
      taken_total += (uint64_t)taken_count;
      unique_total += unique;
      allocated_total += 32;
      finalized_total += delta;
      lean_dec(cell);
    }
    r.raceSealRounds = 64;
    r.raceSealRegisteredTotal = registered_total;
    r.raceSealCommitWinsTotal = commit_wins_total;
    r.raceSealSealWinsTotal = seal_wins_total;
    r.raceSealQueueTotal = queue_total;
    r.raceSealTakenTotal = taken_total;
    r.raceSealUniqueTaken = unique_total;
    r.raceSealAllocatedTotal = allocated_total;
    r.raceSealFinalizedTotal = finalized_total;
    r.raceSealLosersUntouched = losers_untouched ? 1 : 0;
    r.raceSealBadRounds = bad_rounds;
    r.raceSealHangFree = 1;
  }

  /* 14. Dual seal. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    uint64_t tags[16], ids[16];
    lean_object *Ps[16];
    for (int i = 0; i < 16; i++) {
      tags[i] = 50000 + (uint64_t)i;
      Ps[i] = payload_alloc(tags[i]);
      ids[i] = np_owner_wait_register(cell, Ps[i]);
    }
    for (int i = 0; i < 16; i++) lean_dec(Ps[i]);
    pthread_barrier_t bar;
    if (pthread_barrier_init(&bar, NULL, 2) != 0) fail("pthread_barrier_init failed");
    seal_arg_t s1 = {cell, 0, &bar};
    seal_arg_t s2 = {cell, 0, &bar};
    pthread_t t1, t2;
    if (pthread_create(&t1, NULL, seal_thread, &s1) != 0) fail("pthread_create failed");
    if (pthread_create(&t2, NULL, seal_thread, &s2) != 0) fail("pthread_create failed");
    if (pthread_join(t1, NULL) != 0) fail("pthread_join failed");
    if (pthread_join(t2, NULL) != 0) fail("pthread_join failed");
    pthread_barrier_destroy(&bar);
    r.dualSealSum = s1.result + s2.result;
    r.dualSealClosing = np_owner_wait_test_closing(cell);
    r.dualSealResidual = np_owner_wait_test_residual(cell);
    r.dualSealDepth = np_pinned_cell_depth(cell);
    uint64_t taken[16];
    int taken_count = 0;
    for (int i = 0; i < 16; i++) {
      uint64_t tag = 0;
      if (take_tag(cell, &tag)) {
        taken[taken_count++] = tag;
      } else {
        break;
      }
    }
    r.dualSealTakenCount = (uint64_t)taken_count;
    r.dualSealUniqueTags =
        (uint64_t)count_distinct_in_set(taken, taken_count, tags, 16);
    uint64_t dummy = 0;
    r.dualSealThirdTakeNone = (take_tag(cell, &dummy) == 0) ? 1 : 0;
    r.dualSealFinalized = fin() - base;
    lean_dec(cell);
  }

  /* 15. Bounded register/commit/cancel stress. */
  {
    lean_object *cell = cell_new();
    uint64_t base = fin();
    _Atomic(uint64_t) registered = 0, failures = 0, commits = 0, cancels = 0;
    _Atomic(uint64_t) left_registered = 0;
    _Atomic(uint64_t) refusals_untouched = 1;
    pthread_barrier_t bar;
    if (pthread_barrier_init(&bar, NULL, STRESS_THREADS) != 0)
      fail("pthread_barrier_init failed");
    stress_arg_t args[STRESS_THREADS];
    pthread_t threads[STRESS_THREADS];
    for (int i = 0; i < STRESS_THREADS; i++) {
      args[i] = (stress_arg_t){cell, i, &bar, &registered, &failures, &commits, &cancels,
                               &left_registered, &refusals_untouched};
      if (pthread_create(&threads[i], NULL, stress_thread, &args[i]) != 0)
        fail("pthread_create failed");
    }
    for (int i = 0; i < STRESS_THREADS; i++) {
      if (pthread_join(threads[i], NULL) != 0) fail("pthread_join failed");
    }
    pthread_barrier_destroy(&bar);
    r.stressRounds = (uint64_t)STRESS_THREADS * STRESS_ROUNDS;
    r.stressRegistered = atomic_load_explicit(&registered, memory_order_relaxed);
    r.stressRegisterFailures = atomic_load_explicit(&failures, memory_order_relaxed);
    r.stressCommits = atomic_load_explicit(&commits, memory_order_relaxed);
    r.stressCancels = atomic_load_explicit(&cancels, memory_order_relaxed);
    r.stressLeftRegistered = atomic_load_explicit(&left_registered, memory_order_relaxed);
    r.stressSealed = np_owner_wait_seal(cell);
    r.stressQueued = np_pinned_cell_depth(cell);
    uint64_t tags[2048];
    int taken_count = 0;
    for (;;) {
      uint64_t tag = 0;
      if (!take_tag(cell, &tag)) break;
      if (taken_count >= 2048) fail("stress queue tag buffer overflow");
      tags[taken_count++] = tag;
    }
    r.stressTaken = (uint64_t)taken_count;
    r.stressUniqueTaken = (uint64_t)count_unique_sorted(tags, taken_count);
    r.stressAllocated = r.stressRounds + r.stressCommits;
    r.stressFinalized = fin() - base;
    r.stressRefusalsUntouched =
        atomic_load_explicit(&refusals_untouched, memory_order_relaxed);
    r.stressHangFree = 1;
    lean_dec(cell);
  }

  printf("record:pinnedRecvFastpath|case=FP5");
#define X(name) printf("|%s=%llu", #name, (unsigned long long)r.name);
  FP5_FIELDS(X)
#undef X
  printf("|done=1\n");
  return 0;
}
