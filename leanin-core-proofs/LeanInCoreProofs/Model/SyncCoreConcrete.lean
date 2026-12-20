module

public import Std
public import LeanInCore.Model.RuntimeContract
import all LeanInCore.Model.RuntimeContract

public section

namespace LeanInCoreProofs.Model.SyncCoreConcrete

open LeanInCore.Model.RuntimeContract

/-! ## Concrete channel state machine for the native channel core -/

inductive CNodeState where
  | preparing | parked | taken | cancelled | done
deriving DecidableEq, Repr

structure NodeId where
  val : Nat
deriving DecidableEq, Repr

inductive CListKind where
  | senders | receivers | waiters
deriving DecidableEq, Repr

structure CWaitDesc where
  waiter : WaiterId
  owner : Option OwnerId := none
  generation : Generation := Generation.mk 0
  policy : RoutePolicy := .strict
deriving DecidableEq, Repr

structure CNode where
  id : NodeId
  state : CNodeState := .preparing
  waiter : Option CWaitDesc := none
  detachedWaiter : Option CWaitDesc := none
  linked : Bool := false
  ownerLockHeld : Bool := false
  /-- 1 for external shell, +1 while linked or in wakeChain. -/
  shellRefs : Nat := 1
  /-- Count of descriptor references dropped after refused attach/node destroy. -/
  descriptorDrops : Nat := 0
deriving DecidableEq, Repr

structure CWaiterList where
  kind : CListKind
  nodes : List NodeId := []
  head : Option NodeId := none
  tail : Option NodeId := none
  len : Nat := 0
deriving DecidableEq, Repr

inductive CChanWakeKind where
  | sendWake (noticeId : NoticeId)
  | senderWake
  | closeWake (noticeId : NoticeId)
  | destroyWake
deriving DecidableEq, Repr

/-- Refinement/observation ghost ledger; not native ChanCore storage. -/
structure CChanGhost where
  committedPayloads : List PayloadId := []
  deliveredPayloads : List (PayloadId × WaiterId) := []
  pendingCredits : List CreditId := []
  consumedCredits : List CreditId := []
  generationCounter : Nat := 0
  waiters : List ChannelWaiter := []
  notices : List ChannelNotice := []
  stoppedOwners : List (OwnerId × OwnerId) := []
  refusedOwnerWakes : Nat := 0
  resolutionRoute : List (Option OwnerId × ResolutionOutcome) := []
  thread : ThreadingState := threadingInitial
  closeSettled : Bool := false
deriving DecidableEq, Repr

structure CChanState where
  capacity : Nat
  ring : List (Option PayloadId) := []
  size : Nat := 0
  head : Nat := 0
  tail : Nat := 0
  ringCap : Nat := 0
  capLow : Nat := 0
  capUnbounded : Bool := false
  closed : Bool := false
  destroyed : Bool := false
  senders : CWaiterList := { kind := .senders }
  receivers : CWaiterList := { kind := .receivers }
  nodes : List CNode := []
  wakeChain : List NodeId := []
  wakeKind : Option CChanWakeKind := none
  ghost : CChanGhost := {}
deriving DecidableEq, Repr

def cMaxU64 : Nat := 2 ^ 64 - 1
def cRingOccupied (r : List (Option PayloadId)) : Nat :=
  r.countP (fun x => x.isSome)
def cBufferPayloads (c : CChanState) : List PayloadId :=
  if c.ringCap = 0 then []
  else (List.range c.size).filterMap (fun i =>
    match c.ring[((c.head + i) % c.ringCap)]? with
    | some (some p) => some p
    | _ => none)

def CChanState.bufferPayloads (c : CChanState) : List PayloadId := cBufferPayloads c
def cNode? (c : CChanState) (id : NodeId) : Option CNode :=
  c.nodes.find? (fun n => n.id = id)
def cChainDescs (c : CChanState) : List CWaitDesc :=
  c.wakeChain.filterMap (fun id => (cNode? c id).bind CNode.detachedWaiter)
def cFull (c : CChanState) : Prop :=
  c.capUnbounded = false ∧ c.size ≥ c.capLow

instance cChanDecidableFull (c : CChanState) : Decidable (cFull c) :=
  inferInstanceAs (Decidable (c.capUnbounded = false ∧ c.size ≥ c.capLow))

inductive CSendOutcome | closed | full | sent
deriving DecidableEq, Repr
structure CSendResult where
  state : CChanState
  outcome : CSendOutcome
  wakes : List CWaitDesc
inductive CRecvOutcome | value (p : PayloadId) | empty | closed
deriving DecidableEq, Repr
structure CRecvResult where
  state : CChanState
  outcome : CRecvOutcome
  wakes : List CWaitDesc
inductive CParkOutcome | parked | closed | destroyed | badNode
deriving DecidableEq, Repr
structure CParkResult where
  state : CChanState
  outcome : CParkOutcome
structure CAttachResult where
  state : CChanState
  stored : Bool
structure CCancelResult where
  state : CChanState
  returned : Option CWaitDesc
structure CCloseResult where
  state : CChanState
  wakes : List CWaitDesc
structure CFinishResult where
  state : CChanState
  wakes : List CWaitDesc

inductive CChanOp where
  | newNode (id : NodeId)
  | nodeDestroy (id : NodeId)
  | parkSend (id : NodeId)
  | parkRecv (id : NodeId)
  | attachNode (id : NodeId) (desc : CWaitDesc)
  | cancelNode (id : NodeId)
  | trySend (pid : PayloadId) (credit : CreditId) (noticeId : NoticeId)
  | tryRecv (wid : WaiterId)
  | close (noticeId : NoticeId)
  | finishWake (kind : CChanWakeKind)
  | destroy

def CChanOp.isDestroy : CChanOp → Bool
  | .destroy => true
  | _ => false
def cChanCapacityOne (c : CChanState) : Prop :=
  c.capacity = 1 ∧ c.capLow = 1 ∧ c.capUnbounded = false ∧
    c.ringCap = 1 ∧ c.head = 0 ∧ c.tail = 0

instance cChanDecidableCapacityOne (c : CChanState) : Decidable (cChanCapacityOne c) :=
  inferInstanceAs (Decidable (c.capacity = 1 ∧ c.capLow = 1 ∧ c.capUnbounded = false ∧
    c.ringCap = 1 ∧ c.head = 0 ∧ c.tail = 0))
def cNodeState (c : CChanState) (id : NodeId) : Option CNodeState :=
  (cNode? c id).map CNode.state
def cNodeWaiter (c : CChanState) (id : NodeId) : Option (Option CWaitDesc) :=
  (cNode? c id).map CNode.waiter
def cNodeDrops (c : CChanState) (id : NodeId) : Nat :=
  match cNode? c id with | some n => n.descriptorDrops | none => 0
def cHeldDescriptors (c : CChanState) : Nat :=
  (c.nodes.map (fun n => (if n.waiter.isSome then 1 else 0) +
                        (if n.detachedWaiter.isSome then 1 else 0))).sum
def cDroppedDescriptors (c : CChanState) : Nat :=
  (c.nodes.map CNode.descriptorDrops).sum

/-- Exact projection to the accepted abstract channel state. -/
def cChanProject (c : CChanState) : ChannelState :=
  let phase : ClosePhase :=
    if c.closed = false then .open
    else if c.ghost.closeSettled = true ∧ cBufferPayloads c = [] then .closed
    else .closing
  { capacity := c.capacity
    phase := phase
    closed := decide (phase = .closed)
    buffer := cBufferPayloads c
    committedPayloads := c.ghost.committedPayloads
    deliveredPayloads := c.ghost.deliveredPayloads
    retainedCount := c.ghost.committedPayloads.length
    pendingCredits := c.ghost.pendingCredits
    consumedCredits := c.ghost.consumedCredits
    generationCounter := c.ghost.generationCounter
    waiters := c.ghost.waiters
    notices := c.ghost.notices
    stoppedOwners := c.ghost.stoppedOwners
    refusedOwnerWakes := c.ghost.refusedOwnerWakes
    resolutionRoute := c.ghost.resolutionRoute
    thread := c.ghost.thread }

structure CChanInv (c : CChanState) : Prop where
  capacity_pos : 0 < c.capacity
  ring_len : c.ring.length = c.ringCap
  ring_occupied : c.size = cRingOccupied c.ring
  ring_bound : c.size ≤ c.ringCap
  cap_bound : c.capUnbounded = false → c.size ≤ c.capLow
  cap_shape : c.capUnbounded = true → c.capLow = 0
  head_tail_bounds : (c.ringCap = 0 → c.head = 0 ∧ c.tail = 0) ∧
    (0 < c.ringCap → c.head < c.ringCap ∧ c.tail < c.ringCap)
  ring_canonical : (c.ringCap = 0 → c.size = 0) ∧
    ∀ i < c.ringCap,
      ((c.ring[((c.head + i) % c.ringCap)]?).join).isSome = decide (i < c.size)
  tail_relation : c.ringCap = 0 ∨ c.tail = (c.head + c.size) % c.ringCap
  destroyed_closed : c.destroyed = true → c.closed = true
  destroyed_shape : c.destroyed = true →
    c.ring = [] ∧ c.size = 0 ∧ c.ringCap = 0 ∧ c.head = 0 ∧ c.tail = 0 ∧
    c.senders.nodes = [] ∧ c.receivers.nodes = [] ∧ c.wakeChain = [] ∧ c.wakeKind = none
  closed_lists_empty : c.closed = true → c.senders.nodes = [] ∧ c.receivers.nodes = []
  node_nodup : (c.nodes.map CNode.id).Nodup
  list_nodes_member : ∀ id ∈ c.senders.nodes ++ c.receivers.nodes,
    ∃ n ∈ c.nodes, n.id = id
  list_nodes_sound : ∀ n ∈ c.nodes,
    (n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes) →
      n.state = .parked ∧ n.linked = true ∧ n.ownerLockHeld = true ∧
      (n.id ∈ c.senders.nodes → n.id ∉ c.receivers.nodes) ∧
      (n.id ∈ c.receivers.nodes → n.id ∉ c.senders.nodes)
  parked_linked : ∀ n ∈ c.nodes,
    n.state = .parked → n.linked = true ∧
      (n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes)
  chain_nodes_sound : ∀ id ∈ c.wakeChain, ∃ n ∈ c.nodes,
    n.id = id ∧ n.linked = false ∧ n.ownerLockHeld = false ∧
      n.state = .taken ∧ n.waiter = none
  chain_disjoint : ∀ id ∈ c.wakeChain,
    id ∉ c.senders.nodes ∧ id ∉ c.receivers.nodes
  chain_nodup : c.wakeChain.Nodup
  shell_refs_eq : ∀ n ∈ c.nodes,
    n.shellRefs = 1 + (if n.linked then 1 else 0) +
      (if n.id ∈ c.wakeChain then 1 else 0)
  descriptor_exclusive : ∀ n ∈ c.nodes, ¬ (n.waiter.isSome ∧ n.detachedWaiter.isSome)
  detached_in_chain : ∀ n ∈ c.nodes, n.detachedWaiter.isSome → n.id ∈ c.wakeChain
  chain_detached : ∀ n ∈ c.nodes, n.id ∈ c.wakeChain → n.waiter = none
  waiter_not_done : ∀ n ∈ c.nodes, n.waiter.isSome → n.state ≠ .done
  close_notice_sound : c.ghost.notices.any (fun n => n.kind = .close) → c.closed = true
  notice_captures_sound : ∀ n ∈ c.ghost.notices, ∀ dw ∈ n.captured,
    ∃ w ∈ c.ghost.waiters, w.id = dw.waiterId ∧ w.generation = dw.generation
  wake_chain_matches_notice : ∀ nid,
    c.wakeKind = some (.sendWake nid) →
      ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .wake ∧
        n.status = .detached ∧
        (cChainDescs c).map CWaitDesc.waiter =
          n.captured.map DetachedWaiter.waiterId
  wake_chain_descriptors_sound : ∀ id ∈ c.wakeChain,
    ∀ d, (cNode? c id).bind CNode.detachedWaiter = some d →
      c.wakeKind.isSome = true
  committed_nodup : c.ghost.committedPayloads.Nodup
  pending_nodup : c.ghost.pendingCredits.Nodup
  consumed_nodup : c.ghost.consumedCredits.Nodup
  pending_consumed_disjoint : ∀ x ∈ c.ghost.pendingCredits, x ∉ c.ghost.consumedCredits
  credit_conservation : c.ghost.pendingCredits.length + c.ghost.consumedCredits.length =
    c.ghost.committedPayloads.length
  credit_buffer_cover : c.destroyed = false → c.ghost.pendingCredits.length = c.size
  buffer_partition : c.destroyed = false →
    c.ghost.committedPayloads.Perm
      (cBufferPayloads c ++ c.ghost.deliveredPayloads.map Prod.fst)
  notice_disposed : ChannelState.noticeEntriesDisposed (cChanProject c)

def CChanModelWellFormed (c : CChanState) : Prop := CChanInv c

def cChanInitial1 : CChanState :=
  { capacity := 1, ring := [none], size := 0, head := 0, tail := 0,
    ringCap := 1, capLow := 1, capUnbounded := false, closed := false, destroyed := false,
    senders := { kind := .senders }, receivers := { kind := .receivers },
    nodes := [], wakeChain := [], wakeKind := none, ghost := {} }

def cChanNew (capacity : Nat) : Option CChanState :=
  if capacity = 0 then none
  else
    let unbounded := cMaxU64 < capacity
    let capLow := if unbounded then 0 else capacity
    let initialCap := max 1 (if unbounded then 8 else min capacity 8)
    some { capacity := capacity, ring := List.replicate initialCap none,
           size := 0, head := 0, tail := 0, ringCap := initialCap,
           capLow := capLow, capUnbounded := unbounded, closed := false, destroyed := false,
           senders := { kind := .senders }, receivers := { kind := .receivers },
           nodes := [], wakeChain := [], wakeKind := none, ghost := {} }

/-- Boolean settlement precondition for the close-wake / drained-close path. -/
@[expose] def cSettleConditionsBool (c : CChanState) : Bool :=
  decide (c.closed = true) &&
  decide (c.size = 0) &&
  decide (c.ghost.pendingCredits = []) &&
  c.ghost.notices.all (fun n =>
    decide (n.status ≠ .detached) &&
    n.captured.all (fun dw => decide (dw.resolution.isSome = true ∨ dw.retired = true))) &&
  c.ghost.waiters.all (fun w =>
    decide (w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken))

def cSettleConditions (c : CChanState) : Bool := cSettleConditionsBool c

def CWaiterList.push (l : CWaiterList) (id : NodeId) : CWaiterList :=
  { l with nodes := l.nodes ++ [id],
           head := match l.head with | some h => some h | none => some id,
           tail := some id,
           len := l.len + 1 }

def CWaiterList.unlink (l : CWaiterList) (id : NodeId) : CWaiterList :=
  let ns := l.nodes.filter (fun x => decide (x ≠ id))
  { l with nodes := ns, head := ns.head?, tail := ns.reverse.head?, len := ns.length }

def CWaiterList.empty (l : CWaiterList) : CWaiterList :=
  { l with nodes := [], head := none, tail := none, len := 0 }

def cNodeUpdate (c : CChanState) (id : NodeId) (f : CNode → CNode) : CChanState :=
  { c with nodes := c.nodes.map (fun n => if n.id = id then f n else n) }

/-- Active ghost waiter cancel target for a parked receiver node. -/
def cNodeGhostCancelTarget (c : CChanState) (id : NodeId) : Option WaiterId :=
  match cNode? c id with
  | some n =>
      if n.state = .parked ∧ id ∈ c.receivers.nodes then
        match n.waiter with
        | some d =>
            match c.ghost.waiters.find? (fun w => w.id = d.waiter) with
            | some w =>
                if w.phase = .parked ∨ w.phase = .preparing ∨ w.phase = .taken then
                  some w.id
                else none
            | none => none
        | none => none
      else none
  | none => none

def cNextRingCap (c : CChanState) : Nat :=
  let needed := c.size + 1
  let doubled := if c.ringCap > cMaxU64 / 2 then needed else c.ringCap * 2
  let grown := max doubled needed
  let capped := if c.capUnbounded = false ∧ c.capLow < grown then c.capLow else grown
  max capped needed

/-- One physical ring push: an in-place circular advance when the ring has room, or the
doubling/capped growth and re-linearization of the native core when it is full. -/
def cRingPush (c : CChanState) (pid : PayloadId) : CChanState :=
  if c.size < c.ringCap then
    { c with ring := c.ring.set c.tail (some pid),
             tail := if c.tail + 1 = c.ringCap then 0 else c.tail + 1,
             size := c.size + 1 }
  else
    let newCap := cNextRingCap c
    let buf := cBufferPayloads c ++ [pid]
    let ring' := (List.range newCap).map (fun i => buf[i]?)
    { c with ring := ring', ringCap := newCap, head := 0,
             tail := (c.size + 1) % newCap, size := c.size + 1 }

def cRingPop (c : CChanState) : CChanState :=
  let ring' := c.ring.set c.head none
  let head' := if c.head + 1 = c.ringCap then 0 else c.head + 1
  { c with ring := ring', head := head', size := c.size - 1 }

def cChanTrySend (c : CChanState) (pid : PayloadId) (credit : CreditId)
    (noticeId : NoticeId) : CSendResult :=
  if c.closed then
    { state := c, outcome := .closed, wakes := [] }
  else if cFull c then
    { state := c, outcome := .full, wakes := [] }
  else
    let pushed := cRingPush c pid
    let s0 := cChanProject c
    let ghostPushed := { pushed.ghost with
        committedPayloads := pushed.ghost.committedPayloads ++ [pid],
        pendingCredits := pushed.ghost.pendingCredits ++ [credit],
        thread := { pushed.ghost.thread with
          effectTrace := pushed.ghost.thread.effectTrace ++ [.nativeLock, .nativeLock] } }
    let c1 := { pushed with ghost := ghostPushed }
    if c.receivers.nodes = [] then
      { state := c1, outcome := .sent, wakes := cChainDescs c1 }
    else
      let nodes' := c.nodes.map (fun n =>
        if n.id ∈ c.receivers.nodes then
          { n with state := .taken, linked := false, ownerLockHeld := false,
                   detachedWaiter := n.waiter, waiter := none }
        else n)
      let waiters' := s0.waiters.map (fun w =>
        if w.phase = .parked then { w with phase := .taken } else w)
      let notice : ChannelNotice :=
        { noticeId := noticeId, kind := .wake, payload := some pid,
          waiterIds := s0.parkedWaiterIds,
          captured := capturedOfParkedChannel s0.waiters,
          status := .detached }
      let ghost' := { c1.ghost with waiters := waiters',
                                    notices := c1.ghost.notices ++ [notice] }
      let c2 := { c1 with nodes := nodes',
                           receivers := c1.receivers.empty,
                           wakeChain := c1.wakeChain ++ c.receivers.nodes,
                           wakeKind := some (.sendWake noticeId),
                           ghost := ghost' }
      { state := c2, outcome := .sent, wakes := cChainDescs c2 }

def cGhostSettled (b : Bool) (g : CChanGhost) : CChanGhost :=
  if b then { g with closeSettled := true } else g

private theorem cGhostSettled_delivered (b : Bool) (g : CChanGhost) :
    (cGhostSettled b g).deliveredPayloads = g.deliveredPayloads := by
  unfold cGhostSettled
  by_cases hb : b = true <;> simp [hb]

private theorem cGhostSettled_pending (b : Bool) (g : CChanGhost) :
    (cGhostSettled b g).pendingCredits = g.pendingCredits := by
  unfold cGhostSettled
  by_cases hb : b = true <;> simp [hb]

private theorem cGhostSettled_consumed (b : Bool) (g : CChanGhost) :
    (cGhostSettled b g).consumedCredits = g.consumedCredits := by
  unfold cGhostSettled
  by_cases hb : b = true <;> simp [hb]

private theorem cGhostSettled_closeSettled (b : Bool) (g : CChanGhost) :
    (cGhostSettled b g).closeSettled = (b || g.closeSettled) := by
  unfold cGhostSettled
  by_cases hb : b = true
  · simp [hb]
  · have hbF : b = false := by cases b <;> simp_all
    simp [hbF, hb]

def cTryRecvPopState (c : CChanState) (p : PayloadId) (wid : WaiterId) : CChanState :=
  let waited := c.ghost.waiters ++
    [{ id := wid, owner := none, generation := Generation.mk 0,
       phase := .done, policy := .strict }]
  let ghosts := { c.ghost with
    deliveredPayloads := c.ghost.deliveredPayloads ++ [(p, wid)],
    pendingCredits := c.ghost.pendingCredits.tail,
    consumedCredits := c.ghost.consumedCredits ++ c.ghost.pendingCredits.take 1,
    waiters := waited }
  let c0 := { cRingPop c with ghost := ghosts }
  let nodes' := c0.nodes.map (fun n =>
    if n.id ∈ c.senders.nodes then
      { n with state := .taken, linked := false, ownerLockHeld := false,
               detachedWaiter := n.waiter, waiter := none }
    else n)
  let c1 :=
    { c0 with nodes := nodes',
              senders := c0.senders.empty,
              wakeChain := c0.wakeChain ++ c.senders.nodes,
              wakeKind :=
                if c.senders.nodes = [] then c0.wakeKind else some .senderWake }
  let settled := c.closed && cSettleConditionsBool c1
  let ghost2 := cGhostSettled settled c1.ghost
  { c1 with ghost := ghost2 }

def cChanTryRecv (c : CChanState) (wid : WaiterId) : CRecvResult :=
  if c.size = 0 then
    if c.closed then
      { state := c, outcome := .closed, wakes := [] }
    else
      { state := c, outcome := .empty, wakes := [] }
  else
    match (c.ring[c.head]?).join with
    | none =>
        { state := c, outcome := .empty, wakes := [] }
    | some p =>
        { state := cTryRecvPopState c p wid, outcome := .value p,
          wakes := cChainDescs (cTryRecvPopState c p wid) }

def cChanClose (c : CChanState) (noticeId : NoticeId) : CCloseResult :=
  if c.closed || c.destroyed then
    { state := c, wakes := [] }
  else
    let s := cChanProject c
    let nodes' := c.nodes.map (fun n =>
      if n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes then
        { n with state := .taken, linked := false, ownerLockHeld := false,
                 detachedWaiter := n.waiter, waiter := none }
      else n)
    let waiters' := s.waiters.map (fun w =>
      if w.phase = .parked then { w with phase := .taken } else w)
    let notice : ChannelNotice :=
      { noticeId := noticeId, kind := .close, payload := none,
        waiterIds := s.parkedWaiterIds,
        captured := capturedOfParkedChannel s.waiters,
        status := .detached }
    let ghost' := { c.ghost with waiters := waiters',
                                 notices := c.ghost.notices ++ [notice] }
    let c1 := { c with closed := true, nodes := nodes',
                         senders := c.senders.empty, receivers := c.receivers.empty,
                         wakeChain := c.wakeChain ++ c.senders.nodes ++ c.receivers.nodes,
                         wakeKind := some (.closeWake noticeId), ghost := ghost' }
    { state := c1, wakes := cChainDescs c1 }

def cChanDestroy (c : CChanState) : CChanState :=
  if c.destroyed then c
  else
    let inList := fun (id : NodeId) =>
      id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes
    let nodes' := c.nodes.map (fun n =>
      if inList n.id then
        { n with linked := false, state := .done, waiter := none,
                 detachedWaiter := none, shellRefs := 1, ownerLockHeld := false,
                 descriptorDrops := n.descriptorDrops +
                   (if n.waiter.isSome then 1 else 0) +
                   (if n.detachedWaiter.isSome then 1 else 0) }
      else n)
    { c with destroyed := true, closed := true, ring := [], size := 0,
             ringCap := 0, head := 0, tail := 0,
             senders := c.senders.empty, receivers := c.receivers.empty,
             nodes := nodes', wakeChain := [], wakeKind := none }

def cChanNodeNew (c : CChanState) (id : NodeId) : Option CChanState :=
  match cNode? c id with
  | some _ => none
  | none => some { c with nodes := c.nodes ++ [{ id := id }] }

def cChanNodeDestroy (c : CChanState) (id : NodeId) : CChanState :=
  let target := cNodeGhostCancelTarget c id
  let ghost' :=
    match target with
    | some wid =>
        { c.ghost with
            waiters := c.ghost.waiters.map (fun w =>
              if w.id = wid then { w with phase := .cancelled } else w) }
    | none => c.ghost
  match cNode? c id with
  | none => c
  | some n =>
      let isParked := n.state = .parked
      let senders' :=
        if isParked ∧ id ∈ c.senders.nodes then c.senders.unlink id else c.senders
      let receivers' :=
        if isParked ∧ id ∈ c.receivers.nodes then c.receivers.unlink id else c.receivers
      let n' :=
        match n.state with
        | .preparing =>
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
        | .cancelled =>
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
        | .parked =>
            { n with state := .done, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
        | .taken => { n with ownerLockHeld := false }
        | .done => { n with ownerLockHeld := false }
      let nodes' := c.nodes.map fun m => if m.id = id then n' else m
      { c with nodes := nodes', senders := senders', receivers := receivers',
               ghost := ghost' }

def cParkSendState (c : CChanState) (id : NodeId) : CChanState :=
  let nodes' := c.nodes.map (fun m =>
    if m.id = id then
      { m with state := .parked, linked := true, ownerLockHeld := true,
               shellRefs := m.shellRefs + 1 }
    else m)
  { c with nodes := nodes', senders := c.senders.push id }

def cParkRecvState (c : CChanState) (id : NodeId) (n : CNode) : CChanState :=
  let nodes' := c.nodes.map (fun m =>
    if m.id = id then
      { m with state := .parked, linked := true, ownerLockHeld := true,
               shellRefs := m.shellRefs + 1 }
    else m)
  let ghost' :=
    match n.waiter with
    | some d =>
        { c.ghost with waiters := c.ghost.waiters ++
            [{ id := d.waiter, owner := d.owner, generation := d.generation,
               phase := .parked, policy := d.policy }] }
    | none => c.ghost
  { c with nodes := nodes', receivers := c.receivers.push id, ghost := ghost' }

def cChanParkSend (c : CChanState) (id : NodeId) : CParkResult :=
  if c.destroyed then
    { state := c, outcome := .destroyed }
  else
    match cNode? c id with
    | none => { state := c, outcome := .badNode }
    | some n =>
        if n.state ≠ .preparing then
          { state := c, outcome := .badNode }
        else if c.closed then
          { state := c, outcome := .closed }
        else
          { state := cParkSendState c id, outcome := .parked }

def cChanParkRecv (c : CChanState) (id : NodeId) : CParkResult :=
  if c.destroyed then
    { state := c, outcome := .destroyed }
  else
    match cNode? c id with
    | none => { state := c, outcome := .badNode }
    | some n =>
        if n.state ≠ .preparing then
          { state := c, outcome := .badNode }
        else if c.closed then
          { state := c, outcome := .closed }
        else
          { state := cParkRecvState c id n, outcome := .parked }

def cChanAttach (c : CChanState) (id : NodeId) (desc : CWaitDesc) : CAttachResult :=
  match cNode? c id with
  | none => { state := c, stored := false }
  | some n =>
      if n.state = .preparing ∧ n.waiter = none then
        { state := cNodeUpdate c id (fun m => { m with waiter := some desc }),
          stored := true }
      else
        { state := cNodeUpdate c id
            (fun m => { m with descriptorDrops := m.descriptorDrops + 1 }),
          stored := false }

def cChanCancel (c : CChanState) (id : NodeId) : CCancelResult :=
  let target := cNodeGhostCancelTarget c id
  let ghost' :=
    match target with
    | some wid =>
        { c.ghost with
            waiters := c.ghost.waiters.map (fun w =>
              if w.id = wid then { w with phase := .cancelled } else w) }
    | none => c.ghost
  match cNode? c id with
  | none => { state := c, returned := none }
  | some n =>
      match n.state with
      | .preparing =>
          { state := cNodeUpdate c id (fun m => { m with state := .cancelled }),
            returned := none }
      | .parked =>
          let senders' :=
            if id ∈ c.senders.nodes then c.senders.unlink id else c.senders
          let receivers' :=
            if id ∈ c.receivers.nodes then c.receivers.unlink id else c.receivers
          let n' :=
            { n with state := .cancelled, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
          { state := { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                               senders := senders', receivers := receivers',
                               ghost := ghost' },
            returned := n.waiter }
      | .taken => { state := c, returned := none }
      | .done => { state := c, returned := none }
      | .cancelled => { state := c, returned := none }

/-- Post-unlock descriptor-list construction; uses `c.wakeKind` and clears `wakeChain`. -/
def cChanFinishWake (c : CChanState) : CFinishResult :=
  let wakes := cChainDescs c
  let nodes' := c.nodes.map (fun n =>
    if n.id ∈ c.wakeChain then
      { n with detachedWaiter := none, shellRefs := n.shellRefs - 1 }
    else n)
  let coreCleared := { c with nodes := nodes', wakeChain := [], wakeKind := none }
  match c.wakeKind with
  | some (.sendWake nid) =>
      let s := cChanProject c
      let notices' := c.ghost.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          let captured' := s.resolveNoticeEntries m.captured .accepted none
          { m with captured := captured',
                   status := if ChannelState.noticeAllDisposed captured'
                     then .delivered .accepted else .detached }
        else m)
      let resolutionRoute' := c.ghost.resolutionRoute ++
        c.ghost.notices.flatMap (fun m =>
          if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
            m.captured.filterMap (fun dw =>
              if s.entryOutstandingAllows dw .accepted then
                some (dw.owner, .accepted)
              else none)
          else [])
      let thread' := { c.ghost.thread with
        leanCalls := c.ghost.thread.leanCalls + 1,
        wakeResolutions := c.ghost.thread.wakeResolutions + 1,
        effectTrace := c.ghost.thread.effectTrace ++ [.wakeResolve] }
      let ghost' := { c.ghost with notices := notices',
                                   resolutionRoute := resolutionRoute',
                                   thread := thread' }
      { state := { coreCleared with ghost := ghost' }, wakes := wakes }
  | some (.closeWake nid) =>
      let s := cChanProject c
      let waiters' := s.waiters.map (fun w =>
        match s.notices.find? (fun m => m.noticeId = nid) with
        | some m =>
            if w.id ∈ m.captured.map DetachedWaiter.waiterId then
              if w.phase = .taken ∨ w.phase = .parked then
                { w with phase := .closed }
              else w
            else w
        | none => w)
      let notices' := s.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached then
          { m with status := .retired,
                   captured := retireDetachedEntries m.captured }
        else m)
      let thread' := { s.thread with
        leanCalls := s.thread.leanCalls + 1,
        wakeResolutions := s.thread.wakeResolutions + 1,
        effectTrace := s.thread.effectTrace ++ [.wakeResolve] }
      let ghost1 := { c.ghost with waiters := waiters', notices := notices',
                                   thread := thread' }
      let c1 := { coreCleared with ghost := ghost1 }
      let c2 :=
        if c.closed && cSettleConditionsBool c1 then
          { c1 with ghost := { ghost1 with closeSettled := true } }
        else c1
      { state := c2, wakes := wakes }
  | _ => { state := coreCleared, wakes := wakes }

def cChanApplyOp? (c : CChanState) : CChanOp → Option CChanState
  | .newNode id => cChanNodeNew c id
  | .nodeDestroy id => some (cChanNodeDestroy c id)
  | .parkSend id =>
      let r := cChanParkSend c id
      if r.outcome = .parked then some r.state else none
  | .parkRecv id =>
      let r := cChanParkRecv c id
      if r.outcome = .parked then some r.state else none
  | .attachNode id desc =>
      if (cNode? c id).isSome then some (cChanAttach c id desc).state else none
  | .cancelNode id => some (cChanCancel c id).state
  | .trySend pid credit nid =>
      let r := cChanTrySend c pid credit nid
      if r.outcome = .sent then some r.state else none
  | .tryRecv wid =>
      let r := cChanTryRecv c wid
      match r.outcome with
      | .value _ => some r.state
      | _ => none
  | .close nid =>
      if c.closed || c.destroyed then none else some (cChanClose c nid).state
  | .finishWake kind =>
      if c.wakeKind = some kind then some (cChanFinishWake c).state else none
  | .destroy =>
      if c.wakeChain = [] then some (cChanDestroy c) else none

def cChanRun? (c : CChanState) : List CChanOp → Option CChanState
  | [] => some c
  | op :: rest =>
      match cChanApplyOp? c op with
      | some t => cChanRun? t rest
      | none => none

inductive CChanStep : CChanOp → CChanState → CChanState → Prop
  | newNode {c c' : CChanState} {id : NodeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (h : cChanNodeNew c id = some c') :
      CChanStep (.newNode id) c c'
  | nodeDestroyInternal {c c' : CChanState} {id : NodeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (htarget : cNodeGhostCancelTarget c id = none)
      (h : c' = cChanNodeDestroy c id) :
      CChanStep (.nodeDestroy id) c c'
  | nodeDestroyReceiver {c c' : CChanState} {id : NodeId} {wid : WaiterId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (htarget : cNodeGhostCancelTarget c id = some wid)
      (h : c' = cChanNodeDestroy c id) :
      CChanStep (.nodeDestroy id) c c'
  | parkSend {c c' : CChanState} {id : NodeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
        n.linked = false)
      (h : cChanParkSend c id = { state := c', outcome := .parked }) :
      CChanStep (.parkSend id) c c'
  | parkRecvUnregistered {c c' : CChanState} {id : NodeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
      (hbuf : c.size = 0)
      (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
        n.waiter = none ∧ n.linked = false)
      (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
      CChanStep (.parkRecv id) c c'
  | parkRecvRegistered {c c' : CChanState} {id : NodeId} {desc : CWaitDesc}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
      (hbuf : c.size = 0)
      (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
        n.waiter = some desc ∧ n.linked = false)
      (hstrict : desc.policy = .strict)
      (hfresh : ∀ w ∈ c.ghost.waiters, w.id ≠ desc.waiter)
      (hlive : (cChanProject c).ownerLiveBool desc.owner = true)
      (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
      CChanStep (.parkRecv id) c c'
  | attachNode {c c' : CChanState} {id : NodeId} {desc : CWaitDesc} {stored : Bool}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (h : cChanAttach c id desc = { state := c', stored := stored }) :
      CChanStep (.attachNode id desc) c c'
  | cancelNodeInternal {c c' : CChanState} {id : NodeId} {ret : Option CWaitDesc}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (htarget : cNodeGhostCancelTarget c id = none)
      (h : cChanCancel c id = { state := c', returned := ret }) :
      CChanStep (.cancelNode id) c c'
  | cancelNodeReceiver {c c' : CChanState} {id : NodeId} {wid : WaiterId}
      {ret : Option CWaitDesc}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (htarget : cNodeGhostCancelTarget c id = some wid)
      (h : cChanCancel c id = { state := c', returned := ret }) :
      CChanStep (.cancelNode id) c c'
  | trySendRefused {c c' : CChanState} {pid : PayloadId} {credit : CreditId}
      {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hout : (cChanTrySend c pid credit nid).outcome ≠ .sent)
      (h : c' = (cChanTrySend c pid credit nid).state) :
      CChanStep (.trySend pid credit nid) c c'
  | trySendNoParked {c c' : CChanState} {pid : PayloadId} {credit : CreditId}
      {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hclosed : c.closed = false) (hfull : ¬ cFull c)
      (hrecvEmpty : c.receivers.nodes = [])
      (hnopark : ∀ w ∈ c.ghost.waiters, w.phase ≠ .parked)
      (hfreshP : pid ∉ c.ghost.committedPayloads)
      (hfreshC : credit ∉ c.ghost.pendingCredits ∧ credit ∉ c.ghost.consumedCredits)
      (h : c' = (cChanTrySend c pid credit nid).state) :
      CChanStep (.trySend pid credit nid) c c'
  | trySendWake {c c' : CChanState} {pid : PayloadId} {credit : CreditId}
      {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hclosed : c.closed = false) (hfull : ¬ cFull c)
      (hrecvNonEmpty : c.receivers.nodes ≠ [])
      (hrecvNodup : c.receivers.nodes.Nodup)
      (hhasParked : ∃ w ∈ c.ghost.waiters, w.phase = .parked)
      (hfreshP : pid ∉ c.ghost.committedPayloads)
      (hfreshC : credit ∉ c.ghost.pendingCredits ∧ credit ∉ c.ghost.consumedCredits)
      (hfreshN : ∀ n ∈ c.ghost.notices, n.noticeId ≠ nid)
      (hchainEmpty : c.wakeChain = [])
      (hcorr : (cChainDescs c').map CWaitDesc.waiter =
        (capturedOfParkedChannel (cChanProject c).waiters).map DetachedWaiter.waiterId)
      (h : c' = (cChanTrySend c pid credit nid).state) :
      CChanStep (.trySend pid credit nid) c c'
  | tryRecvEmpty {c c' : CChanState} {wid : WaiterId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hsize : c.size = 0) (hclosed : c.closed = false)
      (h : c' = (cChanTryRecv c wid).state) :
      CChanStep (.tryRecv wid) c c'
  | tryRecvClosed {c c' : CChanState} {wid : WaiterId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hsize : c.size = 0) (hclosed : c.closed = true)
      (h : c' = (cChanTryRecv c wid).state) :
      CChanStep (.tryRecv wid) c c'
  | tryRecvValue {c c' : CChanState} {pid : PayloadId} {wid : WaiterId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hsize : 0 < c.size)
      (hhead : (c.ring[c.head]?).join = some pid)
      (hfreshW : ∀ w ∈ c.ghost.waiters, w.id ≠ wid)
      (hsendersNodup : c.senders.nodes.Nodup)
      (holdSettled : c.ghost.closeSettled = false)
      (hsettled : c'.ghost.closeSettled = false)
      (h : c' = (cChanTryRecv c wid).state) :
      CChanStep (.tryRecv wid) c c'
  | tryRecvValueSettle {c c' : CChanState} {pid : PayloadId} {wid : WaiterId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hsize : 0 < c.size)
      (hhead : (c.ring[c.head]?).join = some pid)
      (hfreshW : ∀ w ∈ c.ghost.waiters, w.id ≠ wid)
      (hsendersNodup : c.senders.nodes.Nodup)
      (hclosed : c.closed = true)
      (hsettled : c'.ghost.closeSettled = true)
      (hsettle : cSettleConditions c' = true)
      (h : c' = (cChanTryRecv c wid).state) :
      CChanStep (.tryRecv wid) c c'
  | closeRefused {c c' : CChanState} {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hpre : c.closed = true ∨ c.destroyed = true)
      (h : c' = c) :
      CChanStep (.close nid) c c'
  | closeOpen {c c' : CChanState} {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
      (hnosettled : c.ghost.closeSettled = false ∨ cBufferPayloads c ≠ [])
      (hfreshN : ∀ n ∈ c.ghost.notices, n.noticeId ≠ nid)
      (hsendersNodup : c.senders.nodes.Nodup)
      (hrecvNodup : c.receivers.nodes.Nodup)
      (h : c' = (cChanClose c nid).state) :
      CChanStep (.close nid) c c'
  | finishWakeSend {c c' : CChanState} {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hkind : c.wakeKind = some (.sendWake nid))
      (hpresent : ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .wake ∧
        n.status = .detached)
      (hallowed : ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .wake ∧
        n.status = .detached ∧ ∃ dw ∈ n.captured,
          (cChanProject c).entryOutstandingAllows dw .accepted = true)
      (h : c' = (cChanFinishWake c).state) :
      CChanStep (.finishWake (.sendWake nid)) c c'
  | finishWakeSender {c c' : CChanState}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hkind : c.wakeKind = some .senderWake)
      (h : c' = (cChanFinishWake c).state) :
      CChanStep (.finishWake .senderWake) c c'
  | finishWakeClose {c c' : CChanState} {nid : NoticeId}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hkind : c.wakeKind = some (.closeWake nid))
      (hpresent : ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .close ∧
        n.status = .detached)
      (h : c' = (cChanFinishWake c).state) :
      CChanStep (.finishWake (.closeWake nid)) c c'
  | finishWakeDestroy {c c' : CChanState}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hkind : c.wakeKind = some .destroyWake)
      (h : c' = (cChanFinishWake c).state) :
      CChanStep (.finishWake .destroyWake) c c'
  | destroy {c c' : CChanState}
      (hfree : c.ghost.thread.holdingNativeLock = false)
      (hchain : c.wakeChain = [])
      (h : c' = cChanDestroy c) :
      CChanStep .destroy c c'

inductive CChanReachable : CChanState → Prop where
  | init : CChanReachable cChanInitial1
  | step {op : CChanOp} {c c' : CChanState} :
      CChanReachable c → CChanStep op c c' → CChanReachable c'

inductive CChanObservationAgrees : CChanOp → List ChannelOp → Prop where
  | newNode (id : NodeId) :
      CChanObservationAgrees (.newNode id) []
  | nodeDestroyInternal (id : NodeId) :
      CChanObservationAgrees (.nodeDestroy id) []
  | nodeDestroyReceiver (id : NodeId) (wid : WaiterId) :
      CChanObservationAgrees (.nodeDestroy id) [.cancelWaiter wid]
  | parkSend (id : NodeId) :
      CChanObservationAgrees (.parkSend id) []
  | parkRecvUnregistered (id : NodeId) :
      CChanObservationAgrees (.parkRecv id) []
  | parkRecvRegistered (id : NodeId) (wid : WaiterId) (owner : Option OwnerId)
      (gen : Generation) :
      CChanObservationAgrees (.parkRecv id) [.registerReceiver wid owner gen]
  | attachNode (id : NodeId) (desc : CWaitDesc) :
      CChanObservationAgrees (.attachNode id desc) []
  | cancelNodeInternal (id : NodeId) :
      CChanObservationAgrees (.cancelNode id) []
  | cancelNodeReceiver (id : NodeId) (wid : WaiterId) :
      CChanObservationAgrees (.cancelNode id) [.cancelWaiter wid]
  | trySendRefused (pid : PayloadId) (credit : CreditId) (nid : NoticeId) :
      CChanObservationAgrees (.trySend pid credit nid) []
  | trySendNoParked (pid : PayloadId) (credit : CreditId) (nid : NoticeId) :
      CChanObservationAgrees (.trySend pid credit nid)
        [.enterLock, .commitSendNoParked (WaiterId.mk 0) pid credit, .exitLock]
  | trySendWake (pid : PayloadId) (credit : CreditId) (nid : NoticeId)
      (target : WaiterId) :
      CChanObservationAgrees (.trySend pid credit nid)
        [.enterLock, .commitSend (WaiterId.mk 0) pid credit nid target, .exitLock]
  | tryRecvEmpty (wid : WaiterId) :
      CChanObservationAgrees (.tryRecv wid) []
  | tryRecvClosed (wid : WaiterId) :
      CChanObservationAgrees (.tryRecv wid) []
  | tryRecvValue (pid : PayloadId) (wid : WaiterId) (gen : Generation) :
      CChanObservationAgrees (.tryRecv wid)
        [.registerFreshConsumer wid none gen, .takeFreshPayload pid wid]
  | tryRecvValueSettle (pid : PayloadId) (wid : WaiterId) (gen : Generation) :
      CChanObservationAgrees (.tryRecv wid)
        [.registerFreshConsumer wid none gen, .takeFreshPayload pid wid, .settleClose]
  | closeRefused (nid : NoticeId) :
      CChanObservationAgrees (.close nid) []
  | closeOpen (nid : NoticeId) :
      CChanObservationAgrees (.close nid) [.closeChannel nid]
  | finishWakeSend (nid : NoticeId) :
      CChanObservationAgrees (.finishWake (.sendWake nid))
        [.resolveNotice nid .accepted none]
  | finishWakeSender :
      CChanObservationAgrees (.finishWake .senderWake) []
  | finishWakeClose (nid : NoticeId) :
      CChanObservationAgrees (.finishWake (.closeWake nid))
        [.deliverCloseNotice nid]
  | finishWakeCloseSettle (nid : NoticeId) :
      CChanObservationAgrees (.finishWake (.closeWake nid))
        [.deliverCloseNotice nid, .settleClose]
  | finishWakeDestroy :
      CChanObservationAgrees (.finishWake .destroyWake) []
  | destroy :
      CChanObservationAgrees .destroy []

def desc0 : CWaitDesc :=
  { waiter := WaiterId.mk 0, owner := none, generation := Generation.mk 0, policy := .strict }

def cChanGoodOps : List CChanOp :=
  [ .trySend (PayloadId.mk 1) (CreditId.mk 1) (NoticeId.mk 1),
    .tryRecv (WaiterId.mk 1),
    .close (NoticeId.mk 2),
    .finishWake (.closeWake (NoticeId.mk 2)) ]

def cChanGoodTerminal : CChanState :=
  (cChanRun? cChanInitial1 cChanGoodOps).getD cChanInitial1

def cChanGoodFullState : CChanState :=
  (cChanRun? cChanInitial1
    [.trySend (PayloadId.mk 1) (CreditId.mk 1) (NoticeId.mk 1)]).getD cChanInitial1

def cChanGoodParkedReceiverState : CChanState :=
  (cChanRun? cChanInitial1
    [.newNode (NodeId.mk 0), .attachNode (NodeId.mk 0) desc0,
     .parkRecv (NodeId.mk 0)]).getD cChanInitial1

def cChanGoodSendWakeState : CChanState :=
  (cChanRun? cChanGoodParkedReceiverState
    [.trySend (PayloadId.mk 1) (CreditId.mk 1) (NoticeId.mk 1)]).getD cChanInitial1

def cChanGoodCloseNoticeState : CChanState :=
  (cChanRun? cChanInitial1 [.close (NoticeId.mk 2)]).getD cChanInitial1

def cChanGoodNodeDoneState : CChanState :=
  (cChanRun? cChanInitial1
    [.newNode (NodeId.mk 0), .attachNode (NodeId.mk 0) desc0,
     .nodeDestroy (NodeId.mk 0)]).getD cChanInitial1

def cChanMutWrongWake (c : CChanState) : CChanState :=
  { c with nodes := c.nodes.map fun n =>
      match n.detachedWaiter with
      | some d => { n with detachedWaiter := some { d with waiter := WaiterId.mk 99 } }
      | none => n }

def cChanMutLostClose (c : CChanState) : CChanState :=
  { c with closed := false }

def cChanMutOverwrite (c : CChanState) : CChanState :=
  { c with ring := c.ring.set c.tail (some (PayloadId.mk 2)),
           size := c.size + 1 }

def cChanMutPrematureCredit (c : CChanState) : CChanState :=
  { c with ghost := { c.ghost with pendingCredits := [] } }

def cChanMutDoubleShellRelease (c : CChanState) : CChanState :=
  { c with nodes := c.nodes.map fun n =>
      if n.id = NodeId.mk 0 then { n with shellRefs := n.shellRefs - 2 } else n }

def cChanMutStoreAfterPreparing (c : CChanState) : CChanState :=
  { c with nodes := c.nodes.map fun n =>
      if n.id = NodeId.mk 0 then { n with waiter := some desc0 } else n }

/-! ### Concrete ring, list and node helper lemmas -/

private theorem cFilterMap_congr {α β : Type} {f g : α → Option β} :
    ∀ (l : List α), (∀ x ∈ l, f x = g x) → l.filterMap f = l.filterMap g := by
  intro l h
  induction l with
  | nil => rfl
  | cons a t ih =>
      simp only [List.filterMap_cons]
      rw [h a (by simp), ih (fun x hx => h x (by simp [hx]))]

private theorem cGetElem?_isSome_eq {α : Type} :
    ∀ (l : List α) (i : Nat), (l[i]?).isSome = decide (i < l.length) := by
  intro l
  induction l with
  | nil =>
      intro i
      cases i <;> rfl
  | cons a t ih =>
      intro i
      cases i with
      | zero => simp
      | succ j =>
          simp [ih j]

private theorem cGetElem?_set_self {α : Type} :
    ∀ (l : List α) {i : Nat} (x : α), i < l.length →
      (l.set i x)[i]? = some x := by
  intro l
  induction l with
  | nil =>
      intro i x h
      simp at h
  | cons a t ih =>
      intro i x h
      cases i with
      | zero => simp
      | succ j =>
          have hj : j < t.length := by simpa using h
          simp [ih (x := x) hj]

private theorem cGetElem?_set_ne {α : Type} :
    ∀ (l : List α) {i j : Nat} (x : α), i ≠ j → (l.set i x)[j]? = l[j]? := by
  intro l
  induction l with
  | nil =>
      intro i j x hne
      cases i <;> cases j <;> simp at hne ⊢
  | cons a t ih =>
      intro i j x hne
      cases i with
      | zero =>
          cases j with
          | zero => exact absurd rfl hne
          | succ k => simp
      | succ i' =>
          cases j with
          | zero => simp
          | succ k =>
              have hne' : i' ≠ k := by omega
              simp [ih (x := x) hne']

private theorem cListSet_cons_zero {α : Type} (a : α) (t : List α) (x : α) :
    (a :: t).set 0 x = x :: t := by
  simp [List.set]

private theorem cListSet_cons_succ {α : Type} (a : α) (t : List α) (i : Nat) (x : α) :
    (a :: t).set (i + 1) x = a :: t.set i x := by
  simp [List.set]

private theorem cListSet_nil {α : Type} (i : Nat) (x : α) :
    ([] : List α).set i x = [] := by
  simp [List.set]

private theorem cCountP_isSome_set_none_to_some :
    ∀ (l : List (Option PayloadId)) {i : Nat} (p : PayloadId),
      l[i]? = some none →
      (l.set i (some p)).countP (fun x => x.isSome) =
        l.countP (fun x => x.isSome) + 1 := by
  intro l
  induction l with
  | nil =>
      intro i p h
      cases i <;> simp at h
  | cons a t ih =>
      intro i p h
      cases i with
      | zero =>
          have ha : a = none := by simpa using h
          subst ha
          simp [cListSet_cons_zero, List.countP_cons, Nat.add_comm]
      | succ j =>
          have ht : t[j]? = some none := by simpa using h
          have hj := ih (p := p) ht
          rw [cListSet_cons_succ, List.countP_cons, List.countP_cons]
          cases a with
          | none => simp at *; omega
          | some q => simp at *; omega

private theorem cCountP_isSome_set_some_to_none :
    ∀ (l : List (Option PayloadId)) {i : Nat} (p : PayloadId),
      l[i]? = some (some p) →
      (l.set i none).countP (fun x => x.isSome) + 1 =
        l.countP (fun x => x.isSome) := by
  intro l
  induction l with
  | nil =>
      intro i p h
      cases i <;> simp at h
  | cons a t ih =>
      intro i p h
      cases i with
      | zero =>
          rw [List.getElem?_cons_zero] at h
          injection h with ha
          subst ha
          simp [cListSet_cons_zero, List.countP_cons, Nat.add_comm]
      | succ j =>
          have ht : t[j]? = some (some p) := by simpa using h
          have hj := ih (p := p) ht
          rw [cListSet_cons_succ, List.countP_cons, List.countP_cons]
          cases a with
          | none => simp at *; omega
          | some q => simp at *; omega

private theorem cModIndexInjective {h a b cap : Nat} (ha : a < cap) (hb : b < cap)
    (heq : (h + a) % cap = (h + b) % cap) : a = b := by
  obtain ⟨k1, k2, hk⟩ := Nat.mod_eq_mod_iff.mp heq
  have hcancel : a + k1 * cap = b + k2 * cap := by omega
  have hmod : a % cap = b % cap := Nat.mod_eq_mod_iff.mpr ⟨k1, k2, hcancel⟩
  rwa [Nat.mod_eq_of_lt ha, Nat.mod_eq_of_lt hb] at hmod

private theorem cNextIndex_eq_mod {h cap : Nat} (hlt : h < cap) :
    (if h + 1 = cap then 0 else h + 1) = (h + 1) % cap := by
  by_cases hc : h + 1 = cap
  · simp [hc, Nat.mod_self]
  · have hlt' : h + 1 < cap := by omega
    simp [hc, Nat.mod_eq_of_lt hlt']

private theorem cModIndexStep (h cap i : Nat) :
    ((h + 1) % cap + i) % cap = (h + 1 + i) % cap :=
  Nat.mod_add_mod (h + 1) cap i

private theorem cWaitPush_mem_self (l : CWaiterList) (id : NodeId) :
    id ∈ (l.push id).nodes := by
  simp [CWaiterList.push]

private theorem cWaitPush_mem_of_mem {l : CWaiterList} {id x : NodeId}
    (h : x ∈ l.nodes) : x ∈ (l.push id).nodes := by
  simp [CWaiterList.push, h]

private theorem cWaitPush_mem_iff {l : CWaiterList} {id x : NodeId} :
    x ∈ (l.push id).nodes ↔ x = id ∨ x ∈ l.nodes := by
  simp only [CWaiterList.push, List.mem_append, List.mem_singleton]
  exact or_comm

private theorem cWaitUnlink_mem_iff {l : CWaiterList} {id x : NodeId} :
    x ∈ (l.unlink id).nodes ↔ x ∈ l.nodes ∧ x ≠ id := by
  simp [CWaiterList.unlink, List.mem_filter, decide_eq_true_eq]

private theorem cWaitUnlink_not_mem (l : CWaiterList) (id : NodeId) :
    id ∉ (l.unlink id).nodes := by
  rw [cWaitUnlink_mem_iff]
  exact fun h => h.2 rfl

private theorem cWaitEmpty_nodes (l : CWaiterList) : (l.empty).nodes = [] := rfl

private theorem cLength_filterMap_eq_of_all_some {α β : Type} (f : α → Option β) :
    ∀ (l : List α), (∀ x ∈ l, (f x).isSome = true) → (l.filterMap f).length = l.length := by
  intro l
  induction l with
  | nil =>
      intro _
      rfl
  | cons a t ih =>
      intro h
      have ha : (f a).isSome = true := h a (by simp)
      cases hfa : f a with
      | none => simp [hfa] at ha
      | some b =>
          simp [List.filterMap_cons, hfa, ih (fun x hx => h x (by simp [hx]))]

private theorem cSlotOption_isSome (o : Option (Option PayloadId)) :
    (match o with
      | some (some p) => (some p : Option PayloadId)
      | _ => (none : Option PayloadId)).isSome = o.join.isSome := by
  cases o with
  | none => rfl
  | some x => cases x <;> rfl

private theorem cBufferPayloads_nil_of_ringCap_zero {c : CChanState}
    (h : c.ringCap = 0) : cBufferPayloads c = [] := by
  simp [cBufferPayloads, h]

private theorem cBufferPayloads_nil_of_size_zero {c : CChanState}
    (h : c.size = 0) : cBufferPayloads c = [] := by
  unfold cBufferPayloads
  by_cases hc : c.ringCap = 0 <;> simp [hc, h]

private theorem cBufferPayloads_length {c : CChanState} (hinv : CChanInv c) :
    (cBufferPayloads c).length = c.size := by
  rw [cBufferPayloads]
  by_cases hcap : c.ringCap = 0
  · have hz : c.size = 0 := hinv.ring_canonical.1 hcap
    simp [hcap, hz]
  · simp only [hcap, if_false]
    have hall : ∀ i ∈ List.range c.size,
        (match c.ring[(c.head + i) % c.ringCap]? with
          | some (some p) => (some p : Option PayloadId)
          | _ => (none : Option PayloadId)).isSome = true := by
      intro i hi
      rw [List.mem_range] at hi
      have hiCap : i < c.ringCap := by
        have := hinv.ring_bound
        omega
      have hc := hinv.ring_canonical.2 i hiCap
      have hdec : decide (i < c.size) = true := by simp [hi]
      rw [hdec] at hc
      rw [cSlotOption_isSome]
      exact hc
    rw [cLength_filterMap_eq_of_all_some _ (List.range c.size) hall]
    simp

private theorem cBufferPayloads_head {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) :
    ∃ p rest, cBufferPayloads c = p :: rest ∧ (c.ring[c.head]?).join = some p := by
  have hcap0 : c.ringCap = 0 → c.size = 0 := hinv.ring_canonical.1
  have hcap : c.ringCap ≠ 0 := by
    intro h; have := hcap0 h; omega
  have hcapPos : 0 < c.ringCap := Nat.pos_of_ne_zero hcap
  have hhead : c.head < c.ringCap := (hinv.head_tail_bounds.2 hcapPos).1
  have hindex0 : (c.head + 0) % c.ringCap = c.head := by
    simp [Nat.mod_eq_of_lt hhead]
  have hcanon := hinv.ring_canonical.2 0 hcapPos
  rw [hindex0] at hcanon
  have hdec : decide (0 < c.size) = true := by simp [hpos]
  rw [hdec] at hcanon
  have hjoin : ((c.ring[c.head]?).join).isSome = true := by
    simpa using hcanon
  cases hget : c.ring[c.head]? with
  | none => simp [hget] at hjoin
  | some x =>
      cases x with
      | none => simp [hget] at hjoin
      | some p =>
          have hp : (c.ring[c.head]?).join = some p := by simp [hget]
          have hslot : (match c.ring[(c.head + 0) % c.ringCap]? with
              | some (some q) => (some q : Option PayloadId)
              | _ => (none : Option PayloadId)) = some p := by
            simp [Nat.mod_eq_of_lt hhead, hget]
          unfold cBufferPayloads
          rw [if_neg hcap]
          have hsize : c.size = (c.size - 1) + 1 := by omega
          rw [hsize, List.range_succ_eq_map]
          simp only [List.filterMap_cons, List.map_map]
          rw [hslot]
          exact ⟨p, _, rfl, rfl⟩

private theorem cNodeFind_map_update_same :
    ∀ (l : List CNode) {id : NodeId} {n : CNode} {f : CNode → CNode},
      (∀ m, m.id = id → (f m).id = id) →
      l.find? (fun m => m.id = id) = some n →
      (l.map (fun m => if m.id = id then f m else m)).find? (fun m => m.id = id) =
        some (f n) := by
  intro l
  induction l with
  | nil =>
      intro id n f hf h
      simp at h
  | cons a t ih =>
      intro id n f hf h
      by_cases ha : a.id = id
      · have han : a = n := by
          simpa [List.find?_cons, ha] using h
        subst han
        simp [List.find?_cons, ha, hf a ha]
      · have ht : t.find? (fun m => m.id = id) = some n := by
          simpa [List.find?_cons, ha] using h
        have hfa : ¬ ((if a.id = id then f a else a).id = id) := by
          simp [ha]
        simp [List.find?_cons, ha, hfa, ih hf ht]

private theorem cNode?_update_same {c : CChanState} {id : NodeId} {n : CNode}
    {f : CNode → CNode} (hf : ∀ m, m.id = id → (f m).id = id)
    (h : cNode? c id = some n) :
    cNode? (cNodeUpdate c id f) id = some (f n) := by
  unfold cNode? cNodeUpdate
  exact cNodeFind_map_update_same c.nodes hf h

private theorem cNode?_update_self {c : CChanState} {id : NodeId} {n : CNode}
    {f : CNode → CNode} (hf : ∀ m, m.id = id → (f m).id = id)
    (h : cNode? c id = some n) :
    ∃ n', cNode? (cNodeUpdate c id f) id = some n' ∧ n' = f n :=
  ⟨f n, cNode?_update_same hf h, rfl⟩

private theorem cFilterMap_append_singleton {α β : Type} (f : α → Option β) (l : List α) (a : α) :
    (l ++ [a]).filterMap f = l.filterMap f ++ (f a).toList := by
  induction l with
  | nil =>
      cases h : f a with
      | none => simp [h]
      | some b => simp [h, Option.toList]
  | cons x xs ih =>
      change List.filterMap f (x :: (xs ++ [a])) = List.filterMap f (x :: xs) ++ (f a).toList
      cases hfx : f x with
      | none => simp [List.filterMap_cons, hfx, ih]
      | some b => simp [List.filterMap_cons, hfx, ih]

private theorem cGetElem?_eq_some_of_lt {α : Type} (l : List α) {i : Nat}
    (h : i < l.length) : ∃ x, l[i]? = some x := by
  have hs := cGetElem?_isSome_eq l i
  have hdec : decide (i < l.length) = true := by simp [h]
  rw [hdec] at hs
  cases hget : l[i]? with
  | none => simp [hget] at hs
  | some x => exact ⟨x, rfl⟩

private theorem cFilterMap_map {α β γ : Type} (f : β → Option γ) (g : α → β) :
    ∀ (l : List α), (l.map g).filterMap f = l.filterMap (fun x => f (g x)) := by
  intro l
  induction l with
  | nil => rfl
  | cons a t ih =>
      simp [List.filterMap_cons, ih]

private theorem cRangeMapGet? {α : Type} (f : Nat → α) (n i : Nat) :
    ((List.range n).map f)[i]? = if i < n then some (f i) else none := by
  by_cases hi : i < n
  · rw [List.getElem?_map, List.getElem?_range hi]
    simp [hi]
  · have hnone : (List.range n)[i]? = none := by
      cases h : (List.range n)[i]? with
      | none => rfl
      | some x =>
          have hs := cGetElem?_isSome_eq (List.range n) i
          rw [h] at hs
          have hfalse : decide (i < (List.range n).length) = false := by
            simp [List.length_range, hi]
          rw [hfalse] at hs
          simp at hs
    rw [List.getElem?_map, hnone]
    simp [hi]

private theorem cRangeFilterMap_getElem? {α : Type} :
    ∀ (l : List α), (List.range l.length).filterMap (fun i => l[i]?) = l := by
  intro l
  induction l with
  | nil => rfl
  | cons a t ih =>
      simp only [List.length_cons]
      rw [List.range_succ_eq_map]
      simp only [List.filterMap_cons]
      have hzero : (a :: t)[0]? = some a := rfl
      rw [hzero]
      simp only [Option.toList]
      have htail :
          (List.filterMap (fun i => (a :: t)[i]?) ((List.range t.length).map Nat.succ)) =
            List.filterMap (fun i => t[i]?) (List.range t.length) := by
        simpa using cFilterMap_map (f := fun i => (a :: t)[i]?) (g := Nat.succ)
          (l := List.range t.length)
      rw [htail]
      rw [ih]

private theorem cRangeMapCountP_isSome :
    ∀ (buf : List PayloadId) (n : Nat),
      (((List.range n).map (fun i => buf[i]?)).countP (fun x => x.isSome)) =
        min n buf.length := by
  intro buf n
  induction n with
  | zero => simp
  | succ k ih =>
      simp only [List.range_succ, List.map_append, List.countP_append, List.map_cons,
        List.map_nil]
      have hsingle : ([buf[k]?].countP (fun x => x.isSome)) =
          (if buf[k]?.isSome then 1 else 0) := by
        cases h : buf[k]? <;> simp [h]
      rw [hsingle, cGetElem?_isSome_eq, ih]
      by_cases hk : k < buf.length
      · have hdec : decide (k < buf.length) = true := by simp [hk]
        rw [hdec]
        have hmin1 : min k buf.length = k := Nat.min_eq_left (Nat.le_of_lt hk)
        have hmin2 : min (k + 1) buf.length = k + 1 := Nat.min_eq_left hk
        simp [hmin1, hmin2]
      · have hdec : decide (k < buf.length) = false := by simp [hk]
        rw [hdec]
        have hmin : min (k + 1) buf.length = buf.length := by
          apply Nat.min_eq_right
          omega
        have hmin' : min k buf.length = buf.length := by
          apply Nat.min_eq_right
          omega
        simp [hmin, hmin']

private theorem cNextRingCap_props {c : CChanState} (hfull : ¬ cFull c) :
    c.size + 1 ≤ cNextRingCap c ∧
      (c.capUnbounded = false → cNextRingCap c ≤ c.capLow) := by
  unfold cNextRingCap
  dsimp only
  refine ⟨Nat.le_max_right _ _, ?_⟩
  intro hb
  have hlt : c.size < c.capLow := by
    apply Nat.lt_of_not_le
    intro hle
    exact hfull ⟨hb, hle⟩
  have hneed : c.size + 1 ≤ c.capLow := by omega
  by_cases hD : c.capLow <
      max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2) (c.size + 1)
  · have hrew :
        (if c.capUnbounded = false ∧ c.capLow <
            max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2)
              (c.size + 1)
          then c.capLow
          else max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2)
            (c.size + 1)) = c.capLow := by
      simp [hb, hD]
    rw [hrew]
    exact Nat.max_le.mpr ⟨Nat.le_refl c.capLow, hneed⟩
  · have hDle : max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2)
        (c.size + 1) ≤ c.capLow := by omega
    have hrew :
        (if c.capUnbounded = false ∧ c.capLow <
            max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2)
              (c.size + 1)
          then c.capLow
          else max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2)
            (c.size + 1)) =
          max (if c.ringCap > cMaxU64 / 2 then c.size + 1 else c.ringCap * 2)
            (c.size + 1) := by
      simp [hD]
    rw [hrew]
    exact Nat.max_le.mpr ⟨hDle, hneed⟩

private def cSlot (c : CChanState) (i : Nat) : Option PayloadId :=
  match c.ring[(c.head + i) % c.ringCap]? with
  | some (some p) => some p
  | _ => none

private theorem cBufferPayloads_eq_filterMap_slot (c : CChanState) :
    cBufferPayloads c =
      if c.ringCap = 0 then [] else (List.range c.size).filterMap (cSlot c) := by
  unfold cBufferPayloads cSlot
  rfl

private theorem cSlot_isSome_eq_join (c : CChanState) (i : Nat) :
    (cSlot c i).isSome = ((c.ring[(c.head + i) % c.ringCap]?).join).isSome := by
  unfold cSlot
  exact cSlotOption_isSome _

private theorem cTailShape {c : CChanState} (hinv : CChanInv c)
    (hlt : c.size < c.ringCap) :
    0 < c.ringCap ∧ c.tail < c.ringCap ∧ c.head < c.ringCap ∧
      c.tail = (c.head + c.size) % c.ringCap := by
  have hcapPos : 0 < c.ringCap := by omega
  have hbounds := hinv.head_tail_bounds.2 hcapPos
  have hrel : c.tail = (c.head + c.size) % c.ringCap := by
    rcases hinv.tail_relation with h0 | h
    · omega
    · exact h
  exact ⟨hcapPos, hbounds.2, hbounds.1, hrel⟩

private theorem cTailSlot_none {c : CChanState} (hinv : CChanInv c)
    (hlt : c.size < c.ringCap) : c.ring[c.tail]? = some none := by
  rcases cTailShape hinv hlt with ⟨hcapPos, htailLt, hheadLt, htailRel⟩
  have hcan := hinv.ring_canonical.2 c.size hlt
  rw [← htailRel] at hcan
  have hfalse : decide (c.size < c.size) = false := by simp
  rw [hfalse] at hcan
  cases hget : c.ring[c.tail]? with
  | none =>
      have hlen : c.tail < c.ring.length := by rw [hinv.ring_len]; exact htailLt
      rcases cGetElem?_eq_some_of_lt c.ring hlen with ⟨x, hx⟩
      rw [hget] at hx
      cases hx
  | some x =>
      cases x with
      | none => rfl
      | some p =>
          have htrue : ((some (some p)).join).isSome = true := rfl
          rw [hget, htrue] at hcan
          cases hcan

private theorem cRingPush_fields (c : CChanState) (pid : PayloadId) :
    let d := cRingPush c pid
    d.capacity = c.capacity ∧ d.capLow = c.capLow ∧ d.capUnbounded = c.capUnbounded ∧
    d.closed = c.closed ∧ d.destroyed = c.destroyed ∧ d.ghost = c.ghost ∧
    d.senders = c.senders ∧ d.receivers = c.receivers ∧ d.nodes = c.nodes ∧
    d.wakeChain = c.wakeChain ∧ d.wakeKind = c.wakeKind ∧ d.size = c.size + 1 := by
  unfold cRingPush
  by_cases h : c.size < c.ringCap <;> simp [h]

private theorem cRingPush_len_bound {c : CChanState} (hinv : CChanInv c)
    (hfull : ¬ cFull c) (pid : PayloadId) :
    let d := cRingPush c pid
    d.ring.length = d.ringCap ∧ d.size = c.size + 1 ∧ d.size ≤ d.ringCap ∧
      (d.capUnbounded = false → d.size ≤ d.capLow) := by
  unfold cRingPush
  dsimp only
  by_cases hlt : c.size < c.ringCap
  · rw [if_pos hlt]
    dsimp only
    rcases cTailShape hinv hlt with ⟨hcapPos, htailLt, hheadLt, htailRel⟩
    refine ⟨?_, rfl, by omega, ?_⟩
    · rw [List.length_set, hinv.ring_len]
    · intro hb
      have hltlow : c.size < c.capLow := by
        apply Nat.lt_of_not_le
        intro hge
        exact hfull ⟨hb, hge⟩
      omega
  · rw [if_neg hlt]
    dsimp only
    have hp := cNextRingCap_props (c := c) hfull
    refine ⟨?_, rfl, hp.1, ?_⟩
    · rw [List.length_map, List.length_range]
    · intro hb
      have h1 := hp.1
      have h2 := hp.2 hb
      omega

private theorem cRingPush_tail_shape {c : CChanState} (hinv : CChanInv c)
    (hfull : ¬ cFull c) (pid : PayloadId) :
    let d := cRingPush c pid
    (d.ringCap = 0 → d.size = 0) ∧
      (d.ringCap = 0 → d.head = 0 ∧ d.tail = 0) ∧
      (0 < d.ringCap → d.head < d.ringCap ∧ d.tail < d.ringCap) ∧
      (d.ringCap = 0 ∨ d.tail = (d.head + d.size) % d.ringCap) := by
  unfold cRingPush
  dsimp only
  by_cases hlt : c.size < c.ringCap
  · rw [if_pos hlt]
    dsimp only
    rcases cTailShape hinv hlt with ⟨hcapPos, htailLt, hheadLt, htailRel⟩
    refine ⟨by omega, by omega, ?_, ?_⟩
    · intro hpos
      constructor
      · exact hheadLt
      · by_cases hwrap : c.tail + 1 = c.ringCap
        · simp [hwrap]; omega
        · simp [hwrap]; omega
    · right
      have hnext : (if c.tail + 1 = c.ringCap then 0 else c.tail + 1) =
          (c.tail + 1) % c.ringCap := cNextIndex_eq_mod htailLt
      rw [hnext, htailRel]
      simpa [Nat.add_assoc] using Nat.mod_add_mod (c.head + c.size) c.ringCap 1
  · rw [if_neg hlt]
    dsimp only
    have hp := cNextRingCap_props (c := c) hfull
    have hpos : 0 < cNextRingCap c := by omega
    refine ⟨by omega, by omega, ?_, ?_⟩
    · intro _
      constructor
      · omega
      · exact Nat.mod_lt _ hpos
    · right
      simp [Nat.mod_eq_of_lt hpos]

private theorem cRingPush_canonical {c : CChanState} (hinv : CChanInv c)
    (hfull : ¬ cFull c) (pid : PayloadId) :
    let d := cRingPush c pid
    (d.ringCap = 0 → d.size = 0) ∧
      ∀ i < d.ringCap,
        ((d.ring[(d.head + i) % d.ringCap]?).join).isSome = decide (i < d.size) := by
  unfold cRingPush
  dsimp only
  by_cases hlt : c.size < c.ringCap
  · rw [if_pos hlt]
    dsimp only
    rcases cTailShape hinv hlt with ⟨hcapPos, htailLt, hheadLt, htailRel⟩
    constructor
    · intro h0; omega
    · intro i hi
      by_cases his : i = c.size
      · subst his
        have hidx : (c.head + c.size) % c.ringCap = c.tail := htailRel.symm
        have hslot :
            (c.ring.set c.tail (some pid))[(c.head + c.size) % c.ringCap]? =
              some (some pid) := by
          rw [hidx]
          exact List.getElem?_set_self (l := c.ring) (i := c.tail) (a := some pid)
            (by rw [hinv.ring_len]; exact htailLt)
        rw [hslot]
        simp
      · have hjne : (c.head + i) % c.ringCap ≠ c.tail := by
          intro hjt
          have heq : (c.head + i) % c.ringCap = (c.head + c.size) % c.ringCap := by
            rw [← htailRel]; exact hjt
          exact his (cModIndexInjective hi hlt heq)
        have hset :
            (c.ring.set c.tail (some pid))[(c.head + i) % c.ringCap]? =
              c.ring[(c.head + i) % c.ringCap]? :=
          List.getElem?_set_ne (l := c.ring) (i := c.tail)
            (j := (c.head + i) % c.ringCap) (a := some pid)
            (fun h => hjne h.symm)
        rw [hset]
        have hcan := hinv.ring_canonical.2 i hi
        rw [hcan]
        by_cases hilt : i < c.size
        · have h1 : decide (i < c.size) = true := by simp [hilt]
          have h2 : decide (i < c.size + 1) = true := by
            have hlt' : i < c.size + 1 := by omega
            simp [hlt']
          simp [h1, h2]
        · have hge : c.size < i := by omega
          have h1 : decide (i < c.size) = false := by simp [hilt]
          have h2 : decide (i < c.size + 1) = false := by
            have hlt' : ¬ (i < c.size + 1) := by omega
            simp [hlt']
          simp [h1, h2]
  · rw [if_neg hlt]
    dsimp only
    have hp := cNextRingCap_props (c := c) hfull
    have hpos : 0 < cNextRingCap c := by omega
    have hcapN : cNextRingCap c ≠ 0 := by omega
    have hbufLen : (cBufferPayloads c ++ [pid]).length = c.size + 1 := by
      rw [List.length_append, cBufferPayloads_length hinv]
      simp
    constructor
    · intro h0; omega
    · intro i hi
      have hidx : (0 + i) % cNextRingCap c = i := by
        simp [Nat.mod_eq_of_lt hi]
      rw [hidx]
      rw [cRangeMapGet? (fun j => (cBufferPayloads c ++ [pid])[j]?) (cNextRingCap c) i]
      rw [if_pos hi]
      change ((cBufferPayloads c ++ [pid])[i]?).isSome = decide (i < c.size + 1)
      rw [cGetElem?_isSome_eq, hbufLen]

private theorem cRingPush_occupied {c : CChanState} (hinv : CChanInv c)
    (hfull : ¬ cFull c) (pid : PayloadId) :
    let d := cRingPush c pid
    d.size = cRingOccupied d.ring ∧
      cRingOccupied d.ring = cRingOccupied c.ring + 1 := by
  unfold cRingPush
  dsimp only
  by_cases hlt : c.size < c.ringCap
  · rw [if_pos hlt]
    dsimp only
    have hslot := cTailSlot_none hinv hlt
    have hcnt := cCountP_isSome_set_none_to_some c.ring (i := c.tail) (p := pid) hslot
    have hcnt' : cRingOccupied (c.ring.set c.tail (some pid)) =
        cRingOccupied c.ring + 1 := by
      simpa [cRingOccupied] using hcnt
    constructor
    · rw [hcnt', ← hinv.ring_occupied]
    · exact hcnt'
  · rw [if_neg hlt]
    dsimp only
    have hp := cNextRingCap_props (c := c) hfull
    have hbufLen : (cBufferPayloads c ++ [pid]).length = c.size + 1 := by
      rw [List.length_append, cBufferPayloads_length hinv]
      simp
    have hcnt := cRangeMapCountP_isSome (cBufferPayloads c ++ [pid]) (cNextRingCap c)
    rw [hbufLen] at hcnt
    have hmin : min (cNextRingCap c) (c.size + 1) = c.size + 1 :=
      Nat.min_eq_right hp.1
    rw [hmin] at hcnt
    have hcntR : cRingOccupied
        ((List.range (cNextRingCap c)).map
          (fun i => (cBufferPayloads c ++ [pid])[i]?)) = c.size + 1 := by
      simpa [cRingOccupied] using hcnt
    constructor
    · simpa [cRingOccupied] using hcnt.symm
    · rw [hcntR, hinv.ring_occupied]

private theorem cRingPush_buffer {c : CChanState} (hinv : CChanInv c)
    (hfull : ¬ cFull c) (pid : PayloadId) :
    let d := cRingPush c pid
    cBufferPayloads d = cBufferPayloads c ++ [pid] := by
  unfold cRingPush
  dsimp only
  by_cases hlt : c.size < c.ringCap
  · rw [if_pos hlt]
    rcases cTailShape hinv hlt with ⟨hcapPos, htailLt, hheadLt, htailRel⟩
    have hcap : c.ringCap ≠ 0 := by omega
    rw [cBufferPayloads_eq_filterMap_slot, cBufferPayloads_eq_filterMap_slot]
    simp only [hcap, if_false]
    rw [List.range_succ, cFilterMap_append_singleton]
    have hsloteq : ∀ i ∈ List.range c.size, cSlot
        { c with ring := c.ring.set c.tail (some pid),
                 tail := if c.tail + 1 = c.ringCap then 0 else c.tail + 1,
                 size := c.size + 1 } i = cSlot c i := by
      intro i hi
      rw [List.mem_range] at hi
      have hiCap : i < c.ringCap := by omega
      have hjne : (c.head + i) % c.ringCap ≠ c.tail := by
        intro hjt
        have heq : (c.head + i) % c.ringCap = (c.head + c.size) % c.ringCap := by
          rw [← htailRel]; exact hjt
        have : i = c.size := cModIndexInjective hiCap hlt heq
        omega
      unfold cSlot
      have hset :
          (c.ring.set c.tail (some pid))[(c.head + i) % c.ringCap]? =
            c.ring[(c.head + i) % c.ringCap]? :=
        List.getElem?_set_ne (l := c.ring) (i := c.tail)
          (j := (c.head + i) % c.ringCap) (a := some pid)
          (fun h => hjne h.symm)
      rw [hset]
    have hcongr := cFilterMap_congr (f := cSlot
        { c with ring := c.ring.set c.tail (some pid),
                 tail := if c.tail + 1 = c.ringCap then 0 else c.tail + 1,
                 size := c.size + 1 }) (g := cSlot c)
      (l := List.range c.size) hsloteq
    rw [hcongr]
    have hslotLast : cSlot
        { c with ring := c.ring.set c.tail (some pid),
                 tail := if c.tail + 1 = c.ringCap then 0 else c.tail + 1,
                 size := c.size + 1 } c.size = some pid := by
      unfold cSlot
      have hidx : (c.head + c.size) % c.ringCap = c.tail := htailRel.symm
      change (match (c.ring.set c.tail (some pid))[(c.head + c.size) % c.ringCap]? with
        | some (some p) => (some p : Option PayloadId)
        | _ => (none : Option PayloadId)) = some pid
      rw [hidx]
      rw [List.getElem?_set_self (l := c.ring) (i := c.tail) (a := some pid)
        (by rw [hinv.ring_len]; exact htailLt)]
    rw [hslotLast]
    simp
  · rw [if_neg hlt]
    have hp := cNextRingCap_props (c := c) hfull
    have hcapN : cNextRingCap c ≠ 0 := by omega
    have hbufLen : (cBufferPayloads c ++ [pid]).length = c.size + 1 := by
      rw [List.length_append, cBufferPayloads_length hinv]
      simp
    rw [cBufferPayloads_eq_filterMap_slot]
    simp only [if_neg hcapN]
    have hcongr : ∀ i ∈ List.range (c.size + 1), cSlot
        { c with ring := (List.range (cNextRingCap c)).map
                     (fun j => (cBufferPayloads c ++ [pid])[j]?),
                 ringCap := cNextRingCap c, head := 0,
                 tail := (c.size + 1) % cNextRingCap c, size := c.size + 1 } i =
          (cBufferPayloads c ++ [pid])[i]? := by
      intro i hi
      have hiNeeded : i < c.size + 1 := by simpa using (List.mem_range.mp hi)
      have hiNew : i < cNextRingCap c := by omega
      unfold cSlot
      change (match ((List.range (cNextRingCap c)).map
          (fun j => (cBufferPayloads c ++ [pid])[j]?))[(0 + i) % cNextRingCap c]? with
        | some (some p) => (some p : Option PayloadId)
        | _ => (none : Option PayloadId)) = (cBufferPayloads c ++ [pid])[i]?
      have hidx : (0 + i) % cNextRingCap c = i := by simp [Nat.mod_eq_of_lt hiNew]
      rw [hidx]
      rw [cRangeMapGet? (fun j => (cBufferPayloads c ++ [pid])[j]?) (cNextRingCap c) i]
      rw [if_pos hiNew]
      cases hget : (cBufferPayloads c ++ [pid])[i]? with
      | none => rfl
      | some p => rfl
    rw [cFilterMap_congr (f := cSlot
        { c with ring := (List.range (cNextRingCap c)).map
                     (fun j => (cBufferPayloads c ++ [pid])[j]?),
                 ringCap := cNextRingCap c, head := 0,
                 tail := (c.size + 1) % cNextRingCap c, size := c.size + 1 })
      (g := fun i => (cBufferPayloads c ++ [pid])[i]?)
      (l := List.range (c.size + 1)) hcongr]
    rw [← hbufLen, cRangeFilterMap_getElem?]

private theorem cRingPop_fields (c : CChanState) :
    let d := cRingPop c
    d.capacity = c.capacity ∧ d.capLow = c.capLow ∧ d.capUnbounded = c.capUnbounded ∧
    d.closed = c.closed ∧ d.destroyed = c.destroyed ∧ d.ghost = c.ghost ∧
    d.senders = c.senders ∧ d.receivers = c.receivers ∧ d.nodes = c.nodes ∧
    d.wakeChain = c.wakeChain ∧ d.wakeKind = c.wakeKind ∧ d.ringCap = c.ringCap ∧
    d.tail = c.tail ∧ d.size = c.size - 1 := by
  unfold cRingPop
  dsimp only
  refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem cRingPop_head_lt {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) :
    0 < c.ringCap ∧ c.head < c.ringCap ∧ c.tail < c.ringCap := by
  have hcapPos : 0 < c.ringCap := by
    have := hinv.ring_bound; omega
  have hb := hinv.head_tail_bounds.2 hcapPos
  exact ⟨hcapPos, hb.1, hb.2⟩

private theorem cRingPop_head_slot {c : CChanState} (pid : PayloadId)
    (hhead : (c.ring[c.head]?).join = some pid) :
    c.ring[c.head]? = some (some pid) := by
  cases hget : c.ring[c.head]? with
  | none => simp [hget] at hhead
  | some x =>
      cases x with
      | none => simp [hget] at hhead
      | some q =>
          have hq : q = pid := by simpa [hget] using hhead
          rw [hq]

private theorem cRingPop_canonical {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) :
    let d := cRingPop c
    (d.ringCap = 0 → d.size = 0) ∧
      ∀ i < d.ringCap,
        ((d.ring[(d.head + i) % d.ringCap]?).join).isSome = decide (i < d.size) := by
  unfold cRingPop
  dsimp only
  rcases cRingPop_head_lt hinv hpos with ⟨hcapPos, hheadLt, htailLt⟩
  have hsle : c.size ≤ c.ringCap := hinv.ring_bound
  have hcap : c.ringCap ≠ 0 := by omega
  have hnext : (if c.head + 1 = c.ringCap then 0 else c.head + 1) =
      (c.head + 1) % c.ringCap := cNextIndex_eq_mod hheadLt
  constructor
  · intro h0; omega
  · intro i hi
    rw [hnext]
    have hidx : ((c.head + 1) % c.ringCap + i) % c.ringCap =
        (c.head + (i + 1)) % c.ringCap := by
      rw [cModIndexStep]
      congr 1
      omega
    rw [hidx]
    by_cases hlast : i = c.ringCap - 1
    · subst hlast
      have hidx2 : (c.head + (c.ringCap - 1 + 1)) % c.ringCap = c.head := by
        have heq : c.ringCap - 1 + 1 = c.ringCap := by omega
        rw [heq, Nat.add_mod, Nat.mod_self, Nat.add_zero, Nat.mod_mod,
          Nat.mod_eq_of_lt hheadLt]
      rw [hidx2]
      have hset : (c.ring.set c.head none)[c.head]? = some none :=
        List.getElem?_set_self (l := c.ring) (i := c.head) (a := none)
          (by rw [hinv.ring_len]; exact hheadLt)
      rw [hset]
      have hfalse : ¬ (c.ringCap - 1 < c.size - 1) := by omega
      simp [hfalse]
    · have hilt : i < c.ringCap - 1 := by omega
      have hinext : i + 1 < c.ringCap := by omega
      have hne : (c.head + (i + 1)) % c.ringCap ≠ c.head := by
        intro heq
        have hzero : (c.head + 0) % c.ringCap = c.head := by
          simp [Nat.mod_eq_of_lt hheadLt]
        have heq' : (c.head + (i + 1)) % c.ringCap = (c.head + 0) % c.ringCap := by
          rw [hzero]; exact heq
        have := cModIndexInjective hinext hcapPos heq'
        omega
      have hset : (c.ring.set c.head none)[(c.head + (i + 1)) % c.ringCap]? =
          c.ring[(c.head + (i + 1)) % c.ringCap]? :=
        List.getElem?_set_ne (l := c.ring) (i := c.head)
          (j := (c.head + (i + 1)) % c.ringCap) (a := none)
          (fun h => hne h.symm)
      rw [hset]
      have hcan := hinv.ring_canonical.2 (i + 1) hinext
      rw [hcan]
      by_cases hlti : i < c.size - 1
      · have h2 : i + 1 < c.size := by omega
        have h1 : decide (i < c.size - 1) = true := by simp [hlti]
        have h2d : decide (i + 1 < c.size) = true := by simp [h2]
        simp [h1, h2d]
      · have h2 : ¬ (i + 1 < c.size) := by omega
        have h1 : decide (i < c.size - 1) = false := by simp [hlti]
        have h2d : decide (i + 1 < c.size) = false := by simp [h2]
        simp [h1, h2d]

private theorem cRingPop_len_occupied {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) (pid : PayloadId)
    (hhead : (c.ring[c.head]?).join = some pid) :
    let d := cRingPop c
    d.ring.length = d.ringCap ∧ d.size ≤ d.ringCap ∧
      (d.capUnbounded = false → d.size ≤ d.capLow) ∧
      d.size = cRingOccupied d.ring ∧
      cRingOccupied d.ring + 1 = cRingOccupied c.ring := by
  unfold cRingPop
  dsimp only
  have hslot := cRingPop_head_slot pid hhead
  have hcnt := cCountP_isSome_set_some_to_none c.ring (i := c.head) (p := pid) hslot
  have hcnt' : cRingOccupied (c.ring.set c.head none) + 1 = cRingOccupied c.ring := by
    simpa [cRingOccupied] using hcnt
  have hro := hinv.ring_occupied
  rcases cRingPop_head_lt hinv hpos with ⟨hcapPos, hheadLt, htailLt⟩
  refine ⟨?_, ?_, ?_, ?_, hcnt'⟩
  · rw [List.length_set, hinv.ring_len]
  · have := hinv.ring_bound; omega
  · intro hb; have := hinv.cap_bound hb; omega
  · omega

private theorem cRingPop_tail_shape {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) :
    let d := cRingPop c
    (d.ringCap = 0 → d.size = 0) ∧
      (d.ringCap = 0 → d.head = 0 ∧ d.tail = 0) ∧
      (0 < d.ringCap → d.head < d.ringCap ∧ d.tail < d.ringCap) ∧
      (d.ringCap = 0 ∨ d.tail = (d.head + d.size) % d.ringCap) := by
  unfold cRingPop
  dsimp only
  rcases cRingPop_head_lt hinv hpos with ⟨hcapPos, hheadLt, htailLt⟩
  have hrel : c.tail = (c.head + c.size) % c.ringCap := by
    rcases hinv.tail_relation with h0 | h
    · omega
    · exact h
  have hnext : (if c.head + 1 = c.ringCap then 0 else c.head + 1) =
      (c.head + 1) % c.ringCap := cNextIndex_eq_mod hheadLt
  refine ⟨by omega, by omega, ?_, ?_⟩
  · intro _
    constructor
    · rw [hnext]
      exact Nat.mod_lt _ hcapPos
    · exact htailLt
  · right
    rw [hnext, hrel]
    have hstep : (((c.head + 1) % c.ringCap + (c.size - 1)) % c.ringCap) =
        (c.head + 1 + (c.size - 1)) % c.ringCap :=
      Nat.mod_add_mod (c.head + 1) c.ringCap (c.size - 1)
    rw [hstep]
    congr 1
    omega

private theorem cRingPop_buffer {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) (pid : PayloadId)
    (hhead : (c.ring[c.head]?).join = some pid) :
    let d := cRingPop c
    cBufferPayloads c = pid :: cBufferPayloads d := by
  unfold cRingPop
  dsimp only
  let d : CChanState :=
    { c with ring := c.ring.set c.head none,
             head := if c.head + 1 = c.ringCap then 0 else c.head + 1,
             size := c.size - 1 }
  change cBufferPayloads c = pid :: cBufferPayloads d
  rcases cRingPop_head_lt hinv hpos with ⟨hcapPos, hheadLt, htailLt⟩
  have hcap : c.ringCap ≠ 0 := by omega
  have hslot0 := cRingPop_head_slot (pid := pid) hhead
  have hzero : cSlot c 0 = some pid := by
    unfold cSlot
    change (match c.ring[(c.head + 0) % c.ringCap]? with
      | some (some p) => (some p : Option PayloadId)
      | _ => (none : Option PayloadId)) = some pid
    have h0 : (c.head + 0) % c.ringCap = c.head := by simp [Nat.mod_eq_of_lt hheadLt]
    rw [h0, hslot0]
  rw [cBufferPayloads_eq_filterMap_slot, cBufferPayloads_eq_filterMap_slot]
  dsimp only [d]
  simp only [if_neg hcap]
  have hrange : List.range c.size = 0 :: List.map Nat.succ (List.range (c.size - 1)) := by
    have hsize : c.size = (c.size - 1) + 1 := by omega
    have hr := congrArg (fun n => List.range n) hsize
    rw [hr, List.range_succ_eq_map]
  rw [hrange]
  simp only [List.filterMap_cons]
  rw [hzero]
  congr 1
  have hmap : List.filterMap (fun i => cSlot c i)
      (List.map Nat.succ (List.range (c.size - 1))) =
      List.filterMap (fun i => cSlot c (Nat.succ i)) (List.range (c.size - 1)) := by
    rw [cFilterMap_map (fun i => cSlot c i) Nat.succ (List.range (c.size - 1))]
  rw [hmap]
  have hcongr : ∀ i ∈ List.range (c.size - 1), cSlot c (Nat.succ i) = cSlot d i := by
    intro i hi
    have hist : i < c.size - 1 := List.mem_range.mp hi
    have hinext : i + 1 < c.ringCap := by have := hinv.ring_bound; omega
    have hnext : (if c.head + 1 = c.ringCap then 0 else c.head + 1) =
        (c.head + 1) % c.ringCap := cNextIndex_eq_mod hheadLt
    have hidx : ((if c.head + 1 = c.ringCap then 0 else c.head + 1) + i) % c.ringCap =
        (c.head + (i + 1)) % c.ringCap := by
      rw [hnext, cModIndexStep]
      congr 1
      omega
    have hne : (c.head + (i + 1)) % c.ringCap ≠ c.head := by
      intro heq
      have hzero' : (c.head + 0) % c.ringCap = c.head := by
        simp [Nat.mod_eq_of_lt hheadLt]
      have heq' : (c.head + (i + 1)) % c.ringCap = (c.head + 0) % c.ringCap := by
        rw [hzero']; exact heq
      have := cModIndexInjective hinext hcapPos heq'
      omega
    unfold cSlot
    dsimp only [d]
    change (match c.ring[(c.head + Nat.succ i) % c.ringCap]? with
      | some (some p) => (some p : Option PayloadId)
      | _ => (none : Option PayloadId)) =
      (match (c.ring.set c.head none)[((if c.head + 1 = c.ringCap then 0 else c.head + 1) + i) % c.ringCap]? with
      | some (some p) => (some p : Option PayloadId)
      | _ => (none : Option PayloadId))
    rw [show (c.head + Nat.succ i) % c.ringCap = (c.head + (i + 1)) % c.ringCap from rfl]
    rw [hidx]
    rw [List.getElem?_set_ne (l := c.ring) (i := c.head)
      (j := (c.head + (i + 1)) % c.ringCap) (a := none)
      (fun h => hne h.symm)]
  rw [cFilterMap_congr (f := fun i => cSlot c (Nat.succ i)) (g := cSlot d)
    (l := List.range (c.size - 1)) hcongr]

private theorem cRingOccupied_replicate_none : ∀ (n : Nat),
    cRingOccupied (List.replicate n none) = 0 := by
  intro n
  induction n with
  | zero => rfl
  | succ n ih =>
      rw [List.replicate_succ]
      simp [cRingOccupied, List.countP_cons, ih]

private theorem cReplicate_getElem?_lt {α : Type} (a : α) :
    ∀ (n i : Nat), i < n → (List.replicate n a)[i]? = some a := by
  intro n
  induction n with
  | zero =>
      intro i hi
      omega
  | succ n ih =>
      intro i hi
      cases i with
      | zero => simp [List.replicate_succ]
      | succ k =>
          have hk : k < n := by omega
          rw [List.replicate_succ]
          simp [ih k hk]

theorem cChanNew_refuses_zero : cChanNew 0 = none := by
  simp [cChanNew]

private theorem cChanNew_inv_state {capacity : Nat} (hpos : 0 < capacity) :
    CChanInv
      { capacity := capacity,
        ring := List.replicate
          (max 1 (if cMaxU64 < capacity then 8 else min capacity 8)) none,
        size := 0, head := 0, tail := 0,
        ringCap := max 1 (if cMaxU64 < capacity then 8 else min capacity 8),
        capLow := (if cMaxU64 < capacity then 0 else capacity),
        capUnbounded := decide (cMaxU64 < capacity),
        closed := false, destroyed := false,
        senders := { kind := .senders }, receivers := { kind := .receivers },
        nodes := [], wakeChain := [], wakeKind := none, ghost := {} } := by
  have hcapPos : 0 < max 1 (if cMaxU64 < capacity then 8 else min capacity 8) := by
    have := Nat.le_max_left 1 (if cMaxU64 < capacity then 8 else min capacity 8)
    omega
  constructor
  · exact hpos
  · simp
  · simp [cRingOccupied_replicate_none]
  · simp
  · intro _; simp
  · intro hb
    have hprop : cMaxU64 < capacity := of_decide_eq_true hb
    simp [hprop]
  · constructor
    · intro h0; dsimp only at h0 ⊢; constructor <;> omega
    · intro _; constructor <;> (dsimp only; omega)
  · constructor
    · intro _; rfl
    · intro i hi
      have hmod : (0 + i) % max 1 (if cMaxU64 < capacity then 8 else min capacity 8) = i := by
        simp [Nat.mod_eq_of_lt hi]
      have hget : (List.replicate
          (max 1 (if cMaxU64 < capacity then 8 else min capacity 8)) none)[i]? =
            some none := cReplicate_getElem?_lt (α := Option PayloadId) (a := none) _ i hi
      rw [hmod, hget]
      simp
  · right
    simp
  · intro h; cases h
  · intro h; cases h
  · intro h; cases h
  · simp
  · intro id hid; simp at hid
  · intro n hn; simp at hn
  · intro n hn; simp at hn
  · intro id hid; simp at hid
  · intro id hid; simp at hid
  · simp
  · intro n hn; simp at hn
  · intro n hn; simp at hn
  · intro n hn; simp at hn
  · intro n hn; simp at hn
  · intro n hn; simp at hn
  · intro h; cases h
  · intro n hn; simp at hn
  · intro nid h; simp at h
  · intro id hid; simp at hid
  · simp
  · simp
  · simp
  · intro x hx; simp at hx
  · simp
  · intro _; simp
  · intro _
    unfold cBufferPayloads
    by_cases h0 : max 1 (if cMaxU64 < capacity then 8 else min capacity 8) = 0
    · simp [h0]
    · simp [h0]
  · intro n hn
    simp [cChanProject, ChannelState.noticeEntriesDisposed] at hn

theorem cChanNew_ok {capacity : Nat} (hpos : 0 < capacity) :
  ∃ c, cChanNew capacity = some c ∧ CChanInv c ∧
    c.size = 0 ∧ c.head = 0 ∧ c.tail = 0 ∧
    c.ringCap = max 1 (if cMaxU64 < capacity then 8 else min capacity 8) ∧
    c.capLow = (if cMaxU64 < capacity then 0 else capacity) ∧
    c.capUnbounded = decide (cMaxU64 < capacity) ∧
    c.closed = false ∧ c.destroyed = false ∧
    c.senders.nodes = [] ∧ c.receivers.nodes = [] ∧
    c.nodes = [] ∧ c.wakeChain = [] ∧ c.wakeKind = none := by
  let c : CChanState :=
    { capacity := capacity,
      ring := List.replicate
        (max 1 (if cMaxU64 < capacity then 8 else min capacity 8)) none,
      size := 0, head := 0, tail := 0,
      ringCap := max 1 (if cMaxU64 < capacity then 8 else min capacity 8),
      capLow := (if cMaxU64 < capacity then 0 else capacity),
      capUnbounded := decide (cMaxU64 < capacity),
      closed := false, destroyed := false,
      senders := { kind := .senders }, receivers := { kind := .receivers },
      nodes := [], wakeChain := [], wakeKind := none, ghost := {} }
  have hc : cChanNew capacity = some c := by
    have hne : capacity ≠ 0 := by omega
    simp [cChanNew, hne, c]
  refine ⟨c, hc, ?_, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  exact cChanNew_inv_state hpos

theorem cChanInitial1_eq_new : cChanNew 1 = some cChanInitial1 := by
  decide

theorem cChanInitial1_inv : CChanInv cChanInitial1 := by
  rcases cChanNew_ok (capacity := 1) (by decide) with
    ⟨c, hc, hinv, _⟩
  rw [cChanInitial1_eq_new] at hc
  injection hc with heq
  rw [heq]
  exact hinv

theorem cChanInitial1_capacityOne : cChanCapacityOne cChanInitial1 := by
  unfold cChanCapacityOne
  decide

theorem cChan_initial_project : cChanProject cChanInitial1 = channelInitial := by
  decide

private theorem cRing_head_join_some {c : CChanState} (hinv : CChanInv c)
    (hpos : 0 < c.size) :
    ∃ p, (c.ring[c.head]?).join = some p := by
  rcases cRingPop_head_lt hinv hpos with ⟨hcapPos, hheadLt, htailLt⟩
  have hcan := hinv.ring_canonical.2 0 hcapPos
  have hidx0 : (c.head + 0) % c.ringCap = c.head := by
    simp [Nat.mod_eq_of_lt hheadLt]
  rw [hidx0] at hcan
  have hdec : decide (0 < c.size) = true := by simp [hpos]
  rw [hdec] at hcan
  cases hjoin : (c.ring[c.head]?).join with
  | none =>
      have hfalse : ((none : Option PayloadId).isSome) = true := by
        simpa [hjoin] using hcan
      cases hfalse
  | some p => exact ⟨p, rfl⟩

private theorem cRingPop_size (c : CChanState) : (cRingPop c).size = c.size - 1 := rfl
private theorem cRingPop_ringCap (c : CChanState) : (cRingPop c).ringCap = c.ringCap := rfl

private theorem cTryRecvPopState_ring (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    (cTryRecvPopState c p wid).ring = (cRingPop c).ring ∧
    (cTryRecvPopState c p wid).ringCap = (cRingPop c).ringCap ∧
    (cTryRecvPopState c p wid).head = (cRingPop c).head ∧
    (cTryRecvPopState c p wid).size = (cRingPop c).size := by
  unfold cTryRecvPopState cRingPop
  dsimp only
  refine ⟨rfl, rfl, rfl, rfl⟩

private theorem cTryRecvPopState_buffer (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    cBufferPayloads (cTryRecvPopState c p wid) = cBufferPayloads (cRingPop c) := by
  rcases cTryRecvPopState_ring c p wid with ⟨hr, hcap, hhead, hsize⟩
  unfold cBufferPayloads
  rw [hcap, hhead, hsize, hr]

private theorem cTryRecvPopState_delivered (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    (cTryRecvPopState c p wid).ghost.deliveredPayloads =
      c.ghost.deliveredPayloads ++ [(p, wid)] := by
  unfold cTryRecvPopState
  dsimp only
  rw [cGhostSettled_delivered]

private theorem cTryRecvPopState_pending (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    (cTryRecvPopState c p wid).ghost.pendingCredits = c.ghost.pendingCredits.tail := by
  unfold cTryRecvPopState
  dsimp only
  rw [cGhostSettled_pending]

private theorem cTryRecvPopState_consumed (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    (cTryRecvPopState c p wid).ghost.consumedCredits =
      c.ghost.consumedCredits ++ c.ghost.pendingCredits.take 1 := by
  unfold cTryRecvPopState
  dsimp only
  rw [cGhostSettled_consumed]

theorem cChanTrySend_ownership {c : CChanState} (hinv : CChanInv c)
    (pid : PayloadId) (credit : CreditId) (noticeId : NoticeId) :
  let r := cChanTrySend c pid credit noticeId
  ((r.outcome ≠ .sent → r.state = c ∧ r.wakes = []) ∧
   (r.outcome = .sent →
     r.state.bufferPayloads = c.bufferPayloads ++ [pid] ∧
     r.state.size = c.size + 1 ∧
     cRingOccupied r.state.ring = cRingOccupied c.ring + 1 ∧
     r.state.ghost.committedPayloads = c.ghost.committedPayloads ++ [pid] ∧
     r.state.ghost.pendingCredits = c.ghost.pendingCredits ++ [credit] ∧
     r.wakes = cChainDescs r.state)) := by
  dsimp only
  unfold cChanTrySend
  by_cases hclosed : c.closed = true
  · simp [hclosed]
  · have hclosedF : c.closed = false := by cases h : c.closed <;> simp_all
    rw [if_neg hclosed]
    by_cases hfull : cFull c
    · simp [hfull]
    · rw [if_neg hfull]
      rcases cRingPush_fields c pid with
        ⟨_, _, _, _, _, hghost, _, _, _, _, _, _⟩
      have hbuf : cBufferPayloads (cRingPush c pid) = cBufferPayloads c ++ [pid] :=
        cRingPush_buffer hinv hfull pid
      have hsize : (cRingPush c pid).size = c.size + 1 :=
        (cRingPush_len_bound hinv hfull pid).2.1
      have hocc : cRingOccupied (cRingPush c pid).ring = cRingOccupied c.ring + 1 :=
        (cRingPush_occupied hinv hfull pid).2
      by_cases hrecv : c.receivers.nodes = []
      · rw [if_pos hrecv]
        dsimp only
        constructor
        · intro h; exact absurd rfl h
        · intro _
          refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
          · change cBufferPayloads (cRingPush c pid) = cBufferPayloads c ++ [pid]
            exact hbuf
          · change (cRingPush c pid).size = c.size + 1
            exact hsize
          · change cRingOccupied (cRingPush c pid).ring = cRingOccupied c.ring + 1
            exact hocc
          · rw [hghost]
          · rw [hghost]
          · rfl
      · rw [if_neg hrecv]
        dsimp only
        constructor
        · intro h; exact absurd rfl h
        · intro _
          refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
          · change cBufferPayloads (cRingPush c pid) = cBufferPayloads c ++ [pid]
            exact hbuf
          · change (cRingPush c pid).size = c.size + 1
            exact hsize
          · change cRingOccupied (cRingPush c pid).ring = cRingOccupied c.ring + 1
            exact hocc
          · rw [hghost]
          · rw [hghost]
          · rfl

theorem cChanTryRecv_ownership {c : CChanState} (hinv : CChanInv c) (wid : WaiterId) :
  let r := cChanTryRecv c wid
  (r.outcome = .empty → c.size = 0 ∧ r.state = c ∧ r.wakes = []) ∧
  (r.outcome = .closed → c.size = 0 ∧ c.closed = true ∧ r.state = c ∧ r.wakes = []) ∧
  (∀ p, r.outcome = .value p →
    ∃ rest, c.bufferPayloads = p :: rest ∧ r.state.bufferPayloads = rest ∧
      r.state.size + 1 = c.size ∧
      r.state.ghost.deliveredPayloads = c.ghost.deliveredPayloads ++ [(p, wid)] ∧
      r.state.ghost.pendingCredits = c.ghost.pendingCredits.tail ∧
      r.state.ghost.consumedCredits =
        c.ghost.consumedCredits ++ c.ghost.pendingCredits.take 1 ∧
      r.wakes = cChainDescs r.state) := by
  dsimp only
  unfold cChanTryRecv
  by_cases hsize0 : c.size = 0
  · simp only [hsize0, if_true]
    by_cases hclosed : c.closed = true
    · simp [hclosed]
    · have hclosedF : c.closed = false := by cases h : c.closed <;> simp_all
      simp [hclosedF]
  · have hpos : 0 < c.size := by omega
    obtain ⟨p, hp⟩ := cRing_head_join_some hinv hpos
    have hpopbuf := cRingPop_buffer hinv hpos p hp
    have hpoplen := cRingPop_len_occupied hinv hpos p hp
    have hpopSize : (cRingPop c).size = c.size - 1 := cRingPop_size c
    rw [if_neg hsize0]
    simp only [hp]
    constructor
    · intro h; cases h
    · constructor
      · intro h; cases h
      · intro p' hp'
        injection hp' with hpeq
        subst hpeq
        refine ⟨cBufferPayloads (cRingPop c), ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
        · simpa [CChanState.bufferPayloads] using hpopbuf
        · rw [CChanState.bufferPayloads]
          exact cTryRecvPopState_buffer c p wid
        · have hs : (cTryRecvPopState c p wid).size = c.size - 1 := by
            rw [(cTryRecvPopState_ring c p wid).2.2.2, cRingPop_size]
          rw [hs]
          omega
        · exact cTryRecvPopState_delivered c p wid
        · exact cTryRecvPopState_pending c p wid
        · exact cTryRecvPopState_consumed c p wid
        · trivial

private theorem cFind?_some_mem_id {l : List CNode} {id : NodeId} {n : CNode}
    (h : l.find? (fun m => m.id = id) = some n) : n ∈ l ∧ n.id = id := by
  induction l with
  | nil => simp at h
  | cons a t ih =>
      rw [List.find?_cons] at h
      by_cases ha : a.id = id
      · have han : a = n := by simpa [ha] using h
        subst han
        exact ⟨by simp, ha⟩
      · have ht : t.find? (fun m => m.id = id) = some n := by
          simpa [ha] using h
        rcases ih ht with ⟨hmem, hid⟩
        exact ⟨by simp [hmem], hid⟩

private theorem cNode?_mem {c : CChanState} {id : NodeId} {n : CNode}
    (h : cNode? c id = some n) : n ∈ c.nodes :=
  (cFind?_some_mem_id h).1

private theorem cNode?_id {c : CChanState} {id : NodeId} {n : CNode}
    (h : cNode? c id = some n) : n.id = id :=
  (cFind?_some_mem_id h).2

private theorem cNode?_unique {c : CChanState} {id : NodeId} {n m : CNode}
    (hn : cNode? c id = some n) (hm : cNode? c id = some m) : n = m := by
  rw [hn] at hm
  injection hm

private theorem cNodup_map_id_eq {l : List CNode}
    (hnd : (l.map CNode.id).Nodup) :
    ∀ {a b : CNode}, a ∈ l → b ∈ l → a.id = b.id → a = b := by
  induction l with
  | nil => intro a b ha; cases ha
  | cons x xs ih =>
      rw [List.map_cons, List.nodup_cons] at hnd
      intro a b ha hb hid
      by_cases hax : a = x
      · rw [hax] at hid ⊢
        rcases List.mem_cons.mp hb with hbx | hbxs
        · exact hbx.symm
        · exfalso
          exact hnd.1 (List.mem_map.mpr ⟨b, hbxs, hid.symm⟩)
      · have haxs : a ∈ xs := by
          rcases List.mem_cons.mp ha with h | h
          · exact absurd h hax
          · exact h
        by_cases hbx : b = x
        · rw [hbx] at hid ⊢
          exfalso
          exact hnd.1 (List.mem_map.mpr ⟨a, haxs, hid⟩)
        · have hbxs : b ∈ xs := by
            rcases List.mem_cons.mp hb with h | h
            · exact absurd h hbx
            · exact h
          exact ih hnd.2 haxs hbxs hid

private theorem cNode?_of_nodes_map_const {c : CChanState} {id : NodeId}
    {n n' : CNode} (hn : cNode? c id = some n) (hn'id : n'.id = id) :
    cNode? { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m) } id =
      some n' := by
  unfold cNode? at hn ⊢
  exact cNodeFind_map_update_same c.nodes (f := fun _ => n')
    (fun _ _ => hn'id) hn

private theorem cNode?_of_nodeUpdate {c : CChanState} {id : NodeId}
    {n : CNode} {f : CNode → CNode}
    (hf : ∀ m, m.id = id → (f m).id = id)
    (hn : cNode? c id = some n) :
    cNode? (cNodeUpdate c id f) id = some (f n) :=
  cNode?_update_same hf hn

theorem cChanAttach_stores_only_preparing {c c' : CChanState} {id : NodeId}
    {desc : CWaitDesc} {stored : Bool}
    (hinv : CChanInv c) (hnode : ∃ n, cNode? c id = some n)
    (h : cChanAttach c id desc = { state := c', stored := stored }) :
    (stored = true →
      (∃ n, cNode? c id = some n ∧ n.state = .preparing ∧ n.waiter = none) ∧
        cNodeWaiter c' id = some (some desc) ∧
        cNodeDrops c' id = cNodeDrops c id) ∧
    (stored = false →
      cNodeWaiter c' id = cNodeWaiter c id ∧
      cNodeDrops c' id = cNodeDrops c id + 1) := by
  rcases hnode with ⟨n, hn⟩
  unfold cChanAttach at h
  simp only [hn] at h
  by_cases hpre : n.state = .preparing ∧ n.waiter = none
  · simp [hpre] at h
    rcases h with ⟨hc, hst⟩
    rw [← hc, hst]
    constructor
    · intro _
      have hf : ∀ m : CNode, m.id = id →
          ({ m with waiter := some desc } : CNode).id = id := by
        intro m hm; simpa using hm
      have hfind : cNode? (cNodeUpdate c id (fun m => { m with waiter := some desc })) id =
          some { n with waiter := some desc } :=
        cNode?_of_nodeUpdate hf hn
      refine ⟨⟨n, hn, hpre.1, hpre.2⟩, ?_, ?_⟩
      · unfold cNodeWaiter
        rw [hfind]
        rfl
      · unfold cNodeDrops
        rw [hfind]
        simp [cNodeDrops, hn]
    · intro hbad; cases hbad
  · simp [hpre] at h
    rcases h with ⟨hc, hst⟩
    rw [← hc, hst]
    constructor
    · intro hbad; cases hbad
    · intro _
      have hf : ∀ m : CNode, m.id = id →
          ({ m with descriptorDrops := m.descriptorDrops + 1 } : CNode).id = id := by
        intro m hm; simpa using hm
      have hfind : cNode? (cNodeUpdate c id
          (fun m => { m with descriptorDrops := m.descriptorDrops + 1 })) id =
          some { n with descriptorDrops := n.descriptorDrops + 1 } :=
        cNode?_of_nodeUpdate hf hn
      constructor
      · unfold cNodeWaiter
        rw [hfind, hn]
        rfl
      · unfold cNodeDrops
        rw [hfind, hn]

private theorem cNode?_of_nodes_eq {c c' : CChanState} {id : NodeId}
    {n n' : CNode} (hn : cNode? c id = some n) (hn'id : n'.id = id)
    (hnodes : c'.nodes = c.nodes.map (fun m => if m.id = id then n' else m)) :
    cNode? c' id = some n' := by
  unfold cNode? at hn ⊢
  rw [hnodes]
  exact cNodeFind_map_update_same c.nodes (f := fun _ => n')
    (fun _ _ => hn'id) hn

private theorem cNode?_of_cancel_parked {c : CChanState} {id : NodeId}
    {n n' : CNode} (hn : cNode? c id = some n) (hn'id : n'.id = id)
    (senders' receivers' : CWaiterList) (ghost' : CChanGhost) :
    cNode? { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                    senders := senders', receivers := receivers',
                    ghost := ghost' } id = some n' := by
  unfold cNode? at hn ⊢
  exact cNodeFind_map_update_same c.nodes (f := fun _ => n')
    (fun _ _ => hn'id) hn

theorem cChanCancel_returns_or_marks {c c' : CChanState} {id : NodeId}
    {ret : Option CWaitDesc}
    (hinv : CChanInv c) (h : cChanCancel c id = { state := c', returned := ret }) :
    (cNodeState c id = some .parked →
      ∃ n, cNode? c id = some n ∧ ret = n.waiter ∧
        cNodeWaiter c' id = some none ∧
        cNodeState c' id = some .cancelled ∧
        (cNode? c' id).map CNode.linked = some false ∧
        (cNode? c' id).map CNode.ownerLockHeld = some false ∧
        (∀ n', cNode? c' id = some n' → n.shellRefs = n'.shellRefs + 1)) ∧
    (cNodeState c id = some .preparing →
      ret = none ∧ cNodeState c' id = some .cancelled ∧
        cNodeWaiter c' id = cNodeWaiter c id) ∧
    (cNodeState c id = some .taken ∨ cNodeState c id = some .done →
      ret = none ∧ c' = c) := by
  unfold cChanCancel at h
  dsimp only at h
  cases hget : cNode? c id with
  | none =>
      simp only [hget] at h
      cases h
      constructor
      · intro hp; simp [cNodeState, hget] at hp
      · constructor
        · intro hp; simp [cNodeState, hget] at hp
        · intro hp
          rcases hp with hp | hp <;> simp [cNodeState, hget] at hp
  | some n =>
      simp only [hget] at h
      have hnid : n.id = id := cNode?_id hget
      have hnmem : n ∈ c.nodes := cNode?_mem hget
      cases hstate : n.state with
      | preparing =>
          simp only [hstate] at h
          cases h
          constructor
          · intro hp
            simp [cNodeState, hget, hstate] at hp
          · constructor
            · intro _
              have hf : ∀ m : CNode, m.id = id →
                  ({ m with state := CNodeState.cancelled } : CNode).id = id := by
                intro m hm; simpa using hm
              have hfind : cNode? (cNodeUpdate c id
                  (fun m => { m with state := .cancelled })) id =
                  some { n with state := .cancelled } :=
                cNode?_of_nodeUpdate hf hget
              refine ⟨rfl, ?_, ?_⟩
              · unfold cNodeState
                rw [hfind]
                rfl
              · unfold cNodeWaiter
                rw [hfind, hget]
                rfl
            · intro hp
              rcases hp with hp | hp <;> simp [cNodeState, hget, hstate] at hp
      | parked =>
          simp only [hstate] at h
          injection h with hc hret
          have hret' : ret = n.waiter := hret.symm
          let n' : CNode :=
            { n with state := .cancelled, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
          have hn'id : n'.id = id := by simp [n', hnid]
          have hnodes : c'.nodes = c.nodes.map (fun m => if m.id = id then n' else m) := by
            rw [← hc]
          have hfind : cNode? c' id = some n' :=
            cNode?_of_nodes_eq hget hn'id hnodes
          have hshell : n.shellRefs ≥ 1 := by
            have hs := hinv.shell_refs_eq n hnmem
            omega
          constructor
          · intro _
            refine ⟨n, rfl, hret', ?_, ?_, ?_, ?_, ?_⟩
            · unfold cNodeWaiter
              rw [hfind]
              rfl
            · unfold cNodeState
              rw [hfind]
              rfl
            · rw [hfind]
              rfl
            · rw [hfind]
              rfl
            · intro n''
              intro hn''
              rw [hfind] at hn''
              injection hn'' with hEq
              subst hEq
              simp [n']
              omega
          · constructor
            · intro hp
              simp [cNodeState, hget, hstate] at hp
            · intro hp
              rcases hp with hp | hp <;> simp [cNodeState, hget, hstate] at hp
      | taken =>
          simp only [hstate] at h
          cases h
          constructor
          · intro hp
            simp [cNodeState, hget, hstate] at hp
          · constructor
            · intro hp
              simp [cNodeState, hget, hstate] at hp
            · intro _
              exact ⟨rfl, rfl⟩
      | done =>
          simp only [hstate] at h
          cases h
          constructor
          · intro hp
            simp [cNodeState, hget, hstate] at hp
          · constructor
            · intro hp
              simp [cNodeState, hget, hstate] at hp
            · intro _
              exact ⟨rfl, rfl⟩
      | cancelled =>
          simp only [hstate] at h
          cases h
          constructor
          · intro hp
            simp [cNodeState, hget, hstate] at hp
          · constructor
            · intro hp
              simp [cNodeState, hget, hstate] at hp
            · intro hp
              rcases hp with hp | hp <;> simp [cNodeState, hget, hstate] at hp

private def cHeldLoad (n : CNode) : Nat :=
  (if n.waiter.isSome then 1 else 0) + (if n.detachedWaiter.isSome then 1 else 0)

private theorem cHeldDescriptors_eq_sum (c : CChanState) :
    cHeldDescriptors c = (c.nodes.map cHeldLoad).sum := rfl

private theorem cSum_map_congr {α : Type} (f g : α → Nat) :
    ∀ (l : List α), (∀ x ∈ l, f x = g x) → (l.map f).sum = (l.map g).sum := by
  intro l
  induction l with
  | nil => intro _; rfl
  | cons a t ih =>
      intro h
      simp only [List.map_cons, List.sum_cons]
      rw [h a (by simp), ih (fun x hx => h x (by simp [hx]))]

private theorem cHeldLoad_detach_of_none {n : CNode}
    (hnone : n.detachedWaiter.isSome = false) :
    cHeldLoad { n with waiter := none, detachedWaiter := n.waiter } = cHeldLoad n := by
  unfold cHeldLoad
  cases h : n.waiter.isSome <;> simp [h, hnone]

private theorem cParkSendState_nodes {c : CChanState} {id : NodeId} :
    (cParkSendState c id).nodes =
      c.nodes.map (fun m => if m.id = id then
        { m with state := .parked, linked := true, ownerLockHeld := true,
                 shellRefs := m.shellRefs + 1 } else m) := rfl

private theorem cParkRecvState_nodes {c : CChanState} {id : NodeId} (n : CNode) :
    (cParkRecvState c id n).nodes =
      c.nodes.map (fun m => if m.id = id then
        { m with state := .parked, linked := true, ownerLockHeld := true,
                 shellRefs := m.shellRefs + 1 } else m) := rfl

private theorem cParkRecvState_receivers (c : CChanState) (id : NodeId) (n : CNode) :
    (cParkRecvState c id n).receivers = c.receivers.push id := rfl

private theorem cParkSendState_receivers (c : CChanState) (id : NodeId) :
    (cParkSendState c id).receivers = c.receivers := rfl

private theorem cMap_congr_mem {α β : Type} (f g : α → β) :
    ∀ (l : List α), (∀ x ∈ l, f x = g x) → l.map f = l.map g := by
  intro l
  induction l with
  | nil => intro _; rfl
  | cons a t ih =>
      intro h
      simp only [List.map_cons]
      rw [h a (by simp), ih (fun x hx => h x (by simp [hx]))]

private theorem cParkRecvState_ring (c : CChanState) (id : NodeId) (n : CNode) :
    (cParkRecvState c id n).ring = c.ring ∧
    (cParkRecvState c id n).ringCap = c.ringCap ∧
    (cParkRecvState c id n).head = c.head ∧
    (cParkRecvState c id n).size = c.size := by
  refine ⟨?_, ?_, ?_, ?_⟩ <;> rfl

private theorem cParkSendState_ring (c : CChanState) (id : NodeId) :
    (cParkSendState c id).ring = c.ring ∧
    (cParkSendState c id).ringCap = c.ringCap ∧
    (cParkSendState c id).head = c.head ∧
    (cParkSendState c id).size = c.size := by
  refine ⟨?_, ?_, ?_, ?_⟩ <;> rfl

theorem cChanPark_shell_reference {c : CChanState} (hinv : CChanInv c)
    (id : NodeId) :
  let r := cChanParkRecv c id
  r.outcome = .parked →
    (∃ n', cNode? r.state id = some n' ∧ n'.linked = true ∧
      n'.ownerLockHeld = true ∧ n'.state = .parked ∧
      (∃ n, cNode? c id = some n ∧ n'.shellRefs = n.shellRefs + 1) ∧
      id ∈ r.state.receivers.nodes) := by
  dsimp only
  unfold cChanParkRecv
  by_cases hd : c.destroyed = true
  · simp [hd]
  · rw [if_neg hd]
    cases hget : cNode? c id with
    | none => simp [hget]
    | some n =>
        simp only [hget]
        by_cases hn : n.state ≠ .preparing
        · simp [hn]
        · rw [if_neg hn]
          by_cases hcl : c.closed = true
          · simp [hcl]
          · rw [if_neg hcl]
            dsimp only
            intro _
            let n' : CNode :=
              { n with state := .parked, linked := true, ownerLockHeld := true,
                       shellRefs := n.shellRefs + 1 }
            have hn'id : n'.id = id := by simp [n', cNode?_id hget]
            have hnodes : (cParkRecvState c id n).nodes =
                c.nodes.map (fun m => if m.id = id then n' else m) := by
              rw [cParkRecvState_nodes]
              apply cMap_congr_mem
              intro m hm
              by_cases h : m.id = id
              · have hmn : m = n :=
                  cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget)
                    (by rw [h, cNode?_id hget])
                subst hmn
                simp [h, n']
              · simp [h]
            have hfind : cNode? (cParkRecvState c id n) id = some n' :=
              cNode?_of_nodes_eq hget hn'id hnodes
            refine ⟨n', hfind, rfl, rfl, rfl, ⟨n, rfl, rfl⟩, ?_⟩
            unfold cParkRecvState
            exact cWaitPush_mem_self c.receivers id

theorem cChanDestroy_idempotent_drains_once {c : CChanState} (hinv : CChanInv c) :
  let d := cChanDestroy c
  d.destroyed = true ∧ d.closed = true ∧ d.size = 0 ∧ d.ring = [] ∧
    d.ringCap = 0 ∧ d.head = 0 ∧ d.tail = 0 ∧
    d.senders.nodes = [] ∧ d.receivers.nodes = [] ∧
    d.wakeChain = [] ∧ d.wakeKind = none ∧
    (∀ n ∈ c.nodes, (n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes) →
      ∃ n' ∈ d.nodes, n'.id = n.id ∧ n'.linked = false ∧ n'.state = .done ∧
        n'.waiter = none ∧ n'.detachedWaiter = none ∧ n'.shellRefs = 1 ∧
        n'.ownerLockHeld = false) ∧
    (∀ n ∈ c.nodes, n.id ∉ c.senders.nodes → n.id ∉ c.receivers.nodes →
      ∃ n' ∈ d.nodes, n'.id = n.id ∧ n' = n) ∧
    cChanDestroy d = d ∧ (c.destroyed = true → d = c) := by
  dsimp only
  unfold cChanDestroy
  by_cases hd : c.destroyed = true
  · rw [if_pos hd]
    rcases hinv.destroyed_shape hd with
      ⟨hring, hsize, hcap, hhead, htail, hsenders, hrecv, hchain, hwake⟩
    refine ⟨hd, hinv.destroyed_closed hd, hsize, hring, hcap, hhead, htail,
      hsenders, hrecv, hchain, hwake, ?_, ?_, ?_, ?_⟩
    · intro n _ hlist
      rcases hlist with hl | hr <;> simp_all
    · intro n hn _ _
      exact ⟨n, hn, rfl, rfl⟩
    · simp [hd]
    · intro _
      rfl
  · have hdF : c.destroyed = false := by cases h : c.destroyed <;> simp_all
    rw [if_neg hd]
    dsimp only
    refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_, ?_, rfl, rfl, ?_, ?_, ?_, ?_⟩
    · exact cWaitEmpty_nodes c.senders
    · exact cWaitEmpty_nodes c.receivers
    · intro n hn hlist
      let n' : CNode :=
        { n with linked := false, state := .done, waiter := none,
                 detachedWaiter := none, shellRefs := 1, ownerLockHeld := false,
                 descriptorDrops := n.descriptorDrops +
                   (if n.waiter.isSome then 1 else 0) +
                   (if n.detachedWaiter.isSome then 1 else 0) }
      refine ⟨n', List.mem_map.mpr ⟨n, hn, ?_⟩, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
      simp [hlist, n']
    · intro n hn hns hnr
      refine ⟨n, List.mem_map.mpr ⟨n, hn, ?_⟩, rfl, rfl⟩
      simp [hns, hnr]
    · simp
    · intro h; exact absurd h hd

private theorem cFindNode?_map_update_other {l : List CNode} {id id' : NodeId}
    {n' : CNode} (hn'id : n'.id = id) (hne : id' ≠ id) :
    ∀ {n : CNode}, l.find? (fun m => decide (m.id = id')) = some n →
      (l.map (fun m => if m.id = id then n' else m)).find?
        (fun m => decide (m.id = id')) = some n := by
  induction l with
  | nil => intro n h; simp at h
  | cons a t ih =>
      intro n h
      simp only [List.find?_cons] at h
      simp only [List.map_cons, List.find?_cons]
      by_cases ha' : a.id = id'
      · have ha : ¬ a.id = id := by
          intro hh
          exact hne (ha'.symm.trans hh)
        have hsome : a = n := by simpa [List.find?_cons, ha'] using h
        subst hsome
        simp [List.find?_cons, ha, ha', hne]
      · have hta : t.find? (fun m => decide (m.id = id')) = some n := by
          simpa [List.find?_cons, ha'] using h
        by_cases ha : a.id = id
        · have hna' : ¬ n'.id = id' := by
            intro hh; exact hne (by rw [<- hh, hn'id])
          simp [List.find?_cons, ha, ha', hna', hne, ih hta]
        · simp [List.find?_cons, ha, ha', hne, ih hta]

private theorem cNode?_of_nodes_eq_other {c c' : CChanState} {id id' : NodeId}
    {n n' : CNode} (hn : cNode? c id' = some n) (hn'id : n'.id = id)
    (hne : id' ≠ id)
    (hnodes : c'.nodes = c.nodes.map (fun m => if m.id = id then n' else m)) :
    cNode? c' id' = some n := by
  unfold cNode? at hn ⊢
  rw [hnodes]
  exact cFindNode?_map_update_other hn'id hne hn

private theorem cFind?_none_iff {l : List CNode} {id : NodeId} :
    (l.find? (fun m => m.id = id) = none) ↔ ∀ m ∈ l, m.id ≠ id := by
  induction l with
  | nil => simp
  | cons a t ih =>
      simp only [List.find?_cons]
      by_cases ha : a.id = id
      · simp [ha]
      · simp [ha, ih]

private theorem cNode?_of_nodes_eq_other_eq {c c' : CChanState} {id id' : NodeId}
    {n' : CNode} (hn'id : n'.id = id) (hne : id' ≠ id)
    (hnodes : c'.nodes = c.nodes.map (fun m => if m.id = id then n' else m)) :
    cNode? c' id' = cNode? c id' := by
  cases h : cNode? c id' with
  | some m =>
      exact cNode?_of_nodes_eq_other h hn'id hne hnodes
  | none =>
      have hnone : ∀ m ∈ c.nodes, m.id ≠ id' := by
        unfold cNode? at h
        exact cFind?_none_iff.mp h
      cases h' : cNode? c' id' with
      | none => rfl
      | some m' =>
          exfalso
          have hm'mem : m' ∈ c'.nodes := cNode?_mem h'
          have hm'id : m'.id = id' := cNode?_id h'
          rw [hnodes] at hm'mem
          rcases List.mem_map.mp hm'mem with ⟨x, hxmem, hxeq⟩
          have hxid : x.id = id' := by
            by_cases hxi : x.id = id
            · exfalso
              rw [if_pos hxi] at hxeq
              have hcontra : id = id' := by rw [<- hn'id, <- hm'id, <- hxeq]
              exact hne hcontra.symm
            · rw [if_neg hxi] at hxeq
              rw [hxeq, hm'id]
          exact hnone x hxmem hxid

private theorem cHeldLoad_detach_inlists {c : CChanState} (hinv : CChanInv c)
    {n : CNode} (hn : n ∈ c.nodes)
    (hlist : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes) :
    cHeldLoad { n with state := .taken, linked := false, ownerLockHeld := false,
                       detachedWaiter := n.waiter, waiter := none } = cHeldLoad n := by
  have hdet : n.detachedWaiter.isSome = false := by
    by_cases hsome : n.detachedWaiter.isSome = true
    · have hchain : n.id ∈ c.wakeChain := hinv.detached_in_chain n hn hsome
      have hdisj := hinv.chain_disjoint n.id hchain
      rcases hlist with hl | hr
      · exact absurd hl hdisj.1
      · exact absurd hr hdisj.2
    · cases h : n.detachedWaiter.isSome <;> simp_all
  unfold cHeldLoad
  rw [hdet]
  cases h : n.waiter.isSome <;> simp

theorem cChanClose_preserves_buffered {c : CChanState} (hinv : CChanInv c)
    (noticeId : NoticeId) :
  let r := cChanClose c noticeId
  r.state.bufferPayloads = c.bufferPayloads ∧
  r.state.ring = c.ring ∧ r.state.size = c.size ∧
  r.state.closed = c.closed ∨
    (c.closed = false ∧ c.destroyed = false ∧ r.state.closed = true ∧
      r.state.destroyed = c.destroyed ∧
      r.state.senders.nodes = [] ∧ r.state.receivers.nodes = [] ∧
      r.state.wakeKind = some (.closeWake noticeId) ∧
      cHeldDescriptors r.state = cHeldDescriptors c) ∧
  (c.closed = true ∨ c.destroyed = true → r.state = c ∧ r.wakes = []) ∧
  r.wakes = cChainDescs r.state := by
  dsimp only
  unfold cChanClose
  by_cases hpre : (c.closed || c.destroyed) = true
  · rw [if_pos hpre]
    left
    exact ⟨rfl, rfl, rfl, rfl⟩
  · rw [if_neg hpre]
    dsimp only
    have hclF : c.closed = false := by cases h : c.closed <;> simp_all
    have hdsF : c.destroyed = false := by cases h : c.destroyed <;> simp_all
    right
    refine ⟨⟨hclF, hdsF, rfl, rfl, rfl, rfl, rfl, ?_⟩, ?_, rfl⟩
    · -- held descriptor equality for the concrete close state
      rw [cHeldDescriptors_eq_sum, cHeldDescriptors_eq_sum]
      dsimp only
      rw [List.map_map]
      apply cSum_map_congr
      intro n hn
      simp only [Function.comp_apply]
      by_cases hlist : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hlist]
        exact cHeldLoad_detach_inlists hinv hn hlist
      · rw [if_neg hlist]
    · intro h
      rcases h with hcl | hds
      · rw [hclF] at hcl
        cases hcl
      · rw [hdsF] at hds
        cases hds

private theorem cNode_not_in_lists_of_not_parked {c : CChanState} {n : CNode} {id : NodeId}
    (hinv : CChanInv c) (hn : cNode? c id = some n) (hstate : n.state ≠ .parked) :
    ¬ (id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes) := by
  intro h
  have hmem : n ∈ c.nodes := cNode?_mem hn
  have hid : n.id = id := cNode?_id hn
  rcases h with hl | hr
  · have hl' : n.id ∈ c.senders.nodes := by rwa [hid]
    exact hstate (hinv.list_nodes_sound n hmem (Or.inl hl')).1
  · have hr' : n.id ∈ c.receivers.nodes := by rwa [hid]
    exact hstate (hinv.list_nodes_sound n hmem (Or.inr hr')).1

private theorem cChanInv_nodeOnly {c c' : CChanState} {id : NodeId} {n n' : CNode}
    (hinv : CChanInv c) (hn : cNode? c id = some n)
    (hid : n'.id = id)
    (hnodes : c'.nodes = c.nodes.map (fun m => if m.id = id then n' else m))
    (hcap : c'.capacity = c.capacity)
    (hring : c'.ring = c.ring) (hsize : c'.size = c.size)
    (hhead : c'.head = c.head) (htail : c'.tail = c.tail)
    (hringCap : c'.ringCap = c.ringCap)
    (hcapLow : c'.capLow = c.capLow) (hcapUnb : c'.capUnbounded = c.capUnbounded)
    (hclosed : c'.closed = c.closed) (hdestroyed : c'.destroyed = c.destroyed)
    (hsenders : c'.senders = c.senders) (hreceivers : c'.receivers = c.receivers)
    (hwakeChain : c'.wakeChain = c.wakeChain) (hwakeKind : c'.wakeKind = c.wakeKind)
    (hghost : c'.ghost = c.ghost)
    (hlistSoundNew : (id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes) →
      n'.state = .parked ∧ n'.linked = true ∧ n'.ownerLockHeld = true ∧
        (id ∈ c.senders.nodes → id ∉ c.receivers.nodes) ∧
        (id ∈ c.receivers.nodes → id ∉ c.senders.nodes))
    (hparkedNew : n'.state = .parked →
      n'.linked = true ∧ (id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes))
    (hlinked : n'.linked = n.linked)
    (hdescExcl : ¬ (n'.waiter.isSome ∧ n'.detachedWaiter.isSome))
    (hdetached : n'.detachedWaiter = n.detachedWaiter)
    (hshell : n'.shellRefs = n.shellRefs)
    (hchainState : id ∈ c.wakeChain →
      n'.state = .taken ∧ n'.linked = false ∧ n'.ownerLockHeld = false ∧ n'.waiter = none)
    (hwaiterDone : n'.waiter.isSome = true → n'.state ≠ .done) :
    CChanInv c' := by
  have hnid : n.id = id := cNode?_id hn
  have hnmem : n ∈ c.nodes := cNode?_mem hn
  have hnfind : cNode? c' id = some n' := cNode?_of_nodes_eq hn hid hnodes
  have hother : ∀ id', id' ≠ id → cNode? c' id' = cNode? c id' :=
    fun id' hne => cNode?_of_nodes_eq_other_eq hid hne hnodes
  have hbuf : cBufferPayloads c' = cBufferPayloads c := by
    unfold cBufferPayloads
    rw [hringCap, hsize, hhead, hring]
  have hproj : cChanProject c' = cChanProject c := by
    unfold cChanProject
    simp only [hcap, hbuf, hclosed, hghost]
  have hchainDescs : cChainDescs c' = cChainDescs c := by
    unfold cChainDescs
    rw [hwakeChain]
    apply cFilterMap_congr
    intro x hx
    by_cases hxi : x = id
    · subst hxi
      rw [hnfind, hn]
      simpa [Option.bind] using hdetached
    · rw [hother x hxi]
  have hidsmap : c'.nodes.map CNode.id = c.nodes.map CNode.id := by
    rw [hnodes, List.map_map]
    apply cMap_congr_mem
    intro x hx
    simp only [Function.comp_apply]
    by_cases hxi : x.id = id
    · simp [hxi, hid]
    · simp [hxi]
  refine {
    capacity_pos := by rw [hcap]; exact hinv.capacity_pos
    ring_len := by rw [hring, hringCap]; exact hinv.ring_len
    ring_occupied := by rw [hsize, hring]; exact hinv.ring_occupied
    ring_bound := by rw [hsize, hringCap]; exact hinv.ring_bound
    cap_bound := by
      intro hb
      have hb' : c.capUnbounded = false := by rw [<- hcapUnb]; exact hb
      simpa [hsize, hcapLow] using hinv.cap_bound hb'
    cap_shape := by
      intro hb
      have hb' : c.capUnbounded = true := by rw [<- hcapUnb]; exact hb
      simpa [hcapLow] using hinv.cap_shape hb'
    head_tail_bounds := by
      constructor
      · intro h0
        have h0' : c.ringCap = 0 := by rw [<- hringCap]; exact h0
        simpa [hhead, htail] using hinv.head_tail_bounds.1 h0'
      · intro h0
        have h0' : 0 < c.ringCap := by rw [<- hringCap]; exact h0
        simpa [hhead, htail, hringCap] using hinv.head_tail_bounds.2 h0'
    ring_canonical := by
      constructor
      · intro h0
        have h0' : c.ringCap = 0 := by rw [<- hringCap]; exact h0
        simpa [hsize] using hinv.ring_canonical.1 h0'
      · intro i hi
        have hi' : i < c.ringCap := by rw [<- hringCap]; exact hi
        rw [hringCap, hhead, hsize, hring]
        exact hinv.ring_canonical.2 i hi'
    tail_relation := by
      rw [hringCap, hhead, htail, hsize]
      exact hinv.tail_relation
    destroyed_closed := by
      intro hd
      have hd' : c.destroyed = true := by rw [<- hdestroyed]; exact hd
      rw [hclosed]
      exact hinv.destroyed_closed hd'
    destroyed_shape := by
      intro hd
      have hd' : c.destroyed = true := by rw [<- hdestroyed]; exact hd
      rcases hinv.destroyed_shape hd' with
        ⟨hr, hs, hrc, hhd, htl, hsn, hrn, hwc, hwk⟩
      exact ⟨by simpa [hring] using hr, by simpa [hsize] using hs,
        by simpa [hringCap] using hrc, by simpa [hhead] using hhd,
        by simpa [htail] using htl,
        by simpa [hsenders] using hsn, by simpa [hreceivers] using hrn,
        by simpa [hwakeChain] using hwc, by simpa [hwakeKind] using hwk⟩
    closed_lists_empty := by
      intro hc
      have hc' : c.closed = true := by rw [<- hclosed]; exact hc
      have hs := hinv.closed_lists_empty hc'
      exact ⟨by simpa [hsenders] using hs.1, by simpa [hreceivers] using hs.2⟩
    node_nodup := by
      rw [hidsmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      rw [hsenders, hreceivers] at hidL
      rcases hinv.list_nodes_member idL hidL with ⟨m, hm, hmid⟩
      by_cases hidEq : idL = id
      · refine ⟨n', ?_, by rw [hid, hidEq]⟩
        rw [hnodes]
        exact List.mem_map.mpr ⟨n, hnmem, by simp [hnid]⟩
      · have hmne : m.id ≠ id := by
          intro heq
          exact hidEq (by rw [<- hmid, heq])
        refine ⟨m, ?_, hmid⟩
        rw [hnodes]
        exact List.mem_map.mpr ⟨m, hm, by simp [hmne]⟩
    list_nodes_sound := by
      intro m' hm' hlist'
      rw [hsenders, hreceivers] at hlist'
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlist' ⊢
        have hn'list : id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes := by
          simpa [hid] using hlist'
        rw [hid, hsenders, hreceivers] at ⊢
        exact hlistSoundNew hn'list
      · rw [if_neg hmi] at hlist' ⊢
        rw [hsenders, hreceivers]
        exact hinv.list_nodes_sound m hm hlist'
    parked_linked := by
      intro m' hm' hparked
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hparked ⊢
        rw [hid, hsenders, hreceivers] at ⊢
        exact hparkedNew hparked
      · rw [if_neg hmi] at hparked ⊢
        simpa [hsenders, hreceivers] using hinv.parked_linked m hm hparked
    chain_nodes_sound := by
      intro idC hidC
      rw [hwakeChain] at hidC
      rcases hinv.chain_nodes_sound idC hidC with
        ⟨m, hm, hmid, hlink, hown, hstate, hwait⟩
      refine ⟨if m.id = id then n' else m, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rw [hnodes]
        exact List.mem_map.mpr ⟨m, hm, rfl⟩
      · by_cases hmi : m.id = id
        · simp only [hmi, if_pos]
          rw [hid]
          rw [hmi] at hmid
          exact hmid
        · simp only [hmi, if_neg, not_false_eq_true]; exact hmid
      · by_cases hmi : m.id = id
        · simp only [hmi, if_pos]
          have hmem : id ∈ c.wakeChain := by
            rw [<- hmi, hmid]; exact hidC
          exact (hchainState hmem).2.1
        · simp only [hmi, if_neg, not_false_eq_true]; exact hlink
      · by_cases hmi : m.id = id
        · simp only [hmi, if_pos]
          have hmem : id ∈ c.wakeChain := by
            rw [<- hmi, hmid]; exact hidC
          exact (hchainState hmem).2.2.1
        · simp only [hmi, if_neg, not_false_eq_true]; exact hown
      · by_cases hmi : m.id = id
        · simp only [hmi, if_pos]
          have hmem : id ∈ c.wakeChain := by
            rw [<- hmi, hmid]; exact hidC
          exact (hchainState hmem).1
        · simp only [hmi, if_neg, not_false_eq_true]; exact hstate
      · by_cases hmi : m.id = id
        · simp only [hmi, if_pos]
          have hmem : id ∈ c.wakeChain := by
            rw [<- hmi, hmid]; exact hidC
          exact (hchainState hmem).2.2.2
        · simp only [hmi, if_neg, not_false_eq_true]; exact hwait
    chain_disjoint := by
      intro idC hidC
      have hc : idC ∈ c.wakeChain := by rwa [<- hwakeChain]
      have hd := hinv.chain_disjoint idC hc
      simpa [hsenders, hreceivers] using hd
    chain_nodup := by
      simpa [hwakeChain] using hinv.chain_nodup
    shell_refs_eq := by
      intro m' hm'
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · have hmid : m.id = n.id := by rw [hmi, hnid]
        have hmEqId : m = n := cNodup_map_id_eq hinv.node_nodup hm hnmem hmid
        subst m
        simp only [hmi, hnid, if_pos]
        rw [hshell, hlinked, hid, hwakeChain]
        simpa [hnid] using hinv.shell_refs_eq n hnmem
      · simp only [hmi, if_neg, not_false_eq_true]
        rw [hwakeChain]
        exact hinv.shell_refs_eq m hm
    descriptor_exclusive := by
      intro m' hm' hboth
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · have hmid : m.id = n.id := by rw [hmi, hnid]
        have hmEqId : m = n := cNodup_map_id_eq hinv.node_nodup hm hnmem hmid
        subst m
        rw [if_pos hmi] at hboth
        exact hdescExcl hboth
      · rw [if_neg hmi] at hboth
        exact hinv.descriptor_exclusive m hm hboth
    detached_in_chain := by
      intro m' hm' hdet
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · simp only [hmi, if_pos] at hdet ⊢
        rw [hdetached] at hdet
        have hc := hinv.detached_in_chain n hnmem hdet
        rw [hwakeChain, hid, <- hnid]
        exact hc
      · simp only [hmi, if_neg, not_false_eq_true] at hdet ⊢
        have hc := hinv.detached_in_chain m hm hdet
        simpa [hwakeChain] using hc
    chain_detached := by
      intro m' hm' hc
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · simp only [hmi, if_pos] at hc ⊢
        rw [hwakeChain] at hc
        rw [hid] at hc
        exact (hchainState hc).2.2.2
      · simp only [hmi, if_neg, not_false_eq_true] at hc ⊢
        rw [hwakeChain] at hc
        exact hinv.chain_detached m hm hc
    waiter_not_done := by
      intro m' hm' hw
      rw [hnodes] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · simp only [hmi, if_pos] at hw ⊢
        exact hwaiterDone hw
      · simp only [hmi, if_neg, not_false_eq_true] at hw ⊢
        exact hinv.waiter_not_done m hm hw
    close_notice_sound := by
      intro hany
      have hany' : c.ghost.notices.any (fun n => n.kind = .close) := by
        simpa [hghost] using hany
      rw [hclosed]
      exact hinv.close_notice_sound hany'
    notice_captures_sound := by
      intro n hn dw hdw
      rw [hghost] at hn ⊢
      exact hinv.notice_captures_sound n hn dw hdw
    wake_chain_matches_notice := by
      intro nid hwk
      have hwk' : c.wakeKind = some (.sendWake nid) := by
        rw [hwakeKind] at hwk; exact hwk
      rcases hinv.wake_chain_matches_notice nid hwk' with
        ⟨m, hm, hmid, hmk, hms, heq⟩
      refine ⟨m, ?_, hmid, hmk, hms, ?_⟩
      · rw [hghost]; exact hm
      · rw [hchainDescs]; exact heq
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      rw [hwakeChain] at hidC
      have hbind : (cNode? c' idC).bind CNode.detachedWaiter =
          (cNode? c idC).bind CNode.detachedWaiter := by
        by_cases hci : idC = id
        · subst hci
          rw [hnfind, hn]
          simpa [Option.bind] using hdetached
        · rw [hother idC hci]
      rw [hbind] at hd
      rw [hwakeKind]
      exact hinv.wake_chain_descriptors_sound idC hidC d hd
    committed_nodup := by simpa [hghost] using hinv.committed_nodup
    pending_nodup := by simpa [hghost] using hinv.pending_nodup
    consumed_nodup := by simpa [hghost] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      intro x hx
      rw [hghost] at hx ⊢
      exact hinv.pending_consumed_disjoint x hx
    credit_conservation := by
      rw [hghost]
      exact hinv.credit_conservation
    credit_buffer_cover := by
      intro hd
      have hd' : c.destroyed = false := by rw [<- hdestroyed]; exact hd
      rw [hghost, hsize]
      exact hinv.credit_buffer_cover hd'
    buffer_partition := by
      intro hd
      have hd' : c.destroyed = false := by rw [<- hdestroyed]; exact hd
      rw [hghost, hbuf]
      exact hinv.buffer_partition hd'
    notice_disposed := by
      rw [hproj]
      exact hinv.notice_disposed
  }

theorem cChanNodeDestroy_preserves {c c' : CChanState} {id : NodeId}
    (hinv : CChanInv c) (h : cChanNodeDestroy c id = c') :
  (∀ n, cNode? c id = some n →
    match n.state with
    | .preparing => cNodeState c' id = some .done ∧ cNodeWaiter c' id = some none ∧
        (cNode? c' id).map CNode.ownerLockHeld = some false ∧
        (cNode? c' id).map CNode.shellRefs = some n.shellRefs
    | .cancelled => cNodeState c' id = some .done ∧ cNodeWaiter c' id = some none ∧
        (cNode? c' id).map CNode.ownerLockHeld = some false ∧
        (cNode? c' id).map CNode.shellRefs = some n.shellRefs
    | .parked => cNodeState c' id = some .done ∧ cNodeWaiter c' id = some none ∧
        (cNode? c' id).map CNode.linked = some false ∧
        (cNode? c' id).map CNode.ownerLockHeld = some false ∧
        (cNode? c' id).map CNode.shellRefs = some (n.shellRefs - 1) ∧
        id ∉ c'.senders.nodes ∧ id ∉ c'.receivers.nodes
    | .taken => cNodeState c' id = some .taken ∧ cNodeWaiter c' id = some n.waiter ∧
        (cNode? c' id).map CNode.ownerLockHeld = some false
    | .done => cNodeState c' id = some .done ∧ cNodeWaiter c' id = some n.waiter ∧
        (cNode? c' id).map CNode.ownerLockHeld = some false) ∧
  CChanInv c' := by
  unfold cChanNodeDestroy at h
  cases hget : cNode? c id with
  | none =>
      simp only [hget] at h
      have hc' : c' = c := h.symm
      constructor
      · intro n hn
        simp [hget] at hn
      · rw [hc']
        exact hinv
  | some n =>
      have hnid : n.id = id := cNode?_id hget
      simp only [hget] at h
      cases hstate : n.state with
      | preparing =>
          simp only [cNodeGhostCancelTarget, hget, hstate, reduceCtorEq,
            false_and, Bool.false_eq_true, if_false] at h
          let n' : CNode :=
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
          let st : CChanState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     senders := c.senders, receivers := c.receivers, ghost := c.ghost }
          have hst : c' = st := by
            rw [<- h]
          rw [hst]
          have hn'id : n'.id = id := by simp [n', hnid]
          have hfind : cNode? st id = some n' := by
            apply cNode?_of_nodes_eq hget hn'id
            rfl
          constructor
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            subst hmn
            rw [hstate]
            refine ⟨?_, ?_, ?_, ?_⟩
            · unfold cNodeState; rw [hfind]; simp [n', hstate]
            · unfold cNodeWaiter; rw [hfind]; rfl
            · rw [hfind]; rfl
            · rw [hfind]; rfl
          · have hidNotChain : id ∉ c.wakeChain := by
              intro hc
              rcases hinv.chain_nodes_sound id hc with ⟨m, hm, hmid, _, _, hchainSt, _⟩
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget) (by rw [hmid, hnid])
              subst hmn
              rw [hstate] at hchainSt
              exact absurd hchainSt (by decide)
            exact cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id) (hnodes := rfl)
              (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
              (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
              (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl) (hwakeChain := rfl)
              (hwakeKind := rfl) (hghost := rfl)
              (hlistSoundNew := fun hl => absurd hl
                (cNode_not_in_lists_of_not_parked hinv hget (by simp [hstate])))
              (hparkedNew := fun hp => absurd hp (by simp [n']))
              (hlinked := rfl) (hdescExcl := by intro hb; simp [n'] at hb)
              (hdetached := rfl) (hshell := rfl)
              (hchainState := by intro hc; exact absurd hc hidNotChain)
              (hwaiterDone := by intro hw; simp [n'] at hw)
      | cancelled =>
          simp only [cNodeGhostCancelTarget, hget, hstate, reduceCtorEq,
            false_and, Bool.false_eq_true, if_false] at h
          let n' : CNode :=
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
          let st : CChanState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     senders := c.senders, receivers := c.receivers, ghost := c.ghost }
          have hst : c' = st := by
            rw [<- h]
          rw [hst]
          have hn'id : n'.id = id := by simp [n', hnid]
          have hfind : cNode? st id = some n' := by
            apply cNode?_of_nodes_eq hget hn'id
            rfl
          constructor
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            subst hmn
            rw [hstate]
            refine ⟨?_, ?_, ?_, ?_⟩
            · unfold cNodeState; rw [hfind]; simp [n', hstate]
            · unfold cNodeWaiter; rw [hfind]; rfl
            · rw [hfind]; rfl
            · rw [hfind]; rfl
          · have hidNotChain : id ∉ c.wakeChain := by
              intro hc
              rcases hinv.chain_nodes_sound id hc with ⟨m, hm, hmid, _, _, hchainSt, _⟩
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget) (by rw [hmid, hnid])
              subst hmn
              rw [hstate] at hchainSt
              exact absurd hchainSt (by decide)
            exact cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id) (hnodes := rfl)
              (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
              (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
              (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl) (hwakeChain := rfl)
              (hwakeKind := rfl) (hghost := rfl)
              (hlistSoundNew := fun hl => absurd hl
                (cNode_not_in_lists_of_not_parked hinv hget (by simp [hstate])))
              (hparkedNew := fun hp => absurd hp (by simp [n']))
              (hlinked := rfl) (hdescExcl := by intro hb; simp [n'] at hb)
              (hdetached := rfl) (hshell := rfl)
              (hchainState := by intro hc; exact absurd hc hidNotChain)
              (hwaiterDone := by intro hw; simp [n'] at hw)
      | taken =>
          simp only [cNodeGhostCancelTarget, hget, hstate, reduceCtorEq,
            false_and, Bool.false_eq_true, if_false] at h
          let n' : CNode := { n with ownerLockHeld := false }
          let st : CChanState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     senders := c.senders, receivers := c.receivers, ghost := c.ghost }
          have hst : c' = st := by
            rw [<- h]
            simp [st, n', hstate]
          rw [hst]
          have hn'id : n'.id = id := by simp [n', hnid]
          have hfind : cNode? st id = some n' := by
            apply cNode?_of_nodes_eq hget hn'id
            rfl
          constructor
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            subst hmn
            rw [hstate]
            refine ⟨?_, ?_, ?_⟩
            · unfold cNodeState; rw [hfind]; simp [n', hstate]
            · unfold cNodeWaiter; rw [hfind]; rfl
            · rw [hfind]; rfl
          · exact cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id) (hnodes := rfl)
              (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
              (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
              (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl) (hwakeChain := rfl)
              (hwakeKind := rfl) (hghost := rfl)
              (hlistSoundNew := fun hl => absurd hl
                (cNode_not_in_lists_of_not_parked hinv hget (by simp [hstate])))
              (hparkedNew := fun hp => absurd hp (by simp [n', hstate]))
              (hlinked := rfl)
              (hdescExcl := by
                intro hb
                exact hinv.descriptor_exclusive n (cNode?_mem hget)
                  (by simpa [n'] using hb))
              (hdetached := rfl) (hshell := rfl)
              (hchainState := by
                intro hc
                rcases hinv.chain_nodes_sound id hc with ⟨m, hm, hmid, hlink, hown, hst, hwait⟩
                have hmn : m = n :=
                  cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget) (by rw [hmid, hnid])
                subst hmn
                exact ⟨by simp [n', hstate, hst], by simp [n', hlink],
                  by simp [n'], by simp [n', hwait]⟩)
              (hwaiterDone := by intro hw; simp [n', hstate])
      | done =>
          simp only [cNodeGhostCancelTarget, hget, hstate, reduceCtorEq,
            false_and, Bool.false_eq_true, if_false] at h
          let n' : CNode := { n with ownerLockHeld := false }
          let st : CChanState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     senders := c.senders, receivers := c.receivers, ghost := c.ghost }
          have hst : c' = st := by
            rw [<- h]
            simp [st, n', hstate]
          rw [hst]
          have hn'id : n'.id = id := by simp [n', hnid]
          have hfind : cNode? st id = some n' := by
            apply cNode?_of_nodes_eq hget hn'id
            rfl
          constructor
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            subst hmn
            rw [hstate]
            refine ⟨?_, ?_, ?_⟩
            · unfold cNodeState; rw [hfind]; simp [n', hstate]
            · unfold cNodeWaiter; rw [hfind]; rfl
            · rw [hfind]; rfl
          · have hidNotChain : id ∉ c.wakeChain := by
              intro hc
              rcases hinv.chain_nodes_sound id hc with ⟨m, hm, hmid, _, _, hchainSt, _⟩
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget) (by rw [hmid, hnid])
              subst hmn
              rw [hstate] at hchainSt
              exact absurd hchainSt (by decide)
            exact cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id) (hnodes := rfl)
              (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
              (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
              (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl) (hwakeChain := rfl)
              (hwakeKind := rfl) (hghost := rfl)
              (hlistSoundNew := fun hl => absurd hl
                (cNode_not_in_lists_of_not_parked hinv hget (by simp [hstate])))
              (hparkedNew := fun hp => absurd hp (by simp [n', hstate]))
              (hlinked := rfl)
              (hdescExcl := by
                intro hb
                exact hinv.descriptor_exclusive n (cNode?_mem hget)
                  (by simpa [n'] using hb))
              (hdetached := rfl) (hshell := rfl)
              (hchainState := by intro hc; exact absurd hc hidNotChain)
              (hwaiterDone := by
                intro hw
                simpa [n'] using hinv.waiter_not_done n (cNode?_mem hget) hw)
      | parked =>
          simp only [hstate, true_and] at h
          let n' : CNode :=
            { n with state := .done, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
          let senders' :=
            if id ∈ c.senders.nodes then c.senders.unlink id else c.senders
          let receivers' :=
            if id ∈ c.receivers.nodes then c.receivers.unlink id else c.receivers
          let ghost' :=
            match cNodeGhostCancelTarget c id with
            | some wid =>
                { c.ghost with
                    waiters := c.ghost.waiters.map (fun (w : ChannelWaiter) =>
                      if w.id = wid then { w with phase := .cancelled } else w) }
            | none => c.ghost
          let st : CChanState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     senders := senders', receivers := receivers', ghost := ghost' }
          have hst : c' = st := by
            rw [<- h]
          rw [hst]
          have hn'id : n'.id = id := by simp [n', hnid]
          have hfind : cNode? st id = some n' := by
            apply cNode?_of_nodes_eq hget hn'id
            rfl
          constructor
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            subst hmn
            rw [hstate]
            refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
            · unfold cNodeState; rw [hfind]; simp [n', hstate]
            · unfold cNodeWaiter; rw [hfind]; rfl
            · rw [hfind]; rfl
            · rw [hfind]; rfl
            · rw [hfind]; rfl
            · by_cases hs : id ∈ c.senders.nodes
              · simp only [st, senders', if_pos hs]
                exact cWaitUnlink_not_mem c.senders id
              · simp only [st, senders', if_neg hs]
                exact hs
            · by_cases hr : id ∈ c.receivers.nodes
              · simp only [st, receivers', if_pos hr]
                exact cWaitUnlink_not_mem c.receivers id
              · simp only [st, receivers', if_neg hr]
                exact hr
          · have hsendSub : ∀ x, x ∈ senders'.nodes → x ∈ c.senders.nodes ∧ x ≠ id := by
              intro x hx
              by_cases hs : id ∈ c.senders.nodes
              · simp only [senders', if_pos hs] at hx
                exact cWaitUnlink_mem_iff.mp hx
              · simp only [senders', if_neg hs] at hx
                refine ⟨hx, ?_⟩
                intro h
                rw [h] at hx
                exact hs hx
            have hrecvSub : ∀ x, x ∈ receivers'.nodes → x ∈ c.receivers.nodes ∧ x ≠ id := by
              intro x hx
              by_cases hr : id ∈ c.receivers.nodes
              · simp only [receivers', if_pos hr] at hx
                exact cWaitUnlink_mem_iff.mp hx
              · simp only [receivers', if_neg hr] at hx
                refine ⟨hx, ?_⟩
                intro h
                rw [h] at hx
                exact hr hx
            have hnmem : n ∈ c.nodes := cNode?_mem hget
            have hlistmem : id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes := by
              have hp := (hinv.parked_linked n hnmem hstate).2
              simpa [hnid] using hp
            have hdetNone : n.detachedWaiter = none := by
              cases hd : n.detachedWaiter with
              | none => rfl
              | some d =>
                  exfalso
                  have hsome : n.detachedWaiter.isSome = true := by simp [hd]
                  have hch := hinv.detached_in_chain n hnmem hsome
                  have hdisj := hinv.chain_disjoint n.id hch
                  rcases hlistmem with hl | hr
                  · exact absurd (by rw [hnid]; exact hl) hdisj.1
                  · exact absurd (by rw [hnid]; exact hr) hdisj.2
            have hidNotChain : id ∉ c.wakeChain := by
              intro hc
              rcases hinv.chain_nodes_sound id hc with ⟨m, hm, hmid, _, _, hst, _⟩
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
              subst m
              rw [hstate] at hst
              exact absurd hst (by decide)
            have hghostNotices : ghost'.notices = c.ghost.notices := by
              cases ht : cNodeGhostCancelTarget c id <;> simp [ghost', ht]
            have hghostOther :
                ghost'.committedPayloads = c.ghost.committedPayloads ∧
                ghost'.deliveredPayloads = c.ghost.deliveredPayloads ∧
                ghost'.pendingCredits = c.ghost.pendingCredits ∧
                ghost'.consumedCredits = c.ghost.consumedCredits ∧
                ghost'.generationCounter = c.ghost.generationCounter ∧
                ghost'.stoppedOwners = c.ghost.stoppedOwners ∧
                ghost'.refusedOwnerWakes = c.ghost.refusedOwnerWakes ∧
                ghost'.resolutionRoute = c.ghost.resolutionRoute ∧
                ghost'.thread = c.ghost.thread ∧
                ghost'.closeSettled = c.ghost.closeSettled := by
              cases ht : cNodeGhostCancelTarget c id <;> simp [ghost', ht]
            have hghostWaitersFwd : ∀ w0 ∈ c.ghost.waiters,
                ∃ w ∈ ghost'.waiters, w.id = w0.id ∧ w.generation = w0.generation := by
              intro w0 hw0
              cases ht : cNodeGhostCancelTarget c id with
              | none =>
                  exact ⟨w0, by simp [ghost', ht, hw0], rfl, rfl⟩
              | some wid =>
                  let w' : ChannelWaiter :=
                    if w0.id = wid then { w0 with phase := .cancelled } else w0
                  refine ⟨w', ?_, ?_, ?_⟩
                  · simp only [ghost', ht]
                    exact List.mem_map.mpr ⟨w0, hw0, rfl⟩
                  · by_cases h0 : w0.id = wid <;> simp [w', h0]
                  · by_cases h0 : w0.id = wid <;> simp [w', h0]
            have hchainDescs : cChainDescs st = cChainDescs c := by
              unfold cChainDescs
              apply cFilterMap_congr
              intro x hx
              have hne : x ≠ id := by intro hxi; subst hxi; exact hidNotChain hx
              have hxfind : cNode? st x = cNode? c x :=
                cNode?_of_nodes_eq_other_eq hn'id hne (by rfl)
              rw [hxfind]
            have hbuf : cBufferPayloads st = cBufferPayloads c := by
              unfold cBufferPayloads
              rfl
            have hn'det : n'.detachedWaiter = none := by simp [n', hdetNone]
            refine {
              capacity_pos := by simpa [st] using hinv.capacity_pos
              ring_len := by simpa [st] using hinv.ring_len
              ring_occupied := by simpa [st] using hinv.ring_occupied
              ring_bound := by simpa [st] using hinv.ring_bound
              cap_bound := by simpa [st] using hinv.cap_bound
              cap_shape := by simpa [st] using hinv.cap_shape
              head_tail_bounds := by simpa [st] using hinv.head_tail_bounds
              ring_canonical := by simpa [st] using hinv.ring_canonical
              tail_relation := by simpa [st] using hinv.tail_relation
              destroyed_closed := by simpa [st] using hinv.destroyed_closed
              destroyed_shape := by
                intro hd
                have hds := hinv.destroyed_shape hd
                rcases hds with ⟨hr, hs, hrc, hhd, htl, hsn, hrn, hwc, hwk⟩
                refine ⟨by simpa [st] using hr, by simpa [st] using hs,
                  by simpa [st] using hrc, by simpa [st] using hhd, by simpa [st] using htl,
                  ?_, ?_, by simpa [st] using hwc, by simpa [st] using hwk⟩
                · by_cases hs0 : id ∈ c.senders.nodes
                  · rw [hsn] at hs0; cases hs0
                  · simp [st, senders', if_neg hs0, hsn]
                · by_cases hr0 : id ∈ c.receivers.nodes
                  · rw [hrn] at hr0; cases hr0
                  · simp [st, receivers', if_neg hr0, hrn]
              closed_lists_empty := by
                intro hc
                have hcl := hinv.closed_lists_empty hc
                refine ⟨?_, ?_⟩
                · by_cases hs0 : id ∈ c.senders.nodes
                  · rw [hcl.1] at hs0; cases hs0
                  · simp [st, senders', if_neg hs0, hcl.1]
                · by_cases hr0 : id ∈ c.receivers.nodes
                  · rw [hcl.2] at hr0; cases hr0
                  · simp [st, receivers', if_neg hr0, hcl.2]
              node_nodup := by
                have hmapids : st.nodes.map CNode.id = c.nodes.map CNode.id := by
                  simp only [st]
                  rw [List.map_map]
                  apply cMap_congr_mem
                  intro x hx
                  simp only [Function.comp_apply]
                  by_cases hxi : x.id = id
                  · simp [hxi, hn'id]
                  · simp [hxi]
                rw [hmapids]; exact hinv.node_nodup
              list_nodes_member := by
                intro idL hidL
                rcases List.mem_append.mp hidL with hsl | hrl
                · have hs := hsendSub idL hsl
                  rcases hinv.list_nodes_member idL (List.mem_append.mpr (Or.inl hs.1)) with ⟨m, hm, hmid⟩
                  have hmne : m.id ≠ id := by
                    rw [hmid]; exact hs.2
                  refine ⟨m, ?_, hmid⟩
                  simp only [st]
                  exact List.mem_map.mpr ⟨m, hm, by simp [hmne]⟩
                · have hr := hrecvSub idL hrl
                  rcases hinv.list_nodes_member idL (List.mem_append.mpr (Or.inr hr.1)) with ⟨m, hm, hmid⟩
                  have hmne : m.id ≠ id := by
                    rw [hmid]; exact hr.2
                  refine ⟨m, ?_, hmid⟩
                  simp only [st]
                  exact List.mem_map.mpr ⟨m, hm, by simp [hmne]⟩
              list_nodes_sound := by
                intro m' hm' hlist'
                simp only [st] at hm' hlist' ⊢
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                rw [← hmEq] at hlist' ⊢
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hlist' ⊢
                  simp only [hn'id, senders', receivers'] at hlist'
                  exfalso
                  rcases hlist' with hsl | hrl
                  · by_cases hs0 : id ∈ c.senders.nodes
                    · rw [if_pos hs0] at hsl
                      exact cWaitUnlink_not_mem c.senders id hsl
                    · rw [if_neg hs0] at hsl
                      exact hs0 hsl
                  · by_cases hr0 : id ∈ c.receivers.nodes
                    · rw [if_pos hr0] at hrl
                      exact cWaitUnlink_not_mem c.receivers id hrl
                    · rw [if_neg hr0] at hrl
                      exact hr0 hrl
                · rw [if_neg hmi] at hlist' ⊢
                  have hres := hinv.list_nodes_sound m hm (by
                    rcases hlist' with hsl | hrl
                    · exact Or.inl (hsendSub m.id hsl).1
                    · exact Or.inr (hrecvSub m.id hrl).1)
                  refine ⟨hres.1, hres.2.1, hres.2.2.1, ?_, ?_⟩
                  · intro hmemS hmemR
                    exact hres.2.2.2.1 (hsendSub m.id hmemS).1 (hrecvSub m.id hmemR).1
                  · intro hmemR hmemS
                    exact hres.2.2.2.2 (hrecvSub m.id hmemR).1 (hsendSub m.id hmemS).1
              parked_linked := by
                intro m' hm' hparked
                simp only [st] at hm'
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                cases hmEq
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hparked ⊢
                  exact absurd hparked (by simp [n'])
                · rw [if_neg hmi] at hparked ⊢
                  have hp := hinv.parked_linked m hm hparked
                  refine ⟨hp.1, ?_⟩
                  change m.id ∈ senders'.nodes ∨ m.id ∈ receivers'.nodes
                  rcases hp.2 with hsl | hrl
                  · left
                    by_cases hs0 : id ∈ c.senders.nodes
                    · have hdef : senders' = c.senders.unlink id := by
                        unfold senders'; rw [if_pos hs0]
                      rw [hdef]
                      exact cWaitUnlink_mem_iff.mpr ⟨hsl, hmi⟩
                    · have hdef : senders' = c.senders := by
                        unfold senders'; rw [if_neg hs0]
                      rw [hdef]
                      exact hsl
                  · right
                    by_cases hr0 : id ∈ c.receivers.nodes
                    · have hdef : receivers' = c.receivers.unlink id := by
                        unfold receivers'; rw [if_pos hr0]
                      rw [hdef]
                      exact cWaitUnlink_mem_iff.mpr ⟨hrl, hmi⟩
                    · have hdef : receivers' = c.receivers := by
                        unfold receivers'; rw [if_neg hr0]
                      rw [hdef]
                      exact hrl
              chain_nodes_sound := by
                intro idC hidC
                rcases hinv.chain_nodes_sound idC hidC with
                  ⟨m, hm, hmid, hlink, hown, hst, hwait⟩
                have hne : m.id ≠ id := by
                  intro heq
                  have hmn : m = n :=
                    cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [heq, hnid])
                  subst m
                  rw [hstate] at hst
                  exact absurd hst (by decide)
                refine ⟨m, ?_, hmid, hlink, hown, hst, hwait⟩
                simp only [st]
                exact List.mem_map.mpr ⟨m, hm, by simp [hne]⟩
              chain_disjoint := by
                intro idC hidC
                have hd := hinv.chain_disjoint idC hidC
                constructor
                · intro hmem; exact hd.1 (hsendSub idC hmem).1
                · intro hmem; exact hd.2 (hrecvSub idC hmem).1
              chain_nodup := by simpa [st] using hinv.chain_nodup
              shell_refs_eq := by
                intro m' hm'
                simp only [st] at hm'
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                cases hmEq
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at ⊢
                  have hmn : m = n :=
                    cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
                  subst m
                  have hchain0 : n.id ∉ c.wakeChain := by simpa [hnid] using hidNotChain
                  have hchain0' : id ∉ c.wakeChain := by simpa [hnid] using hchain0
                  have hshellN := hinv.shell_refs_eq n hnmem
                  have hlinkedN : n.linked = true := (hinv.parked_linked n hnmem hstate).1
                  have hshell2 : n.shellRefs = 2 := by
                    rw [hshellN, hlinkedN]
                    have hz : (if n.id ∈ c.wakeChain then (1 : Nat) else 0) = 0 := by
                      simp [hchain0]
                    simp [hz]
                  simp [st, n', hnid, hn'id, hshell2, hlinkedN, hchain0']
                · rw [if_neg hmi] at ⊢
                  simpa [st] using hinv.shell_refs_eq m hm
              descriptor_exclusive := by
                intro m' hm' hboth
                simp only [st] at hm'
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                cases hmEq
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hboth
                  simp [n'] at hboth
                · rw [if_neg hmi] at hboth
                  exact hinv.descriptor_exclusive m hm hboth
              detached_in_chain := by
                intro m' hm' hdet
                simp only [st] at hm'
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                cases hmEq
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hdet ⊢
                  have hfalse : n'.detachedWaiter.isSome = false := by simp [n', hdetNone]
                  rw [hfalse] at hdet
                  exact absurd hdet (by decide)
                · rw [if_neg hmi] at hdet ⊢
                  simpa [st] using hinv.detached_in_chain m hm hdet
              chain_detached := by
                intro m' hm' hc
                simp only [st] at hm'
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                cases hmEq
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hc ⊢
                · rw [if_neg hmi] at hc ⊢
                  exact hinv.chain_detached m hm hc
              waiter_not_done := by
                intro m' hm' hw
                simp only [st] at hm'
                rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
                cases hmEq
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hw ⊢
                  simp [n'] at hw
                · rw [if_neg hmi] at hw ⊢
                  exact hinv.waiter_not_done m hm hw
              close_notice_sound := by
                intro hany
                have hany' : c.ghost.notices.any (fun m => m.kind = .close) := by
                  simpa [st, hghostNotices] using hany
                have hclosed := hinv.close_notice_sound hany'
                simpa [st] using hclosed
              notice_captures_sound := by
                intro m hm dw hdw
                simp only [st, hghostNotices] at hm
                rcases hinv.notice_captures_sound m hm dw hdw with ⟨w0, hw0, hwid, hwgen⟩
                rcases hghostWaitersFwd w0 hw0 with ⟨w, hw, hwid', hwgen'⟩
                exact ⟨w, by simpa [st] using hw, hwid'.trans hwid, hwgen'.trans hwgen⟩
              wake_chain_matches_notice := by
                intro nid hwk
                have hwk' : c.wakeKind = some (.sendWake nid) := by simpa [st] using hwk
                rcases hinv.wake_chain_matches_notice nid hwk' with
                  ⟨m, hm, hmid, hmk, hms, heq⟩
                refine ⟨m, ?_, hmid, hmk, hms, ?_⟩
                · simpa [st, hghostNotices] using hm
                · rw [hchainDescs]; simpa [st] using heq
              wake_chain_descriptors_sound := by
                intro idC hidC d hd
                have hne : idC ≠ id := by
                  intro hxi; subst hxi; exact hidNotChain hidC
                have hxfind : cNode? st idC = cNode? c idC :=
                  cNode?_of_nodes_eq_other_eq hn'id hne (by rfl)
                rw [hxfind] at hd
                simpa [st] using hinv.wake_chain_descriptors_sound idC hidC d hd
              committed_nodup := by simpa [st, hghostOther.1] using hinv.committed_nodup
              pending_nodup := by simpa [st, hghostOther.2.2.1] using hinv.pending_nodup
              consumed_nodup := by simpa [st, hghostOther.2.2.2.1] using hinv.consumed_nodup
              pending_consumed_disjoint := by
                intro x hx
                simp only [st, hghostOther.2.2.1] at hx
                simpa [st, hghostOther.2.2.2.1] using hinv.pending_consumed_disjoint x hx
              credit_conservation := by
                simp only [st, hghostOther.1, hghostOther.2.2.1, hghostOther.2.2.2.1]
                exact hinv.credit_conservation
              credit_buffer_cover := by
                intro hd
                simpa [st, hghostOther.2.2.1] using hinv.credit_buffer_cover (by simpa [st] using hd)
              buffer_partition := by
                intro hd
                simpa [st, hbuf, hghostOther.1, hghostOther.2.1] using
                  hinv.buffer_partition (by simpa [st] using hd)
              notice_disposed := by
                have h := hinv.notice_disposed
                unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
                simpa only [st, hghostNotices] using h
            }

private theorem cChainDescs_map_waiter (c : CChanState) :
    (cChainDescs c).map CWaitDesc.waiter =
      c.wakeChain.filterMap (fun id =>
        ((cNode? c id).bind CNode.detachedWaiter).map CWaitDesc.waiter) := by
  unfold cChainDescs
  induction c.wakeChain with
  | nil => rfl
  | cons a t ih =>
      simp only [List.filterMap_cons]
      cases h : (cNode? c a).bind CNode.detachedWaiter with
      | none => simpa [h] using ih
      | some d => simp [h, ih]

private theorem cLength_filterMap_eq_filter_isSome {α β : Type} (f : α → Option β) :
    ∀ (l : List α),
      (l.filterMap f).length = (l.filter (fun x => (f x).isSome)).length := by
  intro l
  induction l with
  | nil => rfl
  | cons a t ih =>
      cases h : f a with
      | none =>
          simp [List.filterMap_cons, List.filter_cons, h, ih]
      | some b =>
          simp [List.filterMap_cons, List.filter_cons, h, ih]

private theorem cSum_map_bool_indicator {α : Type} (l : List α) (p : α → Bool) :
    (l.map (fun x => if p x then (1 : Nat) else 0)).sum =
      (l.filter p).length := by
  induction l with
  | nil => rfl
  | cons a t ih =>
      cases hp : p a with
      | false =>
          simpa [List.map_cons, List.sum_cons, List.filter_cons, hp] using ih
      | true =>
          have h1 : (List.map (fun x => if p x then (1 : Nat) else 0) (a :: t)).sum =
              1 + (List.map (fun x => if p x then (1 : Nat) else 0) t).sum := by
            simp [List.map_cons, List.sum_cons, hp]
          have h2 : (List.filter p (a :: t)).length = (List.filter p t).length + 1 := by
            simp [List.filter_cons, hp]
          rw [h1, ih, h2]
          omega

private theorem cSum_map_add {α : Type} (l : List α) (f g : α → Nat) :
    (l.map (fun x => f x + g x)).sum = (l.map f).sum + (l.map g).sum := by
  induction l with
  | nil => rfl
  | cons a t ih =>
      simp only [List.map_cons, List.sum_cons, ih]
      omega

private theorem cNodup_filter {α : Type} {l : List α} (h : l.Nodup) (p : α → Bool) :
    (l.filter p).Nodup := by
  induction l with
  | nil => exact List.nodup_nil
  | cons a t ih =>
      rw [List.nodup_cons] at h
      cases hp : p a with
      | false =>
          simpa [List.filter_cons, hp] using ih h.2
      | true =>
          simp only [List.filter_cons, hp, if_true]
          rw [List.nodup_cons]
          refine ⟨?_, ih h.2⟩
          intro hm
          have hm' : a ∈ t := (List.mem_filter.mp hm).1
          exact h.1 hm'

private theorem cNodup_map_filter {α β : Type} (f : α → β) (p : α → Bool) :
    ∀ (l : List α), (l.map f).Nodup → ((l.filter p).map f).Nodup := by
  intro l
  induction l with
  | nil => intro _; exact List.nodup_nil
  | cons a t ih =>
      intro h
      rw [List.map_cons, List.nodup_cons] at h
      cases hp : p a with
      | false =>
          simpa [List.filter_cons, hp] using ih h.2
      | true =>
          simp only [List.filter_cons, hp, if_true, List.map_cons]
          rw [List.nodup_cons]
          refine ⟨?_, ih h.2⟩
          intro hm
          rcases List.mem_map.mp hm with ⟨x, hx, hxf⟩
          have hx' : x ∈ t := (List.mem_filter.mp hx).1
          exact h.1 (List.mem_map.mpr ⟨x, hx', hxf⟩)

private theorem cSplit_of_mem {α : Type} {a : α} :
    ∀ {r : List α}, a ∈ r → ∃ r1 r2, r = r1 ++ a :: r2 := by
  intro r h
  induction r with
  | nil => cases h
  | cons x xs ih =>
      rw [List.mem_cons] at h
      rcases h with rfl | hx
      · exact ⟨[], xs, rfl⟩
      · rcases ih hx with ⟨r1, r2, hr⟩
        exact ⟨x :: r1, r2, by simp [hr]⟩

private theorem cNodup_append_remove {α : Type} :
    ∀ (r1 r2 : List α) {a : α}, (r1 ++ a :: r2).Nodup → (r1 ++ r2).Nodup := by
  intro r1 r2 a
  induction r1 generalizing r2 a with
  | nil =>
      simp only [List.nil_append]
      intro h
      exact (List.nodup_cons.mp h).2
  | cons x xs ih =>
      intro h
      change (x :: (xs ++ a :: r2)).Nodup at h
      have h' : x ∉ xs ++ a :: r2 ∧ (xs ++ a :: r2).Nodup := (List.nodup_cons.mp h)
      refine List.nodup_cons.mpr ⟨?_, ?_⟩
      · intro hx
        have hx' : x ∈ xs ++ a :: r2 := by
          rcases List.mem_append.mp hx with hxs | h2
          · exact List.mem_append.mpr (Or.inl hxs)
          · exact List.mem_append.mpr (Or.inr (List.mem_cons_of_mem a h2))
        exact h'.1 hx'
      · exact ih r2 (a := a) h'.2

private theorem cLength_eq_of_nodup_mem_iff {α : Type} [DecidableEq α] :
    ∀ (l r : List α), l.Nodup → r.Nodup →
      (∀ x, x ∈ l ↔ x ∈ r) → l.length = r.length := by
  intro l
  induction l with
  | nil =>
      intro r _ _ h
      cases r with
      | nil => rfl
      | cons a t =>
          have ha : a ∈ ([] : List α) := (h a).mpr (by simp)
          simp at ha
  | cons a t ih =>
      intro r hl hrnod h
      rw [List.nodup_cons] at hl
      have ha : a ∈ r := (h a).mp (by simp)
      rcases cSplit_of_mem ha with ⟨r1, r2, hrr⟩
      have hrL : (r1 ++ a :: r2).Nodup := by
        rw [← hrr]
        exact hrnod
      have hR1 : r1.Nodup := (List.nodup_append.mp hrL).1
      have hAR2 : (a :: r2).Nodup := (List.nodup_append.mp hrL).2.1
      have hcross := (List.nodup_append.mp hrL).2.2
      have haR1 : a ∉ r1 := by
        intro hmem
        exact hcross a hmem a (by simp) rfl
      have haR2 : a ∉ r2 := (List.nodup_cons.mp hAR2).1
      have hR2 : r2.Nodup := (List.nodup_cons.mp hAR2).2
      have hr12 : (r1 ++ r2).Nodup := by
        rw [List.nodup_append]
        refine ⟨hR1, hR2, ?_⟩
        intro x hx y hy
        exact hcross x hx y (List.mem_cons_of_mem a hy)
      have hmem : ∀ x, x ∈ t ↔ x ∈ r1 ++ r2 := by
        intro x
        constructor
        · intro hxt
          have hxR : x ∈ r1 ++ a :: r2 := by
            have hxr := h x
            rw [hrr] at hxr
            exact hxr.mp (by simp [hxt])
          rcases List.mem_append.mp hxR with h1 | h2
          · exact List.mem_append.mpr (Or.inl h1)
          · rw [List.mem_cons] at h2
            rcases h2 with rfl | h2'
            · exact absurd hxt hl.1
            · exact List.mem_append.mpr (Or.inr h2')
        · intro hx
          by_cases hxa : x = a
          · subst hxa
            exfalso
            rcases List.mem_append.mp hx with h1 | h2
            · exact haR1 h1
            · exact haR2 h2
          · have hxR : x ∈ r1 ++ a :: r2 := by
              rcases List.mem_append.mp hx with h1 | h2
              · exact List.mem_append.mpr (Or.inl h1)
              · exact List.mem_append.mpr (Or.inr (List.mem_cons_of_mem a h2))
            have hxr := h x
            rw [hrr] at hxr
            have hx' : x ∈ a :: t := hxr.mpr hxR
            rw [List.mem_cons] at hx'
            rcases hx' with hxa' | hxt
            · exact absurd hxa' hxa
            · exact hxt
      have hlen := ih (r1 ++ r2) hl.2 hr12 hmem
      rw [hrr]
      simp only [List.length_append, List.length_cons] at hlen ⊢
      omega

private theorem cFind?_of_mem {l : List CNode} (hnd : (l.map CNode.id).Nodup)
    {n : CNode} (hn : n ∈ l) :
    l.find? (fun m => m.id = n.id) = some n := by
  induction l with
  | nil => cases hn
  | cons a t ih =>
      rw [List.map_cons, List.nodup_cons] at hnd
      rw [List.mem_cons] at hn
      simp only [List.find?_cons]
      by_cases ha : a.id = n.id
      · have han : a = n := by
          rcases hn with rfl | hnt
          · rfl
          · exfalso
            exact hnd.1 (List.mem_map.mpr ⟨n, hnt, ha.symm⟩)
        subst han
        simp [ha]
      · simp only [ha, if_false]
        rcases hn with rfl | hnt
        · exact absurd rfl ha
        · exact ih hnd.2 hnt

private theorem cBufferPayloads_congr_state {c d : CChanState}
    (hring : c.ring = d.ring) (hsize : c.size = d.size)
    (hhead : c.head = d.head) (hrc : c.ringCap = d.ringCap) :
    cBufferPayloads c = cBufferPayloads d := by
  unfold cBufferPayloads
  rw [hring, hsize, hhead, hrc]

private theorem cNode?_of_mem {c : CChanState} (hinv : CChanInv c) {n : CNode}
    (hn : n ∈ c.nodes) : cNode? c n.id = some n := by
  unfold cNode?
  exact cFind?_of_mem hinv.node_nodup hn

private def cFinishWakeNode (n : CNode) : CNode :=
  { n with detachedWaiter := none, shellRefs := n.shellRefs - 1 }

private def cFinishWakeBase (c : CChanState) : CChanState :=
  let ns := c.nodes.map (fun n => if n.id ∈ c.wakeChain then cFinishWakeNode n else n)
  { c with nodes := ns, wakeChain := [], wakeKind := none }

private theorem cHeldLoad_finishWake_eq {c : CChanState} (hinv : CChanInv c)
    {n : CNode} (hn : n ∈ c.nodes) :
    cHeldLoad n =
      cHeldLoad (if n.id ∈ c.wakeChain then cFinishWakeNode n else n) +
      (if n.id ∈ c.wakeChain then (if n.detachedWaiter.isSome then 1 else 0) else 0) := by
  by_cases hchain : n.id ∈ c.wakeChain
  · rw [if_pos hchain, if_pos hchain]
    rcases hinv.chain_nodes_sound n.id hchain with
      ⟨m, hm, hmid, hlink, hown, hstate, hwait⟩
    have hmn : m = n :=
      cNodup_map_id_eq hinv.node_nodup hm hn (by rw [hmid])
    subst m
    have hwaitEq : n.waiter = none := hwait
    unfold cHeldLoad cFinishWakeNode
    rw [hwaitEq]
    cases hd : n.detachedWaiter <;> simp
  · rw [if_neg hchain, if_neg hchain]
    simp

private theorem cHeldDescriptors_finishWake_diff {c : CChanState} (hinv : CChanInv c) :
    cHeldDescriptors c =
      cHeldDescriptors (cFinishWakeBase c) + (cChainDescs c).length := by
  rw [cHeldDescriptors_eq_sum, cHeldDescriptors_eq_sum]
  unfold cFinishWakeBase
  dsimp only
  rw [List.map_map]
  have hmapfun : (cHeldLoad ∘ fun n : CNode => if n.id ∈ c.wakeChain then
      cFinishWakeNode n else n) =
    (fun n : CNode => cHeldLoad (if n.id ∈ c.wakeChain then cFinishWakeNode n else n)) := rfl
  rw [hmapfun]
  have hpoint : ∀ n ∈ c.nodes,
      cHeldLoad n =
        cHeldLoad (if n.id ∈ c.wakeChain then cFinishWakeNode n else n) +
        (if (decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome) then (1 : Nat) else 0) := by
    intro n hn
    rw [cHeldLoad_finishWake_eq hinv hn]
    by_cases hc : n.id ∈ c.wakeChain
    · have hd : decide (n.id ∈ c.wakeChain) = true := by simp [hc]
      simp [hc, hd]
    · have hd : decide (n.id ∈ c.wakeChain) = false := by simp [hc]
      simp [hc, hd]
  have hsum : (c.nodes.map cHeldLoad).sum =
      (c.nodes.map (fun n => cHeldLoad (if n.id ∈ c.wakeChain then cFinishWakeNode n else n))).sum +
      (c.nodes.map (fun n =>
        if (decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome) then (1 : Nat) else 0)).sum := by
    have h1 := cSum_map_add c.nodes
      (fun n => cHeldLoad (if n.id ∈ c.wakeChain then cFinishWakeNode n else n))
      (fun n => if (decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome) then (1 : Nat) else 0)
    rw [← h1]
    exact cSum_map_congr _ _ c.nodes hpoint
  rw [hsum]
  have hind := cSum_map_bool_indicator c.nodes
    (fun n => decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome)
  rw [hind]
  have hL := cLength_filterMap_eq_filter_isSome
    (fun id => (cNode? c id).bind CNode.detachedWaiter) c.wakeChain
  unfold cChainDescs
  rw [hL]
  have hnodesNodup : ((c.nodes.filter (fun n =>
      decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome)).map CNode.id).Nodup := by
    have hmap := cNodup_map_filter CNode.id
      (fun n => decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome) c.nodes
    exact hmap hinv.node_nodup
  have hchainNodup : (c.wakeChain.filter (fun id =>
      ((cNode? c id).bind CNode.detachedWaiter).isSome)).Nodup :=
    cNodup_filter hinv.chain_nodup
      (fun id => ((cNode? c id).bind CNode.detachedWaiter).isSome)
  have hmem : ∀ x : NodeId,
      x ∈ (c.nodes.filter (fun n =>
          decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome)).map CNode.id ↔
        x ∈ c.wakeChain.filter (fun id =>
          ((cNode? c id).bind CNode.detachedWaiter).isSome) := by
    intro x
    constructor
    · intro hx
      rcases List.mem_map.mp hx with ⟨n, hnfil, rfl⟩
      rcases List.mem_filter.mp hnfil with ⟨hn, hcond⟩
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hcond
      apply List.mem_filter.mpr
      refine ⟨hcond.1, ?_⟩
      have hfind := cNode?_of_mem hinv hn
      have hdet : n.detachedWaiter.isSome = true := hcond.2
      simp [hfind, hdet]
    · intro hx
      rcases List.mem_filter.mp hx with ⟨hxchain, hcond⟩
      rcases hinv.chain_nodes_sound x hxchain with
        ⟨n, hn, hnx, hlink, hown, hstate, hwait⟩
      have hfind := cNode?_of_mem hinv hn
      have hdet : n.detachedWaiter.isSome = true := by
        rw [← hnx, hfind] at hcond
        simpa using hcond
      apply List.mem_map.mpr
      refine ⟨n, ?_, hnx⟩
      apply List.mem_filter.mpr
      refine ⟨hn, ?_⟩
      simp [hnx, hxchain, hdet]
  have hlen := cLength_eq_of_nodup_mem_iff
    ((c.nodes.filter (fun n =>
      decide (n.id ∈ c.wakeChain) && n.detachedWaiter.isSome)).map CNode.id)
    (c.wakeChain.filter (fun id =>
      ((cNode? c id).bind CNode.detachedWaiter).isSome))
    hnodesNodup hchainNodup hmem
  rw [List.length_map] at hlen
  rw [hlen]

private theorem cIte_state_nodes {p : Prop} [Decidable p] {a b : CChanState}
    (h : a.nodes = b.nodes) : (if p then a else b).nodes = b.nodes := by
  by_cases hp : p <;> simp [hp, h]

private theorem cIte_state_wakeChain {p : Prop} [Decidable p] {a b : CChanState}
    (h : a.wakeChain = b.wakeChain) : (if p then a else b).wakeChain = b.wakeChain := by
  by_cases hp : p <;> simp [hp, h]

private theorem cIte_state_wakeKind {p : Prop} [Decidable p] {a b : CChanState}
    (h : a.wakeKind = b.wakeKind) : (if p then a else b).wakeKind = b.wakeKind := by
  by_cases hp : p <;> simp [hp, h]

private theorem cChanFinishWake_nodes (c : CChanState) :
    (cChanFinishWake c).state.nodes = (cFinishWakeBase c).nodes := by
  unfold cChanFinishWake cFinishWakeBase cFinishWakeNode
  dsimp only [cFinishWakeBase, cFinishWakeNode]
  split
  · rfl
  · apply cIte_state_nodes
    rfl
  · rfl

private theorem cChanFinishWake_wakeChain (c : CChanState) :
    (cChanFinishWake c).state.wakeChain = [] := by
  unfold cChanFinishWake
  dsimp only [cFinishWakeBase]
  split
  · rfl
  · apply cIte_state_wakeChain
    rfl
  · rfl

private theorem cChanFinishWake_wakeKind (c : CChanState) :
    (cChanFinishWake c).state.wakeKind = none := by
  unfold cChanFinishWake
  dsimp only [cFinishWakeBase]
  split
  · rfl
  · apply cIte_state_wakeKind
    rfl
  · rfl

private theorem cChanFinishWake_wakes (c : CChanState) :
    (cChanFinishWake c).wakes = cChainDescs c := by
  unfold cChanFinishWake
  dsimp only
  split <;> rfl

private theorem cChanFinishWake_cleared (c : CChanState)
    (hwk : c.wakeKind = none) (hwc : c.wakeChain = []) :
    cChanFinishWake c = { state := c, wakes := [] } := by
  have hnodes : c.nodes.map (fun n => if n.id ∈ c.wakeChain then
      { n with detachedWaiter := none, shellRefs := n.shellRefs - 1 } else n) = c.nodes := by
    rw [hwc]
    simp
  unfold cChanFinishWake
  dsimp only
  rw [hwk]
  simp only [cChainDescs, hwc, hnodes, List.filterMap_nil, if_false, List.not_mem_nil]
  cases c
  simp_all

theorem cChanDetachFinish_releases_once {c : CChanState} (hinv : CChanInv c) :
  let r := cChanFinishWake c
  r.wakes.map (fun d => d.waiter) =
    (c.wakeChain.filterMap (fun id =>
      (cNode? c id).bind CNode.detachedWaiter |>.map CWaitDesc.waiter)) ∧
  r.state.wakeChain = [] ∧
  r.state.wakeKind = none ∧
  (∀ n ∈ r.state.nodes, n.detachedWaiter = none ∧
    n.shellRefs = 1 + (if n.linked then 1 else 0)) ∧
  cHeldDescriptors r.state + r.wakes.length = cHeldDescriptors c ∧
  cChanFinishWake r.state = { state := r.state, wakes := [] } := by
  refine ⟨?_, cChanFinishWake_wakeChain c, cChanFinishWake_wakeKind c, ?_, ?_, ?_⟩
  · rw [cChanFinishWake_wakes c, cChainDescs_map_waiter]
  · intro n hn
    rw [cChanFinishWake_nodes] at hn
    rcases List.mem_map.mp hn with ⟨m, hm, rfl⟩
    by_cases hchain : m.id ∈ c.wakeChain
    · rw [if_pos hchain]
      rcases hinv.chain_nodes_sound m.id hchain with
        ⟨k, hk, hkm, hlink, hown, hstate, hwait⟩
      have hkm' : k = m :=
        cNodup_map_id_eq hinv.node_nodup hk hm (by rw [hkm])
      subst k
      have hshell := hinv.shell_refs_eq m hm
      have hshell2 : m.shellRefs = 2 := by
        rw [hshell, hlink]
        simp only [Bool.false_eq_true, if_false, Nat.add_zero]
        rw [if_pos hchain]
      simp [cFinishWakeNode, hshell2, hlink]
    · rw [if_neg hchain]
      refine ⟨?_, ?_⟩
      · cases hd : m.detachedWaiter with
        | none => rfl
        | some d =>
            exfalso
            have hsome : m.detachedWaiter.isSome = true := by simp [hd]
            exact hchain (hinv.detached_in_chain m hm hsome)
      · have hshell := hinv.shell_refs_eq m hm
        rw [hshell]
        have hz : (if m.id ∈ c.wakeChain then (1 : Nat) else 0) = 0 := by
          rw [if_neg hchain]
        rw [hz, Nat.add_zero]
  · have hd := cHeldDescriptors_finishWake_diff hinv
    rw [cChanFinishWake_wakes c]
    have hdes : cHeldDescriptors (cChanFinishWake c).state =
        cHeldDescriptors (cFinishWakeBase c) := by
      rw [cHeldDescriptors_eq_sum, cHeldDescriptors_eq_sum]
      rw [cChanFinishWake_nodes c]
    rw [hdes]
    exact hd.symm
  · exact cChanFinishWake_cleared (cChanFinishWake c).state
      (cChanFinishWake_wakeKind c) (cChanFinishWake_wakeChain c)

def CChanDestroyQuiescent (c : CChanState) : Prop :=
  c.closed = true ∧ c.size = 0 ∧ c.senders.nodes = [] ∧ c.receivers.nodes = [] ∧
    c.wakeChain = [] ∧
    (∀ w ∈ c.ghost.waiters,
      w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken) ∧
    (∀ n ∈ c.ghost.notices, n.status ≠ .detached)

theorem cChanProject_inv {c : CChanState} (hinv : CChanInv c)
    (hlive : c.destroyed = false) : ChannelInv (cChanProject c) := by
  refine {
    committed_nodup := by simpa [cChanProject] using hinv.committed_nodup
    pending_nodup := by simpa [cChanProject] using hinv.pending_nodup
    consumed_nodup := by simpa [cChanProject] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      intro x hx
      simpa [cChanProject] using hinv.pending_consumed_disjoint x hx
    buffer_delivered_partition := by
      simpa [cChanProject] using hinv.buffer_partition hlive
    retained_count_eq := by
      simp [cChanProject]
    credit_conservation := by
      simpa [cChanProject] using hinv.credit_conservation
    notice_entries_disposed := hinv.notice_disposed }

private theorem cChanProject_eq_of {c d : CChanState}
    (hcap : c.capacity = d.capacity)
    (hclosed : c.closed = d.closed)
    (hghost : c.ghost = d.ghost)
    (hbuf : cBufferPayloads c = cBufferPayloads d) :
    cChanProject c = cChanProject d := by
  unfold cChanProject
  rw [hcap, hclosed, hghost, hbuf]

theorem cChanDestroy_quiescent_refines {c : CChanState}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hq : CChanDestroyQuiescent c) :
    cChanProject (cChanDestroy c) = cChanProject c := by
  unfold cChanDestroy
  by_cases hd : c.destroyed = true
  · simp [hd]
  · rw [if_neg hd]
    let d : CChanState :=
      { c with destroyed := true, closed := true, ring := [], size := 0,
               ringCap := 0, head := 0, tail := 0,
               senders := c.senders.empty, receivers := c.receivers.empty,
               nodes := c.nodes.map (fun n =>
                 if n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes then
                   { n with linked := false, state := .done, waiter := none,
                            detachedWaiter := none, shellRefs := 1, ownerLockHeld := false,
                            descriptorDrops := n.descriptorDrops +
                              (if n.waiter.isSome then 1 else 0) +
                              (if n.detachedWaiter.isSome then 1 else 0) }
                 else n),
               wakeChain := [], wakeKind := none }
    change cChanProject d = cChanProject c
    symm
    apply cChanProject_eq_of (c := c) (d := d)
    · rfl
    · simp [d, hq.1]
    · rfl
    · have hbd : cBufferPayloads d = [] := by
        simp [d, cBufferPayloads]
      rw [cBufferPayloads_nil_of_size_zero hq.2.1, hbd]

inductive CChanReachNoDestroy : CChanState → Prop where
  | init : CChanReachNoDestroy cChanInitial1
  | step {op : CChanOp} {c c' : CChanState} :
      CChanReachNoDestroy c → CChanStep op c c' →
      CChanOp.isDestroy op = false → CChanReachNoDestroy c'

private theorem cNodeGhostCancelTarget_some {c : CChanState} {id : NodeId}
    {wid : WaiterId} (h : cNodeGhostCancelTarget c id = some wid) :
    ∃ w ∈ c.ghost.waiters, w.id = wid ∧
      (w.phase = .parked ∨ w.phase = .preparing ∨ w.phase = .taken) := by
  unfold cNodeGhostCancelTarget at h
  split at h
  · rename_i n hn
    split at h
    · rename_i ncond
      split at h
      · rename_i d hd
        cases hfind : c.ghost.waiters.find?
            (fun w => w.id = d.waiter) with
        | none => simp [hfind] at h
        | some w =>
            simp only [hfind] at h
            by_cases hph : w.phase = .parked ∨ w.phase = .preparing ∨
                w.phase = .taken
            · rw [if_pos hph] at h
              have hEq : w.id = wid := by injection h
              exact ⟨w, List.mem_of_find?_eq_some hfind, hEq, hph⟩
            · rw [if_neg hph] at h
              cases h
      · simp at h
    · simp at h
  · simp at h

private theorem cChanStep_newNode_project {c c' : CChanState} {id : NodeId}
    (h : cChanNodeNew c id = some c') :
    cChanProject c' = cChanProject c := by
  unfold cChanNodeNew at h
  cases hget : cNode? c id with
  | some n => simp [hget] at h
  | none =>
      simp [hget] at h
      have hc' : c' = { c with nodes := c.nodes ++ [{ id := id }] } := h.symm
      rw [hc']
      unfold cChanProject
      rfl

private theorem cChanStep_nodeDestroyInternal_project {c c' : CChanState}
    {id : NodeId} (htarget : cNodeGhostCancelTarget c id = none)
    (h : c' = cChanNodeDestroy c id) :
    cChanProject c' = cChanProject c := by
  subst c'
  unfold cChanNodeDestroy
  dsimp only
  simp only [htarget]
  cases hget : cNode? c id with
  | none => rfl
  | some n =>
      unfold cChanProject
      rfl

private theorem cChanStep_parkSend_project {c c' : CChanState} {id : NodeId}
    (h : cChanParkSend c id = { state := c', outcome := .parked }) :
    cChanProject c' = cChanProject c := by
  unfold cChanParkSend at h
  by_cases hd : c.destroyed = true
  · simp [hd] at h
  · rw [if_neg hd] at h
    cases hget : cNode? c id with
    | none => simp [hget] at h
    | some n =>
        simp only [hget] at h
        by_cases hs : n.state ≠ .preparing
        · simp [hs] at h
        · rw [if_neg hs] at h
          by_cases hcl : c.closed = true
          · simp [hcl] at h
          · rw [if_neg hcl] at h
            injection h with hst hout
            have hc' : c' = cParkSendState c id := hst.symm
            rw [hc']
            unfold cChanProject cParkSendState
            rfl

private theorem cChanStep_attach_project {c c' : CChanState} {id : NodeId}
    {desc : CWaitDesc} {stored : Bool}
    (h : cChanAttach c id desc = { state := c', stored := stored }) :
    cChanProject c' = cChanProject c := by
  unfold cChanAttach at h
  cases hget : cNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      exact (congrArg cChanProject hc).symm
  | some n =>
      simp only [hget] at h
      split at h
      · injection h with hstate hstored
        rw [← hstate]
        unfold cChanProject cNodeUpdate
        rfl
      · injection h with hstate hstored
        rw [← hstate]
        unfold cChanProject cNodeUpdate
        rfl

private theorem cChanStep_cancelNodeInternal_project {c c' : CChanState}
    {id : NodeId} {ret : Option CWaitDesc}
    (htarget : cNodeGhostCancelTarget c id = none)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    cChanProject c' = cChanProject c := by
  unfold cChanCancel at h
  dsimp only at h
  simp only [htarget] at h
  cases hget : cNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      exact (congrArg cChanProject hc).symm
  | some n =>
      simp only [hget] at h
      cases hstate : n.state with
      | preparing =>
          simp only [hstate] at h
          injection h with hstate' _
          rw [← hstate']
          unfold cChanProject cNodeUpdate
          rfl
      | parked =>
          simp only [hstate] at h
          injection h with hstate' _
          rw [← hstate']
          unfold cChanProject
          rfl
      | taken =>
          simp only [hstate] at h
          injection h with hstate' _
          exact (congrArg cChanProject hstate').symm
      | done =>
          simp only [hstate] at h
          injection h with hstate' _
          exact (congrArg cChanProject hstate').symm
      | cancelled =>
          simp only [hstate] at h
          injection h with hstate' _
          exact (congrArg cChanProject hstate').symm

private theorem cNodeGhostCancelTarget_node {c : CChanState} {id : NodeId}
    {wid : WaiterId} (h : cNodeGhostCancelTarget c id = some wid) :
    ∃ n, cNode? c id = some n ∧ n.state = .parked ∧ id ∈ c.receivers.nodes := by
  unfold cNodeGhostCancelTarget at h
  cases hget : cNode? c id with
  | none => simp [hget] at h
  | some n =>
      simp only [hget] at h
      by_cases hcond : n.state = .parked ∧ id ∈ c.receivers.nodes
      · exact ⟨n, rfl, hcond.1, hcond.2⟩
      · rw [if_neg hcond] at h
        cases h

private theorem cChanStep_trySendRefused_project {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hout : (cChanTrySend c pid credit nid).outcome ≠ .sent)
    (h : c' = (cChanTrySend c pid credit nid).state) :
    cChanProject c' = cChanProject c := by
  subst c'
  unfold cChanTrySend
  by_cases hclosed : c.closed = true
  · rw [if_pos hclosed]
  · rw [if_neg hclosed]
    by_cases hfull : cFull c
    · rw [if_pos hfull]
    · rw [if_neg hfull]
      exfalso
      apply hout
      simp only [cChanTrySend, if_neg hclosed, if_neg hfull]
      split <;> rfl

private theorem cChanStep_tryRecvEmpty_project {c c' : CChanState}
    {wid : WaiterId} (hsize : c.size = 0) (hclosed : c.closed = false)
    (h : c' = (cChanTryRecv c wid).state) :
    cChanProject c' = cChanProject c := by
  subst c'
  unfold cChanTryRecv
  simp [hsize, hclosed]

private theorem cChanStep_tryRecvClosed_project {c c' : CChanState}
    {wid : WaiterId} (hsize : c.size = 0) (hclosed : c.closed = true)
    (h : c' = (cChanTryRecv c wid).state) :
    cChanProject c' = cChanProject c := by
  subst c'
  unfold cChanTryRecv
  simp [hsize, hclosed]

private theorem cChanStep_closeRefused_project {c c' : CChanState}
    {nid : NoticeId} (hpre : c.closed = true ∨ c.destroyed = true)
    (h : c' = c) : cChanProject c' = cChanProject c := by
  subst c'
  rfl

private theorem cChanStep_nodeDestroyReceiver_refines {c c' : CChanState}
    {id : NodeId} {wid : WaiterId}
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (htarget : cNodeGhostCancelTarget c id = some wid)
    (h : c' = cChanNodeDestroy c id) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.nodeDestroy id) aops := by
  subst c'
  obtain ⟨w, hw, hwid, hphase⟩ := cNodeGhostCancelTarget_some htarget
  have hactive : ∃ w ∈ (cChanProject c).waiters, w.id = wid ∧
      (w.phase = .parked ∨ w.phase = .preparing ∨ w.phase = .taken) := by
    refine ⟨w, ?_, hwid, hphase⟩
    simpa [cChanProject] using hw
  have hfree' : (cChanProject c).thread.holdingNativeLock = false := by
    simpa [cChanProject] using hfree
  have hstep : ChannelStep (.cancelWaiter wid) (cChanProject c)
      ((cChanProject c).setWaiterPhase wid .cancelled) :=
    ChannelStep.cancelWaiter hfree' hactive
  have hproj : cChanProject (cChanNodeDestroy c id) =
      (cChanProject c).setWaiterPhase wid .cancelled := by
    unfold cChanNodeDestroy
    dsimp only
    simp only [htarget]
    obtain ⟨n, hget, hstate, hrecv⟩ := cNodeGhostCancelTarget_node htarget
    simp only [hget]
    unfold cChanProject ChannelState.setWaiterPhase
    simp [cBufferPayloads]
  refine ⟨[.cancelWaiter wid], ?_, CChanObservationAgrees.nodeDestroyReceiver id wid⟩
  rw [hproj]
  exact ChannelTrace.cons hstep (ChannelTrace.nil _)

private theorem cChanStep_parkRecvUnregistered_project {c c' : CChanState}
    {id : NodeId} (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
    (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
      n.waiter = none ∧ n.linked = false)
    (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
    cChanProject c' = cChanProject c := by
  unfold cChanParkRecv at h
  by_cases hd : c.destroyed = true
  · simp [hd] at h
  · rw [if_neg hd] at h
    cases hget : cNode? c id with
    | none => simp [hget] at h
    | some n =>
        simp only [hget] at h
        by_cases hs : n.state ≠ .preparing
        · simp [hs] at h
        · rw [if_neg hs] at h
          by_cases hcl : c.closed = true
          · simp [hcl] at h
          · rw [if_neg hcl] at h
            injection h with hst hout
            obtain ⟨n0, hn0, hstprep, hwnone, hlink⟩ := hnode
            have hnn' : n = n0 := cNode?_unique hget hn0
            have hwn : n.waiter = none := by rw [hnn']; exact hwnone
            have hc' : c' = cParkRecvState c id n := hst.symm
            rw [hc']
            unfold cChanProject cParkRecvState
            simp [cBufferPayloads, hwn]

private theorem cChanParkRecv_parked_form {c c' : CChanState} {id : NodeId}
    (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
    ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧ c.closed = false ∧
      c' = cParkRecvState c id n := by
  unfold cChanParkRecv at h
  by_cases hd : c.destroyed = true
  · simp [hd] at h
  · rw [if_neg hd] at h
    cases hget : cNode? c id with
    | none => simp [hget] at h
    | some n =>
        simp only [hget] at h
        by_cases hs : n.state ≠ .preparing
        · simp [hs] at h
        · rw [if_neg hs] at h
          by_cases hcl : c.closed = true
          · simp [hcl] at h
          · rw [if_neg hcl] at h
            injection h with hst hout
            refine ⟨n, rfl, by simpa using hs, by simpa using hcl, hst.symm⟩

private theorem cChanStep_parkRecvRegistered_refines {c c' : CChanState}
    {id : NodeId} {desc : CWaitDesc}
    (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
    (hbuf : c.size = 0)
    (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
      n.waiter = some desc ∧ n.linked = false)
    (hstrict : desc.policy = .strict)
    (hfresh : ∀ w ∈ c.ghost.waiters, w.id ≠ desc.waiter)
    (hlive : (cChanProject c).ownerLiveBool desc.owner = true)
    (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.parkRecv id) aops := by
  obtain ⟨n, hget, hstate, hcl, hc'⟩ := cChanParkRecv_parked_form h
  obtain ⟨n0, hn0, hprep0, hw0, hlink0⟩ := hnode
  have hnn : n = n0 := cNode?_unique hget hn0
  have hwn : n.waiter = some desc := by rw [hnn]; exact hw0
  have hopen : (cChanProject c).phase = .open := by
    unfold cChanProject
    simp [hclosed]
  have hbuffer : (cChanProject c).buffer = [] := by
    unfold cChanProject
    exact cBufferPayloads_nil_of_size_zero hbuf
  have hfresh' : ∀ w ∈ (cChanProject c).waiters, w.id ≠ desc.waiter := by
    simpa [cChanProject] using hfresh
  have hstep := ChannelStep.registerReceiver
    (s := cChanProject c) (wid := desc.waiter) (owner := desc.owner)
    (gen := desc.generation) hopen hbuffer hlive hfresh'
  have hproj : cChanProject c' =
      { (cChanProject c) with
        waiters := (cChanProject c).waiters ++
          [{ id := desc.waiter, owner := desc.owner, generation := desc.generation,
             phase := .parked, policy := .strict }] } := by
    rw [hc']
    unfold cChanProject cParkRecvState
    simp [cBufferPayloads, hwn, hstrict]
  refine ⟨[.registerReceiver desc.waiter desc.owner desc.generation], ?_,
    CChanObservationAgrees.parkRecvRegistered id desc.waiter desc.owner desc.generation⟩
  rw [hproj]
  exact ChannelTrace.cons hstep (ChannelTrace.nil _)

private theorem cChanStep_cancelNodeReceiver_refines {c c' : CChanState}
    {id : NodeId} {wid : WaiterId} {ret : Option CWaitDesc}
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (htarget : cNodeGhostCancelTarget c id = some wid)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.cancelNode id) aops := by
  obtain ⟨n, hget, hstate, hrecv⟩ := cNodeGhostCancelTarget_node htarget
  obtain ⟨w, hw, hwid, hphase⟩ := cNodeGhostCancelTarget_some htarget
  have hactive : ∃ w ∈ (cChanProject c).waiters, w.id = wid ∧
      (w.phase = .parked ∨ w.phase = .preparing ∨ w.phase = .taken) := by
    refine ⟨w, ?_, hwid, hphase⟩
    simpa [cChanProject] using hw
  have hfree' : (cChanProject c).thread.holdingNativeLock = false := by
    simpa [cChanProject] using hfree
  have hstep : ChannelStep (.cancelWaiter wid) (cChanProject c)
      ((cChanProject c).setWaiterPhase wid .cancelled) :=
    ChannelStep.cancelWaiter hfree' hactive
  unfold cChanCancel at h
  dsimp only at h
  simp only [htarget] at h
  simp only [hget, hstate] at h
  injection h with hst hret
  have hproj : cChanProject c' =
      (cChanProject c).setWaiterPhase wid .cancelled := by
    rw [← hst]
    unfold cChanProject ChannelState.setWaiterPhase
    simp [cBufferPayloads]
  refine ⟨[.cancelWaiter wid], ?_, CChanObservationAgrees.cancelNodeReceiver id wid⟩
  rw [hproj]
  exact ChannelTrace.cons hstep (ChannelTrace.nil _)

private theorem cChanStep_finishWakeSender_project {c c' : CChanState}
    (hkind : c.wakeKind = some .senderWake)
    (h : c' = (cChanFinishWake c).state) :
    cChanProject c' = cChanProject c := by
  subst c'
  unfold cChanFinishWake
  rw [hkind]
  dsimp only
  unfold cChanProject
  simp [cBufferPayloads]

private theorem cChanStep_finishWakeDestroy_project {c c' : CChanState}
    (hkind : c.wakeKind = some .destroyWake)
    (h : c' = (cChanFinishWake c).state) :
    cChanProject c' = cChanProject c := by
  subst c'
  unfold cChanFinishWake
  rw [hkind]
  dsimp only
  unfold cChanProject
  simp [cBufferPayloads]

private theorem cChanTrySend_noParked_state {c : CChanState} {pid : PayloadId}
    {credit : CreditId} {nid : NoticeId}
    (hclosed : c.closed = false) (hfull : ¬ cFull c)
    (hrecvEmpty : c.receivers.nodes = []) :
    (cChanTrySend c pid credit nid).state =
      let p := cRingPush c pid
      let g : CChanGhost :=
        { p.ghost with
          committedPayloads := p.ghost.committedPayloads ++ [pid],
          pendingCredits := p.ghost.pendingCredits ++ [credit],
          thread := { p.ghost.thread with
            effectTrace := p.ghost.thread.effectTrace ++ [.nativeLock, .nativeLock] } }
      { p with ghost := g } := by
  unfold cChanTrySend
  have hclF : ¬ c.closed = true := by simp [hclosed]
  rw [if_neg hclF, if_neg hfull, if_pos hrecvEmpty]

private theorem cChanStep_trySendNoParked_refines {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hclosed : c.closed = false) (hfull : ¬ cFull c)
    (hrecvEmpty : c.receivers.nodes = [])
    (hnopark : ∀ w ∈ c.ghost.waiters, w.phase ≠ .parked)
    (hfreshP : pid ∉ c.ghost.committedPayloads)
    (hfreshC : credit ∉ c.ghost.pendingCredits ∧ credit ∉ c.ghost.consumedCredits)
    (h : c' = (cChanTrySend c pid credit nid).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.trySend pid credit nid) aops := by
  let p := cRingPush c pid
  let g : CChanGhost :=
    { p.ghost with
      committedPayloads := p.ghost.committedPayloads ++ [pid],
      pendingCredits := p.ghost.pendingCredits ++ [credit],
      thread := { p.ghost.thread with
        effectTrace := p.ghost.thread.effectTrace ++ [.nativeLock, .nativeLock] } }
  let c1 : CChanState := { p with ghost := g }
  have hc' : c' = c1 := by
    rw [h]
    have hst := cChanTrySend_noParked_state (c := c) (pid := pid)
      (credit := credit) (nid := nid) hclosed hfull hrecvEmpty
    simpa [c1, p, g] using hst
  let s := cChanProject c
  let t1a : ThreadingState := { s.thread with holdingNativeLock := true }
  let t1 : ThreadingState :=
    { t1a with effectTrace := s.thread.effectTrace ++ [.nativeLock] }
  let s1 : ChannelState := { s with thread := t1 }
  let s2 : ChannelState :=
    { s1 with buffer := s1.buffer ++ [pid],
               committedPayloads := s1.committedPayloads ++ [pid],
               retainedCount := s1.retainedCount + 1,
               pendingCredits := s1.pendingCredits ++ [credit] }
  let t3a : ThreadingState := { s2.thread with holdingNativeLock := false }
  let t3 : ThreadingState :=
    { t3a with effectTrace := s2.thread.effectTrace ++ [.nativeLock] }
  let s3 : ChannelState := { s2 with thread := t3 }
  have hcap1 : c.capacity = 1 := hcap.1
  have hlow1 : c.capLow = 1 := hcap.2.1
  have hunbF : c.capUnbounded = false := hcap.2.2.1
  have hsize0 : c.size = 0 := by
    have hnotge : ¬ c.size ≥ c.capLow := fun hge => hfull ⟨hunbF, hge⟩
    omega
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hs1_enter : ChannelStep .enterLock s s1 :=
    ChannelStep.enterLock hfree'
  have hs1_open : s1.phase = .open := by
    simp [s1, s, cChanProject, hclosed]
  have hs1_cap : s1.capacity = 1 := by
    simpa [s1, s, cChanProject] using hcap1
  have hs1_space : s1.buffer.length < s1.capacity := by
    have hlen : s1.buffer.length = c.size := by
      simpa [s1, s, cChanProject] using cBufferPayloads_length hinv
    omega
  have hs1_locked : s1.thread.holdingNativeLock = true := rfl
  have hs1_freshP : pid ∉ s1.committedPayloads := by
    simpa [s1, s, cChanProject] using hfreshP
  have hs1_freshC : credit ∉ s1.pendingCredits ∧
      credit ∉ s1.consumedCredits := by
    simpa [s1, s, cChanProject] using hfreshC
  have hs1_nopark : ∀ w ∈ s1.waiters, w.phase ≠ .parked := by
    simpa [s1, s, cChanProject] using hnopark
  have hcommit : ChannelStep (.commitSendNoParked (WaiterId.mk 0) pid credit) s1 s2 :=
    ChannelStep.commitSendNoParked hs1_open hs1_cap hs1_space hs1_locked
      hs1_freshP hs1_freshC hs1_nopark
  have hs2_locked : s2.thread.holdingNativeLock = true := rfl
  have hexit : ChannelStep .exitLock s2 s3 :=
    ChannelStep.exitLock hs2_locked
  have hproj : cChanProject c1 = s3 := by
    obtain ⟨hcap_p, hlow_p, hunb_p, hcl_p, hdes_p, hghost_p, hsend_p, hrecv_p,
      hnodes_p, hwc_p, hwk_p, hsize_p⟩ := cRingPush_fields c pid
    have hbuf_p : cBufferPayloads (cRingPush c pid) =
        cBufferPayloads c ++ [pid] := cRingPush_buffer hinv hfull pid
    have hg_p : (cRingPush c pid).ghost = c.ghost := hghost_p
    unfold cChanProject
    dsimp only [c1, g, s, t1a, t1, s1, s2, t3a, t3, s3, p, cChanProject]
    simp [hcap_p, hcl_p, hunb_p, hg_p, hbuf_p, hclosed, hfree]
    rw [← hbuf_p]
    apply cBufferPayloads_congr_state <;> rfl
  refine ⟨[.enterLock, .commitSendNoParked (WaiterId.mk 0) pid credit, .exitLock], ?_,
    CChanObservationAgrees.trySendNoParked pid credit nid⟩
  rw [hc', hproj]
  exact ChannelTrace.cons hs1_enter (ChannelTrace.cons hcommit
    (ChannelTrace.cons hexit (ChannelTrace.nil _)))

private theorem cChanStep_trySendWake_refines {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hclosed : c.closed = false) (hfull : ¬ cFull c)
    (hrecvNonEmpty : c.receivers.nodes ≠ [])
    (hrecvNodup : c.receivers.nodes.Nodup)
    (hhasParked : ∃ w ∈ c.ghost.waiters, w.phase = .parked)
    (hfreshP : pid ∉ c.ghost.committedPayloads)
    (hfreshC : credit ∉ c.ghost.pendingCredits ∧ credit ∉ c.ghost.consumedCredits)
    (hfreshN : ∀ n ∈ c.ghost.notices, n.noticeId ≠ nid)
    (hchainEmpty : c.wakeChain = [])
    (hcorr : (cChainDescs c').map CWaitDesc.waiter =
      (capturedOfParkedChannel (cChanProject c).waiters).map DetachedWaiter.waiterId)
    (h : c' = (cChanTrySend c pid credit nid).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.trySend pid credit nid) aops := by
  obtain ⟨w0, hw0, hwph⟩ := hhasParked
  let target := w0.id
  let s := cChanProject c
  let t1a : ThreadingState := { s.thread with holdingNativeLock := true }
  let t1 : ThreadingState :=
    { t1a with effectTrace := s.thread.effectTrace ++ [.nativeLock] }
  let s1 : ChannelState := { s with thread := t1 }
  let targetNotice : ChannelNotice :=
    { noticeId := nid, kind := .wake, payload := some pid,
      waiterIds := s.parkedWaiterIds,
      captured := capturedOfParkedChannel s.waiters,
      status := .detached }
  let s2 : ChannelState :=
    { s1 with buffer := s1.buffer ++ [pid],
               committedPayloads := s1.committedPayloads ++ [pid],
               retainedCount := s1.retainedCount + 1,
               pendingCredits := s1.pendingCredits ++ [credit],
               waiters := s1.waiters.map
                 (fun w => if w.phase = .parked then { w with phase := .taken } else w),
               notices := s1.notices ++ [targetNotice] }
  let t3a : ThreadingState := { s2.thread with holdingNativeLock := false }
  let t3 : ThreadingState :=
    { t3a with effectTrace := s2.thread.effectTrace ++ [.nativeLock] }
  let s3 : ChannelState := { s2 with thread := t3 }
  have hclF : ¬ c.closed = true := by simp [hclosed]
  have hrecvNE : ¬ c.receivers.nodes = [] := hrecvNonEmpty
  have hcap1 : c.capacity = 1 := hcap.1
  have hlow1 : c.capLow = 1 := hcap.2.1
  have hunbF : c.capUnbounded = false := hcap.2.2.1
  have hsize0 : c.size = 0 := by
    have hnotge : ¬ c.size ≥ c.capLow := fun hge => hfull ⟨hunbF, hge⟩
    omega
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hs1_enter : ChannelStep .enterLock s s1 :=
    ChannelStep.enterLock hfree'
  have hs1_open : s1.phase = .open := by
    simp [s1, t1, t1a, s, cChanProject, hclosed]
  have hs1_cap : s1.capacity = 1 := by
    simpa [s1, t1, t1a, s, cChanProject] using hcap1
  have hs1_space : s1.buffer.length < s1.capacity := by
    have hlen : s1.buffer.length = c.size := by
      simpa [s1, t1, t1a, s, cChanProject] using cBufferPayloads_length hinv
    omega
  have hs1_locked : s1.thread.holdingNativeLock = true := rfl
  have hs1_freshP : pid ∉ s1.committedPayloads := by
    simpa [s1, t1, t1a, s, cChanProject] using hfreshP
  have hs1_freshC : credit ∉ s1.pendingCredits ∧
      credit ∉ s1.consumedCredits := by
    simpa [s1, t1, t1a, s, cChanProject] using hfreshC
  have hs1_freshN : ∀ n ∈ s1.notices, n.noticeId ≠ nid := by
    simpa [s1, t1, t1a, s, cChanProject] using hfreshN
  have hs1_hasParked : ∃ w ∈ s1.waiters, w.phase = .parked := by
    refine ⟨w0, ?_, hwph⟩
    simpa [s1, t1, t1a, s, cChanProject] using hw0
  have hs1_targetParked : ∃ w ∈ s1.waiters, w.id = target ∧ w.phase = .parked := by
    refine ⟨w0, ?_, rfl, hwph⟩
    simpa [s1, t1, t1a, s, cChanProject] using hw0
  have hcommit : ChannelStep
      (.commitSend (WaiterId.mk 0) pid credit nid target) s1 s2 :=
    ChannelStep.commitSend hs1_open hs1_cap hs1_space hs1_locked
      hs1_freshN hs1_freshP hs1_freshC hs1_hasParked hs1_targetParked
  have hs2_locked : s2.thread.holdingNativeLock = true := rfl
  have hexit : ChannelStep .exitLock s2 s3 :=
    ChannelStep.exitLock hs2_locked
  have hproj : cChanProject c' = s3 := by
    obtain ⟨hcap_p, hlow_p, hunb_p, hcl_p, hdes_p, hghost_p, hsend_p, hrecv_p,
      hnodes_p, hwc_p, hwk_p, hsize_p⟩ := cRingPush_fields c pid
    have hbuf_p : cBufferPayloads (cRingPush c pid) =
        cBufferPayloads c ++ [pid] := cRingPush_buffer hinv hfull pid
    have hg_p : (cRingPush c pid).ghost = c.ghost := hghost_p
    rw [h]
    unfold cChanTrySend
    rw [if_neg hclF, if_neg hfull, if_neg hrecvNE]
    dsimp only
    unfold cChanProject
    dsimp only [s, t1a, t1, s1, targetNotice, s2, t3a, t3, s3, cChanProject]
    simp [hcap_p, hcl_p, hunb_p, hg_p, hbuf_p, hclosed, hfree,
      capturedOfParkedChannel, ChannelState.parkedWaiterIds]
    rw [← hbuf_p]
    apply cBufferPayloads_congr_state <;> rfl
  refine ⟨[.enterLock, .commitSend (WaiterId.mk 0) pid credit nid target, .exitLock], ?_,
    CChanObservationAgrees.trySendWake pid credit nid target⟩
  rw [hproj]
  exact ChannelTrace.cons hs1_enter (ChannelTrace.cons hcommit
    (ChannelTrace.cons hexit (ChannelTrace.nil _)))

private theorem cBufferPayloads_ne_nil_iff {c : CChanState} :
    cBufferPayloads c ≠ [] ↔ c.ringCap ≠ 0 ∧
      ∃ i, i < c.size ∧
        (match c.ring[(c.head + i) % c.ringCap]? with
         | some (some p) => some p
         | _ => none) ≠ none := by
  constructor
  · intro hne
    unfold cBufferPayloads at hne
    by_cases hrc : c.ringCap = 0
    · simp [hrc] at hne
    · refine ⟨hrc, ?_⟩
      simp only [hrc, if_false] at hne
      cases hlist : (List.range c.size).filterMap (fun i =>
          match c.ring[(c.head + i) % c.ringCap]? with
          | some (some p) => some p
          | _ => none) with
      | nil => rw [hlist] at hne; exact absurd rfl hne
      | cons q rest =>
          have hmem : q ∈ (List.range c.size).filterMap (fun i =>
              match c.ring[(c.head + i) % c.ringCap]? with
              | some (some p) => some p
              | _ => none) := by
            rw [hlist]
            simp
          rcases List.mem_filterMap.mp hmem with ⟨i, hi, hfi⟩
          have hlt : i < c.size := List.mem_range.mp hi
          refine ⟨i, hlt, ?_⟩
          intro hnone
          rw [hnone] at hfi
          cases hfi
  · rintro ⟨hrc, i, hlt, hslot⟩
    unfold cBufferPayloads
    simp only [hrc, if_false]
    have hsome : ∃ p, (match c.ring[(c.head + i) % c.ringCap]? with
        | some (some p) => some p
        | _ => none) = some p := by
      cases hval : (match c.ring[(c.head + i) % c.ringCap]? with
          | some (some p) => some p
          | _ => none) with
      | none => exact absurd hval hslot
      | some p => exact ⟨p, rfl⟩
    rcases hsome with ⟨p, hp⟩
    have hmem : p ∈
        (List.range c.size).filterMap (fun j =>
          match c.ring[(c.head + j) % c.ringCap]? with
          | some (some p) => some p
          | _ => none) := by
      apply List.mem_filterMap.mpr
      exact ⟨i, List.mem_range.mpr hlt, hp⟩
    intro hnil
    rw [hnil] at hmem
    simp at hmem

private theorem cChanStep_closeOpen_refines {c c' : CChanState}
    {nid : NoticeId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
    (hnosettled : c.ghost.closeSettled = false ∨ cBufferPayloads c ≠ [])
    (hfreshN : ∀ n ∈ c.ghost.notices, n.noticeId ≠ nid)
    (hsendersNodup : c.senders.nodes.Nodup)
    (hrecvNodup : c.receivers.nodes.Nodup)
    (h : c' = (cChanClose c nid).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.close nid) aops := by
  let s := cChanProject c
  let s1 : ChannelState :=
    { s with phase := .closing,
             waiters := s.waiters.map
               (fun w => if w.phase = .parked then { w with phase := .taken } else w),
             notices := s.notices ++
               [{ noticeId := nid, kind := .close, payload := none,
                  waiterIds := s.parkedWaiterIds,
                  captured := capturedOfParkedChannel s.waiters,
                  status := .detached }] }
  have hopen : s.phase = .open := by
    simp [s, cChanProject, hclosed]
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hfreshN' : ∀ n ∈ s.notices, n.noticeId ≠ nid := by
    simpa [s, cChanProject] using hfreshN
  have hstep : ChannelStep (.closeChannel nid) s s1 :=
    ChannelStep.closeChannel hopen hfree' hfreshN'
  have hnotsettle : ¬ (c.ghost.closeSettled = true ∧ cBufferPayloads c = []) := by
    rcases hnosettled with h | h
    · intro h'; exact absurd h' (by simp [h])
    · intro h'; exact h h'.2
  have hproj : cChanProject c' = s1 := by
    rw [h]
    unfold cChanClose
    have hpreF : ¬ (c.closed || c.destroyed) = true := by
      simp [hclosed, hdestroyed]
    rw [if_neg hpreF]
    dsimp only
    unfold cChanProject
    dsimp only [s, s1, cChanProject]
    simp [hclosed, hdestroyed, hnotsettle, cBufferPayloads]
    intro hsettled
    have hb : cBufferPayloads c ≠ [] := fun hnil => hnotsettle ⟨hsettled, hnil⟩
    exact (cBufferPayloads_ne_nil_iff).mp hb
  refine ⟨[.closeChannel nid], ?_, CChanObservationAgrees.closeOpen nid⟩
  rw [hproj]
  exact ChannelTrace.cons hstep (ChannelTrace.nil _)

private theorem cChanStep_finishWakeSend_refines {c c' : CChanState}
    {nid : NoticeId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hkind : c.wakeKind = some (.sendWake nid))
    (hpresent : ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .wake ∧
      n.status = .detached)
    (hallowed : ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .wake ∧
      n.status = .detached ∧ ∃ dw ∈ n.captured,
        (cChanProject c).entryOutstandingAllows dw .accepted = true)
    (h : c' = (cChanFinishWake c).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.finishWake (.sendWake nid)) aops := by
  let s := cChanProject c
  let resolveOne : ChannelNotice → ChannelNotice := fun m =>
    if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
      let captured' := s.resolveNoticeEntries m.captured .accepted none
      let status' := if ChannelState.noticeAllDisposed captured'
        then .delivered .accepted else .detached
      { m with captured := captured', status := status' }
    else m
  let routeFlat : ChannelNotice → List (Option OwnerId × ResolutionOutcome) := fun m =>
    if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
      m.captured.filterMap (fun dw =>
        if s.entryOutstandingAllows dw .accepted then
          some (dw.owner, .accepted) else none)
    else []
  let tThread1 : ThreadingState := { s.thread with leanCalls := s.thread.leanCalls + 1 }
  let tThread2 : ThreadingState :=
    { tThread1 with wakeResolutions := s.thread.wakeResolutions + 1 }
  let tThread3 : ThreadingState :=
    { tThread2 with effectTrace := s.thread.effectTrace ++ [.wakeResolve] }
  let t : ChannelState :=
    { s with notices := s.notices.map resolveOne,
             refusedOwnerWakes := s.refusedOwnerWakes +
               (match ResolutionOutcome.accepted with | .strictRefused => 1 | _ => 0),
             resolutionRoute := s.resolutionRoute ++ s.notices.flatMap routeFlat,
             thread := tThread3 }
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hpresent' : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
      n.status = .detached := by
    simpa [s, cChanProject] using hpresent
  have hallowed' : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
      n.status = .detached ∧ ∃ dw ∈ n.captured,
        s.entryOutstandingAllows dw .accepted = true := by
    simpa [s, cChanProject] using hallowed
  have hcleanup : s.resolveNoticeCleanupOk nid .accepted none := by
    simp [ChannelState.resolveNoticeCleanupOk]
  have hstep : ChannelStep (.resolveNotice nid .accepted none) s t := by
    exact ChannelStep.resolveNotice hfree' hpresent' hallowed' hcleanup
  have hproj : cChanProject c' = t := by
    rw [h]
    unfold cChanFinishWake
    rw [hkind]
    dsimp only
    unfold cChanProject
    dsimp only [s, resolveOne, routeFlat, tThread1, tThread2, tThread3, t, cChanProject]
    rfl
  refine ⟨[.resolveNotice nid .accepted none], ?_,
    CChanObservationAgrees.finishWakeSend nid⟩
  rw [hproj]
  exact ChannelTrace.cons hstep (ChannelTrace.nil _)

private theorem cBool_eq_true_of_ne_false {b : Bool} (h : ¬ b = false) : b = true := by
  cases b <;> simp_all

private theorem cList_eq_singleton_of_length_one {α : Type} {l : List α}
    (h : l.length = 1) : ∃ x, l = [x] := by
  cases l with
  | nil => simp at h
  | cons x xs =>
      cases xs with
      | nil => exact ⟨x, rfl⟩
      | cons y ys => simp at h

private def cTryRecvPopCore (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    CChanState :=
  let waited := c.ghost.waiters ++
    [{ id := wid, owner := none, generation := Generation.mk 0,
       phase := .done, policy := .strict }]
  let ghosts := { c.ghost with
    deliveredPayloads := c.ghost.deliveredPayloads ++ [(p, wid)],
    pendingCredits := c.ghost.pendingCredits.tail,
    consumedCredits := c.ghost.consumedCredits ++ c.ghost.pendingCredits.take 1,
    waiters := waited }
  let c0 := { cRingPop c with ghost := ghosts }
  let nodes' := c0.nodes.map (fun n =>
    if n.id ∈ c.senders.nodes then
      { n with state := .taken, linked := false, ownerLockHeld := false,
               detachedWaiter := n.waiter, waiter := none }
    else n)
  { c0 with nodes := nodes',
            senders := c0.senders.empty,
            wakeChain := c0.wakeChain ++ c.senders.nodes,
            wakeKind :=
              if c.senders.nodes = [] then c0.wakeKind else some .senderWake }

private theorem cTryRecvPopState_eq (c : CChanState) (p : PayloadId) (wid : WaiterId) :
    cTryRecvPopState c p wid =
      { cTryRecvPopCore c p wid with
        ghost := cGhostSettled
          (c.closed && cSettleConditionsBool (cTryRecvPopCore c p wid))
          (cTryRecvPopCore c p wid).ghost } := rfl

private theorem cBufferPayloads_ghost_update (c : CChanState) (g : CChanGhost) :
    cBufferPayloads { c with ghost := g } = cBufferPayloads c := by
  apply cBufferPayloads_congr_state <;> rfl

private theorem cGhostSettled_preserve (b : Bool) (g : CChanGhost) :
    (cGhostSettled b g).committedPayloads = g.committedPayloads ∧
    (cGhostSettled b g).generationCounter = g.generationCounter ∧
    (cGhostSettled b g).waiters = g.waiters ∧
    (cGhostSettled b g).notices = g.notices ∧
    (cGhostSettled b g).stoppedOwners = g.stoppedOwners ∧
    (cGhostSettled b g).refusedOwnerWakes = g.refusedOwnerWakes ∧
    (cGhostSettled b g).resolutionRoute = g.resolutionRoute ∧
    (cGhostSettled b g).thread = g.thread ∧
    (cGhostSettled b g).deliveredPayloads = g.deliveredPayloads ∧
    (cGhostSettled b g).pendingCredits = g.pendingCredits ∧
    (cGhostSettled b g).consumedCredits = g.consumedCredits := by
  unfold cGhostSettled
  cases b <;> simp

private theorem cSettleConditions_parts {c : CChanState}
    (h : cSettleConditions c = true) :
    c.closed = true ∧ c.size = 0 ∧ c.ghost.pendingCredits = [] ∧
    (∀ n ∈ c.ghost.notices, n.status ≠ .detached ∧
      ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true) ∧
    (∀ w ∈ c.ghost.waiters,
      w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken) := by
  unfold cSettleConditions cSettleConditionsBool at h
  simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at h
  rcases h with ⟨⟨⟨⟨hcl, hsz⟩, hpend⟩, hnots⟩, hwaits⟩
  exact ⟨hcl, hsz, hpend, hnots, hwaits⟩

private theorem cTryRecvPopCore_fields (c : CChanState) (pid : PayloadId) (wid : WaiterId) :
    (cTryRecvPopCore c pid wid).closed = c.closed ∧
    (cTryRecvPopCore c pid wid).ghost.deliveredPayloads =
      c.ghost.deliveredPayloads ++ [(pid, wid)] ∧
    (cTryRecvPopCore c pid wid).ghost.pendingCredits =
      c.ghost.pendingCredits.tail ∧
    (cTryRecvPopCore c pid wid).ghost.consumedCredits =
      c.ghost.consumedCredits ++ c.ghost.pendingCredits.take 1 ∧
    (cTryRecvPopCore c pid wid).ghost.waiters = c.ghost.waiters ++
      [{ id := wid, owner := none, generation := Generation.mk 0,
         phase := .done, policy := .strict }] ∧
    (cTryRecvPopCore c pid wid).ghost.notices = c.ghost.notices ∧
    (cTryRecvPopCore c pid wid).ghost.committedPayloads =
      c.ghost.committedPayloads ∧
    (cTryRecvPopCore c pid wid).ghost.generationCounter =
      c.ghost.generationCounter ∧
    (cTryRecvPopCore c pid wid).ghost.stoppedOwners = c.ghost.stoppedOwners ∧
    (cTryRecvPopCore c pid wid).ghost.refusedOwnerWakes =
      c.ghost.refusedOwnerWakes ∧
    (cTryRecvPopCore c pid wid).ghost.resolutionRoute =
      c.ghost.resolutionRoute ∧
    (cTryRecvPopCore c pid wid).ghost.thread = c.ghost.thread ∧
    (cTryRecvPopCore c pid wid).ghost.closeSettled = c.ghost.closeSettled ∧
    (cTryRecvPopCore c pid wid).capacity = c.capacity ∧
    cBufferPayloads (cTryRecvPopCore c pid wid) = cBufferPayloads (cRingPop c) := by
  unfold cTryRecvPopCore
  dsimp only
  refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_⟩
  apply cBufferPayloads_congr_state <;> rfl

private theorem cChanStep_tryRecvValue_refines {c c' : CChanState}
    {pid : PayloadId} {wid : WaiterId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hsize : 0 < c.size)
    (hhead : (c.ring[c.head]?).join = some pid)
    (hfreshW : ∀ w ∈ c.ghost.waiters, w.id ≠ wid)
    (hsendersNodup : c.senders.nodes.Nodup)
    (holdSettled : c.ghost.closeSettled = false)
    (hsettled : c'.ghost.closeSettled = false)
    (h : c' = (cChanTryRecv c wid).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.tryRecv wid) aops := by
  let s := cChanProject c
  let gen0 : Generation := Generation.mk 0
  let newWaiter : ChannelWaiter :=
    { id := wid, owner := none, generation := gen0, phase := .preparing, policy := .strict }
  let doneWaiter : ChannelWaiter :=
    { id := wid, owner := none, generation := gen0, phase := .done, policy := .strict }
  let s1 : ChannelState := { s with waiters := s.waiters ++ [newWaiter] }
  let filterW : ChannelWaiter → ChannelWaiter := fun w =>
    if w.id = wid then { w with phase := .done } else w
  let s2 : ChannelState :=
    { s1 with buffer := s1.buffer.filter (fun p => decide (p ≠ pid)),
               deliveredPayloads := s1.deliveredPayloads ++ [(pid, wid)],
               pendingCredits := [],
               consumedCredits := s1.consumedCredits ++ s1.pendingCredits,
               waiters := s1.waiters.map filterW }
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        rcases hinv.destroyed_shape hd with ⟨_, hs, _⟩
        omega
  have hunbF : c.capUnbounded = false := hcap.2.2.1
  have hlow1 : c.capLow = 1 := hcap.2.1
  have hsize_le : c.size ≤ c.capLow := hinv.cap_bound hunbF
  have hsize1 : c.size = 1 := by omega
  have hbuf_len : (cBufferPayloads c).length = 1 := by
    rw [cBufferPayloads_length hinv, hsize1]
  have hbuf_ne : cBufferPayloads c ≠ [] := by
    intro hnil
    rw [hnil] at hbuf_len
    simp at hbuf_len
  obtain ⟨p0, rest, hpidrest, hheadp⟩ := cBufferPayloads_head hinv hsize
  have hp0 : p0 = pid := by
    rw [hhead] at hheadp
    injection hheadp with hEq
    exact hEq.symm
  subst p0
  have hbufNodup : (cBufferPayloads c).Nodup := by
    have hperm := hinv.buffer_partition hdestroyed
    have hnd := (List.Perm.nodup_iff hperm).mp hinv.committed_nodup
    exact (List.nodup_append.mp hnd).1
  rw [hpidrest, List.nodup_cons] at hbufNodup
  have hpidnotin : pid ∉ rest := hbufNodup.1
  have hrestNodup : rest.Nodup := hbufNodup.2
  have hfilterRest : rest.filter (fun p => decide (p ≠ pid)) = rest := by
    rw [List.filter_eq_self]
    intro x hx
    have hxne : x ≠ pid := fun heq => hpidnotin (heq ▸ hx)
    simp [hxne]
  have hfilterBuf : (cBufferPayloads c).filter (fun p => decide (p ≠ pid)) = rest := by
    rw [hpidrest]
    have hstep : (pid :: rest).filter (fun p => decide (p ≠ pid)) =
        rest.filter (fun p => decide (p ≠ pid)) := by
      simp [List.filter_cons]
    rw [hstep, hfilterRest]
  have hpend_len : c.ghost.pendingCredits.length = c.size :=
    hinv.credit_buffer_cover hdestroyed
  have hpend_len1 : c.ghost.pendingCredits.length = 1 := by
    rw [hpend_len, hsize1]
  obtain ⟨cred, hpend⟩ := cList_eq_singleton_of_length_one hpend_len1
  have hphaseAdmit : s.phase = .open ∨ (s.phase = .closing ∧ s.buffer ≠ []) := by
    unfold s cChanProject
    by_cases hc : c.closed = false
    · simp [hc]
    · have hcT : c.closed = true := cBool_eq_true_of_ne_false hc
      have hbufNE : cBufferPayloads c ≠ [] := hbuf_ne
      simp [hcT, hbufNE]
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hfreshW' : ∀ w ∈ s.waiters, w.id ≠ wid := by
    simpa [s, cChanProject] using hfreshW
  have hownerLive : s.ownerLiveBool none = true := by
    simp [ChannelState.ownerLiveBool]
  have hstep1 : ChannelStep (.registerFreshConsumer wid none gen0) s s1 :=
    ChannelStep.registerFreshConsumer hfree' hphaseAdmit hfreshW' hownerLive
  have hfree1 : s1.thread.holdingNativeLock = false := by
    simpa [s1] using hfree'
  have hopenOrClosing : s1.phase = .open ∨ s1.phase = .closing := by
    rcases hphaseAdmit with h | ⟨h, _⟩
    · left; simpa [s1, h]
    · right; simpa [s1, h]
  have hinBuf : pid ∈ s1.buffer := by
    have hb : s1.buffer = pid :: rest := by
      simpa [s1, s, cChanProject] using hpidrest
    rw [hb]
    simp
  have hbufSingleton : s1.buffer.length = 1 := by
    have hlen : s1.buffer.length = c.size := by
      simpa [s1, s, cChanProject] using cBufferPayloads_length hinv
    rw [hlen, hsize1]
  have hcreditPending : s1.pendingCredits ≠ [] := by
    have hp : s1.pendingCredits = [cred] := by
      simpa [s1, s, cChanProject] using hpend
    rw [hp]
    simp
  have hcreditSingleton : s1.pendingCredits.length = 1 := by
    have hp : s1.pendingCredits = [cred] := by
      simpa [s1, s, cChanProject] using hpend
    rw [hp]
    simp
  have hfreshAuth : s1.FreshAccess wid := by
    unfold ChannelState.FreshAccess ChannelState.freshAccessBool
    rw [List.any_eq_true]
    refine ⟨newWaiter, ?_, ?_⟩
    · simp [s1, newWaiter]
    · simp [newWaiter, ChannelState.ownerLiveBool]
  have hstep2 : ChannelStep (.takeFreshPayload pid wid) s1 s2 :=
    ChannelStep.takeFreshPayload hfree1 hopenOrClosing hinBuf hbufSingleton
      hcreditPending hcreditSingleton hfreshAuth
  have hc'def : c' = cTryRecvPopState c pid wid := by
    rw [h]
    unfold cChanTryRecv
    have hsz : ¬ c.size = 0 := by omega
    rw [if_neg hsz]
    rw [hhead]
  have hbuf_core : cBufferPayloads (cTryRecvPopCore c pid wid) = rest := by
    have h1 : cBufferPayloads (cTryRecvPopCore c pid wid) =
        cBufferPayloads (cRingPop c) := by
      unfold cTryRecvPopCore
      dsimp only
      apply cBufferPayloads_congr_state <;> rfl
    rw [h1]
    have hrb := cRingPop_buffer hinv hsize pid hhead
    rw [hpidrest] at hrb
    injection hrb with hp hEq
    exact hEq.symm
  have hset : (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid)) = false := by
    have hpclose : (cTryRecvPopState c pid wid).ghost.closeSettled = false := by
      rw [← hc'def]; exact hsettled
    rw [cTryRecvPopState_eq, cGhostSettled_closeSettled] at hpclose
    cases hv : (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid)) with
    | false => rfl
    | true =>
        rw [hv] at hpclose
        simp [holdSettled] at hpclose
  have hwaiters_expr : (c.ghost.waiters ++ [newWaiter]).map filterW =
      c.ghost.waiters ++ [doneWaiter] := by
    have hmapOld : c.ghost.waiters.map filterW = c.ghost.waiters := by
      have h := cMap_congr_mem filterW id c.ghost.waiters (fun w hw => by
        have hwne : w.id ≠ wid := hfreshW w hw
        simp [filterW, hwne])
      simpa using h
    have hfilterNew : filterW newWaiter = doneWaiter := by
      simp [filterW, newWaiter, doneWaiter]
    simp [List.map_append, hmapOld, hfilterNew]
  have hwaiters_s2 : s2.waiters = c.ghost.waiters ++ [doneWaiter] := by
    have hs : s2.waiters = (c.ghost.waiters ++ [newWaiter]).map filterW := by
      simp [s2, s1, s, cChanProject]
    rw [hs, hwaiters_expr]
  have hbuf_ring : cBufferPayloads (cRingPop c) = rest := by
    obtain ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, _, hbuf1⟩ :=
      cTryRecvPopCore_fields c pid wid
    rw [← hbuf1]
    exact hbuf_core
  have hproj : cChanProject c' = s2 := by
    rw [hc'def, cTryRecvPopState_eq]
    unfold cChanProject cGhostSettled
    dsimp only
    rw [hset]
    simp only [Bool.false_eq_true, if_false]
    change cChanProject (cTryRecvPopCore c pid wid) = s2
    rcases cTryRecvPopCore_fields c pid wid with
      ⟨hcl, hdel, hpen, hcon, hwai, hnot, hcom, hgen, hstop, href, hres, hthr,
        hsett, hcap, hbuf⟩
    unfold cChanProject
    dsimp only [cChanProject, s, s1, s2, filterW]
    rw [hcl, hsett, hcap, hbuf, hbuf_ring, hdel, hpen, hcon, hwai, hnot, hcom, hgen,
      hstop, href, hres, hthr, holdSettled, hpend, hfilterBuf, hwaiters_expr]
    simp [cBufferPayloads, doneWaiter, gen0]
  refine ⟨[.registerFreshConsumer wid none gen0, .takeFreshPayload pid wid], ?_,
    CChanObservationAgrees.tryRecvValue pid wid gen0⟩
  rw [hproj]
  exact ChannelTrace.cons hstep1 (ChannelTrace.cons hstep2 (ChannelTrace.nil _))

private theorem cChanStep_tryRecvValueSettle_refines {c c' : CChanState}
    {pid : PayloadId} {wid : WaiterId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hsize : 0 < c.size)
    (hhead : (c.ring[c.head]?).join = some pid)
    (hfreshW : ∀ w ∈ c.ghost.waiters, w.id ≠ wid)
    (hsendersNodup : c.senders.nodes.Nodup)
    (hclosed : c.closed = true)
    (hsettled : c'.ghost.closeSettled = true)
    (hsettle : cSettleConditions c' = true)
    (h : c' = (cChanTryRecv c wid).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
        CChanObservationAgrees (.tryRecv wid) aops := by
  let s := cChanProject c
  let gen0 : Generation := Generation.mk 0
  let newWaiter : ChannelWaiter :=
    { id := wid, owner := none, generation := gen0, phase := .preparing, policy := .strict }
  let doneWaiter : ChannelWaiter :=
    { id := wid, owner := none, generation := gen0, phase := .done, policy := .strict }
  let s1 : ChannelState := { s with waiters := s.waiters ++ [newWaiter] }
  let filterW : ChannelWaiter → ChannelWaiter := fun w =>
    if w.id = wid then { w with phase := .done } else w
  let s2 : ChannelState :=
    { s1 with buffer := s1.buffer.filter (fun p => decide (p ≠ pid)),
               deliveredPayloads := s1.deliveredPayloads ++ [(pid, wid)],
               pendingCredits := [],
               consumedCredits := s1.consumedCredits ++ s1.pendingCredits,
               waiters := s1.waiters.map filterW }
  let s3 : ChannelState := { s2 with phase := .closed, closed := true }
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        rcases hinv.destroyed_shape hd with ⟨_, hs, _⟩
        omega
  have hunbF : c.capUnbounded = false := hcap.2.2.1
  have hlow1 : c.capLow = 1 := hcap.2.1
  have hsize_le : c.size ≤ c.capLow := hinv.cap_bound hunbF
  have hsize1 : c.size = 1 := by omega
  have hbuf_len : (cBufferPayloads c).length = 1 := by
    rw [cBufferPayloads_length hinv, hsize1]
  have hbuf_ne : cBufferPayloads c ≠ [] := by
    intro hnil
    rw [hnil] at hbuf_len
    simp at hbuf_len
  obtain ⟨p0, rest, hpidrest, hheadp⟩ := cBufferPayloads_head hinv hsize
  have hp0 : p0 = pid := by
    rw [hhead] at hheadp
    injection hheadp with hEq
    exact hEq.symm
  subst p0
  have hrest_nil : rest = [] := by
    have hlen : (pid :: rest).length = 1 := by
      rw [← hpidrest]
      exact hbuf_len
    rw [List.length_cons] at hlen
    have hlen2 : rest.length = 0 := by omega
    exact List.length_eq_zero_iff.mp hlen2
  have hbufNodup : (cBufferPayloads c).Nodup := by
    have hperm := hinv.buffer_partition hdestroyed
    have hnd := (List.Perm.nodup_iff hperm).mp hinv.committed_nodup
    exact (List.nodup_append.mp hnd).1
  rw [hpidrest, List.nodup_cons] at hbufNodup
  have hpidnotin : pid ∉ rest := hbufNodup.1
  have hfilterRest : rest.filter (fun p => decide (p ≠ pid)) = rest := by
    rw [List.filter_eq_self]
    intro x hx
    have hxne : x ≠ pid := fun heq => hpidnotin (heq ▸ hx)
    simp [hxne]
  have hfilterBuf : (cBufferPayloads c).filter (fun p => decide (p ≠ pid)) = rest := by
    rw [hpidrest]
    have hstep : (pid :: rest).filter (fun p => decide (p ≠ pid)) =
        rest.filter (fun p => decide (p ≠ pid)) := by
      simp [List.filter_cons]
    rw [hstep, hfilterRest]
  have hpend_len : c.ghost.pendingCredits.length = c.size :=
    hinv.credit_buffer_cover hdestroyed
  have hpend_len1 : c.ghost.pendingCredits.length = 1 := by
    rw [hpend_len, hsize1]
  obtain ⟨cred, hpend⟩ := cList_eq_singleton_of_length_one hpend_len1
  have hphase_s : s.phase = .closing := by
    have hbufNE : cBufferPayloads c ≠ [] := hbuf_ne
    unfold s cChanProject
    simp [hclosed, hbufNE]
  have hphaseAdmit : s.phase = .open ∨ (s.phase = .closing ∧ s.buffer ≠ []) := by
    refine Or.inr ⟨hphase_s, ?_⟩
    simpa [s, cChanProject] using hbuf_ne
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hfreshW' : ∀ w ∈ s.waiters, w.id ≠ wid := by
    simpa [s, cChanProject] using hfreshW
  have hownerLive : s.ownerLiveBool none = true := by
    simp [ChannelState.ownerLiveBool]
  have hstep1 : ChannelStep (.registerFreshConsumer wid none gen0) s s1 :=
    ChannelStep.registerFreshConsumer hfree' hphaseAdmit hfreshW' hownerLive
  have hfree1 : s1.thread.holdingNativeLock = false := by
    simpa [s1] using hfree'
  have hopenOrClosing : s1.phase = .open ∨ s1.phase = .closing := by
    refine Or.inr ?_
    simpa [s1] using hphase_s
  have hinBuf : pid ∈ s1.buffer := by
    have hb : s1.buffer = pid :: rest := by
      simpa [s1, s, cChanProject] using hpidrest
    rw [hb]
    simp
  have hbufSingleton : s1.buffer.length = 1 := by
    have hlen : s1.buffer.length = c.size := by
      simpa [s1, s, cChanProject] using cBufferPayloads_length hinv
    rw [hlen, hsize1]
  have hcreditPending : s1.pendingCredits ≠ [] := by
    have hp : s1.pendingCredits = [cred] := by
      simpa [s1, s, cChanProject] using hpend
    rw [hp]
    simp
  have hcreditSingleton : s1.pendingCredits.length = 1 := by
    have hp : s1.pendingCredits = [cred] := by
      simpa [s1, s, cChanProject] using hpend
    rw [hp]
    simp
  have hfreshAuth : s1.FreshAccess wid := by
    unfold ChannelState.FreshAccess ChannelState.freshAccessBool
    rw [List.any_eq_true]
    refine ⟨newWaiter, ?_, ?_⟩
    · simp [s1, newWaiter]
    · simp [newWaiter, ChannelState.ownerLiveBool]
  have hstep2 : ChannelStep (.takeFreshPayload pid wid) s1 s2 :=
    ChannelStep.takeFreshPayload hfree1 hopenOrClosing hinBuf hbufSingleton
      hcreditPending hcreditSingleton hfreshAuth
  have hc'def : c' = cTryRecvPopState c pid wid := by
    rw [h]
    unfold cChanTryRecv
    have hsz : ¬ c.size = 0 := by omega
    rw [if_neg hsz]
    rw [hhead]
  rcases cTryRecvPopCore_fields c pid wid with
    ⟨hcl, hdel, hpen, hcon, hwai, hnot, hcom, hgen, hstop, href, hres, hthr,
      hsett, hcap_core, hbuf_core_ring⟩
  have hbuf_core : cBufferPayloads (cTryRecvPopCore c pid wid) = rest := by
    rw [hbuf_core_ring]
    have hrb := cRingPop_buffer hinv hsize pid hhead
    rw [hpidrest] at hrb
    injection hrb with hp hEq
    exact hEq.symm
  have hbuf_ring : cBufferPayloads (cRingPop c) = rest := by
    rw [← hbuf_core_ring]
    exact hbuf_core
  have hparts := cSettleConditions_parts hsettle
  rcases hparts with ⟨hcl_set, hsz_set, hpen_set, hnots_set, hwaits_set⟩
  let core := cTryRecvPopCore c pid wid
  let cond := c.closed && cSettleConditionsBool core
  have hgs := cGhostSettled_preserve cond core.ghost
  rcases hgs with ⟨hgcomm, hggen, hgwai, hgnot, hgstop, hgref, hgres, hgthr,
    hgdel, hgpen, hgcon⟩
  have hc'_closed : c'.closed = true := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change core.closed = true
    rw [hcl, hclosed]
  have hc'_cap : c'.capacity = c.capacity := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change core.capacity = c.capacity
    exact hcap_core
  have hc'_buffer : cBufferPayloads c' = [] := by
    have h1 : cBufferPayloads c' = cBufferPayloads core := by
      rw [hc'def, cTryRecvPopState_eq]
      apply cBufferPayloads_ghost_update
    rw [h1, hbuf_core, hrest_nil]
  have hc'_deliv : c'.ghost.deliveredPayloads =
      c.ghost.deliveredPayloads ++ [(pid, wid)] := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).deliveredPayloads = _
    rw [hgdel]
    exact hdel
  have hc'_pending : c'.ghost.pendingCredits = [] := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).pendingCredits = _
    rw [hgpen]
    change core.ghost.pendingCredits = []
    rw [hpen]
    simp [hpend]
  have hc'_consumed : c'.ghost.consumedCredits =
      c.ghost.consumedCredits ++ [cred] := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).consumedCredits = _
    rw [hgcon]
    change core.ghost.consumedCredits = _
    rw [hcon]
    simp [hpend]
  have hc'_waiters : c'.ghost.waiters = c.ghost.waiters ++ [doneWaiter] := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).waiters = _
    rw [hgwai]
    change core.ghost.waiters = _
    rw [hwai]
  have hc'_notices : c'.ghost.notices = c.ghost.notices := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).notices = _
    rw [hgnot]
    exact hnot
  have hc'_committed : c'.ghost.committedPayloads = c.ghost.committedPayloads := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).committedPayloads = _
    rw [hgcomm]
    exact hcom
  have hc'_gen : c'.ghost.generationCounter = c.ghost.generationCounter := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).generationCounter = _
    rw [hggen]
    exact hgen
  have hc'_stopped : c'.ghost.stoppedOwners = c.ghost.stoppedOwners := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).stoppedOwners = _
    rw [hgstop]
    exact hstop
  have hc'_refused : c'.ghost.refusedOwnerWakes = c.ghost.refusedOwnerWakes := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).refusedOwnerWakes = _
    rw [hgref]
    exact href
  have hc'_route : c'.ghost.resolutionRoute = c.ghost.resolutionRoute := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).resolutionRoute = _
    rw [hgres]
    exact hres
  have hc'_thread : c'.ghost.thread = c.ghost.thread := by
    rw [hc'def, cTryRecvPopState_eq]
    dsimp only
    change (cGhostSettled cond core.ghost).thread = _
    rw [hgthr]
    exact hthr
  have hs2_notices : s2.notices = c'.ghost.notices := by
    rw [hc'_notices]
    simp [s2, s1, s, cChanProject]
  have hs2_notdet : ∀ n ∈ s2.notices, n.status ≠ .detached := by
    intro n hn
    rw [hs2_notices] at hn
    exact (hnots_set n hn).1
  have hs2_entries : ChannelState.noticeEntriesDisposed s2 := by
    intro n hn hnd dw hdw
    rw [hs2_notices] at hn
    exact (hnots_set n hn).2 dw hdw
  have hwaiters_expr : (c.ghost.waiters ++ [newWaiter]).map filterW =
      c.ghost.waiters ++ [doneWaiter] := by
    have hmapOld : c.ghost.waiters.map filterW = c.ghost.waiters := by
      have hh := cMap_congr_mem filterW id c.ghost.waiters (fun w hw => by
        have hwne : w.id ≠ wid := hfreshW w hw
        simp [filterW, hwne])
      simpa using hh
    have hfilterNew : filterW newWaiter = doneWaiter := by
      simp [filterW, newWaiter, doneWaiter]
    simp [List.map_append, hmapOld, hfilterNew]
  have hwaiters_s2 : s2.waiters = c.ghost.waiters ++ [doneWaiter] := by
    have hs : s2.waiters = (c.ghost.waiters ++ [newWaiter]).map filterW := by
      simp [s2, s1, s, cChanProject]
    rw [hs, hwaiters_expr]
  have hs2_waiters : s2.waiters = c'.ghost.waiters := by
    rw [hwaiters_s2, hc'_waiters]
  have hs2_nowait : ∀ w ∈ s2.waiters,
      w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken := by
    intro w hw
    rw [hs2_waiters] at hw
    exact hwaits_set w hw
  have hs2_phase : s2.phase = .closing := by
    simp [s2, s1, hphase_s]
  have hs2_buffer : s2.buffer = [] := by
    have hb : s2.buffer = rest := by
      change (cBufferPayloads c).filter (fun p => decide (p ≠ pid)) = rest
      exact hfilterBuf
    rw [hb, hrest_nil]
  have hs2_pending : s2.pendingCredits = [] := rfl
  have hstep3 : ChannelStep .settleClose s2 s3 :=
    ChannelStep.settleClose hs2_phase hs2_buffer hs2_pending hs2_notdet
      hs2_entries hs2_nowait
  have hproj : cChanProject c' = s3 := by
    unfold cChanProject
    dsimp only [s3, s2, s1, s, cChanProject, filterW]
    rw [hc'_cap, hc'_closed, hc'_buffer, hc'_committed, hc'_deliv,
      hc'_pending, hc'_consumed, hc'_waiters, hc'_notices, hc'_gen,
      hc'_stopped, hc'_refused, hc'_route, hc'_thread, hfilterBuf,
      hwaiters_expr, hpend, hrest_nil]
    simp [hc'_closed, hsettled, doneWaiter, newWaiter, gen0]
  refine ⟨[.registerFreshConsumer wid none gen0, .takeFreshPayload pid wid,
    .settleClose], ?_, CChanObservationAgrees.tryRecvValueSettle pid wid gen0⟩
  rw [hproj]
  exact ChannelTrace.cons hstep1 (ChannelTrace.cons hstep2
    (ChannelTrace.cons hstep3 (ChannelTrace.nil _)))

private def cFinishCloseWaiters (c : CChanState) (nid : NoticeId) : List ChannelWaiter :=
  (cChanProject c).waiters.map (fun w =>
    match (cChanProject c).notices.find? (fun m => m.noticeId = nid) with
    | some m =>
        if w.id ∈ m.captured.map DetachedWaiter.waiterId then
          if w.phase = .taken ∨ w.phase = .parked then
            { w with phase := .closed }
          else w
        else w
    | none => w)

private def cFinishCloseNotices (c : CChanState) (nid : NoticeId) : List ChannelNotice :=
  (cChanProject c).notices.map (fun m =>
    if m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached then
      let m1 : ChannelNotice := { m with status := .retired }
      { m1 with captured := retireDetachedEntries m.captured }
    else m)

private def cFinishCloseThread (c : CChanState) (nid : NoticeId) : ThreadingState :=
  let t0 := (cChanProject c).thread
  let t1 : ThreadingState := { t0 with leanCalls := t0.leanCalls + 1 }
  let t2 : ThreadingState := { t1 with wakeResolutions := t0.wakeResolutions + 1 }
  { t2 with effectTrace := t0.effectTrace ++ [.wakeResolve] }

private def cFinishCloseGhost (c : CChanState) (nid : NoticeId) : CChanGhost :=
  let g0 : CChanGhost := { c.ghost with waiters := cFinishCloseWaiters c nid }
  let g1 : CChanGhost := { g0 with notices := cFinishCloseNotices c nid }
  { g1 with thread := cFinishCloseThread c nid }

private def cFinishCloseState (c : CChanState) (nid : NoticeId) : CChanState :=
  { cFinishWakeBase c with ghost := cFinishCloseGhost c nid }

private def cFinishCloseDeliver (c : CChanState) (nid : NoticeId) : ChannelState :=
  let s := cChanProject c
  let s1 : ChannelState := { s with waiters := cFinishCloseWaiters c nid }
  let s2 : ChannelState := { s1 with notices := cFinishCloseNotices c nid }
  { s2 with thread := cFinishCloseThread c nid }

private theorem cChanFinishWake_close_form (c : CChanState) (nid : NoticeId)
    (hkind : c.wakeKind = some (.closeWake nid)) :
    cChanFinishWake c =
      let c1 := cFinishCloseState c nid
      let c2 := if c.closed && cSettleConditionsBool c1 then
          { c1 with ghost := { c1.ghost with closeSettled := true } } else c1
      { state := c2, wakes := cChainDescs c } := by
  unfold cChanFinishWake cFinishCloseState cFinishCloseGhost cFinishCloseWaiters
    cFinishCloseNotices cFinishCloseThread cFinishWakeBase cFinishWakeNode
  rw [hkind]

private theorem cChanProject_cFinishCloseState (c : CChanState) (nid : NoticeId) :
    cChanProject (cFinishCloseState c nid) = cFinishCloseDeliver c nid := by
  unfold cChanProject cFinishCloseState cFinishCloseDeliver cFinishCloseGhost
    cFinishWakeBase cFinishCloseWaiters cFinishCloseNotices cFinishCloseThread
  dsimp only
  rfl

private theorem cChanProject_ghost_closeSettled_true {d : CChanState}
    (h : d.ghost.closeSettled = true) :
    cChanProject { d with ghost := { d.ghost with closeSettled := true } } =
      cChanProject d := by
  have hbuf : cBufferPayloads { d with ghost := { d.ghost with closeSettled := true } } =
      cBufferPayloads d := by
    apply cBufferPayloads_congr_state <;> rfl
  unfold cChanProject
  dsimp only
  rw [hbuf]
  simp [h]

private theorem cChanProject_ghost_settle_closed {d : CChanState}
    (hcl : d.closed = true) (hbuf : cBufferPayloads d = []) :
    cChanProject { d with ghost := { d.ghost with closeSettled := true } } =
      { cChanProject d with phase := .closed, closed := true } := by
  have hbuf' : cBufferPayloads { d with ghost := { d.ghost with closeSettled := true } } =
      cBufferPayloads d := by
    apply cBufferPayloads_congr_state <;> rfl
  unfold cChanProject
  dsimp only
  rw [hbuf', hcl, hbuf]
  simp

private theorem cChanStep_finishWakeClose_refines {c c' : CChanState} {nid : NoticeId}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hfree : c.ghost.thread.holdingNativeLock = false)
    (hkind : c.wakeKind = some (.closeWake nid))
    (hpresent : ∃ n ∈ c.ghost.notices, n.noticeId = nid ∧ n.kind = .close ∧
      n.status = .detached)
    (h : c' = (cChanFinishWake c).state) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
      CChanObservationAgrees (.finishWake (.closeWake nid)) aops := by
  let s := cChanProject c
  let t := cFinishCloseDeliver c nid
  have hfree' : s.thread.holdingNativeLock = false := by
    simpa [s, cChanProject] using hfree
  have hpresent' : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .close ∧
      n.status = .detached := by
    simpa [s, cChanProject] using hpresent
  have hdeliver : ChannelStep (.deliverCloseNotice nid) s t :=
    ChannelStep.deliverCloseNotice hfree' hpresent'
  have hproj_base : cChanProject (cFinishCloseState c nid) = t :=
    cChanProject_cFinishCloseState c nid
  have hclosed_c : c.closed = true := by
    rcases hpresent with ⟨n0, hn0, hmid, hk, hs⟩
    have hany : c.ghost.notices.any (fun m => m.kind = .close) = true := by
      rw [List.any_eq_true]
      exact ⟨n0, hn0, by simp [hk]⟩
    exact hinv.close_notice_sound hany
  by_cases hold : c.ghost.closeSettled = true
  · have hproj : cChanProject c' = t := by
      rw [h, cChanFinishWake_close_form c nid hkind]
      dsimp only
      let c1 := cFinishCloseState c nid
      by_cases hcond : (c.closed && cSettleConditionsBool c1) = true
      · rw [if_pos hcond]
        have hc1set : c1.ghost.closeSettled = true := by
          simp [c1, cFinishCloseState, cFinishCloseGhost, cFinishWakeBase, hold]
        rw [cChanProject_ghost_closeSettled_true hc1set]
        exact hproj_base
      · rw [if_neg hcond]
        exact hproj_base
    refine ⟨[.deliverCloseNotice nid], ?_, CChanObservationAgrees.finishWakeClose nid⟩
    rw [hproj]
    exact ChannelTrace.cons hdeliver (ChannelTrace.nil _)
  · let c1 := cFinishCloseState c nid
    by_cases hcond : (c.closed && cSettleConditionsBool c1) = true
    · have hcond' : c.closed = true ∧ cSettleConditions c1 = true := by
        rw [Bool.and_eq_true] at hcond
        exact ⟨hcond.1, by simpa [cSettleConditions] using hcond.2⟩
      have hqparts := cSettleConditions_parts hcond'.2
      rcases hqparts with ⟨h1cl, h1sz, h1pend, h1nots, h1waits⟩
      have holdF : c.ghost.closeSettled = false := by
        cases hb : c.ghost.closeSettled with
        | false => rfl
        | true => exact (hold hb).elim
      have hsize0 : c.size = 0 := by
        simpa [c1, cFinishCloseState, cFinishWakeBase] using h1sz
      have hbufnil : cBufferPayloads c = [] := cBufferPayloads_nil_of_size_zero hsize0
      have hcp : c.ghost.pendingCredits = [] := by
        simpa [c1, cFinishCloseState, cFinishCloseGhost, cFinishWakeBase] using h1pend
      have ht_phase : t.phase = .closing := by
        simp [t, cFinishCloseDeliver, s, cChanProject, hclosed_c, holdF]
      have ht_buf : t.buffer = [] := by
        simp [t, cFinishCloseDeliver, s, cChanProject, hbufnil]
      have ht_pend : t.pendingCredits = [] := by
        simp [t, cFinishCloseDeliver, s, cChanProject, hcp]
      have ht_notices : t.notices = c1.ghost.notices := by
        simp [t, c1, cFinishCloseDeliver, cFinishCloseState, cFinishCloseGhost,
          cFinishWakeBase]
      have ht_nodet : ∀ n ∈ t.notices, n.status ≠ .detached := by
        intro n hn
        have hn' : n ∈ c1.ghost.notices := by rwa [ht_notices] at hn
        exact (h1nots n hn').1
      have ht_entries : t.noticeEntriesDisposed := by
        intro n hn hnd dw hdw
        have hn' : n ∈ c1.ghost.notices := by rwa [ht_notices] at hn
        exact (h1nots n hn').2 dw hdw
      have ht_waiters : t.waiters = c1.ghost.waiters := by
        simp [t, c1, cFinishCloseDeliver, cFinishCloseState, cFinishCloseGhost,
          cFinishWakeBase]
      have ht_nowait : ∀ w ∈ t.waiters,
          w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken := by
        intro w hw
        have hw' : w ∈ c1.ghost.waiters := by rwa [ht_waiters] at hw
        exact h1waits w hw'
      have hstep_settle : ChannelStep .settleClose t
          { t with phase := .closed, closed := true } :=
        ChannelStep.settleClose ht_phase ht_buf ht_pend ht_nodet ht_entries ht_nowait
      have hproj_settle : cChanProject c' =
          { t with phase := .closed, closed := true } := by
        rw [h, cChanFinishWake_close_form c nid hkind]
        dsimp only
        rw [if_pos hcond]
        have hdcl : c1.closed = true := by
          simpa [c1, cFinishCloseState, cFinishWakeBase] using hclosed_c
        have hdbuf : cBufferPayloads c1 = [] := by
          have hsame : cBufferPayloads c1 = cBufferPayloads c := by
            unfold c1 cFinishCloseState cFinishWakeBase
            apply cBufferPayloads_congr_state <;> rfl
          rw [hsame, hbufnil]
        rw [cChanProject_ghost_settle_closed hdcl hdbuf]
        rw [hproj_base]
      refine ⟨[.deliverCloseNotice nid, .settleClose], ?_,
        CChanObservationAgrees.finishWakeCloseSettle nid⟩
      rw [hproj_settle]
      exact ChannelTrace.cons hdeliver (ChannelTrace.cons hstep_settle (ChannelTrace.nil _))
    · have hproj : cChanProject c' = t := by
        rw [h, cChanFinishWake_close_form c nid hkind]
        dsimp only
        rw [if_neg hcond]
        exact hproj_base
      refine ⟨[.deliverCloseNotice nid], ?_, CChanObservationAgrees.finishWakeClose nid⟩
      rw [hproj]
      exact ChannelTrace.cons hdeliver (ChannelTrace.nil _)

theorem cChan_step_refines {op : CChanOp} {c c' : CChanState}
    (hinv : CChanInv c) (hcap : cChanCapacityOne c)
    (hstep : CChanStep op c c')
    (hnondestroy : CChanOp.isDestroy op = false) :
    ∃ aops : List ChannelOp,
      ChannelTrace (cChanProject c) aops (cChanProject c') ∧
      CChanObservationAgrees op aops := by
  cases hstep with
  | newNode hfree h =>
      refine ⟨[], ?_, CChanObservationAgrees.newNode _⟩
      rw [cChanStep_newNode_project h]
      exact ChannelTrace.nil _
  | nodeDestroyInternal hfree htarget h =>
      refine ⟨[], ?_, CChanObservationAgrees.nodeDestroyInternal _⟩
      rw [cChanStep_nodeDestroyInternal_project htarget h]
      exact ChannelTrace.nil _
  | nodeDestroyReceiver hfree htarget h =>
      exact cChanStep_nodeDestroyReceiver_refines hfree htarget h
  | parkSend hfree hnode h =>
      refine ⟨[], ?_, CChanObservationAgrees.parkSend _⟩
      rw [cChanStep_parkSend_project h]
      exact ChannelTrace.nil _
  | parkRecvUnregistered hfree hclosed hdestroyed hbuf hnode h =>
      refine ⟨[], ?_, CChanObservationAgrees.parkRecvUnregistered _⟩
      rw [cChanStep_parkRecvUnregistered_project hclosed hdestroyed hnode h]
      exact ChannelTrace.nil _
  | parkRecvRegistered hfree hclosed hdestroyed hbuf hnode hstrict hfresh hlive h =>
      exact cChanStep_parkRecvRegistered_refines hclosed hdestroyed hbuf hnode
        hstrict hfresh hlive h
  | attachNode hfree h =>
      refine ⟨[], ?_, CChanObservationAgrees.attachNode _ _⟩
      rw [cChanStep_attach_project h]
      exact ChannelTrace.nil _
  | cancelNodeInternal hfree htarget h =>
      refine ⟨[], ?_, CChanObservationAgrees.cancelNodeInternal _⟩
      rw [cChanStep_cancelNodeInternal_project htarget h]
      exact ChannelTrace.nil _
  | cancelNodeReceiver hfree htarget h =>
      exact cChanStep_cancelNodeReceiver_refines hfree htarget h
  | trySendRefused hfree hout h =>
      refine ⟨[], ?_, CChanObservationAgrees.trySendRefused _ _ _⟩
      rw [cChanStep_trySendRefused_project hout h]
      exact ChannelTrace.nil _
  | trySendNoParked hfree hclosed hfull hrecvEmpty hnopark hfreshP hfreshC h =>
      exact cChanStep_trySendNoParked_refines hinv hcap hfree hclosed hfull
        hrecvEmpty hnopark hfreshP hfreshC h
  | trySendWake hfree hclosed hfull hrecvNonEmpty hrecvNodup hhasParked
      hfreshP hfreshC hfreshN hchainEmpty hcorr h =>
      exact cChanStep_trySendWake_refines hinv hcap hfree hclosed hfull
        hrecvNonEmpty hrecvNodup hhasParked hfreshP hfreshC hfreshN hchainEmpty hcorr h
  | tryRecvEmpty hfree hsize hclosed h =>
      refine ⟨[], ?_, CChanObservationAgrees.tryRecvEmpty _⟩
      rw [cChanStep_tryRecvEmpty_project hsize hclosed h]
      exact ChannelTrace.nil _
  | tryRecvClosed hfree hsize hclosed h =>
      refine ⟨[], ?_, CChanObservationAgrees.tryRecvClosed _⟩
      rw [cChanStep_tryRecvClosed_project hsize hclosed h]
      exact ChannelTrace.nil _
  | tryRecvValue hfree hsize hhead hfreshW hsendersNodup holdSettled hsettled h =>
      exact cChanStep_tryRecvValue_refines hinv hcap hfree hsize hhead
        hfreshW hsendersNodup holdSettled hsettled h
  | tryRecvValueSettle hfree hsize hhead hfreshW hsendersNodup hclosed
      hsettled hsettle h =>
      exact cChanStep_tryRecvValueSettle_refines hinv hcap hfree hsize hhead
        hfreshW hsendersNodup hclosed hsettled hsettle h
  | @closeRefused c c' nid hfree hpre h =>
      refine ⟨[], ?_, ?_⟩
      · rw [cChanStep_closeRefused_project (nid := nid) hpre h]
        exact ChannelTrace.nil _
      · constructor
  | closeOpen hfree hclosed hdestroyed hnosettled hfreshN hsendersNodup
      hrecvNodup h =>
      exact cChanStep_closeOpen_refines hinv hcap hfree hclosed hdestroyed
        hnosettled hfreshN hsendersNodup hrecvNodup h
  | finishWakeSend hfree hkind hpresent hallowed h =>
      exact cChanStep_finishWakeSend_refines hinv hcap hfree hkind hpresent hallowed h
  | finishWakeSender hfree hkind h =>
      refine ⟨[], ?_, CChanObservationAgrees.finishWakeSender⟩
      rw [cChanStep_finishWakeSender_project hkind h]
      exact ChannelTrace.nil _
  | finishWakeClose hfree hkind hpresent h =>
      exact cChanStep_finishWakeClose_refines hinv hcap hfree hkind hpresent h
  | finishWakeDestroy hfree hkind h =>
      refine ⟨[], ?_, CChanObservationAgrees.finishWakeDestroy⟩
      rw [cChanStep_finishWakeDestroy_project hkind h]
      exact ChannelTrace.nil _
  | destroy hfree hchain h =>
      exfalso
      simp [CChanOp.isDestroy] at hnondestroy

private theorem cNodeUpdate_capacityOne {c : CChanState} {id : NodeId}
    {f : CNode -> CNode} (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cNodeUpdate c id f) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne cNodeUpdate
  dsimp only
  exact ⟨h1, h2, h3, h4, h5, h6⟩

private theorem cParkSendState_capacityOne {c : CChanState} {id : NodeId}
    (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cParkSendState c id) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne cParkSendState
  dsimp only
  exact ⟨h1, h2, h3, h4, h5, h6⟩

private theorem cParkRecvState_capacityOne {c : CChanState} {id : NodeId}
    {n : CNode} (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cParkRecvState c id n) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne cParkRecvState
  dsimp only
  exact ⟨h1, h2, h3, h4, h5, h6⟩

private theorem cChanNodeDestroy_capacityOne {c : CChanState} {id : NodeId}
    (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cChanNodeDestroy c id) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne cChanNodeDestroy
  dsimp only
  split
  · exact ⟨h1, h2, h3, h4, h5, h6⟩
  · exact ⟨h1, h2, h3, h4, h5, h6⟩

private theorem cRingPop_capacityOne {c : CChanState}
    (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cRingPop c) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne cRingPop
  dsimp only
  refine ⟨h1, h2, h3, h4, ?_, h6⟩
  simp [h4, h5]

private theorem cRingPush_capacityOne {c : CChanState} {pid : PayloadId}
    (hcap : cChanCapacityOne c) (hfull : ¬ cFull c) :
    cChanCapacityOne (cRingPush c pid) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  have hgeF : ¬ c.size ≥ c.capLow := fun hge => hfull ⟨h3, hge⟩
  have hlt : c.size < c.ringCap := by omega
  unfold cChanCapacityOne cRingPush
  rw [if_pos hlt]
  dsimp only
  refine ⟨h1, h2, h3, h4, h5, ?_⟩
  simp [h4, h6]

private theorem cTryRecvPopState_capacityOne {c : CChanState} {pid : PayloadId}
    {wid : WaiterId} (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cTryRecvPopState c pid wid) := by
  have hpop := cRingPop_capacityOne hcap
  unfold cChanCapacityOne at hpop ⊢
  unfold cTryRecvPopState
  dsimp only
  exact hpop

private theorem cChanClose_capacityOne {c : CChanState} {nid : NoticeId}
    (hcap : cChanCapacityOne c) (hclosed : c.closed = false)
    (hdestroyed : c.destroyed = false) :
    cChanCapacityOne (cChanClose c nid).state := by
  unfold cChanClose
  have hpreF : ¬ (c.closed || c.destroyed) = true := by
    simp [hclosed, hdestroyed]
  rw [if_neg hpreF]
  dsimp only
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne
  dsimp only
  exact ⟨h1, h2, h3, h4, h5, h6⟩

private theorem cFinishCloseState_capacityOne {c : CChanState} {nid : NoticeId}
    (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cFinishCloseState c nid) := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  unfold cChanCapacityOne cFinishCloseState cFinishWakeBase
  dsimp only
  exact ⟨h1, h2, h3, h4, h5, h6⟩

private theorem cChanFinishWake_capacityOne {c : CChanState}
    (hcap : cChanCapacityOne c) :
    cChanCapacityOne (cChanFinishWake c).state := by
  rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
  cases hwk : c.wakeKind with
  | none =>
      unfold cChanFinishWake
      rw [hwk]
      dsimp only
      exact ⟨h1, h2, h3, h4, h5, h6⟩
  | some k =>
      cases k with
      | sendWake nid =>
          unfold cChanFinishWake
          rw [hwk]
          dsimp only
          exact ⟨h1, h2, h3, h4, h5, h6⟩
      | senderWake =>
          unfold cChanFinishWake
          rw [hwk]
          dsimp only
          exact ⟨h1, h2, h3, h4, h5, h6⟩
      | destroyWake =>
          unfold cChanFinishWake
          rw [hwk]
          dsimp only
          exact ⟨h1, h2, h3, h4, h5, h6⟩
      | closeWake nid =>
          have hc1 := cFinishCloseState_capacityOne (c := c) (nid := nid)
            ⟨h1, h2, h3, h4, h5, h6⟩
          rw [cChanFinishWake_close_form c nid hwk]
          dsimp only
          by_cases hcond : (c.closed && cSettleConditionsBool
            (cFinishCloseState c nid)) = true
          · rw [if_pos hcond]
            exact hc1
          · rw [if_neg hcond]
            exact hc1

private theorem cChanParkSend_parked_form {c c' : CChanState} {id : NodeId}
    (h : cChanParkSend c id = { state := c', outcome := .parked }) :
    c' = cParkSendState c id := by
  unfold cChanParkSend at h
  by_cases hd : c.destroyed = true
  · simp [hd] at h
  · rw [if_neg hd] at h
    cases hget : cNode? c id with
    | none => simp [hget] at h
    | some n =>
        simp only [hget] at h
        by_cases hs : n.state ≠ .preparing
        · simp [hs] at h
        · rw [if_neg hs] at h
          by_cases hcl : c.closed = true
          · simp [hcl] at h
          · rw [if_neg hcl] at h
            injection h with hst hout
            exact hst.symm

private theorem cChanCancel_capacityOne {c c' : CChanState} {id : NodeId}
    {ret : Option CWaitDesc} (hcap : cChanCapacityOne c)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    cChanCapacityOne c' := by
  unfold cChanCancel at h
  dsimp only at h
  cases hget : cNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      rw [← hc]
      exact hcap
  | some n =>
      simp only [hget] at h
      cases hstate : n.state with
      | preparing =>
          simp only [hstate] at h
          injection h with hst _
          rw [← hst]
          exact cNodeUpdate_capacityOne hcap
      | parked =>
          simp only [hstate] at h
          injection h with hst _
          rw [← hst]
          exact hcap
      | taken =>
          simp only [hstate] at h
          injection h with hst _
          rw [← hst]
          exact hcap
      | done =>
          simp only [hstate] at h
          injection h with hst _
          rw [← hst]
          exact hcap
      | cancelled =>
          simp only [hstate] at h
          injection h with hst _
          rw [← hst]
          exact hcap

private theorem cChanAttach_capacityOne {c c' : CChanState} {id : NodeId}
    {desc : CWaitDesc} {stored : Bool} (hcap : cChanCapacityOne c)
    (h : cChanAttach c id desc = { state := c', stored := stored }) :
    cChanCapacityOne c' := by
  unfold cChanAttach at h
  cases hget : cNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      rw [← hc]
      exact hcap
  | some n =>
      simp only [hget] at h
      split at h
      · injection h with hst _
        rw [← hst]
        exact cNodeUpdate_capacityOne hcap
      · injection h with hst _
        rw [← hst]
        exact cNodeUpdate_capacityOne hcap

private theorem cChanTrySend_success_state_capacityOne {c : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hcap : cChanCapacityOne c) (hclosed : c.closed = false)
    (hfull : ¬ cFull c) (hrecv : c.receivers.nodes = [] ∨ c.receivers.nodes ≠ []) :
    cChanCapacityOne (cChanTrySend c pid credit nid).state := by
  have hpush := cRingPush_capacityOne (c := c) (pid := pid) hcap hfull
  unfold cChanTrySend
  have hclF : ¬ c.closed = true := by simp [hclosed]
  rw [if_neg hclF, if_neg hfull]
  rcases hrecv with he | hne
  · rw [if_pos he]
    dsimp only
    exact hpush
  · rw [if_neg hne]
    dsimp only
    exact hpush

private theorem cChanTrySend_refused_state {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hout : (cChanTrySend c pid credit nid).outcome ≠ .sent)
    (h : c' = (cChanTrySend c pid credit nid).state) : c' = c := by
  rw [h]
  unfold cChanTrySend
  by_cases hclosed : c.closed = true
  · rw [if_pos hclosed]
  · rw [if_neg hclosed]
    by_cases hfull : cFull c
    · rw [if_pos hfull]
    · rw [if_neg hfull]
      exfalso
      apply hout
      simp only [cChanTrySend, if_neg hclosed, if_neg hfull]
      split <;> rfl

private theorem cChanStep_capacityOne {op : CChanOp} {c c' : CChanState}
    (hstep : CChanStep op c c') (hcap : cChanCapacityOne c) :
    CChanOp.isDestroy op = false -> cChanCapacityOne c' := by
  intro hnd
  cases hstep with
  | @newNode c c' id hfree h =>
      unfold cChanNodeNew at h
      cases hget : cNode? c id with
      | some n => simp [hget] at h
      | none =>
          simp [hget] at h
          rw [← h]
          rcases hcap with ⟨h1, h2, h3, h4, h5, h6⟩
          exact ⟨h1, h2, h3, h4, h5, h6⟩
  | nodeDestroyInternal hfree htarget h =>
      rw [h]
      exact cChanNodeDestroy_capacityOne hcap
  | nodeDestroyReceiver hfree htarget h =>
      rw [h]
      exact cChanNodeDestroy_capacityOne hcap
  | parkSend hfree hnode h =>
      rw [cChanParkSend_parked_form h]
      exact cParkSendState_capacityOne hcap
  | parkRecvUnregistered hfree hclosed hdestroyed hbuf hnode h =>
      obtain ⟨n, hget, hstate, hcl, hc'⟩ := cChanParkRecv_parked_form h
      rw [hc']
      exact cParkRecvState_capacityOne hcap
  | parkRecvRegistered hfree hclosed hdestroyed hbuf hnode hstrict hfresh hlive h =>
      obtain ⟨n, hget, hstate, hcl, hc'⟩ := cChanParkRecv_parked_form h
      rw [hc']
      exact cParkRecvState_capacityOne hcap
  | attachNode hfree h =>
      exact cChanAttach_capacityOne hcap h
  | cancelNodeInternal hfree htarget h =>
      exact cChanCancel_capacityOne hcap h
  | cancelNodeReceiver hfree htarget h =>
      exact cChanCancel_capacityOne hcap h
  | trySendRefused hfree hout h =>
      have hc' := cChanTrySend_refused_state hout h
      rw [hc']
      exact hcap
  | trySendNoParked hfree hclosed hfull hrecvEmpty hnopark hfreshP hfreshC h =>
      rw [h]
      exact cChanTrySend_success_state_capacityOne hcap hclosed hfull (Or.inl hrecvEmpty)
  | trySendWake hfree hclosed hfull hrecvNonEmpty hrecvNodup hhasParked
      hfreshP hfreshC hfreshN hchainEmpty hcorr h =>
      rw [h]
      exact cChanTrySend_success_state_capacityOne hcap hclosed hfull (Or.inr hrecvNonEmpty)
  | tryRecvEmpty hfree hsize hclosed h =>
      rw [h]
      unfold cChanTryRecv
      simp [hsize, hclosed]
      exact hcap
  | tryRecvClosed hfree hsize hclosed h =>
      rw [h]
      unfold cChanTryRecv
      simp [hsize, hclosed]
      exact hcap
  | @tryRecvValue c c' pid wid hfree hsize hhead hfreshW hsendersNodup holdSettled hsettled h =>
      have hc' : c' = cTryRecvPopState c pid wid := by
        rw [h]
        unfold cChanTryRecv
        have hsz : ¬ c.size = 0 := by omega
        rw [if_neg hsz, hhead]
      rw [hc']
      exact cTryRecvPopState_capacityOne hcap
  | @tryRecvValueSettle c c' pid wid hfree hsize hhead hfreshW hsendersNodup hclosed
      hsettled hsettle h =>
      have hc' : c' = cTryRecvPopState c pid wid := by
        rw [h]
        unfold cChanTryRecv
        have hsz : ¬ c.size = 0 := by omega
        rw [if_neg hsz, hhead]
      rw [hc']
      exact cTryRecvPopState_capacityOne hcap
  | closeRefused hfree hpre h =>
      rw [h]
      exact hcap
  | closeOpen hfree hclosed hdestroyed hnosettled hfreshN hsendersNodup
      hrecvNodup h =>
      rw [h]
      exact cChanClose_capacityOne hcap hclosed hdestroyed
  | finishWakeSend hfree hkind hpresent hallowed h =>
      rw [h]
      exact cChanFinishWake_capacityOne hcap
  | finishWakeSender hfree hkind h =>
      rw [h]
      exact cChanFinishWake_capacityOne hcap
  | finishWakeClose hfree hkind hpresent h =>
      rw [h]
      exact cChanFinishWake_capacityOne hcap
  | finishWakeDestroy hfree hkind h =>
      rw [h]
      exact cChanFinishWake_capacityOne hcap
  | destroy hfree hchain h =>
      exfalso
      simp [CChanOp.isDestroy] at hnd

private theorem cNodeUpdate_nodes_eq_of_nodup {c : CChanState} {id : NodeId}
    {n : CNode} {f : CNode -> CNode} (hinv : CChanInv c)
    (hn : cNode? c id = some n) :
    (cNodeUpdate c id f).nodes =
      c.nodes.map (fun m => if m.id = id then f n else m) := by
  unfold cNodeUpdate
  apply cMap_congr_mem
  intro m hm
  by_cases hmi : m.id = id
  · have hm' : m = n :=
      cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hn)
        (by rw [hmi, cNode?_id hn])
    subst hm'
    simp [hmi]
  · simp [hmi]

private theorem cChanAttach_inv {c c' : CChanState} {id : NodeId}
    {desc : CWaitDesc} {stored : Bool} (hinv : CChanInv c)
    (h : cChanAttach c id desc = { state := c', stored := stored }) :
    CChanInv c' := by
  unfold cChanAttach at h
  cases hget : cNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      rw [← hc]
      exact hinv
  | some n =>
      simp only [hget] at h
      have hnid : n.id = id := cNode?_id hget
      have hnmem : n ∈ c.nodes := cNode?_mem hget
      by_cases hpre : n.state = .preparing ∧ n.waiter = none
      · rw [if_pos hpre] at h
        injection h with hst hstore
        have hc' : c' = cNodeUpdate c id (fun m => { m with waiter := some desc }) :=
          hst.symm
        rw [hc']
        let n' : CNode := { n with waiter := some desc }
        have hn'id : n'.id = id := by simpa [n', hnid]
        have hnodes := cNodeUpdate_nodes_eq_of_nodup (c := c) (id := id) (n := n)
          (f := fun m => { m with waiter := some desc }) hinv hget
        have hnotParkedOld : n.state ≠ .parked := by rw [hpre.1]; decide
        have hnotParkedNew : n'.state ≠ .parked := by
          intro hh
          exact hnotParkedOld (by simpa [n'] using hh)
        have hdetNone : n.detachedWaiter = none := by
          by_cases hsome : n.detachedWaiter.isSome = true
          · have hchain : id ∈ c.wakeChain := by
              simpa [hnid] using hinv.detached_in_chain n hnmem hsome
            rcases hinv.chain_nodes_sound id hchain with
              ⟨m, hm, hmid, hl, ho, hst, hw⟩
            have hmn : m = n :=
              cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
            subst m
            rw [hpre.1] at hst
            cases hst
          · cases hd : n.detachedWaiter with
            | none => rfl
            | some d => simp [hd] at hsome
        have hnotChain : id ∉ c.wakeChain := by
          intro hc
          rcases hinv.chain_nodes_sound id hc with
            ⟨m, hm, hmid, hl, ho, hst, hw⟩
          have hmn : m = n :=
            cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
          subst m
          rw [hpre.1] at hst
          cases hst
        exact cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id)
          (hnodes := hnodes)
          (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
          (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
          (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl) (hwakeChain := rfl)
          (hwakeKind := rfl) (hghost := rfl)
          (hlistSoundNew := fun hl => absurd hl
            (cNode_not_in_lists_of_not_parked hinv hget hnotParkedOld))
          (hparkedNew := fun hp => absurd hp hnotParkedNew)
          (hlinked := rfl)
          (hdescExcl := by intro hb; simp [n', hdetNone] at hb)
          (hdetached := rfl) (hshell := rfl)
          (hchainState := fun hc => (hnotChain hc).elim)
          (hwaiterDone := by intro hw hEq; rw [hpre.1] at hEq; cases hEq)
      · rw [if_neg hpre] at h
        injection h with hst hstore
        have hc' : c' = cNodeUpdate c id
            (fun m => { m with descriptorDrops := m.descriptorDrops + 1 }) := hst.symm
        rw [hc']
        let n' : CNode := { n with descriptorDrops := n.descriptorDrops + 1 }
        have hn'id : n'.id = id := by simpa [n', hnid]
        have hnodes := cNodeUpdate_nodes_eq_of_nodup (c := c) (id := id) (n := n)
          (f := fun m => { m with descriptorDrops := m.descriptorDrops + 1 }) hinv hget
        exact cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id)
          (hnodes := hnodes)
          (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
          (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
          (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl) (hwakeChain := rfl)
          (hwakeKind := rfl) (hghost := rfl)
          (hlistSoundNew := by
            intro hl
            have hls := hinv.list_nodes_sound n hnmem (by simpa [hnid] using hl)
            simpa [n', hnid] using hls)
          (hparkedNew := by
            intro hp
            have hpk := hinv.parked_linked n hnmem (by simpa [n'] using hp)
            simpa [n', hnid] using hpk)
          (hlinked := rfl)
          (hdescExcl := by
            intro hb
            exact hinv.descriptor_exclusive n hnmem (by simpa [n'] using hb))
          (hdetached := rfl) (hshell := rfl)
          (hchainState := by
            intro hc
            rcases hinv.chain_nodes_sound id hc with
              ⟨m, hm, hmid, hlink, hown, hst, hwait⟩
            have hmn : m = n :=
              cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
            subst m
            exact ⟨by simpa [n'] using hst, by simpa [n'] using hlink,
              by simpa [n'] using hown, by simpa [n'] using hwait⟩)
          (hwaiterDone := by
            intro hw
            have hnd := hinv.waiter_not_done n hnmem (by simpa [n'] using hw)
            simpa [n'] using hnd)

private theorem cFind?_append_singleton_ne {l : List CNode} {id x : NodeId}
    (hne : x ≠ id) :
    (l ++ [({ id := id } : CNode)]).find? (fun m => m.id = x) =
      l.find? (fun m => m.id = x) := by
  induction l with
  | nil => simp [show id ≠ x from fun h => hne h.symm]
  | cons a t ih =>
      simp only [List.cons_append, List.find?_cons]
      by_cases ha : a.id = x
      · simp [ha]
      · simp [ha, ih]

private theorem cFind?_append_singleton_same {l : List CNode} {id : NodeId}
    (hnone : l.find? (fun m => m.id = id) = none) :
    (l ++ [({ id := id } : CNode)]).find? (fun m => m.id = id) =
      some ({ id := id } : CNode) := by
  induction l with
  | nil => simp
  | cons a t ih =>
      simp only [List.find?_cons] at hnone ⊢
      by_cases ha : a.id = id
      · simp [ha] at hnone
      · have ht : t.find? (fun m => m.id = id) = none := by
          simpa [ha] using hnone
        simp [ha, ih ht]

private theorem cNodeNew_append_same {c : CChanState} {id : NodeId}
    (hnone : cNode? c id = none) :
    cNode? { c with nodes := c.nodes ++ [({ id := id } : CNode)] } id =
      some ({ id := id } : CNode) := by
  unfold cNode?
  exact cFind?_append_singleton_same hnone

private theorem cNodeNew_append_ne {c : CChanState} {id x : NodeId}
    (hne : x ≠ id) :
    cNode? { c with nodes := c.nodes ++ [{ id := id }] } x = cNode? c x := by
  unfold cNode?
  exact cFind?_append_singleton_ne hne

private theorem cChanNodeNew_inv {c c' : CChanState} {id : NodeId}
    (hinv : CChanInv c) (h : cChanNodeNew c id = some c') :
    CChanInv c' := by
  unfold cChanNodeNew at h
  cases hget : cNode? c id with
  | some n => simp [hget] at h
  | none =>
      simp [hget] at h
      have hc' : c' = { c with nodes := c.nodes ++ [{ id := id }] } := h.symm
      rw [hc']
      let newN : CNode := { id := id }
      have hnmem_new : newN ∈ c.nodes ++ [newN] := by simp [newN]
      have hidNotNodes : id ∉ c.nodes.map CNode.id := by
        intro hmem
        rcases List.mem_map.mp hmem with ⟨n, hn, hmid⟩
        have hfind : cNode? c id = some n := by
          unfold cNode?
          have hf := cFind?_of_mem hinv.node_nodup hn
          rw [hmid] at hf
          exact hf
        rw [hget] at hfind
        cases hfind
      have hidNotLists : id ∉ c.senders.nodes ∧ id ∉ c.receivers.nodes := by
        constructor
        · intro hm
          rcases hinv.list_nodes_member id (by simp [hm]) with ⟨n, hn, hmid⟩
          apply hidNotNodes
          exact List.mem_map.mpr ⟨n, hn, hmid⟩
        · intro hm
          rcases hinv.list_nodes_member id (by simp [hm]) with ⟨n, hn, hmid⟩
          apply hidNotNodes
          exact List.mem_map.mpr ⟨n, hn, hmid⟩
      have hidNotChain : id ∉ c.wakeChain := by
        intro hm
        rcases hinv.chain_nodes_sound id hm with ⟨n, hn, hmid, _⟩
        apply hidNotNodes
        exact List.mem_map.mpr ⟨n, hn, hmid⟩
      have hchainSame : ∀ x ∈ c.wakeChain,
          cNode? ({ c with nodes := c.nodes ++ [{ id := id }] } : CChanState) x =
            cNode? c x := by
        intro x hx
        apply cNodeNew_append_ne
        intro hxi
        subst hxi
        exact hidNotChain hx
      have hchainDescsEq :
          cChainDescs { c with nodes := c.nodes ++ [{ id := id }] } =
            cChainDescs c := by
        unfold cChainDescs
        apply cFilterMap_congr
        intro x hx
        rw [hchainSame x hx]
      refine {
        capacity_pos := hinv.capacity_pos
        ring_len := hinv.ring_len
        ring_occupied := hinv.ring_occupied
        ring_bound := hinv.ring_bound
        cap_bound := hinv.cap_bound
        cap_shape := hinv.cap_shape
        head_tail_bounds := hinv.head_tail_bounds
        ring_canonical := hinv.ring_canonical
        tail_relation := hinv.tail_relation
        destroyed_closed := hinv.destroyed_closed
        destroyed_shape := hinv.destroyed_shape
        closed_lists_empty := hinv.closed_lists_empty
        node_nodup := by
          have hn : (c.nodes.map CNode.id ++ [id]).Nodup := by
            rw [List.nodup_append]
            refine ⟨hinv.node_nodup, by simp, ?_⟩
            intro x hx y hy
            simp at hy
            subst hy
            exact fun hxy => hidNotNodes (hxy ▸ hx)
          simpa [newN] using hn
        list_nodes_member := by
          intro idL hidL
          rcases hinv.list_nodes_member idL hidL with ⟨m, hm, hmid⟩
          exact ⟨m, List.mem_append.mpr (Or.inl hm), hmid⟩
        list_nodes_sound := by
          intro m hm hlist
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.list_nodes_sound m hm hlist
          · rcases hlist with hl | hr
            · exact absurd hl hidNotLists.1
            · exact absurd hr hidNotLists.2
        parked_linked := by
          intro m hm hparked
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.parked_linked m hm hparked
          · simp [newN] at hparked
        chain_nodes_sound := by
          intro idC hidC
          rcases hinv.chain_nodes_sound idC hidC with
            ⟨m, hm, hmid, hlink, hown, hstate, hwait⟩
          exact ⟨m, List.mem_append.mpr (Or.inl hm), hmid, hlink, hown, hstate, hwait⟩
        chain_disjoint := hinv.chain_disjoint
        chain_nodup := hinv.chain_nodup
        shell_refs_eq := by
          intro m hm
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · simpa using hinv.shell_refs_eq m hm
          · have hnotChain : id ∉ c.wakeChain := hidNotChain
            simp [newN, hnotChain]
        descriptor_exclusive := by
          intro m hm hboth
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.descriptor_exclusive m hm hboth
          · simp [newN] at hboth
        detached_in_chain := by
          intro m hm hdet
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.detached_in_chain m hm hdet
          · simp [newN] at hdet
        chain_detached := by
          intro m hm hchain
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.chain_detached m hm hchain
          · exact absurd hchain hidNotChain
        waiter_not_done := by
          intro m hm hw
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.waiter_not_done m hm hw
          · simp [newN] at hw
        close_notice_sound := hinv.close_notice_sound
        notice_captures_sound := hinv.notice_captures_sound
        wake_chain_matches_notice := by
          intro nid hkind
          rcases hinv.wake_chain_matches_notice nid hkind with
            ⟨n, hn, hmid, hk, hs, heq⟩
          refine ⟨n, hn, hmid, hk, hs, ?_⟩
          rw [hchainDescsEq]
          exact heq
        wake_chain_descriptors_sound := by
          intro idC hidC d hd
          have hne : idC ≠ id := by
            intro heq; subst idC; exact hidNotChain hidC
          have hfind : cNode? ({ c with nodes := c.nodes ++ [{ id := id }] } : CChanState) idC =
              cNode? c idC := cNodeNew_append_ne hne
          rw [hfind] at hd
          exact hinv.wake_chain_descriptors_sound idC hidC d hd
        committed_nodup := hinv.committed_nodup
        pending_nodup := hinv.pending_nodup
        consumed_nodup := hinv.consumed_nodup
        pending_consumed_disjoint := hinv.pending_consumed_disjoint
        credit_conservation := hinv.credit_conservation
        credit_buffer_cover := hinv.credit_buffer_cover
        buffer_partition := hinv.buffer_partition
        notice_disposed := by
          simpa [cChanProject] using hinv.notice_disposed }

private theorem cChanInv_parkNode {c c' : CChanState} {id : NodeId}
    {n n' : CNode} {s' r' : CWaiterList} {ws' : List ChannelWaiter}
    (hinv : CChanInv c) (hn : cNode? c id = some n)
    (hprep : n.state = .preparing) (hnlinked : n.linked = false)
    (hclosed : c.closed = false) (hdestroyed : c.destroyed = false)
    (hn'id : n'.id = id) (hn'state : n'.state = .parked)
    (hn'linked : n'.linked = true) (hn'own : n'.ownerLockHeld = true)
    (hn'shell : n'.shellRefs = n.shellRefs + 1)
    (hn'waiter : n'.waiter = n.waiter)
    (hn'detached : n'.detachedWaiter = n.detachedWaiter)
    (hc' : c' = { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                          senders := s', receivers := r',
                          ghost := { c.ghost with waiters := ws' } })
    (hpush : (s' = c.senders.push id ∧ r' = c.receivers) ∨
             (s' = c.senders ∧ r' = c.receivers.push id))
    (hwSub : ∀ w ∈ c.ghost.waiters,
      ∃ w' ∈ ws', w'.id = w.id ∧ w'.generation = w.generation) :
    CChanInv c' := by
  let st : CChanState :=
    { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
             senders := s', receivers := r',
             ghost := { c.ghost with waiters := ws' } }
  have hcst : c' = st := by simpa [st] using hc'
  subst c'
  have hnid : n.id = id := cNode?_id hn
  have hnmem : n ∈ c.nodes := cNode?_mem hn
  have hnotParked : n.state ≠ .parked := by rw [hprep]; decide
  have hidNotLists : id ∉ c.senders.nodes ∧ id ∉ c.receivers.nodes := by
    have h := cNode_not_in_lists_of_not_parked hinv hn hnotParked
    constructor
    · intro hm; exact h (Or.inl hm)
    · intro hm; exact h (Or.inr hm)
  have hidNotChain : id ∉ c.wakeChain := by
    intro hc
    rcases hinv.chain_nodes_sound id hc with
      ⟨m, hm, hmid, hlink, hown, hst_taken, hwait⟩
    have hmn : m = n :=
      cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
    subst m
    rw [hprep] at hst_taken
    cases hst_taken
  have hshellN : n.shellRefs = 1 := by
    have hsch := hinv.shell_refs_eq n hnmem
    have hchainN : n.id ∉ c.wakeChain := by simpa [hnid] using hidNotChain
    have hz : (if n.id ∈ c.wakeChain then (1 : Nat) else 0) = 0 := by simp [hchainN]
    rw [hnlinked, hz] at hsch
    simpa using hsch
  have hnodesEq : st.nodes = c.nodes.map (fun m => if m.id = id then n' else m) := by
    dsimp [st]
  have hst_wc : st.wakeChain = c.wakeChain := by dsimp [st]
  have hNodeOther : ∀ x, x ≠ id → cNode? st x = cNode? c x :=
    fun x hne => cNode?_of_nodes_eq_other_eq hn'id hne hnodesEq
  have hNodeId : cNode? st id = some n' := by
    have h := cNode?_of_nodes_map_const (c := c) (id := id) (n := n) (n' := n') hn hn'id
    unfold cNode? at h ⊢
    simpa [st] using h
  have hn'Mem : n' ∈ st.nodes := by
    dsimp [st]
    exact List.mem_map.mpr ⟨n, hnmem, by simp [hnid]⟩
  have holdMem : ∀ m ∈ c.nodes, m.id ≠ id → m ∈ st.nodes := by
    intro m hm hne
    dsimp [st]
    exact List.mem_map.mpr ⟨m, hm, by simp [hne]⟩
  have hmemS : ∀ x, x ≠ id → (x ∈ st.senders.nodes ↔ x ∈ c.senders.nodes) := by
    intro x hx
    rcases hpush with ⟨hs, hr⟩ | ⟨hs, hr⟩
    · dsimp [st]; rw [hs]; simp [CWaiterList.push, hx]
    · dsimp [st]; rw [hs]
  have hmemR : ∀ x, x ≠ id → (x ∈ st.receivers.nodes ↔ x ∈ c.receivers.nodes) := by
    intro x hx
    rcases hpush with ⟨hs, hr⟩ | ⟨hs, hr⟩
    · dsimp [st]; rw [hr]
    · dsimp [st]; rw [hr]; simp [CWaiterList.push, hx]
  have hidMemSt : id ∈ st.senders.nodes ∨ id ∈ st.receivers.nodes := by
    rcases hpush with ⟨hs, hr⟩ | ⟨hs, hr⟩
    · have hm : id ∈ (c.senders.push id).nodes := by simp [CWaiterList.push]
      exact Or.inl (by dsimp [st]; rwa [hs])
    · have hm : id ∈ (c.receivers.push id).nodes := by simp [CWaiterList.push]
      exact Or.inr (by dsimp [st]; rwa [hr])
  have hidDisjSt :
      (id ∈ st.senders.nodes → id ∉ st.receivers.nodes) ∧
      (id ∈ st.receivers.nodes → id ∉ st.senders.nodes) := by
    constructor
    · intro h1 h2
      rcases hpush with ⟨hs, hr⟩ | ⟨hs, hr⟩
      · have h2old : id ∈ c.receivers.nodes := by
          dsimp [st] at h2; rwa [hr] at h2
        exact hidNotLists.2 h2old
      · have h1old : id ∈ c.senders.nodes := by
          dsimp [st] at h1; rwa [hs] at h1
        exact hidNotLists.1 h1old
    · intro h1 h2
      rcases hpush with ⟨hs, hr⟩ | ⟨hs, hr⟩
      · have h1old : id ∈ c.receivers.nodes := by
          dsimp [st] at h1; rwa [hr] at h1
        exact hidNotLists.2 h1old
      · have h2old : id ∈ c.senders.nodes := by
          dsimp [st] at h2; rwa [hs] at h2
        exact hidNotLists.1 h2old
  have hshellN2 : n'.shellRefs = 2 := by rw [hn'shell, hshellN]
  have hchainDescsEq : cChainDescs st = cChainDescs c := by
    unfold cChainDescs
    rw [hst_wc]
    apply cFilterMap_congr
    intro x hx
    have hne : x ≠ id := by
      intro h; subst x; exact hidNotChain hx
    rw [hNodeOther x hne]
  refine {
    capacity_pos := by simpa [st] using hinv.capacity_pos
    ring_len := by simpa [st] using hinv.ring_len
    ring_occupied := by simpa [st] using hinv.ring_occupied
    ring_bound := by simpa [st] using hinv.ring_bound
    cap_bound := by simpa [st] using hinv.cap_bound
    cap_shape := by simpa [st] using hinv.cap_shape
    head_tail_bounds := by simpa [st] using hinv.head_tail_bounds
    ring_canonical := by simpa [st] using hinv.ring_canonical
    tail_relation := by simpa [st] using hinv.tail_relation
    destroyed_closed := by simpa [st] using hinv.destroyed_closed
    destroyed_shape := by
      intro hd
      have hdT : c.destroyed = true := by simpa [st] using hd
      rw [hdestroyed] at hdT
      cases hdT
    closed_lists_empty := by
      intro hcl
      have hclT : c.closed = true := by simpa [st] using hcl
      rw [hclosed] at hclT
      cases hclT
    node_nodup := by
      have hidsmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        dsimp [st]
        rw [List.map_map]
        apply cMap_congr_mem
        intro m hm
        by_cases hmi : m.id = id
        · simp [hmi, hn'id]
        · simp [hmi]
      rw [hidsmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      by_cases hidEq : idL = id
      · refine ⟨n', hn'Mem, by rw [hn'id, hidEq]⟩
      · have hlistOld : idL ∈ c.senders.nodes ++ c.receivers.nodes := by
          have h := hidL
          rcases hpush with ⟨hs, hr⟩ | ⟨hs, hr⟩
          · dsimp [st] at h; rw [hs, hr] at h
            simp only [CWaiterList.push, List.mem_append, List.mem_singleton] at h
            rcases h with (hS | hidE) | hR
            · exact List.mem_append.mpr (Or.inl hS)
            · exact absurd hidE hidEq
            · exact List.mem_append.mpr (Or.inr hR)
          · dsimp [st] at h; rw [hs, hr] at h
            simp only [CWaiterList.push, List.mem_append, List.mem_singleton] at h
            rcases h with hS | (hR | hidE)
            · exact List.mem_append.mpr (Or.inl hS)
            · exact List.mem_append.mpr (Or.inr hR)
            · exact absurd hidE hidEq
        rcases hinv.list_nodes_member idL hlistOld with ⟨m, hm, hmid⟩
        have hmne : m.id ≠ id := by
          intro heq
          exact hidEq (by rw [<- hmid, heq])
        exact ⟨m, holdMem m hm hmne, hmid⟩
    list_nodes_sound := by
      intro m' hm' hlist'
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlist' ⊢
        simp only [hn'id]
        refine ⟨?_, ?_, ?_, ?_, ?_⟩
        · simpa [hn'id] using hn'state
        · simpa [hn'id] using hn'linked
        · simpa [hn'id] using hn'own
        · intro hs hmemR
          exact hidDisjSt.1 hs hmemR
        · intro hr hmemS
          exact hidDisjSt.2 hr hmemS
      · rw [if_neg hmi] at hlist' ⊢
        have hlistOld : m.id ∈ c.senders.nodes ∨ m.id ∈ c.receivers.nodes := by
          rcases hlist' with hl | hr
          · exact Or.inl ((hmemS m.id hmi).mp hl)
          · exact Or.inr ((hmemR m.id hmi).mp hr)
        have hls := hinv.list_nodes_sound m hm hlistOld
        rcases hls with ⟨hstp, hlnk, hown, hdisjS, hdisjR⟩
        refine ⟨hstp, hlnk, hown, ?_, ?_⟩
        · intro hl hmR
          exact hdisjS ((hmemS m.id hmi).mp hl) ((hmemR m.id hmi).mp hmR)
        · intro hr hmS
          exact hdisjR ((hmemR m.id hmi).mp hr) ((hmemS m.id hmi).mp hmS)
    parked_linked := by
      intro m' hm' hparked
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hparked ⊢
        refine ⟨?_, ?_⟩
        · simpa [hn'id] using hn'linked
        · simpa [hn'id] using hidMemSt
      · rw [if_neg hmi] at hparked ⊢
        have hpk := hinv.parked_linked m hm hparked
        refine ⟨hpk.1, ?_⟩
        rcases hpk.2 with hl | hr
        · exact Or.inl ((hmemS m.id hmi).mpr hl)
        · exact Or.inr ((hmemR m.id hmi).mpr hr)
    chain_nodes_sound := by
      intro idC hidC
      rw [hst_wc] at hidC
      rcases hinv.chain_nodes_sound idC hidC with
        ⟨m, hm, hmid, hlink, hown, hstate, hwait⟩
      have hne : m.id ≠ id := by
        intro heq
        have hEq : idC = id := by rw [<- hmid, heq]
        apply hidNotChain
        rwa [hEq] at hidC
      exact ⟨m, holdMem m hm hne, hmid, hlink, hown, hstate, hwait⟩
    chain_disjoint := by
      intro idC hidC
      rw [hst_wc] at hidC
      have hd := hinv.chain_disjoint idC hidC
      have hne : idC ≠ id := by
        intro heq; subst idC; exact hidNotChain hidC
      constructor
      · intro hm
        exact hd.1 ((hmemS idC hne).mp hm)
      · intro hm
        exact hd.2 ((hmemR idC hne).mp hm)
    chain_nodup := by
      simpa [hst_wc] using hinv.chain_nodup
    shell_refs_eq := by
      intro m' hm'
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at ⊢
        simp [hn'shell, hshellN2, hnlinked, hshellN, hn'linked, hn'id, hst_wc, hidNotChain]
      · rw [if_neg hmi] at ⊢
        rw [hst_wc]
        exact hinv.shell_refs_eq m hm
    descriptor_exclusive := by
      intro m' hm' hboth
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hboth
        apply hinv.descriptor_exclusive n hnmem
        simpa [hn'waiter, hn'detached] using hboth
      · rw [if_neg hmi] at hboth
        exact hinv.descriptor_exclusive m hm hboth
    detached_in_chain := by
      intro m' hm' hdet
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hdet ⊢
        rw [hn'detached] at hdet
        have hc := hinv.detached_in_chain n hnmem hdet
        rw [hnid] at hc
        rw [hn'id, hst_wc]
        exact hc
      · rw [if_neg hmi] at hdet ⊢
        rw [hst_wc]
        exact hinv.detached_in_chain m hm hdet
    chain_detached := by
      intro m' hm' hc
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hc ⊢
        rw [hn'id, hst_wc] at hc
        exact absurd hc hidNotChain
      · rw [if_neg hmi] at hc ⊢
        rw [hst_wc] at hc
        exact hinv.chain_detached m hm hc
    waiter_not_done := by
      intro m' hm' hw
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hw ⊢
        rw [hn'state]
        decide
      · rw [if_neg hmi] at hw ⊢
        exact hinv.waiter_not_done m hm hw
    close_notice_sound := by
      have hcl : st.closed = c.closed := by dsimp [st]
      have hnot : st.ghost.notices = c.ghost.notices := by dsimp [st]
      simpa [hcl, hnot] using hinv.close_notice_sound
    notice_captures_sound := by
      intro n hn dw hdw
      have hn' : n ∈ c.ghost.notices := by simpa [st] using hn
      rcases hinv.notice_captures_sound n hn' dw hdw with
        ⟨w, hw, hwid, hwgen⟩
      rcases hwSub w hw with ⟨w', hw', hwid', hwgen'⟩
      refine ⟨w', ?_, hwid'.trans hwid, hwgen'.trans hwgen⟩
      simpa [st] using hw'
    wake_chain_matches_notice := by
      intro nid hkind
      have hkind' : c.wakeKind = some (.sendWake nid) := by simpa [st] using hkind
      rcases hinv.wake_chain_matches_notice nid hkind' with
        ⟨n, hn, hmid, hk, hs, heq⟩
      refine ⟨n, ?_, hmid, hk, hs, ?_⟩
      · simpa [st] using hn
      · rw [hchainDescsEq]
        exact heq
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      rw [hst_wc] at hidC
      have hne : idC ≠ id := by
        intro heq; subst idC; exact hidNotChain hidC
      have hfind : cNode? st idC = cNode? c idC := hNodeOther idC hne
      rw [hfind] at hd
      have hk := hinv.wake_chain_descriptors_sound idC hidC d hd
      simpa [st] using hk
    committed_nodup := by simpa [st] using hinv.committed_nodup
    pending_nodup := by simpa [st] using hinv.pending_nodup
    consumed_nodup := by simpa [st] using hinv.consumed_nodup
    pending_consumed_disjoint := by simpa [st] using hinv.pending_consumed_disjoint
    credit_conservation := by simpa [st] using hinv.credit_conservation
    credit_buffer_cover := by simpa [st] using hinv.credit_buffer_cover
    buffer_partition := by
      intro hd
      have hbuf_eq : cBufferPayloads st = cBufferPayloads c := by
        dsimp [st]
        unfold cBufferPayloads
        rfl
      have hd' : c.destroyed = false := by simpa [st] using hd
      have hp := hinv.buffer_partition hd'
      rw [hcst]
      simpa [hbuf_eq, hd'] using hp
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      simpa [st] using h }

private theorem cGhost_waiters_self (g : CChanGhost) :
    { g with waiters := g.waiters } = g := by
  cases g
  rfl

private theorem cChanParkSend_parked_closed {c c' : CChanState} {id : NodeId}
    (h : cChanParkSend c id = { state := c', outcome := .parked }) :
    c.closed = false := by
  unfold cChanParkSend at h
  by_cases hd : c.destroyed = true
  · simp [hd] at h
  · rw [if_neg hd] at h
    cases hget : cNode? c id with
    | none => simp [hget] at h
    | some n =>
        simp only [hget] at h
        by_cases hs : n.state ≠ .preparing
        · simp [hs] at h
        · rw [if_neg hs] at h
          by_cases hcl : c.closed = true
          · simp [hcl] at h
          · cases hcb : c.closed with
            | false => rfl
            | true => exact absurd hcb hcl

private theorem cChanParkSend_inv {c c' : CChanState} {id : NodeId}
    (hinv : CChanInv c)
    (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧ n.linked = false)
    (h : cChanParkSend c id = { state := c', outcome := .parked }) :
    CChanInv c' := by
  obtain ⟨n, hget, hprep, hnlink⟩ := hnode
  have hc' := cChanParkSend_parked_form h
  have hclosed := cChanParkSend_parked_closed h
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        have := hinv.destroyed_closed hd
        rw [hclosed] at this
        cases this
  rw [hc']
  let n' : CNode :=
    { n with state := .parked, linked := true, ownerLockHeld := true,
             shellRefs := n.shellRefs + 1 }
  have hmap : (c.nodes.map (fun m => if m.id = id then
      { m with state := .parked, linked := true, ownerLockHeld := true,
               shellRefs := m.shellRefs + 1 } else m)) =
      c.nodes.map (fun m => if m.id = id then n' else m) := by
    apply cMap_congr_mem
    intro m hm
    by_cases hmi : m.id = id
    · have hmn : m = n :=
        cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget)
          (by rw [hmi, cNode?_id hget])
      subst hmn
      simp [hmi, n']
    · simp [hmi]
  have hcEq : cParkSendState c id =
      { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
               senders := c.senders.push id, receivers := c.receivers,
               ghost := { c.ghost with waiters := c.ghost.waiters } } := by
    unfold cParkSendState
    dsimp only
    rw [hmap, cGhost_waiters_self c.ghost]
  rw [hcEq]
  refine cChanInv_parkNode (hinv := hinv) (hn := hget)
    (hprep := hprep) (hnlinked := hnlink)
    (hclosed := hclosed) (hdestroyed := hdestroyed)
    (hn'id := by simp [n', cNode?_id hget])
    (hn'state := rfl) (hn'linked := rfl) (hn'own := rfl)
    (hn'shell := rfl) (hn'waiter := rfl) (hn'detached := rfl)
    (n' := n') (hc' := rfl) (s' := c.senders.push id) (r' := c.receivers)
    (ws' := c.ghost.waiters)
    (hpush := Or.inl ⟨rfl, rfl⟩)
    (hwSub := by
      intro w hw
      exact ⟨w, hw, rfl, rfl⟩)

private theorem cChanParkRecvUnregistered_inv {c c' : CChanState} {id : NodeId}
    (hinv : CChanInv c)
    (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
      n.waiter = none ∧ n.linked = false)
    (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
    CChanInv c' := by
  obtain ⟨n, hget, hprep, hwnone, hnlink⟩ := hnode
  obtain ⟨n0, hget0, hprep0, hclosed, hc'⟩ := cChanParkRecv_parked_form h
  have hn0n : n0 = n := cNode?_unique hget0 hget
  subst n0
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        have := hinv.destroyed_closed hd
        rw [hclosed] at this
        cases this
  rw [hc']
  let n' : CNode :=
    { n with state := .parked, linked := true, ownerLockHeld := true,
             shellRefs := n.shellRefs + 1 }
  have hmap : (c.nodes.map (fun m => if m.id = id then
      { m with state := .parked, linked := true, ownerLockHeld := true,
               shellRefs := m.shellRefs + 1 } else m)) =
      c.nodes.map (fun m => if m.id = id then n' else m) := by
    apply cMap_congr_mem
    intro m hm
    by_cases hmi : m.id = id
    · have hmn : m = n :=
        cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget)
          (by rw [hmi, cNode?_id hget])
      subst hmn
      simp [hmi, n']
    · simp [hmi]
  have hcEq : cParkRecvState c id n =
      { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
               senders := c.senders, receivers := c.receivers.push id,
               ghost := { c.ghost with waiters := c.ghost.waiters } } := by
    unfold cParkRecvState
    dsimp only
    rw [hwnone]
    dsimp only
    rw [hmap, cGhost_waiters_self c.ghost]
  rw [hcEq]
  refine cChanInv_parkNode (hinv := hinv) (hn := hget)
    (hprep := hprep) (hnlinked := hnlink)
    (hclosed := hclosed) (hdestroyed := hdestroyed)
    (hn'id := by simp [n', cNode?_id hget])
    (hn'state := rfl) (hn'linked := rfl) (hn'own := rfl)
    (hn'shell := rfl) (hn'waiter := rfl) (hn'detached := rfl)
    (n' := n') (hc' := rfl) (s' := c.senders) (r' := c.receivers.push id)
    (ws' := c.ghost.waiters)
    (hpush := Or.inr ⟨rfl, rfl⟩)
    (hwSub := by
      intro w hw
      exact ⟨w, hw, rfl, rfl⟩)

private theorem cChanParkRecvRegistered_inv {c c' : CChanState} {id : NodeId}
    {desc : CWaitDesc} (hinv : CChanInv c)
    (hnode : ∃ n, cNode? c id = some n ∧ n.state = .preparing ∧
      n.waiter = some desc ∧ n.linked = false)
    (hstrict : desc.policy = .strict)
    (h : cChanParkRecv c id = { state := c', outcome := .parked }) :
    CChanInv c' := by
  obtain ⟨n, hget, hprep, hwsome, hnlink⟩ := hnode
  obtain ⟨n0, hget0, hprep0, hclosed, hc'⟩ := cChanParkRecv_parked_form h
  have hn0n : n0 = n := cNode?_unique hget0 hget
  subst n0
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        have := hinv.destroyed_closed hd
        rw [hclosed] at this
        cases this
  rw [hc']
  let n' : CNode :=
    { n with state := .parked, linked := true, ownerLockHeld := true,
             shellRefs := n.shellRefs + 1 }
  have hmap : (c.nodes.map (fun m => if m.id = id then
      { m with state := .parked, linked := true, ownerLockHeld := true,
               shellRefs := m.shellRefs + 1 } else m)) =
      c.nodes.map (fun m => if m.id = id then n' else m) := by
    apply cMap_congr_mem
    intro m hm
    by_cases hmi : m.id = id
    · have hmn : m = n :=
        cNodup_map_id_eq hinv.node_nodup hm (cNode?_mem hget)
          (by rw [hmi, cNode?_id hget])
      subst hmn
      simp [hmi, n']
    · simp [hmi]
  have hcEq : cParkRecvState c id n =
      { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
               senders := c.senders, receivers := c.receivers.push id,
               ghost := { c.ghost with waiters := c.ghost.waiters ++
                 [{ id := desc.waiter, owner := desc.owner,
                    generation := desc.generation, phase := .parked,
                    policy := desc.policy }] } } := by
    unfold cParkRecvState
    dsimp only
    rw [hwsome]
    dsimp only
    rw [hmap]
  rw [hcEq]
  refine cChanInv_parkNode (hinv := hinv) (hn := hget)
    (hprep := hprep) (hnlinked := hnlink)
    (hclosed := hclosed) (hdestroyed := hdestroyed)
    (hn'id := by simp [n', cNode?_id hget])
    (hn'state := rfl) (hn'linked := rfl) (hn'own := rfl)
    (hn'shell := rfl) (hn'waiter := rfl) (hn'detached := rfl)
    (n' := n') (hc' := rfl) (s' := c.senders) (r' := c.receivers.push id)
    (ws' := c.ghost.waiters ++
      [{ id := desc.waiter, owner := desc.owner,
         generation := desc.generation, phase := .parked,
         policy := desc.policy }])
    (hpush := Or.inr ⟨rfl, rfl⟩)
    (hwSub := by
      intro w hw
      exact ⟨w, List.mem_append.mpr (Or.inl hw), rfl, rfl⟩)

private theorem cChanCancel_preparing_inv {c c' : CChanState} {id : NodeId}
    {ret : Option CWaitDesc}
    (hinv : CChanInv c) (hget : cNode? c id = some n)
    (hstate : n.state = .preparing)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    CChanInv c' := by
  unfold cChanCancel at h
  dsimp only at h
  simp only [hget, hstate] at h
  injection h with hst _
  have hc' : c' = cNodeUpdate c id (fun m => { m with state := .cancelled }) :=
    hst.symm
  rw [hc']
  let n' : CNode := { n with state := .cancelled }
  have hnid : n.id = id := cNode?_id hget
  have hnmem : n ∈ c.nodes := cNode?_mem hget
  have hn'id : n'.id = id := by simp [n', hnid]
  have hnodes := cNodeUpdate_nodes_eq_of_nodup (c := c) (id := id) (n := n)
    (f := fun m => { m with state := .cancelled }) hinv hget
  have hnotParked : n.state ≠ .parked := by rw [hstate]; decide
  have hnotParkedNew : n'.state ≠ .parked := by
    intro hh
    exact hnotParked (by simpa [n'] using hh)
  have hidNotChain : id ∉ c.wakeChain := by
    intro hc
    rcases hinv.chain_nodes_sound id hc with
      ⟨m, hm, hmid, hlink, hown, hsttaken, hwait⟩
    have hmn : m = n :=
      cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
    subst m
    rw [hstate] at hsttaken
    cases hsttaken
  have hn'Mem : n' ∈ (cNodeUpdate c id (fun m => { m with state := .cancelled })).nodes := by
    unfold cNodeUpdate
    exact List.mem_map.mpr ⟨n, hnmem, by simp [hnid, n']⟩
  have hidNotLists := cNode_not_in_lists_of_not_parked hinv hget hnotParked
  refine cChanInv_nodeOnly (hinv := hinv) (hn := hget) (hid := hn'id)
    (hnodes := hnodes)
    (hcap := rfl) (hring := rfl) (hsize := rfl) (hhead := rfl) (htail := rfl)
    (hringCap := rfl) (hcapLow := rfl) (hcapUnb := rfl) (hclosed := rfl)
    (hdestroyed := rfl) (hsenders := rfl) (hreceivers := rfl)
    (hwakeChain := rfl) (hwakeKind := rfl) (hghost := rfl)
    (hlistSoundNew := fun hl => absurd hl hidNotLists)
    (hparkedNew := fun hp => absurd hp hnotParkedNew)
    (hlinked := rfl) (hdescExcl := by
      intro hb
      exact hinv.descriptor_exclusive n hnmem (by simpa [n'] using hb))
    (hdetached := rfl) (hshell := rfl)
    (hchainState := by intro hc; exact (hidNotChain hc).elim)
    (hwaiterDone := by
      intro _
      simp [n'])

private theorem cChanCancel_stutter_inv {c c' : CChanState} {id : NodeId}
    {n : CNode} {ret : Option CWaitDesc}
    (hinv : CChanInv c) (hget : cNode? c id = some n)
    (hstate : n.state = .taken ∨ n.state = .done ∨ n.state = .cancelled)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    CChanInv c' := by
  unfold cChanCancel at h
  dsimp only at h
  simp only [hget] at h
  rcases hstate with hst | hst | hst <;> simp only [hst] at h
  all_goals
    injection h with hc _
    rw [<- hc]
    exact hinv

private theorem cChanInv_cancelParked {c c' : CChanState} {id : NodeId}
    {n n' : CNode} {s' r' : CWaiterList} {g' : CChanGhost}
    (hinv : CChanInv c) (hget : cNode? c id = some n)
    (hstate : n.state = .parked)
    (hn'id : n'.id = id) (hn'state : n'.state = .cancelled)
    (hn'waiter : n'.waiter = none)
    (hn'linked : n'.linked = false) (hn'own : n'.ownerLockHeld = false)
    (hn'shell : n'.shellRefs = n.shellRefs - 1)
    (hn'detached : n'.detachedWaiter = n.detachedWaiter)
    (hc' : c' = { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                           senders := s', receivers := r', ghost := g' })
    (hs' : s' = (if id ∈ c.senders.nodes then c.senders.unlink id else c.senders))
    (hr' : r' = (if id ∈ c.receivers.nodes then c.receivers.unlink id else c.receivers))
    (hg' : g' = c.ghost ∨ ∃ wid,
      g' = { c.ghost with waiters := c.ghost.waiters.map (fun w =>
        if w.id = wid then { w with phase := .cancelled } else w) }) :
    CChanInv c' := by
  let st : CChanState :=
    { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
             senders := s', receivers := r', ghost := g' }
  have hcst : c' = st := by simpa [st] using hc'
  subst c'
  have hnid : n.id = id := cNode?_id hget
  have hnmem : n ∈ c.nodes := cNode?_mem hget
  have hnodesEq : st.nodes =
      c.nodes.map (fun m => if m.id = id then n' else m) := by dsimp [st]
  have hst_wc : st.wakeChain = c.wakeChain := by dsimp [st]
  have hst_cap : st.capacity = c.capacity := by dsimp [st]
  have hst_low : st.capLow = c.capLow := by dsimp [st]
  have hst_unb : st.capUnbounded = c.capUnbounded := by dsimp [st]
  have hst_closed : st.closed = c.closed := by dsimp [st]
  have hst_destroyed : st.destroyed = c.destroyed := by dsimp [st]
  have hst_ring : st.ring = c.ring := by dsimp [st]
  have hst_size : st.size = c.size := by dsimp [st]
  have hst_head : st.head = c.head := by dsimp [st]
  have hst_tail : st.tail = c.tail := by dsimp [st]
  have hst_ringCap : st.ringCap = c.ringCap := by dsimp [st]
  have hst_wk : st.wakeKind = c.wakeKind := by dsimp [st]
  have hidNotChain : id ∉ c.wakeChain := by
    intro hc
    rcases hinv.chain_nodes_sound id hc with
      ⟨m, hm, hmid, hlink, hown, hsttaken, hwait⟩
    have hmn : m = n :=
      cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmid, hnid])
    subst m
    rw [hstate] at hsttaken
    cases hsttaken
  have hpk := hinv.parked_linked n hnmem hstate
  have hlistmem : id ∈ c.senders.nodes ∨ id ∈ c.receivers.nodes := by
    simpa [hnid] using hpk.2
  have hlinkedN : n.linked = true := hpk.1
  have hchainN : n.id ∉ c.wakeChain := by simpa [hnid] using hidNotChain
  have hshellN : n.shellRefs = 2 := by
    have hs := hinv.shell_refs_eq n hnmem
    have hz : (if n.id ∈ c.wakeChain then (1 : Nat) else 0) = 0 := by simp [hchainN]
    rw [hlinkedN, hz] at hs
    simpa using hs
  have hshellN' : n'.shellRefs = 1 := by rw [hn'shell, hshellN]
  have hmemS : ∀ x, x ∈ st.senders.nodes ↔ x ∈ c.senders.nodes ∧ x ≠ id := by
    intro x
    dsimp [st]
    rw [hs']
    by_cases h : id ∈ c.senders.nodes
    · rw [if_pos h]
      exact cWaitUnlink_mem_iff
    · rw [if_neg h]
      constructor
      · intro hx; exact ⟨hx, fun hxi => h (hxi ▸ hx)⟩
      · intro hx; exact hx.1
  have hmemR : ∀ x, x ∈ st.receivers.nodes ↔ x ∈ c.receivers.nodes ∧ x ≠ id := by
    intro x
    dsimp [st]
    rw [hr']
    by_cases h : id ∈ c.receivers.nodes
    · rw [if_pos h]
      exact cWaitUnlink_mem_iff
    · rw [if_neg h]
      constructor
      · intro hx; exact ⟨hx, fun hxi => h (hxi ▸ hx)⟩
      · intro hx; exact hx.1
  have hidNotSSt : id ∉ st.senders.nodes := by
    intro h; have := (hmemS id).mp h; exact this.2 rfl
  have hidNotRSt : id ∉ st.receivers.nodes := by
    intro h; have := (hmemR id).mp h; exact this.2 rfl
  have hg_comm : g'.committedPayloads = c.ghost.committedPayloads := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_deliv : g'.deliveredPayloads = c.ghost.deliveredPayloads := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_pend : g'.pendingCredits = c.ghost.pendingCredits := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_cons : g'.consumedCredits = c.ghost.consumedCredits := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_gen : g'.generationCounter = c.ghost.generationCounter := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_not : g'.notices = c.ghost.notices := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_stop : g'.stoppedOwners = c.ghost.stoppedOwners := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_ref : g'.refusedOwnerWakes = c.ghost.refusedOwnerWakes := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_route : g'.resolutionRoute = c.ghost.resolutionRoute := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_thread : g'.thread = c.ghost.thread := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hg_settled : g'.closeSettled = c.ghost.closeSettled := by
    rcases hg' with h | ⟨wid, h⟩ <;> simp [h]
  have hgw : ∀ w ∈ c.ghost.waiters,
      ∃ w' ∈ g'.waiters, w'.id = w.id ∧ w'.generation = w.generation := by
    intro w hw
    rcases hg' with h | ⟨wid, h⟩
    · exact ⟨w, by simpa [h] using hw, rfl, rfl⟩
    · refine ⟨if w.id = wid then { w with phase := .cancelled } else w, ?_, ?_, ?_⟩
      · rw [h]
        exact List.mem_map.mpr ⟨w, hw, rfl⟩
      · by_cases hwi : w.id = wid <;> simp [hwi]
      · by_cases hwi : w.id = wid <;> simp [hwi]
  have hNodeOther : ∀ x, x ≠ id -> cNode? st x = cNode? c x := by
    intro x hx
    exact cNode?_of_nodes_eq_other_eq hn'id hx hnodesEq
  have hchainDescsEq : cChainDescs st = cChainDescs c := by
    unfold cChainDescs
    rw [hst_wc]
    apply cFilterMap_congr
    intro x hx
    have hne : x ≠ id := by
      intro h; subst x; exact hidNotChain hx
    rw [hNodeOther x hne]
  have hstListMem : ∀ x, (x ∈ st.senders.nodes ∨ x ∈ st.receivers.nodes) ↔
      ((x ∈ c.senders.nodes ∨ x ∈ c.receivers.nodes) ∧ x ≠ id) := by
    intro x
    constructor
    · rintro (h | h)
      · have := (hmemS x).mp h; exact ⟨Or.inl this.1, this.2⟩
      · have := (hmemR x).mp h; exact ⟨Or.inr this.1, this.2⟩
    · intro hx
      rcases hx with ⟨hm, hne⟩
      rcases hm with h | h
      · exact Or.inl ((hmemS x).mpr ⟨h, hne⟩)
      · exact Or.inr ((hmemR x).mpr ⟨h, hne⟩)
  refine {
    capacity_pos := by simpa [hst_cap] using hinv.capacity_pos
    ring_len := by simpa [hst_ring, hst_ringCap] using hinv.ring_len
    ring_occupied := by
      simpa [st, hst_ring, hst_size] using hinv.ring_occupied
    ring_bound := by simpa [hst_ring, hst_size, hst_ringCap] using hinv.ring_bound
    cap_bound := by simpa [hst_cap, hst_low, hst_unb] using hinv.cap_bound
    cap_shape := by simpa [hst_cap, hst_low, hst_ringCap, hst_head, hst_tail] using hinv.cap_shape
    head_tail_bounds := by
      simpa [hst_head, hst_tail, hst_ringCap, hst_size] using hinv.head_tail_bounds
    ring_canonical := by
      constructor
      · intro h0
        have h0' : c.ringCap = 0 := by rw [<- hst_ringCap]; exact h0
        simpa [hst_size] using hinv.ring_canonical.1 h0'
      · intro i hi
        have hi' : i < c.ringCap := by rw [<- hst_ringCap]; exact hi
        rw [hst_ringCap, hst_head, hst_size, hst_ring]
        exact hinv.ring_canonical.2 i hi'
    tail_relation := by
      rw [hst_ringCap, hst_head, hst_tail, hst_size]
      exact hinv.tail_relation
    destroyed_closed := by
      intro hd
      have hd' : c.destroyed = true := by rw [<- hst_destroyed]; exact hd
      rw [hst_closed]
      exact hinv.destroyed_closed hd'
    destroyed_shape := by
      intro hd
      have hd' : c.destroyed = true := by rw [<- hst_destroyed]; exact hd
      rcases hinv.destroyed_shape hd' with
        ⟨hr, hs, hrc, hhd, htl, hsn, hrn, hwc, hwk⟩
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · simpa [hst_ring] using hr
      · simpa [hst_size] using hs
      · simpa [hst_ringCap] using hrc
      · simpa [hst_head] using hhd
      · simpa [hst_tail] using htl
      · have hsn' : st.senders.nodes = [] := by
          dsimp [st]
          rw [hs']
          by_cases h : id ∈ c.senders.nodes <;> simp [h, hsn]
        exact hsn'
      · have hrn' : st.receivers.nodes = [] := by
          dsimp [st]
          rw [hr']
          by_cases h : id ∈ c.receivers.nodes <;> simp [h, hrn]
        exact hrn'
      · simpa [hst_wc] using hwc
      · simpa [hst_wk] using hwk
    closed_lists_empty := by
      intro hc
      have hc' : c.closed = true := by rw [<- hst_closed]; exact hc
      have hs := hinv.closed_lists_empty hc'
      refine ⟨?_, ?_⟩
      · dsimp [st]
        rw [hs']
        by_cases h : id ∈ c.senders.nodes <;> simp [h, hs.1]
      · dsimp [st]
        rw [hr']
        by_cases h : id ∈ c.receivers.nodes <;> simp [h, hs.2]
    node_nodup := by
      have hidsmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        dsimp [st]
        rw [List.map_map]
        apply cMap_congr_mem
        intro m hm
        by_cases hmi : m.id = id
        · simp [hmi, hn'id]
        · simp [hmi]
      rw [hidsmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      have hidL' : idL ∈ st.senders.nodes ∨ idL ∈ st.receivers.nodes :=
        List.mem_append.mp hidL
      have hx := (hstListMem idL).mp hidL'
      rcases hx with ⟨hm, hne⟩
      have hmOld : idL ∈ c.senders.nodes ∨ idL ∈ c.receivers.nodes := by
        rcases hm with h | h
        · exact Or.inl h
        · exact Or.inr h
      rcases hinv.list_nodes_member idL (List.mem_append.mpr hmOld) with ⟨m, hmNode, hmid⟩
      have hmidne : m.id ≠ id := by
        intro heq
        exact hne (by rw [<- hmid, heq])
      refine ⟨m, ?_, hmid⟩
      rw [hnodesEq]
      exact List.mem_map.mpr ⟨m, hmNode, by simp [hmidne]⟩
    list_nodes_sound := by
      intro m' hm' hlist'
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlist' ⊢
        rw [hn'id] at hlist'
        rcases hlist' with h | h
        · have := (hmemS id).mp h; exact absurd rfl this.2
        · have := (hmemR id).mp h; exact absurd rfl this.2
      · rw [if_neg hmi] at hlist' ⊢
        have hlistOld : m.id ∈ c.senders.nodes ∨ m.id ∈ c.receivers.nodes := by
          rcases hlist' with h | h
          · exact Or.inl ((hmemS m.id).mp h).1
          · exact Or.inr ((hmemR m.id).mp h).1
        have hls := hinv.list_nodes_sound m hm hlistOld
        refine ⟨hls.1, hls.2.1, hls.2.2.1, ?_, ?_⟩
        · intro h1 h2
          exact hls.2.2.2.1 ((hmemS m.id).mp h1).1 ((hmemR m.id).mp h2).1
        · intro h1 h2
          exact hls.2.2.2.2 ((hmemR m.id).mp h1).1 ((hmemS m.id).mp h2).1
    parked_linked := by
      intro m' hm' hparked
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hparked ⊢
        rw [hn'state] at hparked
        cases hparked
      · rw [if_neg hmi] at hparked ⊢
        have hp := hinv.parked_linked m hm hparked
        refine ⟨hp.1, ?_⟩
        rcases hp.2 with h | h
        · exact Or.inl ((hmemS m.id).mpr ⟨h, hmi⟩)
        · exact Or.inr ((hmemR m.id).mpr ⟨h, hmi⟩)
    chain_nodes_sound := by
      intro idC hidC
      have hwc : idC ∈ c.wakeChain := by simpa [hst_wc] using hidC
      have hneC : idC ≠ id := fun h => hidNotChain (h ▸ hwc)
      rcases hinv.chain_nodes_sound idC hwc with
        ⟨m, hm, hmid, hlink, hown, hstateC, hwait⟩
      have hmne : m.id ≠ id := by
        intro h; exact hneC (by rw [<- hmid, h])
      refine ⟨m, ?_, hmid, hlink, hown, hstateC, hwait⟩
      rw [hnodesEq]
      exact List.mem_map.mpr ⟨m, hm, by simp [hmne]⟩
    chain_disjoint := by
      intro idC hidC
      have hd := hinv.chain_disjoint idC hidC
      have hneC : idC ≠ id := by
        intro h; subst idC; exact hidNotChain hidC
      constructor
      · intro hmem
        exact hd.1 ((hmemS idC).mp hmem).1
      · intro hmem
        exact hd.2 ((hmemR idC).mp hmem).1
    chain_nodup := by
      simpa [hst_wc] using hinv.chain_nodup
    shell_refs_eq := by
      intro m' hm'
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at ⊢
        rw [hn'shell, hshellN, hn'linked, hn'id, hst_wc]
        simp [hnid, hidNotChain]
      · rw [if_neg hmi] at ⊢
        have hne : m.id ≠ id := hmi
        rw [hst_wc]
        exact hinv.shell_refs_eq m hm
    descriptor_exclusive := by
      intro m' hm' hboth
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hboth
        rw [hn'waiter] at hboth
        simp at hboth
      · rw [if_neg hmi] at hboth
        exact hinv.descriptor_exclusive m hm hboth
    detached_in_chain := by
      intro m' hm' hdet
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hdet
        rw [hn'detached] at hdet
        have hc := hinv.detached_in_chain n hnmem hdet
        rw [hnid] at hc
        exact (hidNotChain hc).elim
      · rw [if_neg hmi] at hdet ⊢
        have hc := hinv.detached_in_chain m hm hdet
        rw [hst_wc]
        exact hc
    chain_detached := by
      intro m' hm' hchain
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hchain
        have hwc : id ∈ c.wakeChain := by
          rw [<- hst_wc]
          simpa [hn'id] using hchain
        exact (hidNotChain hwc).elim
      · rw [if_neg hmi] at hchain ⊢
        exact hinv.chain_detached m hm (by simpa [hst_wc] using hchain)
    waiter_not_done := by
      intro m' hm' hw
      rw [hnodesEq] at hm'
      rcases List.mem_map.mp hm' with ⟨m, hm, hmEq⟩
      cases hmEq
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hw
        rw [hn'waiter] at hw
        simp at hw
      · rw [if_neg hmi] at hw ⊢
        exact hinv.waiter_not_done m hm hw
    close_notice_sound := by
      intro hany
      have hany' : c.ghost.notices.any (fun n => n.kind = .close) = true := by
        simpa [st, hg_not] using hany
      have hcl := hinv.close_notice_sound hany'
      simpa [hst_closed] using hcl
    notice_captures_sound := by
      intro n hn dw hdw
      have hn' : n ∈ c.ghost.notices := by simpa [st, hg_not] using hn
      rcases hinv.notice_captures_sound n hn' dw hdw with ⟨w, hw, hwid, hwgen⟩
      rcases hgw w hw with ⟨w', hw', hwid', hwgen'⟩
      refine ⟨w', ?_, ?_, ?_⟩
      · simpa [st] using hw'
      · exact hwid'.trans hwid
      · exact hwgen'.trans hwgen
    wake_chain_matches_notice := by
      intro nid hkind
      have hk' : c.wakeKind = some (.sendWake nid) := by simpa [hst_wk] using hkind
      rcases hinv.wake_chain_matches_notice nid hk' with
        ⟨n, hn, hmid, hkk, hstat, heq⟩
      refine ⟨n, ?_, hmid, hkk, hstat, ?_⟩
      · simpa [st, hg_not] using hn
      · rw [hchainDescsEq]
        exact heq
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      have hwc : idC ∈ c.wakeChain := by simpa [hst_wc] using hidC
      have hneC : idC ≠ id := fun h => hidNotChain (h ▸ hwc)
      have hfind := hNodeOther idC hneC
      rw [hfind] at hd
      have hk := hinv.wake_chain_descriptors_sound idC hwc d hd
      simpa [hst_wk] using hk
    committed_nodup := by simpa [st, hg_comm] using hinv.committed_nodup
    pending_nodup := by simpa [st, hg_pend] using hinv.pending_nodup
    consumed_nodup := by simpa [st, hg_cons] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      simpa [st, hg_pend, hg_cons] using hinv.pending_consumed_disjoint
    credit_conservation := by
      simpa [st, hg_pend, hg_cons, hg_comm] using hinv.credit_conservation
    credit_buffer_cover := by
      simpa [st, hst_size, hst_destroyed, hg_pend] using hinv.credit_buffer_cover
    buffer_partition := by
      intro hd
      have hd' : c.destroyed = false := by simpa [hst_destroyed] using hd
      have hp := hinv.buffer_partition hd'
      simpa [st, cBufferPayloads, hg_comm, hg_deliv] using hp
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      simpa [st, hg_not] using h }

private theorem cChanCancel_parked_inv {c c' : CChanState} {id : NodeId}
    {n : CNode} {ret : Option CWaitDesc}
    (hinv : CChanInv c) (hget : cNode? c id = some n)
    (hstate : n.state = .parked)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    CChanInv c' := by
  unfold cChanCancel at h
  dsimp only at h
  simp only [hget, hstate] at h
  let n' : CNode :=
    { n with state := .cancelled, waiter := none, linked := false,
             ownerLockHeld := false, shellRefs := n.shellRefs - 1,
             descriptorDrops := n.descriptorDrops +
               (if n.waiter.isSome then 1 else 0) }
  cases htarget : cNodeGhostCancelTarget c id with
  | none =>
      simp only [htarget] at h
      injection h with hst _
      have hc' : c' = { c with
          nodes := c.nodes.map (fun m => if m.id = id then n' else m),
          senders := (if id ∈ c.senders.nodes then c.senders.unlink id else c.senders),
          receivers := (if id ∈ c.receivers.nodes then c.receivers.unlink id else c.receivers),
          ghost := c.ghost } := by simpa [n'] using hst.symm
      exact cChanInv_cancelParked (hinv := hinv) (hget := hget)
        (hstate := hstate) (n' := n') (g' := c.ghost)
        (hn'id := by simp [n', cNode?_id hget])
        (hn'state := rfl) (hn'waiter := rfl) (hn'linked := rfl)
        (hn'own := rfl) (hn'shell := rfl) (hn'detached := rfl)
        (hc' := hc') (hs' := rfl) (hr' := rfl) (hg' := Or.inl rfl)
  | some wid =>
      simp only [htarget] at h
      injection h with hst _
      have hc' : c' = { c with
          nodes := c.nodes.map (fun m => if m.id = id then n' else m),
          senders := (if id ∈ c.senders.nodes then c.senders.unlink id else c.senders),
          receivers := (if id ∈ c.receivers.nodes then c.receivers.unlink id else c.receivers),
          ghost := { c.ghost with waiters := c.ghost.waiters.map (fun w =>
            if w.id = wid then { w with phase := .cancelled } else w) } } := by
        simpa [n'] using hst.symm
      exact cChanInv_cancelParked (hinv := hinv) (hget := hget)
        (hstate := hstate) (n' := n')
        (g' := { c.ghost with waiters := c.ghost.waiters.map (fun w =>
          if w.id = wid then { w with phase := .cancelled } else w) })
        (hn'id := by simp [n', cNode?_id hget])
        (hn'state := rfl) (hn'waiter := rfl) (hn'linked := rfl)
        (hn'own := rfl) (hn'shell := rfl) (hn'detached := rfl)
        (hc' := hc') (hs' := rfl) (hr' := rfl)
        (hg' := Or.inr ⟨wid, rfl⟩)

private theorem cChanCancel_inv {c c' : CChanState} {id : NodeId}
    {ret : Option CWaitDesc}
    (hinv : CChanInv c)
    (h : cChanCancel c id = { state := c', returned := ret }) :
    CChanInv c' := by
  cases hget : cNode? c id with
  | none =>
      unfold cChanCancel at h
      dsimp only at h
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      rw [<- hc]
      exact hinv
  | some n =>
      cases hstate : n.state with
      | preparing => exact cChanCancel_preparing_inv hinv hget hstate h
      | parked => exact cChanCancel_parked_inv hinv hget hstate h
      | taken => exact cChanCancel_stutter_inv hinv hget (Or.inl hstate) h
      | done => exact cChanCancel_stutter_inv hinv hget (Or.inr (Or.inl hstate)) h
      | cancelled => exact cChanCancel_stutter_inv hinv hget (Or.inr (Or.inr hstate)) h

private theorem cChanTrySendRefused_inv {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hinv : CChanInv c)
    (hout : (cChanTrySend c pid credit nid).outcome ≠ .sent)
    (h : c' = (cChanTrySend c pid credit nid).state) :
    CChanInv c' := by
  rw [cChanTrySend_refused_state hout h]
  exact hinv

private theorem cChanTryRecvZero_inv {c c' : CChanState} {wid : WaiterId}
    (hinv : CChanInv c) (hsize : c.size = 0)
    (h : c' = (cChanTryRecv c wid).state) :
    CChanInv c' := by
  have hc : c' = c := by
    rw [h]
    unfold cChanTryRecv
    rw [if_pos hsize]
    by_cases hcl : c.closed = true
    · rw [if_pos hcl]
    · rw [if_neg hcl]
  rw [hc]
  exact hinv

private theorem cChanCloseRefused_inv {c c' : CChanState}
    (hinv : CChanInv c) (h : c' = c) : CChanInv c' := by
  rw [h]
  exact hinv

private theorem cChanTrySendNoParked_inv {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hinv : CChanInv c)
    (hclosed : c.closed = false) (hfull : ¬ cFull c)
    (hrecvEmpty : c.receivers.nodes = [])
    (hfreshP : pid ∉ c.ghost.committedPayloads)
    (hfreshC : credit ∉ c.ghost.pendingCredits ∧ credit ∉ c.ghost.consumedCredits)
    (h : c' = (cChanTrySend c pid credit nid).state) :
    CChanInv c' := by
  let p : CChanState := cRingPush c pid
  let g : CChanGhost :=
    { p.ghost with
      committedPayloads := p.ghost.committedPayloads ++ [pid],
      pendingCredits := p.ghost.pendingCredits ++ [credit],
      thread := { p.ghost.thread with
        effectTrace := p.ghost.thread.effectTrace ++ [.nativeLock, .nativeLock] } }
  have hc' : c' = { p with ghost := g } := by
    rw [h]
    simpa [p, g] using cChanTrySend_noParked_state hclosed hfull hrecvEmpty
  let st : CChanState := { p with ghost := g }
  have hcst : c' = st := by simpa [st] using hc'
  rw [hcst]
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        have := hinv.destroyed_closed hd
        rw [hclosed] at this
        cases this
  obtain ⟨hpcap, hplow, hpunb, hpclosed, hpdes, hpghost, hpsend, hprecv,
    hpnode, hpwc, hpwk, hpsize⟩ := cRingPush_fields c pid
  obtain ⟨hlb_len, hlb_size, hlb_bound, hlb_cap⟩ := cRingPush_len_bound hinv hfull pid
  obtain ⟨hts_zsize, hts_zh, hts_bd, hts_rel⟩ := cRingPush_tail_shape hinv hfull pid
  obtain ⟨hcan_z, hcan_all⟩ := cRingPush_canonical hinv hfull pid
  obtain ⟨hocc_eq, hocc_inc⟩ := cRingPush_occupied hinv hfull pid
  have hbuf : cBufferPayloads p = cBufferPayloads c ++ [pid] := by
    simpa [p] using cRingPush_buffer hinv hfull pid
  have hbuf_st : cBufferPayloads st = cBufferPayloads c ++ [pid] :=
    (cBufferPayloads_ghost_update p g).trans hbuf
  refine {
    capacity_pos := by simpa [st, p, hpcap] using hinv.capacity_pos
    ring_len := by simpa [st, p] using hlb_len
    ring_occupied := by simpa [st, p] using hocc_eq
    ring_bound := by simpa [st, p] using hlb_bound
    cap_bound := by
      intro hb
      have hb' : p.capUnbounded = false := by simpa [st] using hb
      have hbP : p.capUnbounded = false := hb'
      have hle := hlb_cap hbP
      simpa [st, p, hplow] using hle
    cap_shape := by
      intro hb
      have hbP : p.capUnbounded = true := by simpa [st] using hb
      have hb' : c.capUnbounded = true := by rwa [hpunb] at hbP
      simpa [st, p, hplow] using hinv.cap_shape hb'
    head_tail_bounds := by
      constructor
      · intro hz
        have hz' : p.ringCap = 0 := by simpa [st] using hz
        exact ⟨by simpa [st, p] using (hts_zh hz').1,
               by simpa [st, p] using (hts_zh hz').2⟩
      · intro hpos
        have hposP : 0 < p.ringCap := by simpa [st] using hpos
        simpa [st, p] using hts_bd hposP
    ring_canonical := by
      constructor
      · simpa [st, p] using hcan_z
      · intro i hi
        have hiP : i < p.ringCap := by simpa [st] using hi
        simpa [st, p] using hcan_all i hiP
    tail_relation := by
      simpa [st, p] using hts_rel
    destroyed_closed := by
      intro hd
      have hdP : p.destroyed = true := by simpa [st] using hd
      have hd' : c.destroyed = true := by rwa [hpdes] at hdP
      have hcl := hinv.destroyed_closed hd'
      rw [hclosed] at hcl
      simp at hcl
    destroyed_shape := by
      intro hd
      have hdP : p.destroyed = true := by simpa [st] using hd
      have hd' : c.destroyed = true := by rwa [hpdes] at hdP
      rw [hdestroyed] at hd'
      simp at hd'
    closed_lists_empty := by
      intro hc
      have hcP : p.closed = true := by simpa [st] using hc
      have hc' : c.closed = true := by rwa [hpclosed] at hcP
      rw [hclosed] at hc'
      simp at hc'
    node_nodup := by simpa [st, p, hpnode] using hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      have hidL' : idL ∈ c.senders.nodes ++ c.receivers.nodes := by
        simpa [st, p, hpsend, hprecv] using hidL
      have hm := hinv.list_nodes_member idL hidL'
      simpa [st, p, hpnode] using hm
    list_nodes_sound := by
      intro n hn hlist
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      have hlist' : (n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes) := by
        rcases hlist with h | h
        · left; exact by simpa [st, p, hpsend] using h
        · right; exact by simpa [st, p, hprecv] using h
      have hs := hinv.list_nodes_sound n hn' hlist'
      simpa [st, p, hpnode, hpsend, hprecv] using hs
    parked_linked := by
      intro n hn hparked
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      have hp := hinv.parked_linked n hn' hparked
      simpa [st, p, hpnode, hpsend, hprecv] using hp
    chain_nodes_sound := by
      intro idC hidC
      have hwc : idC ∈ c.wakeChain := by simpa [st, p, hpwc] using hidC
      have h := hinv.chain_nodes_sound idC hwc
      simpa [st, p, hpnode, hpwc] using h
    chain_disjoint := by
      intro idC hidC
      have hwc : idC ∈ c.wakeChain := by simpa [st, p, hpwc] using hidC
      have hd := hinv.chain_disjoint idC hwc
      have hd' : idC ∉ c.senders.nodes ∧ idC ∉ c.receivers.nodes := hd
      simpa [st, p, hpsend, hprecv, hpwc] using hd'
    chain_nodup := by simpa [st, p, hpwc] using hinv.chain_nodup
    shell_refs_eq := by
      intro n hn
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      have hs := hinv.shell_refs_eq n hn'
      simpa [st, p, hpwc, hpnode] using hs
    descriptor_exclusive := by
      intro n hn hboth
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      exact hinv.descriptor_exclusive n hn' hboth
    detached_in_chain := by
      intro n hn hdet
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      have hc := hinv.detached_in_chain n hn' hdet
      simpa [st, p, hpwc] using hc
    chain_detached := by
      intro n hn hchain
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      have hwc : n.id ∈ c.wakeChain := by simpa [st, p, hpwc] using hchain
      exact hinv.chain_detached n hn' hwc
    waiter_not_done := by
      intro n hn hw
      have hn' : n ∈ c.nodes := by simpa [st, p, hpnode] using hn
      exact hinv.waiter_not_done n hn' hw
    close_notice_sound := by
      intro hany
      have hany' : c.ghost.notices.any (fun n => n.kind = .close) = true := by
        simpa [st, g, p, hpghost] using hany
      have hcl := hinv.close_notice_sound hany'
      rw [hclosed] at hcl
      simp at hcl
    notice_captures_sound := by
      intro n hn dw hdw
      have hn' : n ∈ c.ghost.notices := by simpa [st, g, p, hpghost] using hn
      have hr := hinv.notice_captures_sound n hn' dw hdw
      simpa [st, g, p, hpghost] using hr
    wake_chain_matches_notice := by
      intro nid hkind
      have hkind' : c.wakeKind = some (.sendWake nid) := by
        simpa [st, p, hpwk] using hkind
      have hwc_st : st.wakeChain = c.wakeChain := by simpa [st, p] using hpwc
      have hnode_st : st.nodes = c.nodes := by simpa [st, p] using hpnode
      have hcdesc : cChainDescs st = cChainDescs c := by
        unfold cChainDescs
        rw [hwc_st]
        apply cFilterMap_congr
        intro x hx
        have hfind : cNode? st x = cNode? c x := by
          unfold cNode?
          rw [hnode_st]
        rw [hfind]
      rcases hinv.wake_chain_matches_notice nid hkind' with
        ⟨n, hn, hmid, hkk, hstat, heq⟩
      refine ⟨n, by simpa [st, g, p, hpghost] using hn, hmid, hkk, hstat, ?_⟩
      rw [hcdesc]
      exact heq
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      have hwc : idC ∈ c.wakeChain := by simpa [st, p, hpwc] using hidC
      have hnode_st : st.nodes = c.nodes := by simpa [st, p] using hpnode
      have hnfind : cNode? st idC = cNode? c idC := by
        unfold cNode?
        rw [hnode_st]
      rw [hnfind] at hd
      have hk := hinv.wake_chain_descriptors_sound idC hwc d hd
      simpa [st, p, hpwk] using hk
    committed_nodup := by
      have hnd : (c.ghost.committedPayloads ++ [pid]).Nodup := by
        rw [List.nodup_append]
        refine ⟨hinv.committed_nodup, by simp, ?_⟩
        intro x hx y hy
        simp at hy
        subst hy
        exact fun hxy => hfreshP (hxy ▸ hx)
      simpa [st, g, p, hpghost] using hnd
    pending_nodup := by
      have hnd : (c.ghost.pendingCredits ++ [credit]).Nodup := by
        rw [List.nodup_append]
        refine ⟨hinv.pending_nodup, by simp, ?_⟩
        intro x hx y hy
        simp at hy
        subst hy
        exact fun hxy => hfreshC.1 (hxy ▸ hx)
      simpa [st, g, p, hpghost] using hnd
    consumed_nodup := by simpa [st, g, p, hpghost] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      intro x hx hcon
      have hx' : x ∈ c.ghost.pendingCredits ∨ x = credit := by
        simpa [st, g, p, hpghost, List.mem_append, List.mem_singleton] using hx
      have hcon' : x ∈ c.ghost.consumedCredits := by simpa [st, g, p, hpghost] using hcon
      rcases hx' with h | h
      · exact hinv.pending_consumed_disjoint x h hcon'
      · subst x
        exact hfreshC.2 hcon'
    credit_conservation := by
      simp only [st, g, p, hpghost, List.length_append, List.length_singleton]
      have hc := hinv.credit_conservation
      omega
    credit_buffer_cover := by
      intro hd
      have hdP : p.destroyed = false := by simpa [st] using hd
      have hd' : c.destroyed = false := by rwa [hpdes] at hdP
      simp only [st, g, p, hpghost, List.length_append, List.length_singleton]
      rw [hpsize, hinv.credit_buffer_cover hd']
    buffer_partition := by
      intro hd
      have hdP : p.destroyed = false := by simpa [st] using hd
      have hd' : c.destroyed = false := by rwa [hpdes] at hdP
      have hperm := hinv.buffer_partition hd'
      have hcomm : (c.ghost.committedPayloads ++ [pid]).Perm
          ((cBufferPayloads c ++ [pid]) ++ c.ghost.deliveredPayloads.map Prod.fst) := by
        have hswap := List.perm_append_comm
          (l₁ := c.ghost.deliveredPayloads.map Prod.fst) (l₂ := [pid])
        refine List.Perm.trans (hperm.append_right [pid]) ?_
        simpa [List.append_assoc] using
          List.Perm.append_left (cBufferPayloads c) (by simpa using hswap)
      have hcommS : st.ghost.committedPayloads.Perm
          ((cBufferPayloads c ++ [pid]) ++ c.ghost.deliveredPayloads.map Prod.fst) := by
        simpa [st, g, p, hpghost] using hcomm
      have hdelivS : st.ghost.deliveredPayloads = c.ghost.deliveredPayloads := by
        simp [st, g, p, hpghost]
      change st.ghost.committedPayloads.Perm
        (cBufferPayloads st ++ st.ghost.deliveredPayloads.map Prod.fst)
      rw [hbuf_st, hdelivS]
      simpa [List.append_assoc] using hcommS
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      simpa [st, g, p, hpghost] using h }

private theorem cCapturedDw_mem {ws : List ChannelWaiter} {dw : DetachedWaiter}
    (h : dw ∈ capturedOfParkedChannel ws) :
    ∃ w ∈ ws, w.phase = .parked ∧ w.id = dw.waiterId ∧ w.generation = dw.generation := by
  unfold capturedOfParkedChannel at h
  rcases List.mem_filterMap.mp h with ⟨w, hw, hmap⟩
  by_cases hp : w.phase = .parked
  · rw [if_pos hp] at hmap
    injection hmap with hdw
    cases hdw
    exact ⟨w, hw, hp, rfl, rfl⟩
  · rw [if_neg hp] at hmap
    cases hmap

private def cDetachNode (n : CNode) : CNode :=
  { n with state := .taken, linked := false, ownerLockHeld := false,
           detachedWaiter := n.waiter, waiter := none }

private theorem cChanCloseOpen_inv {c c' : CChanState} {nid : NoticeId}
    (hinv : CChanInv c) (hclosed : c.closed = false)
    (hdestroyed : c.destroyed = false)
    (hsendersNodup : c.senders.nodes.Nodup)
    (hrecvNodup : c.receivers.nodes.Nodup)
    (h : c' = (cChanClose c nid).state) :
    CChanInv c' := by
  let waiters' := (cChanProject c).waiters.map (fun w =>
    if w.phase = .parked then { w with phase := .taken } else w)
  let notice : ChannelNotice :=
    { noticeId := nid, kind := .close, payload := none,
      waiterIds := (cChanProject c).parkedWaiterIds,
      captured := capturedOfParkedChannel (cChanProject c).waiters,
      status := .detached }
  let nodes' := c.nodes.map (fun n =>
    if n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes then cDetachNode n else n)
  let st : CChanState :=
    { c with closed := true, nodes := nodes',
             senders := c.senders.empty, receivers := c.receivers.empty,
             wakeChain := c.wakeChain ++ c.senders.nodes ++ c.receivers.nodes,
             wakeKind := some (.closeWake nid),
             ghost := { c.ghost with waiters := waiters',
                                      notices := c.ghost.notices ++ [notice] } }
  have hcst : c' = st := by
    unfold cChanClose at h
    have hpreF : ¬ (c.closed || c.destroyed) = true := by simp [hclosed, hdestroyed]
    rw [if_neg hpreF] at h
    dsimp only at h
    simpa [st, nodes', waiters', notice, cDetachNode, cChanProject] using h
  rw [hcst]
  have hdestroyedN : c.destroyed = false := hdestroyed
  have hst_s : st.senders.nodes = [] := rfl
  have hst_r : st.receivers.nodes = [] := rfl
  have hst_wc : st.wakeChain =
      c.wakeChain ++ c.senders.nodes ++ c.receivers.nodes := rfl
  have hst_nodes : st.nodes = c.nodes.map (fun n =>
      if n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes then cDetachNode n else n) := rfl
  have hst_closed : st.closed = true := rfl
  have hst_destroyed : st.destroyed = c.destroyed := rfl
  have hst_cap : st.capacity = c.capacity := rfl
  have hst_low : st.capLow = c.capLow := rfl
  have hst_unb : st.capUnbounded = c.capUnbounded := rfl
  have hst_ring : st.ring = c.ring := rfl
  have hst_size : st.size = c.size := rfl
  have hst_head : st.head = c.head := rfl
  have hst_tail : st.tail = c.tail := rfl
  have hst_rc : st.ringCap = c.ringCap := rfl
  have hst_wk : st.wakeKind = some (.closeWake nid) := rfl
  have hst_ghost : st.ghost =
      { c.ghost with waiters := waiters', notices := c.ghost.notices ++ [notice] } := rfl
  have hst_waiters : st.ghost.waiters = waiters' := rfl
  have hst_notices : st.ghost.notices = c.ghost.notices ++ [notice] := rfl
  have hst_comm : st.ghost.committedPayloads = c.ghost.committedPayloads := rfl
  have hst_deliv : st.ghost.deliveredPayloads = c.ghost.deliveredPayloads := rfl
  have hst_pend : st.ghost.pendingCredits = c.ghost.pendingCredits := rfl
  have hst_cons : st.ghost.consumedCredits = c.ghost.consumedCredits := rfl
  have hSRDisj : ∀ x ∈ c.senders.nodes, x ∉ c.receivers.nodes := by
    intro x hxS hxR
    have hm := hinv.list_nodes_member x (List.mem_append.mpr (Or.inl hxS))
    rcases hm with ⟨n, hn, hmid⟩
    have hs := hinv.list_nodes_sound n hn (Or.inl (by rwa [hmid]))
    exact hs.2.2.2.1 (by rwa [hmid]) (by rwa [hmid])
  refine {
    capacity_pos := by simpa [hst_cap] using hinv.capacity_pos
    ring_len := by simpa [hst_ring, hst_rc] using hinv.ring_len
    ring_occupied := by simpa [hst_ring, hst_size] using hinv.ring_occupied
    ring_bound := by simpa [hst_ring, hst_size, hst_rc] using hinv.ring_bound
    cap_bound := by simpa [hst_cap, hst_low, hst_unb] using hinv.cap_bound
    cap_shape := by simpa [hst_cap, hst_low, hst_unb] using hinv.cap_shape
    head_tail_bounds := by simpa [hst_head, hst_tail, hst_rc, hst_size] using hinv.head_tail_bounds
    ring_canonical := by
      constructor
      · intro h0
        have h0' : c.ringCap = 0 := by rw [<- hst_rc]; exact h0
        simpa [hst_size] using hinv.ring_canonical.1 h0'
      · intro i hi
        have hi' : i < c.ringCap := by rw [<- hst_rc]; exact hi
        rw [hst_rc, hst_head, hst_size, hst_ring]
        exact hinv.ring_canonical.2 i hi'
    tail_relation := by
      rw [hst_rc, hst_head, hst_tail, hst_size]
      exact hinv.tail_relation
    destroyed_closed := by
      intro hd
      have hd' : c.destroyed = true := by simpa [hst_destroyed] using hd
      rw [hdestroyed] at hd'
    destroyed_shape := by
      intro hd
      have hd' : c.destroyed = true := by simpa [hst_destroyed] using hd
      rw [hdestroyed] at hd'
      simp at hd'
    closed_lists_empty := by
      intro _
      exact ⟨rfl, rfl⟩
    node_nodup := by
      have hidsmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        rw [hst_nodes, List.map_map]
        apply cMap_congr_mem
        intro n hn
        by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
        · simp [hmem, cDetachNode]
        · simp [hmem]
      rw [hidsmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      simp [hst_s, hst_r] at hidL
    list_nodes_sound := by
      intro n hn hlist
      simp [hst_s, hst_r] at hlist
    parked_linked := by
      intro n' hn' hp
      have hmem' := hn'
      rw [hst_nodes] at hmem'
      rcases List.mem_map.mp hmem' with ⟨n, hn, rfl⟩
      by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hmem] at hp
        simp [cDetachNode] at hp
      · rw [if_neg hmem] at hp
        have hpk := hinv.parked_linked n hn hp
        exact absurd hpk.2 hmem
    chain_nodes_sound := by
      intro idC hidC
      have hmemC : idC ∈ c.wakeChain ∨ idC ∈ c.senders.nodes ∨ idC ∈ c.receivers.nodes := by
        have h := hidC
        rw [hst_wc] at h
        simpa [List.mem_append, or_assoc] using h
      rcases hmemC with hw | hs | hr
      · rcases hinv.chain_nodes_sound idC hw with
          ⟨n, hn, hmid, hlink, hown, hstate, hwait⟩
        have hnNotMem : ¬ (n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes) := by
          intro h
          rcases h with h1 | h2
          · exact (hinv.chain_disjoint idC hw).1 (by simpa [hmid] using h1)
          · exact (hinv.chain_disjoint idC hw).2 (by simpa [hmid] using h2)
        refine ⟨n, ?_, hmid, hlink, hown, hstate, hwait⟩
        rw [hst_nodes]
        exact List.mem_map.mpr ⟨n, hn, by simp [hnNotMem]⟩
      · have hml := hinv.list_nodes_member idC (List.mem_append.mpr (Or.inl hs))
        rcases hml with ⟨n, hn, hmid⟩
        have hls := hinv.list_nodes_sound n hn (Or.inl (by rwa [hmid]))
        have hsel : n.id ∈ c.senders.nodes := by rwa [hmid]
        refine ⟨cDetachNode n, ?_, by simp [cDetachNode, hmid], rfl, rfl, rfl, rfl⟩
        · rw [hst_nodes]
          exact List.mem_map.mpr ⟨n, hn, by simp [hsel]⟩
      · have hml := hinv.list_nodes_member idC (List.mem_append.mpr (Or.inr hr))
        rcases hml with ⟨n, hn, hmid⟩
        have hls := hinv.list_nodes_sound n hn (Or.inr (by rwa [hmid]))
        have hsel : n.id ∈ c.receivers.nodes := by rwa [hmid]
        refine ⟨cDetachNode n, ?_, by simp [cDetachNode, hmid], rfl, rfl, rfl, rfl⟩
        · rw [hst_nodes]
          exact List.mem_map.mpr ⟨n, hn, by simp [hsel]⟩
    chain_disjoint := by
      intro idC hidC
      simp [hst_s, hst_r]
    chain_nodup := by
      have hWS : (c.wakeChain ++ c.senders.nodes).Nodup := by
        rw [List.nodup_append]
        refine ⟨hinv.chain_nodup, hsendersNodup, ?_⟩
        intro x hx y hy hxy
        subst y
        exact (hinv.chain_disjoint x hx).1 hy
      rw [hst_wc]
      rw [List.nodup_append]
      refine ⟨hWS, hrecvNodup, ?_⟩
      intro x hx y hy hxy
      subst y
      rcases List.mem_append.mp hx with hw | hS
      · exact (hinv.chain_disjoint x hw).2 hy
      · exact hSRDisj x hS hy
    shell_refs_eq := by
      intro n' hn'
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hmem]
        have hls := hinv.list_nodes_sound n hn hmem
        have hnotChain : n.id ∉ c.wakeChain := by
          intro hc
          rcases hmem with hS | hR
          · exact (hinv.chain_disjoint n.id hc).1 hS
          · exact (hinv.chain_disjoint n.id hc).2 hR
        have hnewChain : n.id ∈ st.wakeChain := by
          rw [hst_wc]
          rcases hmem with hS | hR
          · exact List.mem_append.mpr (Or.inl (List.mem_append.mpr (Or.inr hS)))
          · exact List.mem_append.mpr (Or.inr hR)
        have hs := hinv.shell_refs_eq n hn
        simp [cDetachNode, hls.2.1, hnotChain, hnewChain] at hs ⊢
        exact hs
      · rw [if_neg hmem]
        have hs := hinv.shell_refs_eq n hn
        have hnotS : n.id ∉ c.senders.nodes := fun h => hmem (Or.inl h)
        have hnotR : n.id ∉ c.receivers.nodes := fun h => hmem (Or.inr h)
        rw [hst_wc]
        simp only [List.mem_append, hnotS, hnotR, or_false]
        exact hs
    descriptor_exclusive := by
      intro n' hn' hboth
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hmem] at hboth
        simp [cDetachNode] at hboth
      · rw [if_neg hmem] at hboth
        exact hinv.descriptor_exclusive n hn hboth
    detached_in_chain := by
      intro n' hn' hdet
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hmem] at hdet ⊢
        simp only [cDetachNode]
        rw [hst_wc]
        rcases hmem with hS | hR
        · exact List.mem_append.mpr (Or.inl (List.mem_append.mpr (Or.inr hS)))
        · exact List.mem_append.mpr (Or.inr hR)
      · rw [if_neg hmem] at hdet ⊢
        have hc := hinv.detached_in_chain n hn hdet
        rw [hst_wc]
        exact List.mem_append.mpr (Or.inl (List.mem_append.mpr (Or.inl hc)))
    chain_detached := by
      intro n' hn' hchain
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hmem]
        simp [cDetachNode]
      · rw [if_neg hmem] at hchain ⊢
        have hc : n.id ∈ c.wakeChain := by
          have h := hchain
          rw [hst_wc] at h
          simpa [List.mem_append, hmem] using h
        exact hinv.chain_detached n hn hc
    waiter_not_done := by
      intro n' hn' hw
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmem : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
      · rw [if_pos hmem] at hw ⊢
        simp [cDetachNode]
      · rw [if_neg hmem] at hw ⊢
        exact hinv.waiter_not_done n hn hw
    close_notice_sound := by
      intro _
      rfl
    notice_captures_sound := by
      intro n hn dw hdw
      have hn' : n ∈ c.ghost.notices ++ [notice] := by simpa [st] using hn
      rcases List.mem_append.mp hn' with hold | hnew
      · have hr := hinv.notice_captures_sound n hold dw hdw
        rcases hr with ⟨w, hw, hwid, hwgen⟩
        refine ⟨if w.phase = .parked then { w with phase := .taken } else w,
          ?_, ?_, ?_⟩
        · show _ ∈ waiters'
          exact List.mem_map.mpr ⟨w, hw, rfl⟩
        · by_cases hp : w.phase = .parked <;> simp [hp, hwid]
        · by_cases hp : w.phase = .parked <;> simp [hp, hwgen]
      · simp at hnew
        subst n
        simp [notice] at hdw
        rcases cCapturedDw_mem hdw with ⟨w, hw, hp, hwid, hwgen⟩
        refine ⟨if w.phase = .parked then { w with phase := .taken } else w,
          ?_, ?_, ?_⟩
        · show _ ∈ waiters'
          exact List.mem_map.mpr ⟨w, hw, rfl⟩
        · simp [hp, hwid]
        · simp [hp, hwgen]
    wake_chain_matches_notice := by
      intro nid' hkind
      simp [hst_wk] at hkind
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      simp [hst_wk]
    committed_nodup := by simpa [hst_comm] using hinv.committed_nodup
    pending_nodup := by simpa [hst_pend] using hinv.pending_nodup
    consumed_nodup := by simpa [hst_cons] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      simpa [hst_pend, hst_cons] using hinv.pending_consumed_disjoint
    credit_conservation := by
      simpa [hst_pend, hst_cons, hst_comm] using hinv.credit_conservation
    credit_buffer_cover := by
      intro hd
      have hd' : c.destroyed = false := by simpa [hst_destroyed] using hd
      simpa [hst_pend, hst_size] using hinv.credit_buffer_cover hd'
    buffer_partition := by
      intro hd
      have hd' : c.destroyed = false := by simpa [hst_destroyed] using hd
      have hbuf : cBufferPayloads st = cBufferPayloads c := by
        unfold cBufferPayloads
        rw [hst_rc, hst_size, hst_head, hst_ring]
      have hp := hinv.buffer_partition hd'
      simpa [hst_comm, hst_deliv, hbuf] using hp
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      intro n hn hnd dw hdw
      have hn' : n ∈ c.ghost.notices ++ [notice] := by simpa [st] using hn
      rcases List.mem_append.mp hn' with hold | hnew
      · exact h n hold hnd dw hdw
      · simp at hnew
        subst n
        exact absurd rfl hnd
  }

private theorem cChanInv_closeSettled {c : CChanState} (hinv : CChanInv c) (b : Bool) :
    CChanInv { c with ghost := { c.ghost with closeSettled := b } } := by
  refine {
    capacity_pos := hinv.capacity_pos
    ring_len := hinv.ring_len
    ring_occupied := hinv.ring_occupied
    ring_bound := hinv.ring_bound
    cap_bound := hinv.cap_bound
    cap_shape := hinv.cap_shape
    head_tail_bounds := hinv.head_tail_bounds
    ring_canonical := hinv.ring_canonical
    tail_relation := hinv.tail_relation
    destroyed_closed := hinv.destroyed_closed
    destroyed_shape := hinv.destroyed_shape
    closed_lists_empty := hinv.closed_lists_empty
    node_nodup := hinv.node_nodup
    list_nodes_member := hinv.list_nodes_member
    list_nodes_sound := hinv.list_nodes_sound
    parked_linked := hinv.parked_linked
    chain_nodes_sound := hinv.chain_nodes_sound
    chain_disjoint := hinv.chain_disjoint
    chain_nodup := hinv.chain_nodup
    shell_refs_eq := hinv.shell_refs_eq
    descriptor_exclusive := hinv.descriptor_exclusive
    detached_in_chain := hinv.detached_in_chain
    chain_detached := hinv.chain_detached
    waiter_not_done := hinv.waiter_not_done
    close_notice_sound := hinv.close_notice_sound
    notice_captures_sound := hinv.notice_captures_sound
    wake_chain_matches_notice := hinv.wake_chain_matches_notice
    wake_chain_descriptors_sound := hinv.wake_chain_descriptors_sound
    committed_nodup := hinv.committed_nodup
    pending_nodup := hinv.pending_nodup
    consumed_nodup := hinv.consumed_nodup
    pending_consumed_disjoint := hinv.pending_consumed_disjoint
    credit_conservation := hinv.credit_conservation
    credit_buffer_cover := hinv.credit_buffer_cover
    buffer_partition := hinv.buffer_partition
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      simpa using h }


private theorem cChanTryRecvPopCore_inv {c : CChanState}
    {pid : PayloadId} {wid : WaiterId}
    (hinv : CChanInv c) (hsize : 0 < c.size)
    (hhead : (c.ring[c.head]?).join = some pid)
    (hfreshW : ∀ w ∈ c.ghost.waiters, w.id ≠ wid)
    (hsendersNodup : c.senders.nodes.Nodup) :
    CChanInv (cTryRecvPopCore c pid wid) := by
  let p : CChanState := cRingPop c
  let st : CChanState := cTryRecvPopCore c pid wid
  change CChanInv st
  obtain ⟨hpcap, hplow, hpunb, hpclosed, hpdes, hpghost, hpsend, hprec,
    hpnode, hpwc, hpwk, hprc, hptail, hpsize⟩ := cRingPop_fields c
  obtain ⟨hlb_len, hlb_bound, hlb_cap, hocc_eq, hocc_inc⟩ :=
    cRingPop_len_occupied hinv hsize pid hhead
  obtain ⟨hcan_z, hcan_all⟩ := cRingPop_canonical hinv hsize
  obtain ⟨hts_zsz, hts_zh, hts_bd, hts_rel⟩ := cRingPop_tail_shape hinv hsize
  have hbuf_ring : cBufferPayloads c = pid :: cBufferPayloads p := by
    simpa [p] using cRingPop_buffer hinv hsize pid hhead
  obtain ⟨hcl, hdel, hpen, hcon, hwai, hnot, hcom, hgen, hstop, href, hres,
    hthr, hsett, hcap, hbuf_core⟩ := cTryRecvPopCore_fields c pid wid
  have hst_ring : st.ring = p.ring := rfl
  have hst_rc : st.ringCap = p.ringCap := rfl
  have hst_head : st.head = p.head := rfl
  have hst_tail : st.tail = p.tail := rfl
  have hst_size : st.size = p.size := rfl
  have hst_low : st.capLow = p.capLow := rfl
  have hst_unb : st.capUnbounded = p.capUnbounded := rfl
  have hst_closed : st.closed = p.closed := rfl
  have hst_des : st.destroyed = p.destroyed := rfl
  have hst_nodes : st.nodes = c.nodes.map (fun m =>
      if m.id ∈ c.senders.nodes then cDetachNode m else m) := by
    unfold st cTryRecvPopCore
    dsimp only
    rw [hpnode]
    simp [cDetachNode]
  have hst_s : st.senders.nodes = [] := by
    unfold st cTryRecvPopCore
    rfl
  have hst_r : st.receivers.nodes = c.receivers.nodes := by
    unfold st cTryRecvPopCore
    dsimp only
    rw [hprec]
  have hst_wc : st.wakeChain = c.wakeChain ++ c.senders.nodes := by
    unfold st cTryRecvPopCore
    dsimp only
    rw [hpwc]
  have hst_wk : st.wakeKind =
      (if c.senders.nodes = [] then c.wakeKind else some .senderWake) := by
    unfold st cTryRecvPopCore
    dsimp only
    rw [hpwk]
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        rcases hinv.destroyed_shape hd with ⟨_, hs, _⟩
        omega
  have hpend_len : c.ghost.pendingCredits.length = c.size :=
    hinv.credit_buffer_cover hdestroyed
  have hpend_pos : 0 < c.ghost.pendingCredits.length := by omega
  obtain ⟨x, xs, hpendEq⟩ : ∃ x xs, c.ghost.pendingCredits = x :: xs := by
    cases h : c.ghost.pendingCredits with
    | nil => simp [h] at hpend_pos
    | cons x xs => exact ⟨x, xs, rfl⟩
  have hpend_tail : c.ghost.pendingCredits.tail = xs := by rw [hpendEq]; rfl
  have hpend_take : c.ghost.pendingCredits.take 1 = [x] := by rw [hpendEq]; rfl
  have hpend_len_xs : xs.length + 1 = c.size := by
    have := hpend_len; rw [hpendEq] at this; simpa using this
  have hst_pend : st.ghost.pendingCredits = xs := by rw [hpen, hpend_tail]
  have hst_cons : st.ghost.consumedCredits = c.ghost.consumedCredits ++ [x] := by
    rw [hcon, hpend_take]
  have hst_comm : st.ghost.committedPayloads = c.ghost.committedPayloads := hcom
  have hst_deliv : st.ghost.deliveredPayloads =
      c.ghost.deliveredPayloads ++ [(pid, wid)] := hdel
  have hSRDisj : ∀ y ∈ c.senders.nodes, y ∉ c.receivers.nodes := by
    intro y hyS hyR
    rcases hinv.list_nodes_member y (List.mem_append.mpr (Or.inl hyS)) with ⟨n, hn, hmid⟩
    have hls := hinv.list_nodes_sound n hn (Or.inl (by rwa [hmid]))
    exact hls.2.2.2.1 (by rwa [hmid]) (by rwa [hmid])
  refine {
    capacity_pos := by simpa [st, hcap] using hinv.capacity_pos
    ring_len := by simpa [st, p, cTryRecvPopCore] using hlb_len
    ring_occupied := by simpa [st, p, cTryRecvPopCore] using hocc_eq
    ring_bound := by simpa [st, p, cTryRecvPopCore] using hlb_bound
    cap_bound := by
      intro hb
      have hbP : p.capUnbounded = false := by
        simpa [st, p, cTryRecvPopCore] using hb
      have hbC : c.capUnbounded = false := by rwa [hpunb] at hbP
      have hle := hlb_cap hbC
      simpa [st, p, cTryRecvPopCore] using hle
    cap_shape := by
      intro hb
      have hbP : p.capUnbounded = true := by
        simpa [st, p, cTryRecvPopCore] using hb
      have hbC : c.capUnbounded = true := by rwa [hpunb] at hbP
      simpa [st, p, cTryRecvPopCore, hplow] using hinv.cap_shape hbC
    head_tail_bounds := by
      constructor
      · intro hz
        have hzP : p.ringCap = 0 := by simpa [st, p, cTryRecvPopCore] using hz
        have hbd := hts_zh hzP
        exact ⟨by simpa [st, p, cTryRecvPopCore] using hbd.1,
               by simpa [st, p, cTryRecvPopCore] using hbd.2⟩
      · intro hpos
        have hposP : 0 < p.ringCap := by simpa [st, p, cTryRecvPopCore] using hpos
        have hbd := hts_bd hposP
        exact ⟨by simpa [st, p, cTryRecvPopCore] using hbd.1,
               by simpa [st, p, cTryRecvPopCore] using hbd.2⟩
    ring_canonical := by
      constructor
      · intro hz
        have hzP : p.ringCap = 0 := by simpa [st, p, cTryRecvPopCore] using hz
        simpa [st, p, cTryRecvPopCore] using hcan_z hzP
      · intro i hi
        have hiP : i < p.ringCap := by simpa [st, p, cTryRecvPopCore] using hi
        simpa [st, p, cTryRecvPopCore] using hcan_all i hiP
    tail_relation := by
      simpa [st, p, cTryRecvPopCore] using hts_rel
    destroyed_closed := by
      intro hd
      have hdP : p.destroyed = true := by simpa [st, p, cTryRecvPopCore] using hd
      have hd' : c.destroyed = true := by rwa [hpdes] at hdP
      rw [hdestroyed] at hd'
      simp at hd'
    destroyed_shape := by
      intro hd
      have hdP : p.destroyed = true := by simpa [st, p, cTryRecvPopCore] using hd
      have hd' : c.destroyed = true := by rwa [hpdes] at hdP
      rw [hdestroyed] at hd'
      simp at hd'
    closed_lists_empty := by
      intro hc
      have hcP : p.closed = true := by simpa [st, p, cTryRecvPopCore] using hc
      have hc' : c.closed = true := by rwa [hpclosed] at hcP
      have hs := hinv.closed_lists_empty hc'
      refine ⟨rfl, ?_⟩
      simpa [hst_r] using hs.2
    node_nodup := by
      have hidsmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        rw [hst_nodes, List.map_map]
        apply cMap_congr_mem
        intro n hn
        by_cases hmem : n.id ∈ c.senders.nodes
        · simp [hmem, cDetachNode]
        · simp [hmem]
      rw [hidsmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      have hmemR : idL ∈ c.receivers.nodes := by
        have h := hidL
        rw [hst_s, hst_r] at h
        simpa using h
      rcases hinv.list_nodes_member idL (List.mem_append.mpr (Or.inr hmemR)) with
        ⟨n, hn, hmid⟩
      have hnNotS : n.id ∉ c.senders.nodes := by
        intro hS
        have hls := hinv.list_nodes_sound n hn (Or.inr (by rwa [hmid]))
        exact hls.2.2.2.2 (by rwa [hmid]) hS
      refine ⟨n, ?_, hmid⟩
      rw [hst_nodes]
      exact List.mem_map.mpr ⟨n, hn, by simp [hnNotS]⟩
    list_nodes_sound := by
      intro n' hn' hlist
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS] at hlist ⊢
        have hlistR : n.id ∈ c.receivers.nodes := by
          have h := hlist
          rw [hst_s, hst_r] at h
          simpa [cDetachNode] using h
        have hls := hinv.list_nodes_sound n hn (Or.inl hmemS)
        exact absurd hlistR (hls.2.2.2.1 hmemS)
      · rw [if_neg hmemS] at hlist ⊢
        have hlistR : n.id ∈ c.receivers.nodes := by
          have h := hlist
          rw [hst_s, hst_r] at h
          simpa using h
        have hls := hinv.list_nodes_sound n hn (Or.inr hlistR)
        refine ⟨hls.1, hls.2.1, hls.2.2.1, ?_, ?_⟩
        · intro hh; simp [hst_s] at hh
        · intro _ hh; simp [hst_s] at hh
    parked_linked := by
      intro n' hn' hp
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS] at hp ⊢
        simp [cDetachNode] at hp
      · rw [if_neg hmemS] at hp ⊢
        have hpk := hinv.parked_linked n hn hp
        refine ⟨hpk.1, ?_⟩
        rcases hpk.2 with hl | hr
        · exact absurd hl hmemS
        · exact Or.inr (by simpa [hst_r] using hr)
    chain_nodes_sound := by
      intro idC hidC
      have hmemC : idC ∈ c.wakeChain ∨ idC ∈ c.senders.nodes := by
        have h := hidC
        rw [hst_wc] at h
        exact List.mem_append.mp h
      rcases hmemC with hw | hs
      · rcases hinv.chain_nodes_sound idC hw with
          ⟨n, hn, hmid, hlink, hown, hstate, hwait⟩
        have hnNotS : n.id ∉ c.senders.nodes := by
          intro hS
          exact (hinv.chain_disjoint idC hw).1 (by simpa [hmid] using hS)
        refine ⟨n, ?_, hmid, hlink, hown, hstate, hwait⟩
        rw [hst_nodes]
        exact List.mem_map.mpr ⟨n, hn, by simp [hnNotS]⟩
      · rcases hinv.list_nodes_member idC (List.mem_append.mpr (Or.inl hs)) with
          ⟨n, hn, hmid⟩
        have hls := hinv.list_nodes_sound n hn (Or.inl (by rwa [hmid]))
        have hsel : n.id ∈ c.senders.nodes := by rwa [hmid]
        refine ⟨cDetachNode n, ?_, by simp [cDetachNode, hmid], rfl, rfl, rfl, rfl⟩
        rw [hst_nodes]
        exact List.mem_map.mpr ⟨n, hn, by simp [hsel]⟩
    chain_disjoint := by
      intro idC hidC
      have hc : idC ∈ c.wakeChain ∨ idC ∈ c.senders.nodes := by
        have h := hidC
        rw [hst_wc] at h
        exact List.mem_append.mp h
      refine ⟨?_, ?_⟩
      · intro h; simp [hst_s] at h
      · intro h
        rw [hst_r] at h
        rcases hc with hw | hs
        · exact (hinv.chain_disjoint idC hw).2 h
        · exact hSRDisj idC hs h
    chain_nodup := by
      rw [hst_wc]
      rw [List.nodup_append]
      refine ⟨hinv.chain_nodup, hsendersNodup, ?_⟩
      intro y hy z hz hyz
      subst z
      exact (hinv.chain_disjoint y hy).1 hz
    shell_refs_eq := by
      intro n' hn'
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS]
        have hls := hinv.list_nodes_sound n hn (Or.inl hmemS)
        have hnotChain : n.id ∉ c.wakeChain := by
          intro hc; exact (hinv.chain_disjoint n.id hc).1 hmemS
        have hnewChain : n.id ∈ st.wakeChain := by
          rw [hst_wc]; exact List.mem_append.mpr (Or.inr hmemS)
        have hs := hinv.shell_refs_eq n hn
        simp [cDetachNode, hls.2.1, hnotChain, hnewChain] at hs ⊢
        exact hs
      · rw [if_neg hmemS]
        have hs := hinv.shell_refs_eq n hn
        rw [hst_wc]
        simp only [List.mem_append, hmemS, or_false]
        exact hs
    descriptor_exclusive := by
      intro n' hn' hboth
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS] at hboth
        simp [cDetachNode] at hboth
      · rw [if_neg hmemS] at hboth
        exact hinv.descriptor_exclusive n hn hboth
    detached_in_chain := by
      intro n' hn' hdet
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS] at hdet ⊢
        simp only [cDetachNode]
        rw [hst_wc]
        exact List.mem_append.mpr (Or.inr hmemS)
      · rw [if_neg hmemS] at hdet ⊢
        have hc := hinv.detached_in_chain n hn hdet
        rw [hst_wc]
        exact List.mem_append.mpr (Or.inl hc)
    chain_detached := by
      intro n' hn' hchain
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS]
        simp [cDetachNode]
      · rw [if_neg hmemS] at hchain ⊢
        have hc : n.id ∈ c.wakeChain := by
          have h := hchain
          rw [hst_wc] at h
          rcases List.mem_append.mp h with hw | hs
          · exact hw
          · exact absurd hs hmemS
        exact hinv.chain_detached n hn hc
    waiter_not_done := by
      intro n' hn' hw
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemS : n.id ∈ c.senders.nodes
      · rw [if_pos hmemS] at hw ⊢
        simp [cDetachNode]
      · rw [if_neg hmemS] at hw ⊢
        exact hinv.waiter_not_done n hn hw
    close_notice_sound := by
      intro hany
      have hany' : c.ghost.notices.any (fun n => n.kind = .close) = true := by
        simpa [st, hnot] using hany
      have hc := hinv.close_notice_sound hany'
      simpa [st, p, cTryRecvPopCore, hpclosed] using hc
    notice_captures_sound := by
      intro n hn dw hdw
      have hn' : n ∈ c.ghost.notices := by simpa [st, hnot] using hn
      rcases hinv.notice_captures_sound n hn' dw hdw with ⟨w, hw, hwid, hwgen⟩
      have hw' : w ∈ st.ghost.waiters := by
        rw [hwai]
        exact List.mem_append.mpr (Or.inl hw)
      exact ⟨w, hw', hwid, hwgen⟩
    wake_chain_matches_notice := by
      intro nid hkind
      by_cases hsEmpty : c.senders.nodes = []
      · have hkind' : c.wakeKind = some (.sendWake nid) := by
          have h := hkind
          rw [hst_wk] at h
          simpa [hsEmpty] using h
        have hcdesc : cChainDescs st = cChainDescs c := by
          unfold cChainDescs
          rw [hst_wc]
          simp only [hsEmpty, List.append_nil]
          apply cFilterMap_congr
          intro y hy
          have hnodes : st.nodes = c.nodes := by
            rw [hst_nodes]
            simp [hsEmpty]
          have hfind : cNode? st y = cNode? c y := by
            unfold cNode?; rw [hnodes]
          rw [hfind]
        rcases hinv.wake_chain_matches_notice nid hkind' with
          ⟨n, hn, hmid, hkk, hstat, heq⟩
        refine ⟨n, by simpa [st, hnot] using hn, hmid, hkk, hstat, ?_⟩
        rw [hcdesc]; exact heq
      · have hkindFalse : (if c.senders.nodes = [] then c.wakeKind else some .senderWake) =
            some (.sendWake nid) := by
          have h := hkind
          rw [hst_wk] at h
          exact h
        rw [if_neg hsEmpty] at hkindFalse
        simp at hkindFalse
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      by_cases hsEmpty : c.senders.nodes = []
      · have hwcOld : st.wakeChain = c.wakeChain := by
          rw [hst_wc, hsEmpty, List.append_nil]
        have hnodes : st.nodes = c.nodes := by
          rw [hst_nodes]
          simp [hsEmpty]
        have hnfind : cNode? st idC = cNode? c idC := by
          unfold cNode?; rw [hnodes]
        rw [hnfind] at hd
        have hwc : idC ∈ c.wakeChain := by simpa [hwcOld] using hidC
        have hk := hinv.wake_chain_descriptors_sound idC hwc d hd
        have hwkSome : st.wakeKind.isSome = true := by
          rw [hst_wk]; simp [hsEmpty, hk]
        exact hwkSome
      · rw [hst_wk]
        simp [hsEmpty]
    committed_nodup := by simpa [hst_comm] using hinv.committed_nodup
    pending_nodup := by
      rw [hst_pend]
      have hnd := hinv.pending_nodup
      rw [hpendEq] at hnd
      exact (List.nodup_cons.mp hnd).2
    consumed_nodup := by
      rw [hst_cons]
      have hxNotCons : x ∉ c.ghost.consumedCredits :=
        hinv.pending_consumed_disjoint x (by rw [hpendEq]; simp)
      rw [List.nodup_append]
      refine ⟨hinv.consumed_nodup, by simp, ?_⟩
      intro y hy z hz
      simp at hz
      have hzx : z = x := by simpa [eq_comm] using hz
      subst z
      exact fun hyx => hxNotCons (by
        have hyx' : y = x := by simpa [eq_comm] using hyx
        rwa [hyx'] at hy)
    pending_consumed_disjoint := by
      intro y hy hcon
      rw [hst_pend] at hy
      rw [hst_cons] at hcon
      have hyPend : y ∈ c.ghost.pendingCredits := by
        rw [hpendEq]; exact List.mem_cons_of_mem x hy
      rcases List.mem_append.mp hcon with hc | hx
      · exact hinv.pending_consumed_disjoint y hyPend hc
      · simp at hx
        have hyx : y = x := by simpa [eq_comm] using hx
        subst y
        have hnd := hinv.pending_nodup
        rw [hpendEq] at hnd
        have hxnot : x ∉ xs := (List.nodup_cons.mp hnd).1
        exact hxnot hy
    credit_conservation := by
      rw [hst_pend, hst_cons, hst_comm, List.length_append, List.length_singleton]
      have hcc := hinv.credit_conservation
      rw [hpendEq] at hcc
      simp at hcc
      omega
    credit_buffer_cover := by
      intro hd
      have hdP : p.destroyed = false := by simpa [st, p, cTryRecvPopCore] using hd
      have hd' : c.destroyed = false := by rwa [hpdes] at hdP
      rw [hst_pend, hst_size, hpsize]
      have hcov := hinv.credit_buffer_cover hd'
      omega
    buffer_partition := by
      intro hd
      have hdP : p.destroyed = false := by simpa [st, p, cTryRecvPopCore] using hd
      have hd' : c.destroyed = false := by rwa [hpdes] at hdP
      have hp := hinv.buffer_partition hd'
      have hdelMap : st.ghost.deliveredPayloads.map Prod.fst =
          c.ghost.deliveredPayloads.map Prod.fst ++ [pid] := by
        rw [hst_deliv, List.map_append, List.map_singleton]
      have hbufSt : cBufferPayloads st = cBufferPayloads p := by
        simpa [st] using hbuf_core
      rw [hst_comm, hdelMap, hbufSt]
      have hp' : c.ghost.committedPayloads.Perm
          (pid :: (cBufferPayloads p ++ c.ghost.deliveredPayloads.map Prod.fst)) := by
        have hp0 := hp
        rw [hbuf_ring] at hp0
        simpa [List.append_assoc] using hp0
      have hrot := List.perm_append_comm
        (l₁ := [pid]) (l₂ := cBufferPayloads p ++ c.ghost.deliveredPayloads.map Prod.fst)
      have h1 : (pid :: (cBufferPayloads p ++ c.ghost.deliveredPayloads.map Prod.fst)).Perm
          ((cBufferPayloads p ++ c.ghost.deliveredPayloads.map Prod.fst) ++ [pid]) := by
        simpa using hrot
      have h2 : ((cBufferPayloads p ++ c.ghost.deliveredPayloads.map Prod.fst) ++ [pid]).Perm
          (cBufferPayloads p ++ (c.ghost.deliveredPayloads.map Prod.fst ++ [pid])) := by
        rw [List.append_assoc]
      exact hp'.trans (h1.trans h2)
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      simpa [st, hnot] using h }

private theorem cChanTryRecvPop_inv {c c' : CChanState}
    {pid : PayloadId} {wid : WaiterId}
    (hinv : CChanInv c) (hsize : 0 < c.size)
    (hhead : (c.ring[c.head]?).join = some pid)
    (hfreshW : ∀ w ∈ c.ghost.waiters, w.id ≠ wid)
    (hsendersNodup : c.senders.nodes.Nodup)
    (h : c' = cTryRecvPopState c pid wid) :
    CChanInv c' := by
  have hc := cChanTryRecvPopCore_inv hinv hsize hhead hfreshW hsendersNodup
  have hc' : c' = { cTryRecvPopCore c pid wid with
      ghost := cGhostSettled
        (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid))
        (cTryRecvPopCore c pid wid).ghost } := by
    rw [h, cTryRecvPopState_eq]
  by_cases hs : (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid)) = true
  · rw [hc']
    have hset : cGhostSettled
        (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid))
        (cTryRecvPopCore c pid wid).ghost =
        { (cTryRecvPopCore c pid wid).ghost with closeSettled := true } := by
      simp [cGhostSettled, hs]
    rw [hset]
    simpa using cChanInv_closeSettled (c := cTryRecvPopCore c pid wid) hc true
  · rw [hc']
    have hset : cGhostSettled
        (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid))
        (cTryRecvPopCore c pid wid).ghost =
        (cTryRecvPopCore c pid wid).ghost := by
      cases hv : (c.closed && cSettleConditionsBool (cTryRecvPopCore c pid wid)) with
      | false => rfl
      | true => exact absurd hv hs
    rw [hset]
    simpa using hc

private theorem cChanTrySendWake_inv {c c' : CChanState}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId}
    (hinv : CChanInv c)
    (hclosed : c.closed = false) (hfull : ¬ cFull c)
    (hrecvNonEmpty : c.receivers.nodes ≠ [])
    (hrecvNodup : c.receivers.nodes.Nodup)
    (hfreshP : pid ∉ c.ghost.committedPayloads)
    (hfreshC : credit ∉ c.ghost.pendingCredits ∧ credit ∉ c.ghost.consumedCredits)
    (hchainEmpty : c.wakeChain = [])
    (hcorr : (cChainDescs c').map CWaitDesc.waiter =
      (capturedOfParkedChannel (cChanProject c).waiters).map DetachedWaiter.waiterId)
    (h : c' = (cChanTrySend c pid credit nid).state) :
    CChanInv c' := by
  let p : CChanState := cRingPush c pid
  let gp : CChanGhost :=
    { p.ghost with
      committedPayloads := p.ghost.committedPayloads ++ [pid],
      pendingCredits := p.ghost.pendingCredits ++ [credit],
      thread := { p.ghost.thread with
        effectTrace := p.ghost.thread.effectTrace ++ [.nativeLock, .nativeLock] } }
  let c1 : CChanState := { p with ghost := gp }
  let waiters' := (cChanProject c).waiters.map (fun w =>
    if w.phase = .parked then { w with phase := .taken } else w)
  let notice : ChannelNotice :=
    { noticeId := nid, kind := .wake, payload := some pid,
      waiterIds := (cChanProject c).parkedWaiterIds,
      captured := capturedOfParkedChannel (cChanProject c).waiters,
      status := .detached }
  let gh' : CChanGhost := { c1.ghost with waiters := waiters' }
  let gh'' : CChanGhost := { gh' with notices := c1.ghost.notices ++ [notice] }
  let nodes' := c.nodes.map (fun n =>
    if n.id ∈ c.receivers.nodes then cDetachNode n else n)
  let recv' := c1.receivers.empty
  let wc' := c1.wakeChain ++ c.receivers.nodes
  let wk' : Option CChanWakeKind := some (CChanWakeKind.sendWake nid)
  let st : CChanState :=
    { c1 with nodes := nodes', receivers := recv', wakeChain := wc',
              wakeKind := wk', ghost := gh'' }
  have hcst : c' = st := by
    rw [h]
    unfold cChanTrySend
    have hclF : ¬ c.closed = true := by simp [hclosed]
    rw [if_neg hclF, if_neg hfull, if_neg hrecvNonEmpty]
    simpa [st, c1, p, gp, gh', gh'', nodes', recv', wc', wk', waiters',
      notice, cDetachNode, cChanProject]
  rw [hcst]
  obtain ⟨hpcap, hplow, hpunb, hpclosed, hpdes, hpghost, hpsend, hprec,
    hpnode, hpwc, hpwk, hpsize⟩ := cRingPush_fields c pid
  obtain ⟨hlb_len, hlb_size, hlb_bound, hlb_cap⟩ := cRingPush_len_bound hinv hfull pid
  obtain ⟨hts_zsz, hts_zh, hts_bd, hts_rel⟩ := cRingPush_tail_shape hinv hfull pid
  obtain ⟨hcan_z, hcan_all⟩ := cRingPush_canonical hinv hfull pid
  obtain ⟨hocc_eq, hocc_inc⟩ := cRingPush_occupied hinv hfull pid
  have hbuf_push : cBufferPayloads p = cBufferPayloads c ++ [pid] := by
    simpa [p] using cRingPush_buffer hinv hfull pid
  have hbuf_st : cBufferPayloads st = cBufferPayloads c ++ [pid] := by
    have hbuf_p : cBufferPayloads st = cBufferPayloads p := by
      have h1 : st.ring = p.ring := rfl
      have h2 : st.ringCap = p.ringCap := rfl
      have h3 : st.head = p.head := rfl
      have h4 : st.size = p.size := rfl
      unfold cBufferPayloads
      rw [h1, h2, h3, h4]
    exact hbuf_p.trans hbuf_push
  have hst_cap : st.capacity = c.capacity := hpcap
  have hst_low : st.capLow = c.capLow := hplow
  have hst_unb : st.capUnbounded = c.capUnbounded := hpunb
  have hst_closed : st.closed = c.closed := hpclosed
  have hst_des : st.destroyed = c.destroyed := hpdes
  have hst_ring : st.ring = p.ring := rfl
  have hst_rc : st.ringCap = p.ringCap := rfl
  have hst_head : st.head = p.head := rfl
  have hst_tail : st.tail = p.tail := rfl
  have hst_size : st.size = p.size := rfl
  have hst_s : st.senders.nodes = c.senders.nodes := by
    change p.senders.nodes = c.senders.nodes
    exact congrArg CWaiterList.nodes hpsend
  have hst_r : st.receivers.nodes = [] := rfl
  have hst_nodes : st.nodes = c.nodes.map (fun n =>
      if n.id ∈ c.receivers.nodes then cDetachNode n else n) := by
    dsimp only [st, c1, nodes']
  have hst_wc : st.wakeChain = c.receivers.nodes := by
    change p.wakeChain ++ c.receivers.nodes = c.receivers.nodes
    rw [show p.wakeChain = c.wakeChain from hpwc, hchainEmpty]
    rfl
  have hst_wk : st.wakeKind = some (.sendWake nid) := rfl
  have hst_ghost_comm : st.ghost.committedPayloads =
      c.ghost.committedPayloads ++ [pid] := by
    change gp.committedPayloads = c.ghost.committedPayloads ++ [pid]
    dsimp only [gp, p]
    simp [hpghost]
  have hst_ghost_deliv : st.ghost.deliveredPayloads = c.ghost.deliveredPayloads := by
    change gp.deliveredPayloads = c.ghost.deliveredPayloads
    dsimp only [gp, p]
    simp [hpghost]
  have hst_ghost_pend : st.ghost.pendingCredits =
      c.ghost.pendingCredits ++ [credit] := by
    change gp.pendingCredits = c.ghost.pendingCredits ++ [credit]
    dsimp only [gp, p]
    simp [hpghost]
  have hst_ghost_cons : st.ghost.consumedCredits = c.ghost.consumedCredits := by
    change gp.consumedCredits = c.ghost.consumedCredits
    dsimp only [gp, p]
    simp [hpghost]
  have hst_ghost_notices : st.ghost.notices = c.ghost.notices ++ [notice] := by
    change gp.notices ++ [notice] = c.ghost.notices ++ [notice]
    dsimp only [gp, p]
    simp [hpghost]
  have hst_ghost_waiters : st.ghost.waiters = waiters' := by rfl
  have hdestroyed : c.destroyed = false := by
    cases hd : c.destroyed with
    | false => rfl
    | true =>
        have hcl := hinv.destroyed_closed hd
        rw [hclosed] at hcl
        simp at hcl
  have hRSDisj : ∀ y ∈ c.receivers.nodes, y ∉ c.senders.nodes := by
    intro y hyR hyS
    rcases hinv.list_nodes_member y (List.mem_append.mpr (Or.inr hyR)) with ⟨n, hn, hmid⟩
    have hls := hinv.list_nodes_sound n hn (Or.inr (by rwa [hmid]))
    exact hls.2.2.2.2 (by rwa [hmid]) (by rwa [hmid])
  have hwmap : ∀ w ∈ c.ghost.waiters,
      ∃ w' ∈ waiters', w'.id = w.id ∧ w'.generation = w.generation := by
    intro w hw
    subst waiters'
    -- waiters' is let; use simplified membership
    refine ⟨if w.phase = .parked then { w with phase := .taken } else w, ?_, ?_, ?_⟩
    · show _ ∈ (cChanProject c).waiters.map (fun w =>
        if w.phase = .parked then { w with phase := .taken } else w)
      exact List.mem_map.mpr ⟨w, by simpa [cChanProject] using hw, rfl⟩
    · by_cases hp : w.phase = .parked <;> simp [hp]
    · by_cases hp : w.phase = .parked <;> simp [hp]
  have hcorr' : (cChainDescs st).map CWaitDesc.waiter =
      (capturedOfParkedChannel (cChanProject c).waiters).map DetachedWaiter.waiterId := by
    simpa [hcst] using hcorr
  refine {
    capacity_pos := by simpa [hst_cap] using hinv.capacity_pos
    ring_len := by simpa [st, p, c1] using hlb_len
    ring_occupied := by simpa [st, p, c1] using hocc_eq
    ring_bound := by simpa [st, p, c1] using hlb_bound
    cap_bound := by
      intro hb
      have hbC : c.capUnbounded = false := by
        rw [<- hst_unb]
        exact hb
      have hbP : p.capUnbounded = false := by
        rw [hpunb]
        exact hbC
      have hle := hlb_cap hbP
      simpa [st, p, c1, hplow] using hle
    cap_shape := by
      intro hb
      have hbC : c.capUnbounded = true := by
        rw [<- hst_unb]
        exact hb
      simpa [st, p, c1, hplow] using hinv.cap_shape hbC
    head_tail_bounds := by
      constructor
      · intro hz
        have hzP : p.ringCap = 0 := by simpa [st, p, c1] using hz
        have hbd := hts_zh hzP
        exact ⟨by simpa [st, p, c1] using hbd.1,
               by simpa [st, p, c1] using hbd.2⟩
      · intro hpos
        have hposP : 0 < p.ringCap := by simpa [st, p, c1] using hpos
        have hbd := hts_bd hposP
        exact ⟨by simpa [st, p, c1] using hbd.1,
               by simpa [st, p, c1] using hbd.2⟩
    ring_canonical := by
      constructor
      · intro hz
        have hzP : p.ringCap = 0 := by simpa [st, p, c1] using hz
        simpa [st, p, c1] using hcan_z hzP
      · intro i hi
        have hiP : i < p.ringCap := by simpa [st, p, c1] using hi
        simpa [st, p, c1] using hcan_all i hiP
    tail_relation := by simpa [st, p, c1] using hts_rel
    destroyed_closed := by
      intro hd
      have hdP : p.destroyed = true := by simpa [st, c1, p] using hd
      have hd' : c.destroyed = true := by rwa [hpdes] at hdP
      rw [hdestroyed] at hd'
      simp at hd'
    destroyed_shape := by
      intro hd
      have hdP : p.destroyed = true := by simpa [st, c1, p] using hd
      have hd' : c.destroyed = true := by rwa [hpdes] at hdP
      rw [hdestroyed] at hd'
      simp at hd'
    closed_lists_empty := by
      intro hc
      have hcP : p.closed = true := by simpa [st, c1, p] using hc
      have hc' : c.closed = true := by rwa [hpclosed] at hcP
      rw [hclosed] at hc'
      simp at hc'
    node_nodup := by
      have hidsmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        rw [hst_nodes, List.map_map]
        apply cMap_congr_mem
        intro n hn
        by_cases hmem : n.id ∈ c.receivers.nodes
        · simp [hmem, cDetachNode]
        · simp [hmem]
      rw [hidsmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      have hmemS : idL ∈ c.senders.nodes := by
        have h := hidL
        rw [hst_s, hst_r, List.append_nil] at h
        exact h
      rcases hinv.list_nodes_member idL (List.mem_append.mpr (Or.inl hmemS)) with
        ⟨n, hn, hmid⟩
      have hnNotR : n.id ∉ c.receivers.nodes := by
        intro hR
        have hls := hinv.list_nodes_sound n hn (Or.inl (by rwa [hmid]))
        exact hls.2.2.2.1 (by rwa [hmid]) hR
      refine ⟨n, ?_, hmid⟩
      rw [hst_nodes]
      exact List.mem_map.mpr ⟨n, hn, by simp [hnNotR]⟩
    list_nodes_sound := by
      intro n' hn' hlist
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR] at hlist ⊢
        have hlistS : n.id ∈ c.senders.nodes := by
          have h := hlist
          rw [hst_s, hst_r] at h
          simpa [cDetachNode] using h
        have hls := hinv.list_nodes_sound n hn (Or.inr hmemR)
        exact absurd hlistS (hls.2.2.2.2 hmemR)
      · rw [if_neg hmemR] at hlist ⊢
        have hlistS : n.id ∈ c.senders.nodes := by
          have h := hlist
          rw [hst_s, hst_r] at h
          simpa using h
        have hls := hinv.list_nodes_sound n hn (Or.inl hlistS)
        refine ⟨hls.1, hls.2.1, hls.2.2.1, ?_, ?_⟩
        · intro _ hhR
          have hhR' : n.id ∈ c.receivers.nodes := by simpa [hst_r] using hhR
          exact hmemR hhR'
        · intro hhR _
          have hhR' : n.id ∈ c.receivers.nodes := by simpa [hst_r] using hhR
          exact hmemR hhR'
    parked_linked := by
      intro n' hn' hp
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR] at hp ⊢
        simp [cDetachNode] at hp
      · rw [if_neg hmemR] at hp ⊢
        have hpk := hinv.parked_linked n hn hp
        refine ⟨hpk.1, ?_⟩
        rcases hpk.2 with hl | hr
        · exact Or.inl (by simpa [hst_s] using hl)
        · exact absurd hr hmemR
    chain_nodes_sound := by
      intro idC hidC
      have hR : idC ∈ c.receivers.nodes := by
        have h := hidC
        rw [hst_wc] at h
        exact h
      rcases hinv.list_nodes_member idC (List.mem_append.mpr (Or.inr hR)) with
        ⟨n, hn, hmid⟩
      have hls := hinv.list_nodes_sound n hn (Or.inr (by rwa [hmid]))
      have hmemR : n.id ∈ c.receivers.nodes := by rwa [hmid]
      refine ⟨cDetachNode n, ?_, by simp [cDetachNode, hmid], rfl, rfl, rfl, rfl⟩
      rw [hst_nodes]
      exact List.mem_map.mpr ⟨n, hn, by simp [hmemR]⟩
    chain_disjoint := by
      intro idC hidC
      have hR : idC ∈ c.receivers.nodes := by
        have h := hidC
        rw [hst_wc] at h
        exact h
      refine ⟨?_, ?_⟩
      · intro hmem
        have hmemS : idC ∈ c.senders.nodes := by simpa [hst_s] using hmem
        exact hRSDisj idC hR hmemS
      · intro hmem
        simp [hst_r] at hmem
    chain_nodup := by
      rw [hst_wc]
      exact hrecvNodup
    shell_refs_eq := by
      intro n' hn'
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR]
        have hls := hinv.list_nodes_sound n hn (Or.inr hmemR)
        have hnotChain : n.id ∉ c.wakeChain := by
          rw [hchainEmpty]; simp
        have hnewChain : n.id ∈ st.wakeChain := by
          rw [hst_wc]; exact hmemR
        have hs := hinv.shell_refs_eq n hn
        simp [cDetachNode, hls.2.1, hnotChain, hnewChain] at hs ⊢
        exact hs
      · rw [if_neg hmemR]
        have hs := hinv.shell_refs_eq n hn
        simpa [hst_wc, hchainEmpty, hmemR] using hs
    descriptor_exclusive := by
      intro n' hn' hboth
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR] at hboth
        simp [cDetachNode] at hboth
      · rw [if_neg hmemR] at hboth
        exact hinv.descriptor_exclusive n hn hboth
    detached_in_chain := by
      intro n' hn' hdet
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR] at hdet ⊢
        simp only [cDetachNode]
        rw [hst_wc]
        exact hmemR
      · rw [if_neg hmemR] at hdet ⊢
        have hc := hinv.detached_in_chain n hn hdet
        rw [hchainEmpty] at hc
        exact absurd hc (by simp)
    chain_detached := by
      intro n' hn' hchain
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR]
        simp [cDetachNode]
      · rw [if_neg hmemR] at hchain ⊢
        have hR : n.id ∈ c.receivers.nodes := by
          have h := hchain
          rw [hst_wc] at h
          exact h
        exact absurd hR hmemR
    waiter_not_done := by
      intro n' hn' hw
      rw [hst_nodes] at hn'
      rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
      by_cases hmemR : n.id ∈ c.receivers.nodes
      · rw [if_pos hmemR] at hw ⊢
        simp [cDetachNode]
      · rw [if_neg hmemR] at hw ⊢
        exact hinv.waiter_not_done n hn hw
    close_notice_sound := by
      intro hany
      have hanyOld : c.ghost.notices.any (fun n => n.kind = .close) = true := by
        have h := hany
        rw [hst_ghost_notices] at h
        simpa [notice] using h
      have hc := hinv.close_notice_sound hanyOld
      rw [hclosed] at hc
      simp at hc
    notice_captures_sound := by
      intro n hn dw hdw
      have hn' : n ∈ c.ghost.notices ++ [notice] := by simpa [hst_ghost_notices] using hn
      rcases List.mem_append.mp hn' with hold | hnew
      · rcases hinv.notice_captures_sound n hold dw hdw with ⟨w, hw, hwid, hwgen⟩
        rcases hwmap w hw with ⟨w', hw', hwid', hwgen'⟩
        exact ⟨w', hw', hwid'.trans hwid, hwgen'.trans hwgen⟩
      · simp at hnew
        subst n
        simp [notice] at hdw
        rcases cCapturedDw_mem hdw with ⟨w, hw, hp, hwid, hwgen⟩
        rcases hwmap w hw with ⟨w', hw', hwid', hwgen'⟩
        exact ⟨w', hw', hwid'.trans hwid, hwgen'.trans hwgen⟩
    wake_chain_matches_notice := by
      intro nid' hkind
      have hkind' : nid' = nid := by
        have hEq : some (CChanWakeKind.sendWake nid') =
            some (CChanWakeKind.sendWake nid) := by
          rw [<- hst_wk]
          exact hkind.symm
        injection hEq with h1
        injection h1 with h2
      subst nid'
      refine ⟨notice, ?_, rfl, rfl, rfl, ?_⟩
      · rw [hst_ghost_notices]
        exact List.mem_append.mpr (Or.inr (by simp))
      · have hcap : notice.captured = capturedOfParkedChannel (cChanProject c).waiters := rfl
        rw [hcap]
        simpa [hcst] using hcorr
    wake_chain_descriptors_sound := by
      intro idC hidC d hd
      rw [hst_wk]
      rfl
    committed_nodup := by
      have hnd : (c.ghost.committedPayloads ++ [pid]).Nodup := by
        rw [List.nodup_append]
        refine ⟨hinv.committed_nodup, by simp, ?_⟩
        intro x hx y hy
        simp at hy
        subst hy
        exact fun hxy => hfreshP (hxy ▸ hx)
      simpa [hst_ghost_comm] using hnd
    pending_nodup := by
      have hnd : (c.ghost.pendingCredits ++ [credit]).Nodup := by
        rw [List.nodup_append]
        refine ⟨hinv.pending_nodup, by simp, ?_⟩
        intro x hx y hy
        simp at hy
        subst hy
        exact fun hxy => hfreshC.1 (hxy ▸ hx)
      simpa [hst_ghost_pend] using hnd
    consumed_nodup := by simpa [hst_ghost_cons] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      intro x hx hcon
      have hx' : x ∈ c.ghost.pendingCredits ∨ x = credit := by
        simpa [hst_ghost_pend, List.mem_append, List.mem_singleton] using hx
      have hcon' : x ∈ c.ghost.consumedCredits := by simpa [hst_ghost_cons] using hcon
      rcases hx' with h | h
      · exact hinv.pending_consumed_disjoint x h hcon'
      · subst x; exact hfreshC.2 hcon'
    credit_conservation := by
      rw [hst_ghost_pend, hst_ghost_cons, hst_ghost_comm, List.length_append,
        List.length_append, List.length_singleton, List.length_singleton]
      have hc := hinv.credit_conservation
      omega
    credit_buffer_cover := by
      intro hd
      have hdP : p.destroyed = false := by simpa [st, c1, p] using hd
      have hd' : c.destroyed = false := by rwa [hpdes] at hdP
      rw [hst_ghost_pend, hst_size] at *
      have hcov := hinv.credit_buffer_cover hd'
      have hsz : p.size = c.size + 1 := by simpa [p] using hlb_size
      rw [hsz]
      simp only [List.length_append, List.length_singleton, hcov]
    buffer_partition := by
      intro hd
      have hdP : p.destroyed = false := by simpa [st, c1, p] using hd
      have hd' : c.destroyed = false := by rwa [hpdes] at hdP
      have hp := hinv.buffer_partition hd'
      have hdelMap : st.ghost.deliveredPayloads.map Prod.fst =
          c.ghost.deliveredPayloads.map Prod.fst := by
        rw [hst_ghost_deliv]
      rw [hst_ghost_comm, hdelMap, hbuf_st]
      have hcomm : (c.ghost.committedPayloads ++ [pid]).Perm
          ((cBufferPayloads c ++ [pid]) ++ c.ghost.deliveredPayloads.map Prod.fst) := by
        have hswap := List.perm_append_comm
          (l₁ := c.ghost.deliveredPayloads.map Prod.fst) (l₂ := [pid])
        refine List.Perm.trans (hp.append_right [pid]) ?_
        simpa [List.append_assoc] using
          List.Perm.append_left (cBufferPayloads c) (by simpa using hswap)
      simpa [List.append_assoc] using hcomm
    notice_disposed := by
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
      intro n hn hnd dw hdw
      have hn' : n ∈ c.ghost.notices ++ [notice] := by
        rw [<- hst_ghost_notices]
        exact hn
      rcases List.mem_append.mp hn' with hold | hnew
      · exact h n hold hnd dw hdw
      · simp at hnew
        subst n
        exact absurd rfl hnd
  }

private def cFinishWakeNodes (c : CChanState) : List CNode :=
  c.nodes.map (fun n =>
    if n.id ∈ c.wakeChain then
      { n with detachedWaiter := none, shellRefs := n.shellRefs - 1 }
    else n)

private def cFinishWakeState (c : CChanState) (g : CChanGhost) : CChanState :=
  let nodes := cFinishWakeNodes c
  { c with nodes := nodes, wakeChain := [], wakeKind := none, ghost := g }

private theorem cChanInv_finishWakeCore {c c' : CChanState} {g' : CChanGhost}
  (hinv : CChanInv c)
  (hc' : c' = cFinishWakeState c g')
  (hcomm : g'.committedPayloads = c.ghost.committedPayloads)
  (hdel : g'.deliveredPayloads = c.ghost.deliveredPayloads)
  (hpend : g'.pendingCredits = c.ghost.pendingCredits)
  (hcons : g'.consumedCredits = c.ghost.consumedCredits)
  (hclose : g'.notices.any (fun n => n.kind = .close) = true ->
    c.closed = true)
  (hcapt : ∀ n ∈ g'.notices, ∀ dw ∈ n.captured,
    ∃ w ∈ g'.waiters, w.id = dw.waiterId ∧ w.generation = dw.generation)
  (hdisp : ∀ n ∈ g'.notices, n.status ≠ .detached ->
    ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true) :
  CChanInv c' := by
  let st : CChanState := cFinishWakeState c g'
  have hcst : c' = st := by simpa [st] using hc'
  rw [hcst]
  have hn_eq : st.nodes = cFinishWakeNodes c := rfl
  have hwc0 : st.wakeChain = [] := rfl
  have hwk0 : st.wakeKind = none := rfl
  refine {
    capacity_pos := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.capacity_pos
    ring_len := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.ring_len
    ring_occupied := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.ring_occupied
    ring_bound := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.ring_bound
    cap_bound := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.cap_bound
    cap_shape := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.cap_shape
    head_tail_bounds := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.head_tail_bounds
    ring_canonical := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.ring_canonical
    tail_relation := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.tail_relation
    destroyed_closed := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.destroyed_closed
    destroyed_shape := by
      intro hd
      have hd' : c.destroyed = true := by
        simpa [st, cFinishWakeState, cFinishWakeNodes] using hd
      rcases hinv.destroyed_shape hd' with
        ⟨hr, hs, hrc, hhd, htl, hsn, hrn, hwcOld, hwkOld⟩
      exact ⟨by simpa [st, cFinishWakeState, cFinishWakeNodes] using hr,
        by simpa [st, cFinishWakeState, cFinishWakeNodes] using hs,
        by simpa [st, cFinishWakeState, cFinishWakeNodes] using hrc,
        by simpa [st, cFinishWakeState, cFinishWakeNodes] using hhd,
        by simpa [st, cFinishWakeState, cFinishWakeNodes] using htl,
        by simpa [st, cFinishWakeState, cFinishWakeNodes] using hsn,
        by simpa [st, cFinishWakeState, cFinishWakeNodes] using hrn⟩
    closed_lists_empty := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hinv.closed_lists_empty
    node_nodup := by
      have hmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        rw [hn_eq]
        unfold cFinishWakeNodes
        rw [List.map_map]
        apply cMap_congr_mem
        intro n hn
        by_cases hc : n.id ∈ c.wakeChain <;> simp [hc]
      rw [hmap]
      exact hinv.node_nodup
    list_nodes_member := by
      intro idL hidL
      have hidOld : idL ∈ c.senders.nodes ++ c.receivers.nodes := by
        simpa [st, cFinishWakeState, cFinishWakeNodes] using hidL
      rcases hinv.list_nodes_member idL hidOld with ⟨n, hn, hmid⟩
      have hmemOld : idL ∈ c.senders.nodes ∨ idL ∈ c.receivers.nodes :=
        List.mem_append.mp hidOld
      have hnNotChain : n.id ∉ c.wakeChain := by
        intro hc
        have hcd := hinv.chain_disjoint n.id hc
        rcases hmemOld with hl | hr
        · exact hcd.1 (by simpa [hmid] using hl)
        · exact hcd.2 (by simpa [hmid] using hr)
      refine ⟨n, ?_, hmid⟩
      rw [hn_eq]
      unfold cFinishWakeNodes
      exact List.mem_map.mpr ⟨n, hn, by simp [hnNotChain]⟩
    list_nodes_sound := by
      intro m' hm' hlist
      rw [hn_eq] at hm'
      unfold cFinishWakeNodes at hm'
      rcases List.mem_map.mp hm' with ⟨n, hn, rfl⟩
      by_cases hc : n.id ∈ c.wakeChain
      · rw [if_pos hc] at hlist ⊢
        have hlist' : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes := by
          simpa [st, cFinishWakeState, cFinishWakeNodes] using hlist
        have hcd := hinv.chain_disjoint n.id hc
        rcases hlist' with hl | hr
        · exact (hcd.1 hl).elim
        · exact (hcd.2 hr).elim
      · rw [if_neg hc] at hlist ⊢
        have hlist' : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes := by
          simpa [st, cFinishWakeState, cFinishWakeNodes] using hlist
        exact hinv.list_nodes_sound n hn hlist'
    parked_linked := by
      intro m' hm' hp
      rw [hn_eq] at hm'
      unfold cFinishWakeNodes at hm'
      rcases List.mem_map.mp hm' with ⟨n, hn, rfl⟩
      by_cases hc : n.id ∈ c.wakeChain
      · have hch := hinv.chain_nodes_sound n.id hc
        rcases hch with ⟨m, hm, hmid, hlink, hown, hstate, hwait⟩
        have hmn : m = n := cNodup_map_id_eq hinv.node_nodup hm hn hmid
        subst m
        rw [if_pos hc] at hp
        simp only at hp
        rw [hstate] at hp
        cases hp
      · rw [if_neg hc] at hp ⊢
        have hpk := hinv.parked_linked n hn hp
        refine ⟨hpk.1, ?_⟩
        simpa [st, cFinishWakeState, cFinishWakeNodes] using hpk.2
    chain_nodes_sound := by
      intro idC hidC
      rw [hwc0] at hidC
      simp at hidC
    chain_disjoint := by
      intro idC hidC
      rw [hwc0] at hidC
      simp at hidC
    chain_nodup := by
      rw [hwc0]
      simp
    shell_refs_eq := by
      intro m' hm'
      rw [hn_eq] at hm'
      unfold cFinishWakeNodes at hm'
      rcases List.mem_map.mp hm' with ⟨n, hn, rfl⟩
      by_cases hc : n.id ∈ c.wakeChain
      · rw [if_pos hc]
        have hch := hinv.chain_nodes_sound n.id hc
        rcases hch with ⟨m, hm, hmid, hlink, hown, hstate, hwait⟩
        have hmn : m = n := cNodup_map_id_eq hinv.node_nodup hm hn hmid
        subst m
        have hs := hinv.shell_refs_eq n hn
        have hgoal : n.shellRefs = 2 := by
          simpa [hlink, hc] using hs
        rw [hwc0]
        simp [hlink]
        omega
      · rw [if_neg hc]
        have hs := hinv.shell_refs_eq n hn
        rw [hwc0]
        simpa [hc] using hs
    descriptor_exclusive := by
      intro m' hm' hboth
      rw [hn_eq] at hm'
      unfold cFinishWakeNodes at hm'
      rcases List.mem_map.mp hm' with ⟨n, hn, rfl⟩
      by_cases hc : n.id ∈ c.wakeChain
      · rw [if_pos hc] at hboth
        simp at hboth
      · rw [if_neg hc] at hboth
        exact hinv.descriptor_exclusive n hn hboth
    detached_in_chain := by
      intro m' hm' hdet
      rw [hn_eq] at hm'
      unfold cFinishWakeNodes at hm'
      rcases List.mem_map.mp hm' with ⟨n, hn, rfl⟩
      by_cases hc : n.id ∈ c.wakeChain
      · rw [if_pos hc] at hdet
        simp at hdet
      · rw [if_neg hc] at hdet
        have hcOld := hinv.detached_in_chain n hn hdet
        rw [hwc0]
        exact absurd hcOld hc
    chain_detached := by
      intro m' hm' hchain
      rw [hwc0] at hchain
      simp at hchain
    waiter_not_done := by
      intro m' hm' hw
      rw [hn_eq] at hm'
      unfold cFinishWakeNodes at hm'
      rcases List.mem_map.mp hm' with ⟨n, hn, rfl⟩
      by_cases hc : n.id ∈ c.wakeChain
      · rw [if_pos hc] at hw ⊢
        simp only at hw ⊢
        exact hinv.waiter_not_done n hn hw
      · rw [if_neg hc] at hw ⊢
        exact hinv.waiter_not_done n hn hw
    close_notice_sound := by
      intro hany
      exact hclose (by simpa [st, cFinishWakeState, cFinishWakeNodes] using hany)
    notice_captures_sound := by
      intro n hn dw hdw
      exact hcapt n (by simpa [st, cFinishWakeState, cFinishWakeNodes] using hn) dw hdw
    wake_chain_matches_notice := by
      intro nid hkind
      rw [hwk0] at hkind
      cases hkind
    wake_chain_descriptors_sound := by
      intro idC hidC
      rw [hwc0] at hidC
      simp at hidC
    committed_nodup := by simpa [st, cFinishWakeState, cFinishWakeNodes, hcomm] using hinv.committed_nodup
    pending_nodup := by simpa [st, cFinishWakeState, cFinishWakeNodes, hpend] using hinv.pending_nodup
    consumed_nodup := by simpa [st, cFinishWakeState, cFinishWakeNodes, hcons] using hinv.consumed_nodup
    pending_consumed_disjoint := by
      intro x hx
      have hx' : x ∈ c.ghost.pendingCredits := by simpa [st, cFinishWakeState, cFinishWakeNodes, hpend] using hx
      have hcon : x ∉ c.ghost.consumedCredits := hinv.pending_consumed_disjoint x hx'
      intro hcon'
      have hcon'' : x ∈ c.ghost.consumedCredits := by simpa [st, cFinishWakeState, cFinishWakeNodes, hcons] using hcon'
      exact hcon hcon''
    credit_conservation := by
      have hcc := hinv.credit_conservation
      simpa [st, cFinishWakeState, cFinishWakeNodes, hcomm, hpend, hcons] using hcc
    credit_buffer_cover := by
      intro hd
      have hd' : c.destroyed = false := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hd
      have hcov := hinv.credit_buffer_cover hd'
      simpa [st, cFinishWakeState, cFinishWakeNodes, hpend] using hcov
    buffer_partition := by
      intro hd
      have hd' : c.destroyed = false := by simpa [st, cFinishWakeState, cFinishWakeNodes] using hd
      have hp := hinv.buffer_partition hd'
      have hbuf_eq : cBufferPayloads st = cBufferPayloads c := by
        unfold cBufferPayloads
        dsimp only [st, cFinishWakeState, cFinishWakeNodes]
        rfl
      change g'.committedPayloads.Perm
        (cBufferPayloads st ++ g'.deliveredPayloads.map Prod.fst)
      rw [hcomm, hdel, hbuf_eq]
      exact hp
    notice_disposed := by
      unfold ChannelState.noticeEntriesDisposed cChanProject
      intro n hn hnd dw hdw
      exact hdisp n (by simpa [st, cFinishWakeState, cFinishWakeNodes] using hn) hnd dw hdw
  }

private theorem cResolveEntries_mem {s : ChannelState} {dws : List DetachedWaiter}
  {outcome : ResolutionOutcome} {cleanup : Option OwnerId} {dw : DetachedWaiter}
  (h : dw ∈ s.resolveNoticeEntries dws outcome cleanup) :
  ∃ dw0 ∈ dws, dw.waiterId = dw0.waiterId ∧ dw.generation = dw0.generation := by
  unfold ChannelState.resolveNoticeEntries at h
  rcases List.mem_map.mp h with ⟨dw0, hdw0, rfl⟩
  by_cases hc : s.entryOutstandingAllows dw0 outcome
  · simp only [hc, if_true]
    exact ⟨dw0, hdw0, rfl, rfl⟩
  · simp only [hc, if_false]
    exact ⟨dw0, hdw0, rfl, rfl⟩

private theorem cRetireEntries_mem {dws : List DetachedWaiter} {cause : RetireCause}
  {dw : DetachedWaiter} (h : dw ∈ retireDetachedEntries dws cause) :
  ∃ dw0 ∈ dws, dw.waiterId = dw0.waiterId ∧ dw.generation = dw0.generation := by
  unfold retireDetachedEntries at h
  rcases List.mem_map.mp h with ⟨dw0, hdw0, rfl⟩
  by_cases hc : dw0.resolution.isNone
  · simp only [hc, if_true]
    exact ⟨dw0, hdw0, rfl, rfl⟩
  · simp only [hc, if_false]
    exact ⟨dw0, hdw0, rfl, rfl⟩

private theorem cNoticeAllDisposed {dws : List DetachedWaiter}
  (h : ChannelState.noticeAllDisposed dws = true) :
  ∀ dw ∈ dws, dw.resolution.isSome = true ∨ dw.retired = true := by
  intro dw hdw
  unfold ChannelState.noticeAllDisposed at h
  have h' : (dw.resolution.isSome || dw.retired) = true :=
    List.all_eq_true.mp h dw hdw
  simpa [Bool.or_eq_true] using h'

private theorem cFinishWake_plain_inv {c c' : CChanState}
  (hinv : CChanInv c)
  (hc' : c' = cFinishWakeState c c.ghost) : CChanInv c' := by
  have hdisp : ∀ n ∈ c.ghost.notices, n.status ≠ .detached ->
      ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true := by
    intro n hn hnd dw hdw
    have h := hinv.notice_disposed
    unfold ChannelState.noticeEntriesDisposed cChanProject at h
    exact h n hn hnd dw hdw
  exact cChanInv_finishWakeCore hinv hc' rfl rfl rfl rfl
    (fun hany => hinv.close_notice_sound hany)
    (fun n hn dw hdw => hinv.notice_captures_sound n hn dw hdw)
    hdisp

private theorem cChanFinishWake_sendInv {c c' : CChanState} {nid : NoticeId}
  (hinv : CChanInv c)
  (hwk : c.wakeKind = some (.sendWake nid))
  (h : c' = (cChanFinishWake c).state) : CChanInv c' := by
  let s := cChanProject c
  let notices' := c.ghost.notices.map (fun m =>
    if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
      let captured' := s.resolveNoticeEntries m.captured .accepted none
      let m1 : ChannelNotice := { m with captured := captured' }
      { m1 with status := if ChannelState.noticeAllDisposed captured'
        then .delivered .accepted else .detached }
    else m)
  let resolutionRoute' := c.ghost.resolutionRoute ++
    c.ghost.notices.flatMap (fun m =>
      if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
        m.captured.filterMap (fun dw =>
          if s.entryOutstandingAllows dw .accepted then
            some (dw.owner, .accepted)
          else none)
      else [])
  let thread' := { c.ghost.thread with
    leanCalls := c.ghost.thread.leanCalls + 1,
    wakeResolutions := c.ghost.thread.wakeResolutions + 1,
    effectTrace := c.ghost.thread.effectTrace ++ [Effect.wakeResolve] }
  let g' : CChanGhost :=
    { { { c.ghost with notices := notices' } with
          resolutionRoute := resolutionRoute' } with thread := thread' }
  have hc' : c' = cFinishWakeState c g' := by
    unfold cChanFinishWake at h
    simp only [hwk] at h
    simpa [cFinishWakeState, cFinishWakeNodes, g', notices', resolutionRoute',
      thread', s] using h
  have hclose : g'.notices.any (fun n => n.kind = .close) = true ->
      c.closed = true := by
    intro hany
    have hanyMap : (c.ghost.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          let captured' := s.resolveNoticeEntries m.captured .accepted none
          let m1 : ChannelNotice := { m with captured := captured' }
          { m1 with status := if ChannelState.noticeAllDisposed captured'
            then .delivered .accepted else .detached }
        else m)).any (fun n => n.kind = .close) = true := by
      simpa [g', notices'] using hany
    rw [List.any_map] at hanyMap
    have hanyOld : c.ghost.notices.any (fun n => n.kind = .close) = true := by
      rw [List.any_eq_true] at hanyMap ⊢
      rcases hanyMap with ⟨m, hm, hmc⟩
      refine ⟨m, hm, ?_⟩
      by_cases hcond : m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached
      · simp [hcond] at hmc
      · simpa [hcond] using hmc
    exact hinv.close_notice_sound hanyOld
  have hcapt : ∀ n ∈ g'.notices, ∀ dw ∈ n.captured,
      ∃ w ∈ g'.waiters, w.id = dw.waiterId ∧ w.generation = dw.generation := by
    intro n hn dw hdw
    have hnMap : n ∈ c.ghost.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          let captured' := s.resolveNoticeEntries m.captured .accepted none
          let m1 : ChannelNotice := { m with captured := captured' }
          { m1 with status := if ChannelState.noticeAllDisposed captured'
            then .delivered .accepted else .detached }
        else m) := by simpa [g', notices'] using hn
    rcases List.mem_map.mp hnMap with ⟨m, hm, rfl⟩
    by_cases hcond : m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached
    · have hdw' : dw ∈ s.resolveNoticeEntries m.captured .accepted none := by
        simpa [hcond] using hdw
      rcases cResolveEntries_mem hdw' with ⟨dw0, hdw0, hwid, hwgen⟩
      rcases hinv.notice_captures_sound m hm dw0 hdw0 with ⟨w, hw, hwid0, hwgen0⟩
      exact ⟨w, by simpa [g'] using hw, hwid0.trans hwid.symm, hwgen0.trans hwgen.symm⟩
    · have hdw' : dw ∈ m.captured := by simpa [hcond] using hdw
      rcases hinv.notice_captures_sound m hm dw hdw' with ⟨w, hw, hwid, hwgen⟩
      exact ⟨w, by simpa [g'] using hw, hwid, hwgen⟩
  have hdisp : ∀ n ∈ g'.notices, n.status ≠ .detached ->
      ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true := by
    intro n hn hnd dw hdw
    have hnMap : n ∈ c.ghost.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          let captured' := s.resolveNoticeEntries m.captured .accepted none
          let m1 : ChannelNotice := { m with captured := captured' }
          { m1 with status := if ChannelState.noticeAllDisposed captured'
            then .delivered .accepted else .detached }
        else m) := by simpa [g', notices'] using hn
    rcases List.mem_map.mp hnMap with ⟨m, hm, rfl⟩
    by_cases hcond : m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached
    · have hdw' : dw ∈ s.resolveNoticeEntries m.captured .accepted none := by
        simpa [hcond] using hdw
      have hnd' : (if ChannelState.noticeAllDisposed
          (s.resolveNoticeEntries m.captured .accepted none)
          then NoticeStatus.delivered .accepted else .detached) ≠ .detached := by
        simpa [hcond] using hnd
      have hall : ChannelState.noticeAllDisposed
          (s.resolveNoticeEntries m.captured .accepted none) = true := by
        by_cases hb : ChannelState.noticeAllDisposed
            (s.resolveNoticeEntries m.captured .accepted none) <;> simp [hb] at hnd' ⊢
      exact cNoticeAllDisposed hall dw hdw'
    · have hdw' : dw ∈ m.captured := by simpa [hcond] using hdw
      have hnd' : m.status ≠ .detached := by simpa [hcond] using hnd
      have h := hinv.notice_disposed
      unfold ChannelState.noticeEntriesDisposed cChanProject at h
      exact h m hm hnd' dw hdw'
  exact cChanInv_finishWakeCore hinv hc' rfl rfl rfl rfl hclose hcapt hdisp

private theorem cWaitMap_id (w : ChannelWaiter) (notices : List ChannelNotice)
    (nid : NoticeId) :
    (match notices.find? (fun (m : ChannelNotice) => m.noticeId = nid) with
      | some m =>
          if w.id ∈ m.captured.map DetachedWaiter.waiterId then
            if w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked then
              { w with phase := WaiterPhase.closed }
            else w
          else w
      | none => w).id = w.id := by
  cases hfind : notices.find? (fun (m : ChannelNotice) => m.noticeId = nid) with
  | none => rfl
  | some m =>
      dsimp only
      by_cases h1 : w.id ∈ m.captured.map DetachedWaiter.waiterId
      · rw [if_pos h1]
        by_cases hp : w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked
        · rw [if_pos hp]
        · rw [if_neg hp]
      · rw [if_neg h1]

private theorem cWaitMap_gen (w : ChannelWaiter) (notices : List ChannelNotice)
    (nid : NoticeId) :
    (match notices.find? (fun (m : ChannelNotice) => m.noticeId = nid) with
      | some m =>
          if w.id ∈ m.captured.map DetachedWaiter.waiterId then
            if w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked then
              { w with phase := WaiterPhase.closed }
            else w
          else w
      | none => w).generation = w.generation := by
  cases hfind : notices.find? (fun (m : ChannelNotice) => m.noticeId = nid) with
  | none => rfl
  | some m =>
      dsimp only
      by_cases h1 : w.id ∈ m.captured.map DetachedWaiter.waiterId
      · rw [if_pos h1]
        by_cases hp : w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked
        · rw [if_pos hp]
        · rw [if_neg hp]
      · rw [if_neg h1]

private theorem cChanFinishWake_closeInv {c c' : CChanState} {nid : NoticeId}
  (hinv : CChanInv c)
  (hwk : c.wakeKind = some (.closeWake nid))
  (h : c' = (cChanFinishWake c).state) : CChanInv c' := by
  let s := cChanProject c
  let waiters' := s.waiters.map (fun (w : ChannelWaiter) =>
    match s.notices.find? (fun m => m.noticeId = nid) with
    | some m =>
        if w.id ∈ m.captured.map DetachedWaiter.waiterId then
          if w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked then
            { w with phase := WaiterPhase.closed }
          else w
        else w
    | none => w)
  let notices' := s.notices.map (fun m =>
    if m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached then
      let m1 : ChannelNotice := { m with status := .retired }
      { m1 with captured := retireDetachedEntries m.captured }
    else m)
  let thread' := { s.thread with
    leanCalls := s.thread.leanCalls + 1,
    wakeResolutions := s.thread.wakeResolutions + 1,
    effectTrace := s.thread.effectTrace ++ [Effect.wakeResolve] }
  let ghost1 : CChanGhost :=
    { { { c.ghost with waiters := waiters' } with
          notices := notices' } with thread := thread' }
  let core : CChanState := cFinishWakeState c ghost1
  let c2 : CChanState :=
    if c.closed && cSettleConditionsBool core then
      { core with ghost := { ghost1 with closeSettled := true } }
    else core
  have hc' : c' = c2 := by
    unfold cChanFinishWake at h
    simp only [hwk] at h
    simpa [c2, core, cFinishWakeState, cFinishWakeNodes, ghost1, waiters',
      notices', thread', s] using h
  have hc2_ghost : c2.ghost = c'.ghost := by rw [hc']
  have h2cases : c2 = core ∨ c2 = { core with ghost := { ghost1 with closeSettled := true } } := by
    by_cases hb : (c.closed && cSettleConditionsBool core) = true
    · right
      change (if (c.closed && cSettleConditionsBool core) = true then
        { core with ghost := { ghost1 with closeSettled := true } } else core) = _
      rw [if_pos hb]
    · left
      change (if (c.closed && cSettleConditionsBool core) = true then
        { core with ghost := { ghost1 with closeSettled := true } } else core) = core
      rw [if_neg hb]
  have hc'notices : c'.ghost.notices = notices' := by
    rw [hc']
    rcases h2cases with h2 | h2 <;> rw [h2] <;>
      simp [core, cFinishWakeState, cFinishWakeNodes, ghost1, waiters',
        notices', thread', s, cChanProject]
  have hc'waiters : c'.ghost.waiters = waiters' := by
    rw [hc']
    rcases h2cases with h2 | h2 <;> rw [h2] <;>
      simp [core, cFinishWakeState, cFinishWakeNodes, ghost1, waiters',
        notices', thread', s, cChanProject]
  have hcapt : ∀ n ∈ c'.ghost.notices, ∀ dw ∈ n.captured,
      ∃ w ∈ c'.ghost.waiters, w.id = dw.waiterId ∧ w.generation = dw.generation := by
    intro n hn dw hdw
    have hn2 : n ∈ c2.ghost.notices := by simpa [hc2_ghost] using hn
    have hnMap : n ∈ (s.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached then
          let m1 : ChannelNotice := { m with status := .retired }
          { m1 with captured := retireDetachedEntries m.captured }
        else m)) := by
      rcases h2cases with h2 | h2 <;> rw [h2] at hn2 <;>
        simpa [core, cFinishWakeState, cFinishWakeNodes, ghost1, notices', waiters', thread', s, cChanProject] using hn2
    rcases List.mem_map.mp hnMap with ⟨m, hm, rfl⟩
    by_cases hcond : m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached
    · have hdw' : dw ∈ retireDetachedEntries m.captured := by simpa [hcond] using hdw
      rcases cRetireEntries_mem hdw' with ⟨dw0, hdw0, hwid, hwgen⟩
      have hnOld : m ∈ s.notices := by simpa [s, cChanProject] using hm
      have hnOld2 : m ∈ c.ghost.notices := by simpa [s, cChanProject] using hnOld
      rcases hinv.notice_captures_sound m hnOld2 dw0 hdw0 with ⟨w, hw, hwid0, hwgen0⟩
      let w' : ChannelWaiter := (fun w =>
        match s.notices.find? (fun m => m.noticeId = nid) with
        | some m =>
            if w.id ∈ m.captured.map DetachedWaiter.waiterId then
              if w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked then
                { w with phase := WaiterPhase.closed }
              else w
            else w
        | none => w) w
      have hwMap' : w' ∈ waiters' := by
        dsimp [w', waiters']
        exact List.mem_map.mpr ⟨w, by simpa [s, cChanProject] using hw, rfl⟩
      have hw'id : w'.id = w.id := by
        simpa [w'] using cWaitMap_id w s.notices nid
      have hw'gen : w'.generation = w.generation := by
        simpa [w'] using cWaitMap_gen w s.notices nid
      refine ⟨w', ?_, ?_, ?_⟩
      · rw [hc'waiters]
        exact hwMap'
      · exact hw'id.trans (hwid0.trans hwid.symm)
      · exact hw'gen.trans (hwgen0.trans hwgen.symm)
    · have hdw' : dw ∈ m.captured := by simpa [hcond] using hdw
      have hnOld2 : m ∈ c.ghost.notices := by simpa [s, cChanProject] using hm
      rcases hinv.notice_captures_sound m hnOld2 dw hdw' with ⟨w, hw, hwid, hwgen⟩
      let w' : ChannelWaiter := (fun w =>
        match s.notices.find? (fun m => m.noticeId = nid) with
        | some m =>
            if w.id ∈ m.captured.map DetachedWaiter.waiterId then
              if w.phase = WaiterPhase.taken ∨ w.phase = WaiterPhase.parked then
                { w with phase := WaiterPhase.closed }
              else w
            else w
        | none => w) w
      have hwMap' : w' ∈ waiters' := by
        dsimp [w', waiters']
        exact List.mem_map.mpr ⟨w, by simpa [s, cChanProject] using hw, rfl⟩
      have hw'id : w'.id = w.id := by
        simpa [w'] using cWaitMap_id w s.notices nid
      have hw'gen : w'.generation = w.generation := by
        simpa [w'] using cWaitMap_gen w s.notices nid
      refine ⟨w', ?_, ?_, ?_⟩
      · rw [hc'waiters]
        exact hwMap'
      · exact hw'id.trans hwid
      · exact hw'gen.trans hwgen
  have hclose1 : ghost1.notices.any (fun n => n.kind = .close) = true ->
      c.closed = true := by
    intro hany
    have hMap : (s.notices.map (fun m =>
        if m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached then
          let m1 : ChannelNotice := { m with status := .retired }
          { m1 with captured := retireDetachedEntries m.captured }
        else m)).any (fun n => n.kind = .close) = true := by
      simpa [ghost1, notices', s, cChanProject] using hany
    rw [List.any_map] at hMap
    have hanyOld : c.ghost.notices.any (fun n => n.kind = .close) = true := by
      rw [List.any_eq_true] at hMap ⊢
      rcases hMap with ⟨m, hm, hmc⟩
      refine ⟨m, hm, ?_⟩
      by_cases hcond : m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached
      · simpa [hcond] using hmc
      · simpa [hcond] using hmc
    exact hinv.close_notice_sound hanyOld
  have hcapt1 : ∀ n ∈ ghost1.notices, ∀ dw ∈ n.captured,
      ∃ w ∈ ghost1.waiters, w.id = dw.waiterId ∧ w.generation = dw.generation := by
    intro n hn dw hdw
    have hn' : n ∈ c'.ghost.notices := by
      rw [hc'notices]
      simpa [ghost1, notices'] using hn
    rcases hcapt n hn' dw hdw with ⟨w, hw, hwid, hwgen⟩
    refine ⟨w, ?_, hwid, hwgen⟩
    dsimp only [ghost1]
    rw [<- hc'waiters]
    exact hw
  have hcore : CChanInv core := by
    apply cChanInv_finishWakeCore hinv (c' := core) (g' := ghost1) rfl rfl rfl rfl rfl
    · exact hclose1
    · exact hcapt1
    · intro n hn hnd dw hdw
      have hnMap : n ∈ (s.notices.map (fun m =>
          if m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached then
            let m1 : ChannelNotice := { m with status := .retired }
            { m1 with captured := retireDetachedEntries m.captured }
          else m)) := by
        simpa [ghost1, notices', s, cChanProject] using hn
      rcases List.mem_map.mp hnMap with ⟨m, hm, rfl⟩
      by_cases hcond : m.noticeId = nid ∧ m.kind = .close ∧ m.status = .detached
      · have hdw' : dw ∈ retireDetachedEntries m.captured := by simpa [hcond] using hdw
        exact retireDetachedEntries_disposed dw hdw'
      · have hdw' : dw ∈ m.captured := by simpa [hcond] using hdw
        have hnd' : m.status ≠ .detached := by simpa [hcond] using hnd
        have h := hinv.notice_disposed
        unfold ChannelState.noticeEntriesDisposed cChanProject at h
        exact h m (by simpa [s, cChanProject] using hm) hnd' dw hdw'
  rcases h2cases with h2 | h2
  · rw [h2] at hc'
    rw [hc']
    exact hcore
  · rw [h2] at hc'
    have hc2 : c' = { core with ghost := { core.ghost with closeSettled := true } } := by
      simpa [core, cFinishWakeState, cFinishWakeNodes] using hc'
    rw [hc2]
    exact cChanInv_closeSettled hcore true

private theorem cChanFinishWake_inv {c c' : CChanState}
  (hinv : CChanInv c) (h : c' = (cChanFinishWake c).state) : CChanInv c' := by
  unfold cChanFinishWake at h
  cases hwk : c.wakeKind with
  | none =>
      simp only [hwk] at h
      apply cFinishWake_plain_inv hinv
      simpa [cFinishWakeState, cFinishWakeNodes] using h
  | some k =>
      cases k with
      | sendWake nid => exact cChanFinishWake_sendInv hinv hwk h
      | closeWake nid => exact cChanFinishWake_closeInv hinv hwk h
      | senderWake =>
          simp only [hwk] at h
          apply cFinishWake_plain_inv hinv
          simpa [cFinishWakeState, cFinishWakeNodes] using h
      | destroyWake =>
          simp only [hwk] at h
          apply cFinishWake_plain_inv hinv
          simpa [cFinishWakeState, cFinishWakeNodes] using h

private def cDestroyNode (n : CNode) : CNode :=
  let drops := n.descriptorDrops +
    (if n.waiter.isSome then 1 else 0) +
    (if n.detachedWaiter.isSome then 1 else 0)
  let n1 := { n with linked := false }
  let n2 := { n1 with state := .done }
  let n3 := { n2 with waiter := none }
  let n4 := { n3 with detachedWaiter := none }
  let n5 := { n4 with shellRefs := 1 }
  let n6 := { n5 with ownerLockHeld := false }
  { n6 with descriptorDrops := drops }

private def cDestroyNodes (c : CChanState) : List CNode :=
  c.nodes.map (fun n =>
    if n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes then
      cDestroyNode n
    else n)

private def cDestroyState (c : CChanState) : CChanState :=
  let nodes := cDestroyNodes c
  let senders := c.senders.empty
  let receivers := c.receivers.empty
  let c1 := { c with destroyed := true }
  let c2 := { c1 with closed := true }
  let c3 := { c2 with ring := [] }
  let c4 := { c3 with size := 0 }
  let c5 := { c4 with ringCap := 0 }
  let c6 := { c5 with head := 0 }
  let c7 := { c6 with tail := 0 }
  let c8 := { c7 with senders := senders }
  let c9 := { c8 with receivers := receivers }
  let c10 := { c9 with nodes := nodes }
  let c11 := { c10 with wakeChain := [] }
  { c11 with wakeKind := none }

private theorem cChanDestroy_inv {c c' : CChanState}
  (hinv : CChanInv c) (hchain : c.wakeChain = [])
  (h : c' = cChanDestroy c) : CChanInv c' := by
  unfold cChanDestroy at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    rw [h]
    exact hinv
  · rw [if_neg hd] at h
    have hdestF : c.destroyed = false := by
      cases hcb : c.destroyed with
      | false => rfl
      | true => exact absurd hcb hd
    have hcst : c' = cDestroyState c := by
      simpa [cDestroyState, cDestroyNodes, cDestroyNode] using h
    rw [hcst]
    let st : CChanState := cDestroyState c
    change CChanInv st
    have hst_ring : st.ring = [] := rfl
    have hst_size : st.size = 0 := rfl
    have hst_rc : st.ringCap = 0 := rfl
    have hst_head : st.head = 0 := rfl
    have hst_tail : st.tail = 0 := rfl
    have hst_s : st.senders.nodes = [] := rfl
    have hst_r : st.receivers.nodes = [] := rfl
    have hst_wc : st.wakeChain = [] := rfl
    have hst_wk : st.wakeKind = none := rfl
    have hst_nodes : st.nodes = cDestroyNodes c := rfl
    have hst_des : st.destroyed = true := rfl
    have hst_cl : st.closed = true := rfl
    have hmem := cWaitEmpty_nodes c.senders
    refine {
      capacity_pos := by simpa [st, cDestroyState] using hinv.capacity_pos
      ring_len := by simp [st, cDestroyState]
      ring_occupied := by simp [st, cDestroyState, cRingOccupied]
      ring_bound := by simp [st, cDestroyState]
      cap_bound := by simpa [st, cDestroyState] using hinv.cap_bound
      cap_shape := by simpa [st, cDestroyState] using hinv.cap_shape
      head_tail_bounds := by simp [st, cDestroyState]
      ring_canonical := by simp [st, cDestroyState]
      tail_relation := by simp [st, cDestroyState]
      destroyed_closed := by simp [st, cDestroyState]
      destroyed_shape := by simp [st, cDestroyState, cWaitEmpty_nodes]
      closed_lists_empty := by simp [st, cDestroyState, cWaitEmpty_nodes]
      node_nodup := by
        have hmap : st.nodes.map CNode.id = c.nodes.map CNode.id := by
          rw [hst_nodes]
          unfold cDestroyNodes
          rw [List.map_map]
          apply cMap_congr_mem
          intro n hn
          by_cases hm : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
          · simp [hm, cDestroyNode]
          · simp [hm]
        rw [hmap]
        exact hinv.node_nodup
      list_nodes_member := by
        intro idL hidL
        simp [st, cDestroyState, cWaitEmpty_nodes] at hidL
      list_nodes_sound := by
        intro n hn hlist
        simp [st, cDestroyState, cWaitEmpty_nodes] at hlist
      parked_linked := by
        intro n' hn' hp
        rw [hst_nodes] at hn'
        unfold cDestroyNodes at hn'
        rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
        by_cases hm : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
        · rw [if_pos hm] at hp
          simp [cDestroyNode] at hp
        · rw [if_neg hm] at hp
          have hpk := hinv.parked_linked n hn hp
          rcases hpk.2 with hl | hr
          · exact (hm (Or.inl hl)).elim
          · exact (hm (Or.inr hr)).elim
      chain_nodes_sound := by
        intro idC hidC
        simp [st, cDestroyState] at hidC
      chain_disjoint := by
        intro idC hidC
        refine ⟨?_, ?_⟩ <;> simp [st, cDestroyState, cWaitEmpty_nodes]
      chain_nodup := by simp [st, cDestroyState]
      shell_refs_eq := by
        intro n' hn'
        rw [hst_nodes] at hn'
        unfold cDestroyNodes at hn'
        rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
        by_cases hm : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
        · rw [if_pos hm]
          simp [cDestroyNode, st, cDestroyState]
        · rw [if_neg hm]
          have hs := hinv.shell_refs_eq n hn
          rw [hchain] at hs
          simp at hs
          simpa [hs, hm, st, cDestroyState]
      descriptor_exclusive := by
        intro n' hn' hboth
        rw [hst_nodes] at hn'
        unfold cDestroyNodes at hn'
        rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
        by_cases hm : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
        · rw [if_pos hm] at hboth
          simp [cDestroyNode] at hboth
        · rw [if_neg hm] at hboth
          have h := hinv.descriptor_exclusive n hn hboth
          exact h
      detached_in_chain := by
        intro n' hn' hdet
        rw [hst_nodes] at hn'
        unfold cDestroyNodes at hn'
        rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
        by_cases hm : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
        · rw [if_pos hm] at hdet
          simp [cDestroyNode] at hdet
        · rw [if_neg hm] at hdet
          have hc := hinv.detached_in_chain n hn hdet
          rw [hchain] at hc
          simp at hc
      chain_detached := by
        intro n' hn' hchain'
        simp [st, cDestroyState] at hchain'
      waiter_not_done := by
        intro n' hn' hw
        rw [hst_nodes] at hn'
        unfold cDestroyNodes at hn'
        rcases List.mem_map.mp hn' with ⟨n, hn, rfl⟩
        by_cases hm : n.id ∈ c.senders.nodes ∨ n.id ∈ c.receivers.nodes
        · rw [if_pos hm] at hw ⊢
          exact absurd hw (by simp [cDestroyNode])
        · rw [if_neg hm] at hw ⊢
          exact hinv.waiter_not_done n hn hw
      close_notice_sound := by
        intro _
        simp [st, cDestroyState]
      notice_captures_sound := by simpa [st, cDestroyState] using hinv.notice_captures_sound
      wake_chain_matches_notice := by
        intro nid hkind
        simp [st, cDestroyState] at hkind
      wake_chain_descriptors_sound := by
        intro idC hidC
        simp [st, cDestroyState] at hidC
      committed_nodup := by simpa [st, cDestroyState] using hinv.committed_nodup
      pending_nodup := by simpa [st, cDestroyState] using hinv.pending_nodup
      consumed_nodup := by simpa [st, cDestroyState] using hinv.consumed_nodup
      pending_consumed_disjoint := by
        simpa [st, cDestroyState] using hinv.pending_consumed_disjoint
      credit_conservation := by simpa [st, cDestroyState] using hinv.credit_conservation
      credit_buffer_cover := by
        intro hdest
        simp [st, cDestroyState] at hdest
      buffer_partition := by
        intro hdest
        simp [st, cDestroyState] at hdest
      notice_disposed := by
        have h := hinv.notice_disposed
        unfold ChannelState.noticeEntriesDisposed cChanProject at h ⊢
        simpa [st, cDestroyState] using h
    }

theorem cChanReachable_inv {c : CChanState} (h : CChanReachable c) : CChanInv c := by
  induction h with
  | init => exact cChanInitial1_inv
  | step hreach hstep ih =>
      cases hstep with
      | newNode hfree h => exact cChanNodeNew_inv ih h
      | nodeDestroyInternal hfree htarget h =>
          exact (cChanNodeDestroy_preserves ih h.symm).2
      | nodeDestroyReceiver hfree htarget h =>
          exact (cChanNodeDestroy_preserves ih h.symm).2
      | parkSend hfree hnode h =>
          exact cChanParkSend_inv ih hnode h
      | parkRecvUnregistered hfree hclosed hdestroyed hbuf hnode h =>
          exact cChanParkRecvUnregistered_inv ih hnode h
      | parkRecvRegistered hfree hclosed hdestroyed hbuf hnode hstrict hfresh hlive h =>
          exact cChanParkRecvRegistered_inv ih hnode hstrict h
      | attachNode hfree h =>
          exact cChanAttach_inv ih h
      | cancelNodeInternal hfree htarget h =>
          exact cChanCancel_inv ih h
      | cancelNodeReceiver hfree htarget h =>
          exact cChanCancel_inv ih h
      | trySendRefused hfree hout h =>
          exact cChanTrySendRefused_inv ih hout h
      | trySendNoParked hfree hclosed hfull hrecvEmpty hnopark hfreshP hfreshC h =>
          exact cChanTrySendNoParked_inv ih hclosed hfull hrecvEmpty hfreshP hfreshC h
      | trySendWake hfree hclosed hfull hrecvNonEmpty hrecvNodup hhasParked
          hfreshP hfreshC hfreshN hchainEmpty hcorr h =>
          exact cChanTrySendWake_inv ih hclosed hfull hrecvNonEmpty hrecvNodup
            hfreshP hfreshC hchainEmpty hcorr h
      | tryRecvEmpty hfree hsize hclosed h =>
          exact cChanTryRecvZero_inv ih hsize h
      | tryRecvClosed hfree hsize hclosed h =>
          exact cChanTryRecvZero_inv ih hsize h
      | tryRecvValue hfree hsize hhead hfreshW hsendersNodup
          holdSettled hsettled h =>
          refine cChanTryRecvPop_inv ih hsize hhead hfreshW hsendersNodup ?_
          rw [h]
          unfold cChanTryRecv
          rw [if_neg (by omega)]
          rw [hhead]
      | tryRecvValueSettle hfree hsize hhead hfreshW hsendersNodup
          hclosed hsettled hsettle h =>
          refine cChanTryRecvPop_inv ih hsize hhead hfreshW hsendersNodup ?_
          rw [h]
          unfold cChanTryRecv
          rw [if_neg (by omega)]
          rw [hhead]
      | closeRefused hfree hpre h =>
          exact cChanCloseRefused_inv ih h
      | closeOpen hfree hclosed hdestroyed hnosettled hfreshN hsendersNodup
          hrecvNodup h =>
          exact cChanCloseOpen_inv ih hclosed hdestroyed hsendersNodup hrecvNodup h
      | finishWakeSend hfree hkind hpresent hallowed h =>
          exact cChanFinishWake_inv ih h
      | finishWakeSender hfree hkind h =>
          exact cChanFinishWake_inv ih h
      | finishWakeClose hfree hkind hpresent h =>
          exact cChanFinishWake_inv ih h
      | finishWakeDestroy hfree hkind h =>
          exact cChanFinishWake_inv ih h
      | destroy hfree hchain h =>
          exact cChanDestroy_inv ih hchain h

private theorem cChanReachNoDestroy_to_reachable {c : CChanState}
    (hreach : CChanReachNoDestroy c) : CChanReachable c := by
  induction hreach with
  | init => exact CChanReachable.init
  | step hreach hstep hnd ih => exact CChanReachable.step ih hstep

private theorem cChanReachNoDestroy_capacityOne {c : CChanState}
    (hreach : CChanReachNoDestroy c) : cChanCapacityOne c := by
  induction hreach with
  | init => exact cChanInitial1_capacityOne
  | step hreach hstep hnd ih => exact cChanStep_capacityOne hstep ih hnd

private theorem cChanReachNoDestroy_proj_reachable {c : CChanState}
    (hreach : CChanReachNoDestroy c) : ChannelReachable (cChanProject c) := by
  induction hreach with
  | init =>
      rw [cChan_initial_project]
      exact ChannelReachable.init
  | step hreach hstep hnd ih =>
      have hinv : CChanInv _ :=
        cChanReachable_inv (cChanReachNoDestroy_to_reachable hreach)
      have hcap : cChanCapacityOne _ :=
        cChanReachNoDestroy_capacityOne hreach
      rcases cChan_step_refines hinv hcap hstep hnd with ⟨aops, htrace, _⟩
      exact channelTrace_reachable htrace ih

theorem cChan_reachNoDestroy_refines {c : CChanState}
    (hreach : CChanReachNoDestroy c) (hcap : cChanCapacityOne c) :
    ChannelReachable (cChanProject c) :=
  cChanReachNoDestroy_proj_reachable hreach

private theorem cChanGoodFullState_reachable : CChanReachable cChanGoodFullState := by
  let s0 := cChanInitial1
  let pid1 := PayloadId.mk 1
  let cred1 := CreditId.mk 1
  let nid1 := NoticeId.mk 1
  let s1 := (cChanTrySend s0 pid1 cred1 nid1).state
  have hEq : cChanGoodFullState = s1 := by decide
  rw [hEq]
  refine CChanReachable.step (op := CChanOp.trySend pid1 cred1 nid1) CChanReachable.init ?_
  refine CChanStep.trySendNoParked (c := s0) (c' := s1)
    (pid := pid1) (credit := cred1) (nid := nid1) ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_
  · rfl
  · rfl
  · simp [s0, cFull, cChanInitial1]
  · rfl
  · intro w hw; simp [s0, cChanInitial1] at hw
  · simp [s0, cChanInitial1]
  · constructor <;> simp [s0, cChanInitial1]
  · rfl

private theorem cChanGoodCloseNoticeState_reachable :
    CChanReachable cChanGoodCloseNoticeState := by
  let s0 := cChanInitial1
  let nid2 := NoticeId.mk 2
  let s1 := (cChanClose s0 nid2).state
  have hEq : cChanGoodCloseNoticeState = s1 := by decide
  rw [hEq]
  refine CChanReachable.step (op := CChanOp.close nid2) CChanReachable.init ?_
  refine CChanStep.closeOpen (c := s0) (c' := s1) (nid := nid2)
    ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_
  · rfl
  · rfl
  · rfl
  · left; rfl
  · intro n hn; simp [s0, cChanInitial1] at hn
  · simp [s0, cChanInitial1]
  · simp [s0, cChanInitial1]
  · rfl

private theorem cChanGoodTerminal_reachable_aux :
    CChanReachable cChanGoodTerminal := by
  let s0 := cChanInitial1
  let pid1 := PayloadId.mk 1
  let cred1 := CreditId.mk 1
  let wid1 := WaiterId.mk 1
  let nid1 := NoticeId.mk 1
  let nid2 := NoticeId.mk 2
  let s1 := (cChanTrySend s0 pid1 cred1 nid1).state
  let s2 := (cChanTryRecv s1 wid1).state
  let s3 := (cChanClose s2 nid2).state
  let s4 := (cChanFinishWake s3).state
  have hEq : cChanGoodTerminal = s4 := by decide
  rw [hEq]
  have h1 : CChanReachable s1 := by
    refine CChanReachable.step (op := CChanOp.trySend pid1 cred1 nid1) CChanReachable.init ?_
    refine CChanStep.trySendNoParked (c := s0) (c' := s1)
      (pid := pid1) (credit := cred1) (nid := nid1) ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_
    · rfl
    · rfl
    · simp [s0, cFull, cChanInitial1]
    · rfl
    · intro w hw; simp [s0, cChanInitial1] at hw
    · simp [s0, cChanInitial1]
    · constructor <;> simp [s0, cChanInitial1]
    · rfl
  have h2 : CChanReachable s2 := by
    refine CChanReachable.step (op := CChanOp.tryRecv wid1) h1 ?_
    have hwaiters : s1.ghost.waiters = [] := by decide
    refine CChanStep.tryRecvValue (c := s1) (c' := s2)
      (pid := pid1) (wid := wid1) ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_
    · decide
    · decide
    · decide
    · intro w hw
      rw [hwaiters] at hw
      simp at hw
    · decide
    · decide
    · decide
    · rfl
  have h3 : CChanReachable s3 := by
    refine CChanReachable.step (op := CChanOp.close nid2) h2 ?_
    have hnotices : s2.ghost.notices = [] := by decide
    refine CChanStep.closeOpen (c := s2) (c' := s3) (nid := nid2)
      ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_
    · decide
    · decide
    · decide
    · left; decide
    · intro n hn
      rw [hnotices] at hn
      simp at hn
    · decide
    · decide
    · rfl
  refine CChanReachable.step (op := CChanOp.finishWake (.closeWake nid2)) h3 ?_
  let notice2 : ChannelNotice :=
    { noticeId := nid2, kind := .close, payload := none,
      waiterIds := [], captured := [], status := .detached }
  refine CChanStep.finishWakeClose (c := s3) (c' := s4) (nid := nid2)
    ?_ ?_ ?_ ?_
  · decide
  · decide
  · refine ⟨notice2, ?_, rfl, rfl, rfl⟩
    decide
  · rfl

private theorem cChanGoodParkedReceiverState_reachable :
    CChanReachable cChanGoodParkedReceiverState := by
  let s0 := cChanInitial1
  let id0 := NodeId.mk 0
  let t1 : CChanState := { s0 with nodes := [{ id := id0 }] }
  have h1 : CChanReachable t1 := by
    refine CChanReachable.step (op := CChanOp.newNode id0) CChanReachable.init ?_
    refine CChanStep.newNode (c := s0) (c' := t1) (id := id0) rfl ?_
    decide
  let t2 := (cChanAttach t1 id0 desc0).state
  have h2 : CChanReachable t2 := by
    refine CChanReachable.step (op := CChanOp.attachNode id0 desc0) h1 ?_
    refine CChanStep.attachNode (c := t1) (c' := t2) (id := id0) (desc := desc0)
      (stored := (cChanAttach t1 id0 desc0).stored) ?_ ?_
    · decide
    · cases hres : cChanAttach t1 id0 desc0 with
      | mk st sto =>
          simp only [t2, hres]
  let t3 := (cChanParkRecv t2 id0).state
  have hEq : cChanGoodParkedReceiverState = t3 := by decide
  rw [hEq]
  refine CChanReachable.step (op := CChanOp.parkRecv id0) h2 ?_
  let n0 : CNode := { id := id0, waiter := some desc0 }
  have hnode : ∃ n, cNode? t2 id0 = some n ∧ n.state = .preparing ∧
      n.waiter = some desc0 ∧ n.linked = false := by
    refine ⟨n0, ?_, rfl, rfl, rfl⟩
    decide
  have hwaiters : t2.ghost.waiters = [] := by decide
  have hout : (cChanParkRecv t2 id0).outcome = .parked := by decide
  have hpark : cChanParkRecv t2 id0 = { state := t3, outcome := .parked } := by
    cases hres : cChanParkRecv t2 id0 with
    | mk st out =>
        have hout' : out = .parked := by simpa [hres] using hout
        subst out
        simp only [t3, hres]
  refine CChanStep.parkRecvRegistered (c := t2) (c' := t3) (id := id0)
    (desc := desc0) ?_ ?_ ?_ ?_ hnode ?_ ?_ ?_ hpark
  · decide
  · decide
  · decide
  · decide
  · rfl
  · intro w hw
    rw [hwaiters] at hw
    simp at hw
  · decide

private theorem cChanGoodNodeDoneState_reachable :
    CChanReachable cChanGoodNodeDoneState := by
  let s0 := cChanInitial1
  let id0 := NodeId.mk 0
  let t1 : CChanState := { s0 with nodes := [{ id := id0 }] }
  have h1 : CChanReachable t1 := by
    refine CChanReachable.step (op := CChanOp.newNode id0) CChanReachable.init ?_
    refine CChanStep.newNode (c := s0) (c' := t1) (id := id0) rfl ?_
    decide
  let t2 := (cChanAttach t1 id0 desc0).state
  have h2 : CChanReachable t2 := by
    refine CChanReachable.step (op := CChanOp.attachNode id0 desc0) h1 ?_
    refine CChanStep.attachNode (c := t1) (c' := t2) (id := id0) (desc := desc0)
      (stored := (cChanAttach t1 id0 desc0).stored) ?_ ?_
    · decide
    · cases hres : cChanAttach t1 id0 desc0 with
      | mk st sto =>
          simp only [t2, hres]
  let t3 := cChanNodeDestroy t2 id0
  have hEq : cChanGoodNodeDoneState = t3 := by decide
  rw [hEq]
  refine CChanReachable.step (op := CChanOp.nodeDestroy id0) h2 ?_
  refine CChanStep.nodeDestroyInternal (c := t2) (c' := t3) (id := id0) (by decide) ?_ rfl
  decide

private theorem cChanGoodSendWakeState_reachable :
    CChanReachable cChanGoodSendWakeState := by
  let c0 := cChanGoodParkedReceiverState
  let pid1 := PayloadId.mk 1
  let cred1 := CreditId.mk 1
  let nid1 := NoticeId.mk 1
  let u1 := (cChanTrySend c0 pid1 cred1 nid1).state
  have hEq : cChanGoodSendWakeState = u1 := by decide
  rw [hEq]
  have hc0 : CChanReachable c0 := cChanGoodParkedReceiverState_reachable
  refine CChanReachable.step (op := CChanOp.trySend pid1 cred1 nid1) hc0 ?_
  let w0 : ChannelWaiter :=
    { id := WaiterId.mk 0, owner := none, generation := Generation.mk 0,
      phase := .parked, policy := .strict }
  have hhasParked : ∃ w ∈ c0.ghost.waiters, w.phase = .parked := by
    refine ⟨w0, ?_, rfl⟩
    decide
  have hnotices : c0.ghost.notices = [] := by decide
  refine CChanStep.trySendWake (c := c0) (c' := u1)
    (pid := pid1) (credit := cred1) (nid := nid1) ?_ ?_ ?_ ?_ ?_ hhasParked
    ?_ ?_ ?_ ?_ ?_ ?_
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · intro n hn
    rw [hnotices] at hn
    simp at hn
  · decide
  · decide
  · rfl

theorem cChanGoodTerminal_reachable :
    CChanReachable cChanGoodTerminal ∧ CChanInv cChanGoodTerminal ∧
      cChanCapacityOne cChanGoodTerminal ∧
      cChanGoodTerminal.closed = true ∧ cChanGoodTerminal.destroyed = false ∧
      cChanGoodTerminal.size = 0 ∧
      (cChanProject cChanGoodTerminal).phase = .closed := by
  have hr := cChanGoodTerminal_reachable_aux
  refine ⟨hr, cChanReachable_inv hr, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem cChanMutantBaseStates_reachable :
    CChanReachable cChanGoodFullState ∧
      CChanReachable cChanGoodParkedReceiverState ∧
      CChanReachable cChanGoodSendWakeState ∧
      CChanReachable cChanGoodCloseNoticeState ∧
      CChanReachable cChanGoodNodeDoneState ∧
      CChanInv cChanGoodFullState ∧ CChanInv cChanGoodParkedReceiverState ∧
      CChanInv cChanGoodSendWakeState ∧ CChanInv cChanGoodCloseNoticeState ∧
      CChanInv cChanGoodNodeDoneState := by
  have hF := cChanGoodFullState_reachable
  have hP := cChanGoodParkedReceiverState_reachable
  have hS := cChanGoodSendWakeState_reachable
  have hC := cChanGoodCloseNoticeState_reachable
  have hD := cChanGoodNodeDoneState_reachable
  exact ⟨hF, hP, hS, hC, hD,
    cChanReachable_inv hF, cChanReachable_inv hP, cChanReachable_inv hS,
    cChanReachable_inv hC, cChanReachable_inv hD⟩

theorem cChanMutants_rejected :
    ¬ CChanInv (cChanMutWrongWake cChanGoodSendWakeState) ∧
    ¬ CChanInv (cChanMutLostClose cChanGoodCloseNoticeState) ∧
    ¬ CChanInv (cChanMutOverwrite cChanGoodFullState) ∧
    ¬ CChanInv (cChanMutPrematureCredit cChanGoodFullState) ∧
    ¬ CChanInv (cChanMutDoubleShellRelease cChanGoodParkedReceiverState) ∧
    ¬ CChanInv (cChanMutStoreAfterPreparing cChanGoodNodeDoneState) ∧
    CChanInv cChanGoodTerminal := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, cChanReachable_inv cChanGoodTerminal_reachable_aux⟩
  · intro hinv
    let dw0 : DetachedWaiter :=
      { waiterId := WaiterId.mk 0, owner := none, policy := .strict,
        generation := Generation.mk 0, resolution := none, retired := false,
        cleanupOwner := none, retireCause := none }
    let notice0 : ChannelNotice :=
      { noticeId := NoticeId.mk 1, kind := .wake, payload := some (PayloadId.mk 1),
        waiterIds := [WaiterId.mk 0], captured := [dw0], status := .detached }
    have hkind : (cChanMutWrongWake cChanGoodSendWakeState).wakeKind =
        some (.sendWake (NoticeId.mk 1)) := by decide
    rcases hinv.wake_chain_matches_notice (NoticeId.mk 1) hkind with
      ⟨n, hmem, _, _, _, heq⟩
    have hnotices : (cChanMutWrongWake cChanGoodSendWakeState).ghost.notices =
        [notice0] := by decide
    rw [hnotices] at hmem
    have hn : n = notice0 := by simpa using hmem
    subst n
    have hleft : (cChainDescs (cChanMutWrongWake cChanGoodSendWakeState)).map
        CWaitDesc.waiter = [WaiterId.mk 99] := by decide
    have hright : notice0.captured.map DetachedWaiter.waiterId =
        [WaiterId.mk 0] := by decide
    rw [hleft, hright] at heq
    have hne : WaiterId.mk 99 ≠ WaiterId.mk 0 := by decide
    exact hne (by simpa using heq)
  · intro hinv
    have hany : (cChanMutLostClose cChanGoodCloseNoticeState).ghost.notices.any
        (fun n => n.kind = .close) = true := by decide
    have hcl := hinv.close_notice_sound hany
    simp [cChanMutLostClose] at hcl
  · intro hinv
    have hle : (cChanMutOverwrite cChanGoodFullState).size ≤
        (cChanMutOverwrite cChanGoodFullState).ringCap := hinv.ring_bound
    have hgt : (cChanMutOverwrite cChanGoodFullState).size >
        (cChanMutOverwrite cChanGoodFullState).ringCap := by decide
    omega
  · intro hinv
    have hcc := hinv.credit_conservation
    have hleft : (cChanMutPrematureCredit cChanGoodFullState).ghost.pendingCredits.length +
        (cChanMutPrematureCredit cChanGoodFullState).ghost.consumedCredits.length = 0 := by
      decide
    have hright : (cChanMutPrematureCredit cChanGoodFullState).ghost.committedPayloads.length =
        1 := by decide
    omega
  · intro hinv
    let n0 : CNode :=
      { id := NodeId.mk 0, state := .parked, waiter := some desc0,
        linked := true, ownerLockHeld := true, shellRefs := 0 }
    have hmem : n0 ∈ (cChanMutDoubleShellRelease cChanGoodParkedReceiverState).nodes := by
      decide
    have hs := hinv.shell_refs_eq n0 hmem
    have hwc : (cChanMutDoubleShellRelease cChanGoodParkedReceiverState).wakeChain = [] := by
      decide
    have hcalc : n0.shellRefs = 1 + (if n0.linked then 1 else 0) +
        (if n0.id ∈ (cChanMutDoubleShellRelease cChanGoodParkedReceiverState).wakeChain
          then 1 else 0) := hs
    simp [n0, hwc] at hcalc
  · intro hinv
    let n0 : CNode :=
      { id := NodeId.mk 0, state := .done, waiter := some desc0,
        linked := false, ownerLockHeld := false, shellRefs := 1, descriptorDrops := 1 }
    have hmem : n0 ∈ (cChanMutStoreAfterPreparing cChanGoodNodeDoneState).nodes := by
      decide
    have hw : n0.waiter.isSome = true := rfl
    have hne := hinv.waiter_not_done n0 hmem hw
    exact hne rfl

/-! ### Concrete semaphore, one-permit mutex and waiter-node model

This section models the pure state and transitions of the native `sync_core` semaphore core,
its waiter-node lifecycle and its one-permit mutex slice under the single-mutex serialization
premise: each operation is one atomic critical-section transition, with no interleaved
ready-check/park schedule. It is a concrete pure-Lean transition model only; it does not claim
a C-source proof, a refinement from C semantics, weak-memory or atomic-ordering properties,
compiler/FFI/ABI correspondence, linearizability, progress or fairness, concurrent schedules,
or discharge of any runtime-contract obligation. The native mutex is a one-permit semaphore with
no owner check and no matched-right exclusion; no projection to the abstract `MutexState` is
claimed. -/

/-- Observation/accounting ledger for the concrete semaphore; not native `sync_sem_t` storage. -/
structure CSemGhost where
  /-- Initial permit count, kept for conservation accounting after permits are mutated. -/
  initialPermits : Nat := 0
  /-- Successful acquisitions, including served park calls. -/
  acquired : Nat := 0
  /-- Release calls on a live semaphore. -/
  released : Nat := 0
  /-- Live zero-permit acquire refusals, mirroring `SemState.acquire`. -/
  blocked : Nat := 0
deriving DecidableEq, Repr

/-- Concrete semaphore state: full-width permit count, destroyed bit, `.waiters` list, node table
and ghost accounting. No held count, owner check or matched-right identity is stored. -/
structure CSemState where
  permits : Nat := 0
  destroyed : Bool := false
  waiters : CWaiterList := { kind := .waiters }
  nodes : List CNode := []
  ghost : CSemGhost := {}
deriving DecidableEq, Repr

def cSemNode? (c : CSemState) (id : NodeId) : Option CNode :=
  c.nodes.find? (fun n => n.id = id)

def cSemNodeUpdate (c : CSemState) (id : NodeId) (f : CNode → CNode) : CSemState :=
  { c with nodes := c.nodes.map (fun n => if n.id = id then f n else n) }

/-- Fresh live semaphore with the given full-width permit count; zero permits are accepted. -/
def cSemNew (permits : Nat) : CSemState :=
  { permits := permits, destroyed := false, waiters := { kind := .waiters },
    nodes := [], ghost := { initialPermits := permits } }

/-- Live-state projection to the abstract semaphore model. Destroyed states remain structurally
representable but are outside the live transition projection; destroyed teardown is proved by its
own idempotence/teardown shape instead. -/
def cSemProject (c : CSemState) : SemState :=
  { initialPermits := c.ghost.initialPermits
    permits := c.permits
    acquired := c.ghost.acquired
    released := c.ghost.released
    blocked := c.ghost.blocked }

/-- A live semaphore state, i.e. not destroyed. -/
def cSemLive (c : CSemState) : Prop := c.destroyed = false

instance cSemDecidableLive (c : CSemState) : Decidable (cSemLive c) :=
  inferInstanceAs (Decidable (c.destroyed = false))

/-- Little-endian base-2^32 value of a cold limb list above the fast 64-bit word. -/
def cSemLimbSum : List Nat → Nat
  | [] => 0
  | x :: xs => x + 2 ^ 32 * cSemLimbSum xs

/-- Observable native permit representation: low 64-bit fast word plus normalized base-2^32
limbs above it. -/
structure CSemPermitRepr where
  fast : Nat := 0
  limbs : List Nat := []
deriving DecidableEq, Repr

def cSemPermitLow (n : Nat) : Nat := n % 2 ^ 64

/-- Base-2^32 little-endian cold limbs of a non-zero magnitude, normalized so the top limb is
non-zero when non-empty; the first argument is a decreasing fuel bounded by the magnitude. -/
def cSemPermitLimbsGo (fuel m : Nat) : List Nat :=
  match fuel with
  | 0 => []
  | fuel + 1 =>
      if m = 0 then []
      else (m % 2 ^ 32) :: cSemPermitLimbsGo fuel (m / 2 ^ 32)

/-- Limbs stored beyond the fast word, matching `sync_sem_permits_from_nat` (whose indices
0 and 1 populate `fast` and whose indices 2 and above populate normalized little-endian limbs). -/
def cSemPermitLimbs (n : Nat) : List Nat :=
  let m := n / 2 ^ 64
  cSemPermitLimbsGo m m

def cSemPermitRepr (n : Nat) : CSemPermitRepr :=
  { fast := cSemPermitLow n, limbs := cSemPermitLimbs n }

/-- Reconstruct the full Nat represented by a fast word and cold limbs. -/
def cSemPermitToNat (r : CSemPermitRepr) : Nat :=
  r.fast + 2 ^ 64 * cSemLimbSum r.limbs

inductive CSemParkOutcome where
  | parked | served | refused
deriving DecidableEq, Repr

structure CSemAcquireResult where
  state : CSemState
  ok : Bool
deriving DecidableEq, Repr

structure CSemReleaseResult where
  state : CSemState
  wakes : List CWaitDesc
deriving DecidableEq, Repr

structure CSemParkResult where
  state : CSemState
  outcome : CSemParkOutcome
deriving DecidableEq, Repr

structure CSemAttachResult where
  state : CSemState
  stored : Bool
deriving DecidableEq, Repr

structure CSemCancelResult where
  state : CSemState
  returned : Option CWaitDesc
deriving DecidableEq, Repr

/-- Concrete semaphore/mutex/waiter-state invariant. The live permit conservation equation is
conditional on not being destroyed; destroy clears permits and waiter links without mutating the
ghost ledger. -/
structure CSemInv (c : CSemState) : Prop where
  permit_conservation : c.destroyed = false →
    c.permits + c.ghost.acquired = c.ghost.initialPermits + c.ghost.released
  waiters_kind : c.waiters.kind = .waiters
  waiters_len : c.waiters.len = c.waiters.nodes.length
  waiters_head : c.waiters.head = c.waiters.nodes.head?
  waiters_tail : c.waiters.tail = c.waiters.nodes.reverse.head?
  waiters_nodup : c.waiters.nodes.Nodup
  node_nodup : (c.nodes.map CNode.id).Nodup
  waiters_member : ∀ id ∈ c.waiters.nodes, ∃ n ∈ c.nodes, n.id = id
  list_nodes_sound : ∀ n ∈ c.nodes, n.id ∈ c.waiters.nodes →
    n.state = .parked ∧ n.linked = true ∧ n.ownerLockHeld = true
  parked_linked : ∀ n ∈ c.nodes, n.state = .parked →
    n.linked = true ∧ n.id ∈ c.waiters.nodes
  linked_parked : ∀ n ∈ c.nodes, n.linked = true → n.state = .parked
  waiters_permits_zero : c.waiters.nodes ≠ [] → c.permits = 0
  shell_refs_eq : ∀ n ∈ c.nodes,
    n.shellRefs = 1 + (if n.linked then 1 else 0)
  descriptor_exclusive : ∀ n ∈ c.nodes, ¬ (n.waiter.isSome ∧ n.detachedWaiter.isSome)
  detached_cleared : ∀ n ∈ c.nodes, n.detachedWaiter = none
  waiter_not_terminal : ∀ n ∈ c.nodes, n.waiter.isSome →
    n.state ≠ .done ∧ n.state ≠ .taken
  destroyed_permits_zero : c.destroyed = true → c.permits = 0
  destroyed_waiters_empty : c.destroyed = true →
    c.waiters.nodes = [] ∧ c.waiters.head = none ∧
      c.waiters.tail = none ∧ c.waiters.len = 0
  destroyed_no_parked : c.destroyed = true →
    ∀ n ∈ c.nodes, n.state ≠ .parked ∧ n.linked = false

/-- Decidable decomposition pieces of `CSemInv`; each piece is small enough for computable
instance synthesis in compiled concrete examples. -/
abbrev cSemInvPartA (c : CSemState) : Prop :=
  (c.destroyed = false →
    c.permits + c.ghost.acquired = c.ghost.initialPermits + c.ghost.released) ∧
  (c.waiters.kind = .waiters) ∧
  (c.waiters.len = c.waiters.nodes.length) ∧
  (c.waiters.head = c.waiters.nodes.head?) ∧
  (c.waiters.tail = c.waiters.nodes.reverse.head?) ∧
  (c.waiters.nodes.Nodup) ∧
  ((c.nodes.map CNode.id).Nodup)

abbrev cSemInvPartB (c : CSemState) : Prop :=
  (∀ id ∈ c.waiters.nodes, ∃ n ∈ c.nodes, n.id = id) ∧
  (∀ n ∈ c.nodes, n.id ∈ c.waiters.nodes →
    n.state = .parked ∧ n.linked = true ∧ n.ownerLockHeld = true) ∧
  (∀ n ∈ c.nodes, n.state = .parked →
    n.linked = true ∧ n.id ∈ c.waiters.nodes) ∧
  (∀ n ∈ c.nodes, n.linked = true → n.state = .parked) ∧
  (c.waiters.nodes ≠ [] → c.permits = 0)

abbrev cSemInvPartC (c : CSemState) : Prop :=
  (∀ n ∈ c.nodes, n.shellRefs = 1 + (if n.linked then 1 else 0)) ∧
  (∀ n ∈ c.nodes, ¬ (n.waiter.isSome ∧ n.detachedWaiter.isSome)) ∧
  (∀ n ∈ c.nodes, n.detachedWaiter = none) ∧
  (∀ n ∈ c.nodes, n.waiter.isSome → n.state ≠ .done ∧ n.state ≠ .taken)

abbrev cSemInvPartD (c : CSemState) : Prop :=
  (c.destroyed = true → c.permits = 0) ∧
  (c.destroyed = true →
    c.waiters.nodes = [] ∧ c.waiters.head = none ∧
      c.waiters.tail = none ∧ c.waiters.len = 0) ∧
  (c.destroyed = true →
    ∀ n ∈ c.nodes, n.state ≠ .parked ∧ n.linked = false)

instance cSemDecidableInvPartA (c : CSemState) : Decidable (cSemInvPartA c) :=
  inferInstanceAs (Decidable (
    (c.destroyed = false →
      c.permits + c.ghost.acquired = c.ghost.initialPermits + c.ghost.released) ∧
    (c.waiters.kind = .waiters) ∧
    (c.waiters.len = c.waiters.nodes.length) ∧
    (c.waiters.head = c.waiters.nodes.head?) ∧
    (c.waiters.tail = c.waiters.nodes.reverse.head?) ∧
    (c.waiters.nodes.Nodup) ∧
    ((c.nodes.map CNode.id).Nodup)))

instance cSemDecidableInvPartB (c : CSemState) : Decidable (cSemInvPartB c) :=
  inferInstanceAs (Decidable (
    (∀ id ∈ c.waiters.nodes, ∃ n ∈ c.nodes, n.id = id) ∧
    (∀ n ∈ c.nodes, n.id ∈ c.waiters.nodes →
      n.state = .parked ∧ n.linked = true ∧ n.ownerLockHeld = true) ∧
    (∀ n ∈ c.nodes, n.state = .parked →
      n.linked = true ∧ n.id ∈ c.waiters.nodes) ∧
    (∀ n ∈ c.nodes, n.linked = true → n.state = .parked) ∧
    (c.waiters.nodes ≠ [] → c.permits = 0)))

instance cSemDecidableInvPartC (c : CSemState) : Decidable (cSemInvPartC c) :=
  inferInstanceAs (Decidable (
    (∀ n ∈ c.nodes, n.shellRefs = 1 + (if n.linked then 1 else 0)) ∧
    (∀ n ∈ c.nodes, ¬ (n.waiter.isSome ∧ n.detachedWaiter.isSome)) ∧
    (∀ n ∈ c.nodes, n.detachedWaiter = none) ∧
    (∀ n ∈ c.nodes, n.waiter.isSome → n.state ≠ .done ∧ n.state ≠ .taken)))

instance cSemDecidableInvPartD (c : CSemState) : Decidable (cSemInvPartD c) :=
  inferInstanceAs (Decidable (
    (c.destroyed = true → c.permits = 0) ∧
    (c.destroyed = true →
      c.waiters.nodes = [] ∧ c.waiters.head = none ∧
        c.waiters.tail = none ∧ c.waiters.len = 0) ∧
    (c.destroyed = true →
      ∀ n ∈ c.nodes, n.state ≠ .parked ∧ n.linked = false)))

/-- Decidable form of `CSemInv` for compiled concrete examples and mutation controls. -/
instance cSemDecidableInv (c : CSemState) : Decidable (CSemInv c) :=
  match (inferInstance : Decidable (
      cSemInvPartA c ∧ cSemInvPartB c ∧ cSemInvPartC c ∧ cSemInvPartD c)) with
  | isTrue h =>
      isTrue (by
        rcases h with ⟨ha, hb, hc, hd⟩
        rcases ha with ⟨h1, h2, h3, h4, h5, h6, h7⟩
        rcases hb with ⟨h8, h9, h10, h11, h12⟩
        rcases hc with ⟨h13, h14, h15, h16⟩
        rcases hd with ⟨h17, h18, h19⟩
        exact {
          permit_conservation := h1
          waiters_kind := h2
          waiters_len := h3
          waiters_head := h4
          waiters_tail := h5
          waiters_nodup := h6
          node_nodup := h7
          waiters_member := h8
          list_nodes_sound := h9
          parked_linked := h10
          linked_parked := h11
          waiters_permits_zero := h12
          shell_refs_eq := h13
          descriptor_exclusive := h14
          detached_cleared := h15
          waiter_not_terminal := h16
          destroyed_permits_zero := h17
          destroyed_waiters_empty := h18
          destroyed_no_parked := h19 })
  | isFalse h =>
      isFalse (fun inv =>
        h ⟨
          ⟨inv.permit_conservation, inv.waiters_kind, inv.waiters_len,
            inv.waiters_head, inv.waiters_tail, inv.waiters_nodup, inv.node_nodup⟩,
          ⟨inv.waiters_member, inv.list_nodes_sound, inv.parked_linked,
            inv.linked_parked, inv.waiters_permits_zero⟩,
          ⟨inv.shell_refs_eq, inv.descriptor_exclusive, inv.detached_cleared,
            inv.waiter_not_terminal⟩,
          ⟨inv.destroyed_permits_zero, inv.destroyed_waiters_empty,
            inv.destroyed_no_parked⟩⟩)

def CSemModelWellFormed (c : CSemState) : Prop := CSemInv c

instance cSemDecidableWellFormed (c : CSemState) : Decidable (CSemModelWellFormed c) :=
  inferInstanceAs (Decidable (CSemInv c))

/-- One native try-acquire under the serialization premise. Destroyed states are unchanged; a
live zero-permit refusal increments the ghost `blocked` counter to match `SemState.acquire`. -/
def cSemTryAcquire (c : CSemState) : CSemAcquireResult :=
  if c.destroyed then
    { state := c, ok := false }
  else if c.permits = 0 then
    { state := { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } },
      ok := false }
  else
    { state := { c with permits := c.permits - 1,
                         ghost := { c.ghost with acquired := c.ghost.acquired + 1 } },
      ok := true }

/-- Locked try-acquire as called by the park slow path under the caller's core lock; same
transition and accounting under the serialization premise. -/
def cSemTryAcquireLocked (c : CSemState) : CSemAcquireResult :=
  if c.destroyed then
    { state := c, ok := false }
  else if c.permits = 0 then
    { state := { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } },
      ok := false }
  else
    { state := { c with permits := c.permits - 1,
                         ghost := { c.ghost with acquired := c.ghost.acquired + 1 } },
      ok := true }

/-- Detached-node shape after a release detaches a waiter: terminal `TAKEN`, descriptor moved
to the call's wake batch, link cleared and its shell reference released once. -/
def cSemDetachWaiterNode (n : CNode) : CNode :=
  { n with state := .taken, waiter := none, detachedWaiter := none,
           linked := false, ownerLockHeld := false,
           shellRefs := n.shellRefs - 1 }

/-- Detached descriptor batch for a release, in waiter-list order. -/
def cSemReleaseWakes (c : CSemState) : List CWaitDesc :=
  c.waiters.nodes.filterMap (fun id => (cSemNode? c id).bind CNode.waiter)

/-- Release on a live semaphore increments permits and released count, detaches the whole
waiter list to `TAKEN`, returns its descriptors and releases linked shell references once.
Destroyed states are unchanged with no wakes. -/
def cSemRelease (c : CSemState) : CSemReleaseResult :=
  if c.destroyed then
    { state := c, wakes := [] }
  else
    let ids := c.waiters.nodes
    { state :=
        { c with permits := c.permits + 1,
                 waiters := c.waiters.empty,
                 nodes := c.nodes.map (fun n =>
                   if n.id ∈ ids then cSemDetachWaiterNode n else n),
                 ghost := { c.ghost with released := c.ghost.released + 1 } },
      wakes := cSemReleaseWakes c }

/-- Park a node under the semaphore's core lock: destroyed and non-preparing nodes are refused;
a positive permit is consumed as `served` leaving the node `PREPARING`; zero permits link the
node into `.waiters`, set the owner-lock marker, increment its shell reference and return
`parked`. -/
def cSemPark (c : CSemState) (id : NodeId) : CSemParkResult :=
  if c.destroyed then
    { state := c, outcome := .refused }
  else
    match cSemNode? c id with
    | none => { state := c, outcome := .refused }
    | some n =>
        if n.state ≠ .preparing then
          { state := c, outcome := .refused }
        else if c.permits = 0 then
          { state :=
              { c with nodes := c.nodes.map (fun m =>
                  if m.id = id then
                    { m with state := .parked, linked := true, ownerLockHeld := true,
                             shellRefs := m.shellRefs + 1 }
                  else m),
                       waiters := c.waiters.push id },
            outcome := .parked }
        else
          { state :=
              { c with permits := c.permits - 1,
                       ghost := { c.ghost with acquired := c.ghost.acquired + 1 } },
            outcome := .served }

/-- Attach a descriptor under the core lock: only a live semaphore and a still-`PREPARING` node
without an existing waiter stores it. Every refusal on an existing node consumes the descriptor
once by incrementing `descriptorDrops`. -/
def cSemAttach (c : CSemState) (id : NodeId) (desc : CWaitDesc) : CSemAttachResult :=
  match cSemNode? c id with
  | none => { state := c, stored := false }
  | some n =>
      if c.destroyed = false ∧ n.state = .preparing ∧ n.waiter = none then
        { state := cSemNodeUpdate c id (fun m => { m with waiter := some desc }),
          stored := true }
      else
        { state := cSemNodeUpdate c id
            (fun m => { m with descriptorDrops := m.descriptorDrops + 1 }),
          stored := false }

/-- Cancel a node under the core lock: `PREPARING` becomes `CANCELLED` with no return; `PARKED`
unlinks, becomes `CANCELLED`, returns its descriptor and releases its shell reference; terminal
states are unchanged. -/
def cSemCancel (c : CSemState) (id : NodeId) : CSemCancelResult :=
  match cSemNode? c id with
  | none => { state := c, returned := none }
  | some n =>
      match n.state with
      | .preparing =>
          { state := cSemNodeUpdate c id (fun m => { m with state := .cancelled }),
            returned := none }
      | .parked =>
          let waiters' :=
            if id ∈ c.waiters.nodes then c.waiters.unlink id else c.waiters
          let n' :=
            { n with state := .cancelled, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1 }
          { state :=
              { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                       waiters := waiters' },
            returned := n.waiter }
      | .taken => { state := c, returned := none }
      | .done => { state := c, returned := none }
      | .cancelled => { state := c, returned := none }

/-- Allocate a fresh node shell: fail on a duplicate node id, otherwise append a `PREPARING`
node with default descriptor, link, owner-lock and shell-reference fields. -/
def cSemNodeNew (c : CSemState) (id : NodeId) : Option CSemState :=
  match cSemNode? c id with
  | some _ => none
  | none => some { c with nodes := c.nodes ++ [{ id := id }] }

/-- Destroy a waiter node shell: `PREPARING`/`CANCELLED` become `DONE` and drop any stored
descriptor; `PARKED` unlinks, becomes `DONE`, drops its descriptor and releases its shell
reference; `TAKEN`/`DONE` are terminal observations with the owner-lock marker cleared. The
operation is idempotent. -/
def cSemNodeDestroy (c : CSemState) (id : NodeId) : CSemState :=
  match cSemNode? c id with
  | none => c
  | some n =>
      let waiters' :=
        if n.state = .parked then
          (if id ∈ c.waiters.nodes then c.waiters.unlink id else c.waiters)
        else c.waiters
      let n' :=
        match n.state with
        | .preparing =>
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
        | .cancelled =>
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
        | .parked =>
            { n with state := .done, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops +
                       (if n.waiter.isSome then 1 else 0) }
        | .taken => { n with ownerLockHeld := false }
        | .done => { n with ownerLockHeld := false }
      { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
               waiters := waiters' }

/-- Idempotent semaphore teardown: the first call sets `destroyed`, detaches the waiter list as
`DONE`, clears permits and the waiter list, drops queued descriptors and releases linked shell
references once; later calls are no-ops. -/
def cSemDestroy (c : CSemState) : CSemState :=
  if c.destroyed then c
  else
    let ids := c.waiters.nodes
    let nodes' := c.nodes.map (fun n =>
      if n.id ∈ ids then
        { n with state := .done, waiter := none, detachedWaiter := none,
                 linked := false, ownerLockHeld := false,
                 shellRefs := n.shellRefs - 1,
                 descriptorDrops := n.descriptorDrops +
                   (if n.waiter.isSome then 1 else 0) }
      else n)
    { c with destroyed := true, permits := 0,
             waiters := c.waiters.empty,
             nodes := nodes' }

inductive CSemOp where
  | nodeNew (id : NodeId)
  | nodeDestroy (id : NodeId)
  | tryAcquire
  | tryAcquireLocked
  | release
  | park (id : NodeId)
  | attach (id : NodeId) (desc : CWaitDesc)
  | cancel (id : NodeId)
  | destroy
deriving DecidableEq, Repr

def cSemApplyOp (c : CSemState) : CSemOp → CSemState
  | .nodeNew id => (cSemNodeNew c id).getD c
  | .nodeDestroy id => cSemNodeDestroy c id
  | .tryAcquire => (cSemTryAcquire c).state
  | .tryAcquireLocked => (cSemTryAcquireLocked c).state
  | .release => (cSemRelease c).state
  | .park id => (cSemPark c id).state
  | .attach id desc => (cSemAttach c id desc).state
  | .cancel id => (cSemCancel c id).state
  | .destroy => cSemDestroy c

def cSemRun (c : CSemState) : List CSemOp → CSemState
  | [] => c
  | op :: rest => cSemRun (cSemApplyOp c op) rest

inductive CSemStep : CSemOp → CSemState → CSemState → Prop
  | nodeNew {c c' : CSemState} {id : NodeId}
      (h : cSemNodeNew c id = some c') :
      CSemStep (.nodeNew id) c c'
  | nodeDestroy {c c' : CSemState} {id : NodeId}
      (h : c' = cSemNodeDestroy c id) :
      CSemStep (.nodeDestroy id) c c'
  | tryAcquire {c c' : CSemState} {ok : Bool}
      (h : cSemTryAcquire c = { state := c', ok := ok }) :
      CSemStep .tryAcquire c c'
  | tryAcquireLocked {c c' : CSemState} {ok : Bool}
      (h : cSemTryAcquireLocked c = { state := c', ok := ok }) :
      CSemStep .tryAcquireLocked c c'
  | release {c c' : CSemState} {wakes : List CWaitDesc}
      (h : cSemRelease c = { state := c', wakes := wakes }) :
      CSemStep .release c c'
  | park {c c' : CSemState} {id : NodeId} {outcome : CSemParkOutcome}
      (h : cSemPark c id = { state := c', outcome := outcome }) :
      CSemStep (.park id) c c'
  | attach {c c' : CSemState} {id : NodeId} {desc : CWaitDesc} {stored : Bool}
      (h : cSemAttach c id desc = { state := c', stored := stored }) :
      CSemStep (.attach id desc) c c'
  | cancel {c c' : CSemState} {id : NodeId} {ret : Option CWaitDesc}
      (h : cSemCancel c id = { state := c', returned := ret }) :
      CSemStep (.cancel id) c c'
  | destroy {c c' : CSemState}
      (h : c' = cSemDestroy c) :
      CSemStep .destroy c c'

inductive CSemReachable : CSemState → Prop where
  | init (permits : Nat) : CSemReachable (cSemNew permits)
  | step {op : CSemOp} {c c' : CSemState} :
      CSemReachable c → CSemStep op c c' → CSemReachable c'

/-- One-permit native mutex slice: initial permit count one and live. The native core has no
owner check or matched-right identity; net-count bounds and unmatched-release witnesses are the
only mutex claims, and no projection to abstract `MutexState` is made. -/
def cSemMutexSlice (c : CSemState) : Prop :=
  c.ghost.initialPermits = 1 ∧ c.destroyed = false

instance cSemDecidableMutexSlice (c : CSemState) : Decidable (cSemMutexSlice c) :=
  inferInstanceAs (Decidable (c.ghost.initialPermits = 1 ∧ c.destroyed = false))

/-- Outstanding acquisitions under matched acquire/release discipline: `acquired - released`. -/
def cSemOutstanding (c : CSemState) : Nat :=
  c.ghost.acquired - c.ghost.released

def cSemDesc (w : Nat) : CWaitDesc := { waiter := WaiterId.mk w }

def cSemGoodEmpty : CSemState := cSemNew 0

def cSemGoodAcquired : CSemState :=
  cSemRun (cSemNew 1) [.tryAcquire]

def cSemGoodParked : CSemState :=
  cSemRun (cSemNew 0)
    [.nodeNew (NodeId.mk 0), .attach (NodeId.mk 0) (cSemDesc 0),
     .park (NodeId.mk 0)]

def cSemGoodServedPark : CSemState :=
  cSemRun (cSemNew 1)
    [.nodeNew (NodeId.mk 0), .attach (NodeId.mk 0) (cSemDesc 0),
     .park (NodeId.mk 0)]

def cSemGoodReleasedWake : CSemState :=
  cSemRun (cSemNew 0)
    [.nodeNew (NodeId.mk 0), .attach (NodeId.mk 0) (cSemDesc 0),
     .park (NodeId.mk 0), .release]

def cSemGoodDestroyed : CSemState :=
  cSemRun (cSemNew 0)
    [.nodeNew (NodeId.mk 0), .attach (NodeId.mk 0) (cSemDesc 0),
     .park (NodeId.mk 0), .destroy]

/-- Full-width permit state built by a live carry transition from `2^64 - 1` to `2^64`. -/
def cSemGoodFullWidth : CSemState :=
  cSemRun (cSemNew (2 ^ 64 - 1)) [.release]

def cSemGoodMutexIdle : CSemState := cSemNew 1

def cSemGoodMutexHeld : CSemState :=
  cSemRun (cSemNew 1) [.tryAcquire]

def cSemGoodMutexMatched : CSemState :=
  cSemRun (cSemNew 1) [.tryAcquire, .release]

def cSemGoodMutexUnmatchedRelease : CSemState :=
  cSemRun (cSemNew 1) [.release]

def cSemGoodMutexUnmatchedTwoAcquires : CSemState :=
  cSemRun (cSemNew 1) [.release, .tryAcquire, .tryAcquire]

def cSemMutTruncatePermits (c : CSemState) : CSemState :=
  { c with permits := c.permits % 2 ^ 64 }

def cSemMutAccounting (c : CSemState) : CSemState :=
  { c with ghost := { c.ghost with acquired := c.ghost.acquired + 1 } }

def cSemMutDestroyedPermits (c : CSemState) : CSemState :=
  { c with permits := 1 }

def cSemMutDestroyedWaiters (c : CSemState) : CSemState :=
  { c with destroyed := true }

def cSemMutDropWaiters (c : CSemState) : CSemState :=
  { c with waiters := c.waiters.empty }

def cSemMutReleaseKeepsWaiters (c : CSemState) : CSemState :=
  { c with permits := c.permits + 1,
           ghost := { c.ghost with released := c.ghost.released + 1 } }

def cSemMutDoubleShellRelease (c : CSemState) : CSemState :=
  { c with nodes := c.nodes.map (fun n =>
      if n.id = NodeId.mk 0 then { n with shellRefs := n.shellRefs - 2 } else n) }

def cSemMutWaiterOnDone (c : CSemState) : CSemState :=
  { c with nodes := c.nodes.map (fun n =>
      if n.id = NodeId.mk 0 then { n with waiter := some (cSemDesc 0) } else n) }

def cSemMutBothDescriptors (c : CSemState) : CSemState :=
  { c with nodes := c.nodes.map (fun n =>
      if n.id = NodeId.mk 0 then { n with detachedWaiter := some (cSemDesc 0) } else n) }

private theorem cSemNode?_mem {c : CSemState} {id : NodeId} {n : CNode}
    (h : cSemNode? c id = some n) : n ∈ c.nodes :=
  (cFind?_some_mem_id h).1

private theorem cSemNode?_id {c : CSemState} {id : NodeId} {n : CNode}
    (h : cSemNode? c id = some n) : n.id = id :=
  (cFind?_some_mem_id h).2

private theorem cSemNode?_unique {c : CSemState} {id : NodeId} {n m : CNode}
    (hn : cSemNode? c id = some n) (hm : cSemNode? c id = some m) : n = m := by
  rw [hn] at hm
  injection hm

private theorem cSemFind?_map_update_ne {l : List CNode} {id x : NodeId}
    {f : CNode → CNode} (hid : ∀ m, (f m).id = m.id) (hx : x ≠ id) :
    (l.map (fun m => if m.id = id then f m else m)).find? (fun m => m.id = x) =
      l.find? (fun m => m.id = x) := by
  induction l with
  | nil => rfl
  | cons a t ih =>
      by_cases ha : a.id = id
      · have hif : (if a.id = id then f a else a) = f a := if_pos ha
        have hfa : ¬ (f a).id = x := by
          rw [hid a, ha]
          intro h
          exact hx h.symm
        have hax : ¬ a.id = x := by
          intro h
          exact hx (h.symm.trans ha)
        rw [List.map_cons, hif]
        simp [List.find?_cons, hfa, hax, ih]
      · have hif : (if a.id = id then f a else a) = a := if_neg ha
        rw [List.map_cons, hif]
        by_cases hax : a.id = x
        · simp [List.find?_cons, hax]
        · simp [List.find?_cons, hax, ih]

private theorem cSemNodeUpdate_get_same {c : CSemState} {id : NodeId}
    {f : CNode → CNode} (hid : ∀ m, m.id = id → (f m).id = id) {n : CNode}
    (h : cSemNode? c id = some n) :
    cSemNode? (cSemNodeUpdate c id f) id = some (f n) := by
  unfold cSemNode? cSemNodeUpdate
  exact cNodeFind_map_update_same c.nodes hid h

private theorem cSemNodeUpdate_get_ne {c : CSemState} {id x : NodeId}
    {f : CNode → CNode} (hid : ∀ m, (f m).id = m.id) (hx : x ≠ id) :
    cSemNode? (cSemNodeUpdate c id f) x = cSemNode? c x := by
  unfold cSemNode? cSemNodeUpdate
  exact cSemFind?_map_update_ne hid hx

private theorem cSemNodeUpdate_ids {c : CSemState} {id : NodeId}
    {f : CNode → CNode} (hid : ∀ m, (f m).id = m.id) :
    (cSemNodeUpdate c id f).nodes.map CNode.id = c.nodes.map CNode.id := by
  unfold cSemNodeUpdate
  dsimp only
  rw [List.map_map]
  apply cMap_congr_mem
  intro m hm
  by_cases hmi : m.id = id
  · simp [hmi, hid m]
  · simp [hmi]

private theorem cSemNodeUpdate_mem (c : CSemState) (id : NodeId)
    (f : CNode → CNode) {n : CNode} (hn : n ∈ c.nodes) :
    (if n.id = id then f n else n) ∈ (cSemNodeUpdate c id f).nodes := by
  unfold cSemNodeUpdate
  exact List.mem_map.mpr ⟨n, hn, rfl⟩

private theorem cSemNodeUpdate_mem_iff {c : CSemState} {id : NodeId}
    {f : CNode → CNode} {n' : CNode} :
    n' ∈ (cSemNodeUpdate c id f).nodes ↔
      ∃ n ∈ c.nodes, n' = (if n.id = id then f n else n) := by
  unfold cSemNodeUpdate
  constructor
  · intro h
    rcases List.mem_map.mp h with ⟨n, hn, hnn⟩
    exact ⟨n, hn, hnn.symm⟩
  · rintro ⟨n, hn, rfl⟩
    exact List.mem_map.mpr ⟨n, hn, rfl⟩

private theorem cWaitPush_head_eq {l : CWaiterList} {id : NodeId}
    (hhead : l.head = l.nodes.head?) :
    (l.push id).head = (l.nodes ++ [id]).head? := by
  cases hn : l.nodes with
  | nil =>
      have hh : l.head = none := by simpa [hn] using hhead
      simp [CWaiterList.push, hh]
  | cons a t =>
      have hh : l.head = some a := by simpa [hn] using hhead
      simp [CWaiterList.push, hh]

private theorem cWaitPush_tail_eq (l : CWaiterList) (id : NodeId) :
    (l.push id).tail = (l.nodes ++ [id]).reverse.head? := by
  unfold CWaiterList.push
  rw [List.reverse_append]
  simp

private theorem cWaitPush_len_eq {l : CWaiterList} {id : NodeId}
    (hlen : l.len = l.nodes.length) :
    (l.push id).len = (l.push id).nodes.length := by
  simp [CWaiterList.push, hlen]

private theorem cWaitPush_nodup {l : CWaiterList} {id : NodeId}
    (hnd : l.nodes.Nodup) (hn : id ∉ l.nodes) :
    (l.push id).nodes.Nodup := by
  simp only [CWaiterList.push]
  rw [List.nodup_append]
  refine ⟨hnd, by simp, ?_⟩
  intro x hx y hy
  simp at hy
  subst hy
  exact fun hxy => hn (hxy ▸ hx)

private theorem cSemNew_inv (permits : Nat) : CSemInv (cSemNew permits) := by
  refine {
    permit_conservation := ?_
    waiters_kind := rfl
    waiters_len := rfl
    waiters_head := rfl
    waiters_tail := rfl
    waiters_nodup := List.nodup_nil
    node_nodup := by simp [cSemNew]
    waiters_member := by intro id h; simp [cSemNew] at h
    list_nodes_sound := by intro n h; simp [cSemNew] at h
    parked_linked := by intro n h; simp [cSemNew] at h
    linked_parked := by intro n h; simp [cSemNew] at h
    waiters_permits_zero := by intro h; simp [cSemNew] at h
    shell_refs_eq := by intro n h; simp [cSemNew] at h
    descriptor_exclusive := by intro n h; simp [cSemNew] at h
    detached_cleared := by intro n h; simp [cSemNew] at h
    waiter_not_terminal := by intro n h; simp [cSemNew] at h
    destroyed_permits_zero := by intro h; simp [cSemNew] at h
    destroyed_waiters_empty := by intro h; simp [cSemNew] at h
    destroyed_no_parked := by intro h; simp [cSemNew] at h
  }
  intro hd
  simp [cSemNew]

private theorem cSemInv_update_blocked (c : CSemState) (hinv : CSemInv c) :
    CSemInv { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } := by
  refine {
    permit_conservation := ?_
    waiters_kind := hinv.waiters_kind
    waiters_len := hinv.waiters_len
    waiters_head := hinv.waiters_head
    waiters_tail := hinv.waiters_tail
    waiters_nodup := hinv.waiters_nodup
    node_nodup := hinv.node_nodup
    waiters_member := hinv.waiters_member
    list_nodes_sound := hinv.list_nodes_sound
    parked_linked := hinv.parked_linked
    linked_parked := hinv.linked_parked
    waiters_permits_zero := hinv.waiters_permits_zero
    shell_refs_eq := hinv.shell_refs_eq
    descriptor_exclusive := hinv.descriptor_exclusive
    detached_cleared := hinv.detached_cleared
    waiter_not_terminal := hinv.waiter_not_terminal
    destroyed_permits_zero := hinv.destroyed_permits_zero
    destroyed_waiters_empty := hinv.destroyed_waiters_empty
    destroyed_no_parked := hinv.destroyed_no_parked
  }
  intro hd
  simpa using hinv.permit_conservation hd

private theorem cSemInv_after_acquire {c : CSemState} (hinv : CSemInv c)
    (hd : c.destroyed = false) (hp : 0 < c.permits) :
    CSemInv ({ c with permits := c.permits - 1,
                      ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } : CSemState) := by
  refine {
    permit_conservation := ?_
    waiters_kind := hinv.waiters_kind
    waiters_len := hinv.waiters_len
    waiters_head := hinv.waiters_head
    waiters_tail := hinv.waiters_tail
    waiters_nodup := hinv.waiters_nodup
    node_nodup := hinv.node_nodup
    waiters_member := hinv.waiters_member
    list_nodes_sound := hinv.list_nodes_sound
    parked_linked := hinv.parked_linked
    linked_parked := hinv.linked_parked
    waiters_permits_zero := by
      intro hne
      have h0 := hinv.waiters_permits_zero hne
      omega
    shell_refs_eq := hinv.shell_refs_eq
    descriptor_exclusive := hinv.descriptor_exclusive
    detached_cleared := hinv.detached_cleared
    waiter_not_terminal := hinv.waiter_not_terminal
    destroyed_permits_zero := by
      intro hdT
      have h0 := hinv.destroyed_permits_zero hdT
      omega
    destroyed_waiters_empty := hinv.destroyed_waiters_empty
    destroyed_no_parked := hinv.destroyed_no_parked
  }
  intro _
  have hcons := hinv.permit_conservation hd
  dsimp only
  omega

private theorem cSemTryAcquire_inv {c c' : CSemState} {ok : Bool}
    (hinv : CSemInv c) (h : cSemTryAcquire c = { state := c', ok := ok }) :
    CSemInv c' := by
  unfold cSemTryAcquire at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs _
    rw [← hs]
    exact hinv
  · rw [if_neg hd] at h
    by_cases hp : c.permits = 0
    · rw [if_pos hp] at h
      injection h with hs _
      have hc' : c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } :=
        hs.symm
      rw [hc']
      exact cSemInv_update_blocked c hinv
    · rw [if_neg hp] at h
      have hpos : 0 < c.permits := Nat.pos_of_ne_zero hp
      injection h with hs _
      have hc' : c' = { c with permits := c.permits - 1,
                                ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } :=
        hs.symm
      rw [hc']
      have hdF : c.destroyed = false := by cases h : c.destroyed <;> simp_all
      exact cSemInv_after_acquire hinv hdF hpos

private theorem cSemTryAcquireLocked_inv {c c' : CSemState} {ok : Bool}
    (hinv : CSemInv c) (h : cSemTryAcquireLocked c = { state := c', ok := ok }) :
    CSemInv c' := by
  unfold cSemTryAcquireLocked at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs _
    rw [← hs]
    exact hinv
  · rw [if_neg hd] at h
    by_cases hp : c.permits = 0
    · rw [if_pos hp] at h
      injection h with hs _
      have hc' : c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } :=
        hs.symm
      rw [hc']
      exact cSemInv_update_blocked c hinv
    · rw [if_neg hp] at h
      have hpos : 0 < c.permits := Nat.pos_of_ne_zero hp
      injection h with hs _
      have hc' : c' = { c with permits := c.permits - 1,
                                ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } :=
        hs.symm
      rw [hc']
      have hdF : c.destroyed = false := by cases h : c.destroyed <;> simp_all
      exact cSemInv_after_acquire hinv hdF hpos

private theorem cSemNotLinked_of_not_parked {c : CSemState} {n : CNode}
    (hinv : CSemInv c) (hnmem : n ∈ c.nodes) (hnot : n.state ≠ .parked) :
    n.linked = false := by
  cases hl : n.linked with
  | false => rfl
  | true =>
      have hp := hinv.linked_parked n hnmem hl
      exact absurd hp hnot

private theorem cSemNotWaiters_of_preparing {c : CSemState} {id : NodeId} {n : CNode}
    (hinv : CSemInv c) (hget : cSemNode? c id = some n)
    (hprep : n.state = .preparing) :
    id ∉ c.waiters.nodes := by
  intro hm
  have hmem := cSemNode?_mem hget
  have hnid := cSemNode?_id hget
  have hls := hinv.list_nodes_sound n hmem (by rw [hnid]; exact hm)
  rw [hprep] at hls
  cases hls.1

private theorem cSemParked_props {c : CSemState} {n : CNode}
    (hinv : CSemInv c) (hnmem : n ∈ c.nodes) (hparked : n.state = .parked) :
    n.linked = true ∧ n.ownerLockHeld = true ∧ n.shellRefs = 2 ∧
      n.id ∈ c.waiters.nodes := by
  have hpk := hinv.parked_linked n hnmem hparked
  have hls := hinv.list_nodes_sound n hnmem hpk.2
  have hsh := hinv.shell_refs_eq n hnmem
  have hshell : n.shellRefs = 2 := by
    rw [hsh, hpk.1]
    rfl
  exact ⟨hpk.1, hls.2.2, hshell, hpk.2⟩

private theorem cSemNodeNew_inv {c c' : CSemState} {id : NodeId}
    (hinv : CSemInv c) (h : cSemNodeNew c id = some c') : CSemInv c' := by
  unfold cSemNodeNew at h
  cases hget : cSemNode? c id with
  | some n => simp [hget] at h
  | none =>
      simp [hget] at h
      have hc' : c' = { c with nodes := c.nodes ++ [{ id := id }] } := h.symm
      rw [hc']
      let newN : CNode := { id := id }
      have hidNotNodes : id ∉ c.nodes.map CNode.id := by
        intro hmem
        rcases List.mem_map.mp hmem with ⟨n, hn, hmid⟩
        have hfind : cSemNode? c id = some n := by
          unfold cSemNode?
          have hf := cFind?_of_mem hinv.node_nodup hn
          rw [hmid] at hf
          exact hf
        rw [hget] at hfind
        cases hfind
      have hidNotWaiters : id ∉ c.waiters.nodes := by
        intro hm
        rcases hinv.waiters_member id hm with ⟨n, hn, hmid⟩
        exact hidNotNodes (List.mem_map.mpr ⟨n, hn, hmid⟩)
      refine {
        permit_conservation := fun hd => by simpa using hinv.permit_conservation hd
        waiters_kind := hinv.waiters_kind
        waiters_len := hinv.waiters_len
        waiters_head := hinv.waiters_head
        waiters_tail := hinv.waiters_tail
        waiters_nodup := hinv.waiters_nodup
        node_nodup := by
          have hnd : (c.nodes.map CNode.id ++ [id]).Nodup := by
            rw [List.nodup_append]
            refine ⟨hinv.node_nodup, by simp, ?_⟩
            intro x hx y hy
            simp at hy
            subst hy
            exact fun hxy => hidNotNodes (hxy ▸ hx)
          simpa [newN] using hnd
        waiters_member := by
          intro idL hL
          rcases hinv.waiters_member idL hL with ⟨m, hm, hmid⟩
          exact ⟨m, List.mem_append.mpr (Or.inl hm), hmid⟩
        list_nodes_sound := by
          intro m hm hlist
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.list_nodes_sound m hm hlist
          · exact absurd hlist hidNotWaiters
        parked_linked := by
          intro m hm hparked
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.parked_linked m hm hparked
          · simp [newN] at hparked
        linked_parked := by
          intro m hm hlinked
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.linked_parked m hm hlinked
          · simp [newN] at hlinked
        waiters_permits_zero := hinv.waiters_permits_zero
        shell_refs_eq := by
          intro m hm
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.shell_refs_eq m hm
          · simp [newN]
        descriptor_exclusive := by
          intro m hm hboth
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.descriptor_exclusive m hm hboth
          · simp [newN] at hboth
        detached_cleared := by
          intro m hm
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.detached_cleared m hm
          · simp [newN]
        waiter_not_terminal := by
          intro m hm hw
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.waiter_not_terminal m hm hw
          · simp [newN] at hw
        destroyed_permits_zero := fun hd => by simpa using hinv.destroyed_permits_zero hd
        destroyed_waiters_empty := fun hd => by simpa using hinv.destroyed_waiters_empty hd
        destroyed_no_parked := by
          intro hd m hm
          rw [List.mem_append, List.mem_singleton] at hm
          rcases hm with hm | rfl
          · exact hinv.destroyed_no_parked hd m hm
          · simp [newN]
      }

private theorem cSemNodeUpdate_drops_inv {c : CSemState} {id : NodeId}
    (hinv : CSemInv c) :
    CSemInv (cSemNodeUpdate c id (fun m => { m with descriptorDrops := m.descriptorDrops + 1 })) := by
  let f : CNode → CNode := fun m => { m with descriptorDrops := m.descriptorDrops + 1 }
  change CSemInv (cSemNodeUpdate c id f)
  have hfid : ∀ m, (f m).id = m.id := fun m => rfl
  refine {
    permit_conservation := fun hd => by simpa [cSemNodeUpdate] using hinv.permit_conservation hd
    waiters_kind := hinv.waiters_kind
    waiters_len := hinv.waiters_len
    waiters_head := hinv.waiters_head
    waiters_tail := hinv.waiters_tail
    waiters_nodup := hinv.waiters_nodup
    node_nodup := by
      rw [cSemNodeUpdate_ids (f := f) hfid]
      exact hinv.node_nodup
    waiters_member := by
      intro idL hL
      rcases hinv.waiters_member idL hL with ⟨m, hm, hmid⟩
      refine ⟨(if m.id = id then f m else m), cSemNodeUpdate_mem c id f hm, ?_⟩
      have hidif : (if m.id = id then f m else m).id = m.id := by
        by_cases hmi : m.id = id <;> simp [f, hmi]
      rw [hidif]
      exact hmid
    list_nodes_sound := by
      intro m' hm' hlist'
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlist' ⊢
        have hlistm : m.id ∈ c.waiters.nodes := by
          simpa [cSemNodeUpdate, f] using hlist'
        simpa [f] using hinv.list_nodes_sound m hm hlistm
      · rw [if_neg hmi] at hlist' ⊢
        exact hinv.list_nodes_sound m hm (by simpa [cSemNodeUpdate, f] using hlist')
    parked_linked := by
      intro m' hm' hparked
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hparked ⊢
        have hpk := hinv.parked_linked m hm (by simpa [cSemNodeUpdate, f] using hparked)
        simpa [cSemNodeUpdate, f] using hpk
      · rw [if_neg hmi] at hparked ⊢
        exact hinv.parked_linked m hm (by simpa [cSemNodeUpdate, f] using hparked)
    linked_parked := by
      intro m' hm' hlinked
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlinked ⊢
        have hlp := hinv.linked_parked m hm (by simpa [f] using hlinked)
        simpa [f] using hlp
      · rw [if_neg hmi] at hlinked ⊢
        exact hinv.linked_parked m hm (by simpa [f] using hlinked)
    waiters_permits_zero := hinv.waiters_permits_zero
    shell_refs_eq := by
      intro m' hm'
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi]
        simpa [cSemNodeUpdate, f] using hinv.shell_refs_eq m hm
      · rw [if_neg hmi]
        exact hinv.shell_refs_eq m hm
    descriptor_exclusive := by
      intro m' hm' hboth
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hboth
        exact hinv.descriptor_exclusive m hm (by simpa [cSemNodeUpdate, f] using hboth)
      · rw [if_neg hmi] at hboth
        exact hinv.descriptor_exclusive m hm hboth
    detached_cleared := by
      intro m' hm'
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi]
        simpa [cSemNodeUpdate, f] using hinv.detached_cleared m hm
      · rw [if_neg hmi]
        exact hinv.detached_cleared m hm
    waiter_not_terminal := by
      intro m' hm' hw
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hw ⊢
        simpa [f] using hinv.waiter_not_terminal m hm (by simpa [cSemNodeUpdate, f] using hw)
      · rw [if_neg hmi] at hw ⊢
        exact hinv.waiter_not_terminal m hm (by simpa [cSemNodeUpdate] using hw)
    destroyed_permits_zero := fun hd => by
      simpa [cSemNodeUpdate] using hinv.destroyed_permits_zero hd
    destroyed_waiters_empty := fun hd => by
      simpa [cSemNodeUpdate] using hinv.destroyed_waiters_empty hd
    destroyed_no_parked := by
      intro hd m' hm'
      rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi]
        simpa [f] using hinv.destroyed_no_parked hd m hm
      · rw [if_neg hmi]
        exact hinv.destroyed_no_parked hd m hm
  }

private theorem cSemAttach_inv {c c' : CSemState} {id : NodeId} {desc : CWaitDesc}
    {stored : Bool} (hinv : CSemInv c)
    (h : cSemAttach c id desc = { state := c', stored := stored }) :
    CSemInv c' := by
  unfold cSemAttach at h
  cases hget : cSemNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      rw [← hc]
      exact hinv
  | some n =>
      simp only [hget] at h
      have hnmem := cSemNode?_mem hget
      have hnid := cSemNode?_id hget
      by_cases hcond : c.destroyed = false ∧ n.state = .preparing ∧ n.waiter = none
      · rw [if_pos hcond] at h
        injection h with hs _
        have hc' : c' = cSemNodeUpdate c id (fun m => { m with waiter := some desc }) :=
          hs.symm
        rw [hc']
        let f : CNode → CNode := fun m => { m with waiter := some desc }
        change CSemInv (cSemNodeUpdate c id f)
        rcases hcond with ⟨hdest, hprep, _⟩
        have hfid : ∀ m, (f m).id = m.id := fun m => rfl
        have idNotWaiters : id ∉ c.waiters.nodes :=
          cSemNotWaiters_of_preparing hinv hget hprep
        refine {
          permit_conservation := fun hd => by
            simpa [cSemNodeUpdate] using hinv.permit_conservation hd
          waiters_kind := hinv.waiters_kind
          waiters_len := hinv.waiters_len
          waiters_head := hinv.waiters_head
          waiters_tail := hinv.waiters_tail
          waiters_nodup := hinv.waiters_nodup
          node_nodup := by
            rw [cSemNodeUpdate_ids (f := f) hfid]
            exact hinv.node_nodup
          waiters_member := by
            intro idL hL
            rcases hinv.waiters_member idL hL with ⟨m, hm, hmid⟩
            refine ⟨(if m.id = id then f m else m), cSemNodeUpdate_mem c id f hm, ?_⟩
            have hidif : (if m.id = id then f m else m).id = m.id := by
              by_cases hmi : m.id = id <;> simp [f, hmi]
            rw [hidif]
            exact hmid
          list_nodes_sound := by
            intro m' hm' hlist'
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi] at hlist' ⊢
              have hlistm : m.id ∈ c.waiters.nodes := by
                simpa [cSemNodeUpdate, f] using hlist'
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
              have hlistN : n.id ∈ c.waiters.nodes := by rwa [hmn] at hlistm
              exact absurd hlistN (by simpa [hnid] using idNotWaiters)
            · rw [if_neg hmi] at hlist' ⊢
              exact hinv.list_nodes_sound m hm (by simpa [cSemNodeUpdate, f] using hlist')
          parked_linked := by
            intro m' hm' hparked
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi] at hparked ⊢
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
              have hparkM : m.state = .parked := by simpa [cSemNodeUpdate, f] using hparked
              have hparkN : n.state = .parked := by rwa [hmn] at hparkM
              rw [hprep] at hparkN
              cases hparkN
            · rw [if_neg hmi] at hparked ⊢
              exact hinv.parked_linked m hm (by simpa [cSemNodeUpdate, f] using hparked)
          linked_parked := by
            intro m' hm' hlinked
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi] at hlinked ⊢
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
              have hlinkM : m.linked = true := by simpa [f] using hlinked
              have hlinkN : n.linked = true := by rwa [hmn] at hlinkM
              have hnotpark : n.state ≠ .parked := by rw [hprep]; decide
              exact absurd (hinv.linked_parked n hnmem hlinkN) hnotpark
            · rw [if_neg hmi] at hlinked ⊢
              exact hinv.linked_parked m hm (by simpa [f] using hlinked)
          waiters_permits_zero := hinv.waiters_permits_zero
          shell_refs_eq := by
            intro m' hm'
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi]
              simpa [f] using hinv.shell_refs_eq m hm
            · rw [if_neg hmi]
              exact hinv.shell_refs_eq m hm
          descriptor_exclusive := by
            intro m' hm' hboth
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi] at hboth
              have hdet := hinv.detached_cleared m hm
              have hdetSome : (f m).detachedWaiter.isSome = true := hboth.2
              have : (f m).detachedWaiter = none := by simpa [f] using hdet
              rw [this] at hdetSome
              cases hdetSome
            · rw [if_neg hmi] at hboth
              exact hinv.descriptor_exclusive m hm hboth
          detached_cleared := by
            intro m' hm'
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi]
              simpa [f] using hinv.detached_cleared m hm
            · rw [if_neg hmi]
              exact hinv.detached_cleared m hm
          waiter_not_terminal := by
            intro m' hm' hw
            rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
            by_cases hmi : m.id = id
            · rw [if_pos hmi] at hw ⊢
              have hmn : m = n :=
                cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
              have hmprep : m.state = .preparing := by rw [hmn]; exact hprep
              have hprep' : (f m).state = .preparing := by simpa [f] using hmprep
              rw [hprep']
              decide
            · rw [if_neg hmi] at hw ⊢
              exact hinv.waiter_not_terminal m hm (by simpa [cSemNodeUpdate, f] using hw)
          destroyed_permits_zero := by
            intro hd
            have : c.destroyed = true := by simpa [cSemNodeUpdate] using hd
            rw [hdest] at this
            cases this
          destroyed_waiters_empty := by
            intro hd
            have : c.destroyed = true := by simpa [cSemNodeUpdate] using hd
            rw [hdest] at this
            cases this
          destroyed_no_parked := by
            intro hd
            have : c.destroyed = true := by simpa [cSemNodeUpdate] using hd
            rw [hdest] at this
            cases this
        }
      · rw [if_neg hcond] at h
        injection h with hs _
        have hc' : c' = cSemNodeUpdate c id
            (fun m => { m with descriptorDrops := m.descriptorDrops + 1 }) := hs.symm
        rw [hc']
        exact cSemNodeUpdate_drops_inv hinv

private theorem cSemPark_inv {c c' : CSemState} {id : NodeId}
    {outcome : CSemParkOutcome} (hinv : CSemInv c)
    (h : cSemPark c id = { state := c', outcome := outcome }) :
    CSemInv c' := by
  unfold cSemPark at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs _
    rw [← hs]
    exact hinv
  · rw [if_neg hd] at h
    have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
    cases hget : cSemNode? c id with
    | none =>
        simp [hget] at h
        rcases h with ⟨hc, _⟩
        rw [← hc]
        exact hinv
    | some n =>
        simp only [hget] at h
        by_cases hnprep : n.state ≠ .preparing
        · rw [if_pos hnprep] at h
          injection h with hs _
          rw [← hs]
          exact hinv
        · rw [if_neg hnprep] at h
          have hprep : n.state = .preparing := by
            cases hstate : n.state <;> simp_all
          by_cases hp0 : c.permits = 0
          · rw [if_pos hp0] at h
            injection h with hs _
            have hc' : c' =
                { c with nodes := c.nodes.map (fun m =>
                    if m.id = id then
                      { m with state := .parked, linked := true,
                               ownerLockHeld := true, shellRefs := m.shellRefs + 1 }
                    else m),
                           waiters := c.waiters.push id } := hs.symm
            rw [hc']
            let f : CNode → CNode := fun m =>
              { m with state := .parked, linked := true,
                       ownerLockHeld := true, shellRefs := m.shellRefs + 1 }
            let st : CSemState :=
              { cSemNodeUpdate c id f with waiters := c.waiters.push id }
            change CSemInv st
            have hnmem := cSemNode?_mem hget
            have hnid := cSemNode?_id hget
            have hfid : ∀ m, (f m).id = m.id := fun m => rfl
            have idNotWaiters : id ∉ c.waiters.nodes :=
              cSemNotWaiters_of_preparing hinv hget hprep
            refine {
              permit_conservation := by
                intro _
                have hcons := hinv.permit_conservation hdf
                simpa [st, cSemNodeUpdate] using hcons
              waiters_kind := by simpa [st, cSemNodeUpdate, CWaiterList.push] using hinv.waiters_kind
              waiters_len := by
                simpa [st, cSemNodeUpdate] using
                  cWaitPush_len_eq (l := c.waiters) (id := id) hinv.waiters_len
              waiters_head := by
                simpa [st, cSemNodeUpdate, CWaiterList.push] using
                  cWaitPush_head_eq (l := c.waiters) (id := id) hinv.waiters_head
              waiters_tail := by
                simpa [st, cSemNodeUpdate, CWaiterList.push] using cWaitPush_tail_eq c.waiters id
              waiters_nodup := by
                simpa [st, cSemNodeUpdate] using
                  cWaitPush_nodup (l := c.waiters) (id := id) hinv.waiters_nodup idNotWaiters
              node_nodup := by
                have h := cSemNodeUpdate_ids (c := c) (id := id) (f := f) hfid
                have hst : st.nodes.map CNode.id = c.nodes.map CNode.id := by
                  simpa [st, cSemNodeUpdate] using h
                rw [hst]
                exact hinv.node_nodup
              waiters_member := by
                intro idL hL
                have hLpush : idL ∈ (c.waiters.push id).nodes := by
                  simpa [st, cSemNodeUpdate] using hL
                rcases cWaitPush_mem_iff.mp hLpush with hidEq | hold
                · subst idL
                  have hnmem_st : f n ∈ st.nodes := by
                    have hm := cSemNodeUpdate_mem c id f hnmem
                    simpa [st, cSemNodeUpdate, f, hnid] using hm
                  refine ⟨f n, hnmem_st, ?_⟩
                  simp [f, hnid]
                · rcases hinv.waiters_member idL hold with ⟨m, hm, hmid⟩
                  refine ⟨(if m.id = id then f m else m), ?_, ?_⟩
                  · have hm' := cSemNodeUpdate_mem c id f hm
                    simpa [st, cSemNodeUpdate] using hm'
                  · have hidif : (if m.id = id then f m else m).id = m.id := by
                      by_cases hmi : m.id = id <;> simp [f, hmi]
                    rw [hidif]
                    exact hmid
              list_nodes_sound := by
                intro m' hm' hlist'
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                have hlistPush :
                    (if m.id = id then f m else m).id ∈ (c.waiters.push id).nodes := by
                  simpa [st, cSemNodeUpdate] using hlist'
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hlistPush ⊢
                  exact ⟨rfl, rfl, rfl⟩
                · rw [if_neg hmi] at hlistPush ⊢
                  have hlistOld : m.id ∈ c.waiters.nodes := by
                    rcases cWaitPush_mem_iff.mp hlistPush with hidEq | hold
                    · exact absurd hidEq hmi
                    · exact hold
                  exact hinv.list_nodes_sound m hm hlistOld
              parked_linked := by
                intro m' hm' hparked
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hparked ⊢
                  refine ⟨rfl, ?_⟩
                  have hmSelf : id ∈ (c.waiters.push id).nodes :=
                    cWaitPush_mem_self c.waiters id
                  simpa [st, cSemNodeUpdate, f, hmi] using hmSelf
                · rw [if_neg hmi] at hparked ⊢
                  have hpk := hinv.parked_linked m hm hparked
                  refine ⟨hpk.1, ?_⟩
                  have hmPush : m.id ∈ (c.waiters.push id).nodes :=
                    cWaitPush_mem_of_mem hpk.2
                  simpa [st, cSemNodeUpdate] using hmPush
              linked_parked := by
                intro m' hm' hlinked
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                by_cases hmi : m.id = id
                · simp [f, hmi]
                · rw [if_neg hmi] at hlinked ⊢
                  exact hinv.linked_parked m hm hlinked
              waiters_permits_zero := by
                intro _
                simp [st, cSemNodeUpdate, hp0]
              shell_refs_eq := by
                intro m' hm'
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                by_cases hmi : m.id = id
                · rw [if_pos hmi]
                  have hmn : m = n :=
                    cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
                  have hmnotpark : m.state ≠ .parked := by
                    rw [hmn, hprep]
                    decide
                  have hmlink : m.linked = false :=
                    cSemNotLinked_of_not_parked hinv hm hmnotpark
                  have hs1 : m.shellRefs = 1 := by
                    have hs := hinv.shell_refs_eq m hm
                    rw [hmlink] at hs
                    simpa using hs
                  simp [f, hs1]
                · rw [if_neg hmi]
                  exact hinv.shell_refs_eq m hm
              descriptor_exclusive := by
                intro m' hm' hboth
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                by_cases hmi : m.id = id
                · rw [if_pos hmi] at hboth
                  exact hinv.descriptor_exclusive m hm (by simpa [f] using hboth)
                · rw [if_neg hmi] at hboth
                  exact hinv.descriptor_exclusive m hm hboth
              detached_cleared := by
                intro m' hm'
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                by_cases hmi : m.id = id
                · rw [if_pos hmi]
                  simpa [f] using hinv.detached_cleared m hm
                · rw [if_neg hmi]
                  exact hinv.detached_cleared m hm
              waiter_not_terminal := by
                intro m' hm' hw
                have hm_st : m' ∈ (cSemNodeUpdate c id f).nodes := by
                  simpa [st, cSemNodeUpdate] using hm'
                rcases cSemNodeUpdate_mem_iff.mp hm_st with ⟨m, hm, rfl⟩
                by_cases hmi : m.id = id
                · rw [if_pos hmi]
                  simp [f]
                · rw [if_neg hmi] at hw ⊢
                  exact hinv.waiter_not_terminal m hm hw
              destroyed_permits_zero := by
                intro hdst
                have : c.destroyed = true := by simpa [st, cSemNodeUpdate] using hdst
                rw [hdf] at this
                cases this
              destroyed_waiters_empty := by
                intro hdst
                have : c.destroyed = true := by simpa [st, cSemNodeUpdate] using hdst
                rw [hdf] at this
                cases this
              destroyed_no_parked := by
                intro hdst
                have : c.destroyed = true := by simpa [st, cSemNodeUpdate] using hdst
                rw [hdf] at this
                cases this
            }
          · rw [if_neg hp0] at h
            injection h with hs _
            have hc' : c' =
                { c with permits := c.permits - 1,
                         ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } := hs.symm
            rw [hc']
            have hpos : 0 < c.permits := Nat.pos_of_ne_zero hp0
            exact cSemInv_after_acquire hinv hdf hpos

private theorem cSemRelease_inv {c c' : CSemState} {wakes : List CWaitDesc}
    (hinv : CSemInv c) (h : cSemRelease c = { state := c', wakes := wakes }) :
    CSemInv c' := by
  unfold cSemRelease at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs _
    rw [← hs]
    exact hinv
  · rw [if_neg hd] at h
    have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
    dsimp only at h
    injection h with hs _
    have hc' : c' =
        { c with permits := c.permits + 1,
                 waiters := c.waiters.empty,
                 nodes := c.nodes.map (fun n =>
                   if n.id ∈ c.waiters.nodes then cSemDetachWaiterNode n else n),
                 ghost := { c.ghost with released := c.ghost.released + 1 } } := hs.symm
    rw [hc']
    let ids := c.waiters.nodes
    let f : CNode → CNode := fun n =>
      if n.id ∈ ids then cSemDetachWaiterNode n else n
    let st : CSemState :=
      { c with permits := c.permits + 1, waiters := c.waiters.empty,
               nodes := c.nodes.map f,
               ghost := { c.ghost with released := c.ghost.released + 1 } }
    change CSemInv st
    have hfid : ∀ m, (f m).id = m.id := by
      intro m
      by_cases hm : m.id ∈ ids <;> simp [f, hm, cSemDetachWaiterNode]
    refine {
      permit_conservation := by
        intro _
        have hcons := hinv.permit_conservation hdf
        dsimp only [st]
        omega
      waiters_kind := by simpa [st, CWaiterList.empty] using hinv.waiters_kind
      waiters_len := by simp [st, CWaiterList.empty]
      waiters_head := by simp [st, CWaiterList.empty]
      waiters_tail := by simp [st, CWaiterList.empty]
      waiters_nodup := by simp [st, CWaiterList.empty]
      node_nodup := by
        have hids : st.nodes.map CNode.id = c.nodes.map CNode.id := by
          dsimp only [st]
          rw [List.map_map]
          apply cMap_congr_mem
          intro m hm
          exact hfid m
        rw [hids]
        exact hinv.node_nodup
      waiters_member := by
        intro id hmem
        simp [st, CWaiterList.empty] at hmem
      list_nodes_sound := by
        intro n hn hlist
        simp [st, CWaiterList.empty] at hlist
      parked_linked := by
        intro m' hm' hparked
        have hmem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hmem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hstate : (f m).state = .taken := by
            simp [f, hcond, cSemDetachWaiterNode]
          rw [hstate] at hparked
          cases hparked
        · have hparkM : m.state = .parked := by simpa [f, hcond] using hparked
          have hpk := hinv.parked_linked m hm hparkM
          have hlistM : m.id ∈ c.waiters.nodes := by simpa [ids] using hpk.2
          exact absurd hlistM hcond
      linked_parked := by
        intro m' hm' hlinked
        have hmem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hmem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hlinkFalse : (f m).linked = false := by
            simp [f, hcond, cSemDetachWaiterNode]
          rw [hlinkFalse] at hlinked
          cases hlinked
        · have hlinkM : m.linked = true := by simpa [f, hcond] using hlinked
          have hpark := hinv.linked_parked m hm hlinkM
          simpa [f, hcond] using hpark
      waiters_permits_zero := by
        intro hne
        simp [st, CWaiterList.empty] at hne
      shell_refs_eq := by
        intro m' hm'
        have hmem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hmem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hlistM : m.id ∈ c.waiters.nodes := by simpa [ids] using hcond
          have hls := hinv.list_nodes_sound m hm hlistM
          have hlinkM : m.linked = true := hls.2.1
          have hs := hinv.shell_refs_eq m hm
          rw [hlinkM] at hs
          have hs2 : m.shellRefs = 2 := by simpa using hs
          simp [f, hcond, cSemDetachWaiterNode, hs2]
        · simpa [f, hcond] using hinv.shell_refs_eq m hm
      descriptor_exclusive := by
        intro m' hm' hboth
        have hmem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hmem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hboth' : (cSemDetachWaiterNode m).waiter.isSome ∧
              (cSemDetachWaiterNode m).detachedWaiter.isSome := by
            simpa [f, hcond] using hboth
          simp [cSemDetachWaiterNode] at hboth'
        · exact hinv.descriptor_exclusive m hm (by simpa [f, hcond] using hboth)
      detached_cleared := by
        intro m' hm'
        have hmem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hmem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · simp [f, hcond, cSemDetachWaiterNode]
        · simpa [f, hcond] using hinv.detached_cleared m hm
      waiter_not_terminal := by
        intro m' hm' hw
        have hmem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hmem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hwaiterNone : (f m).waiter = none := by
            simp [f, hcond, cSemDetachWaiterNode]
          rw [hwaiterNone] at hw
          cases hw
        · have hwM : m.waiter.isSome = true := by simpa [f, hcond] using hw
          have hne := hinv.waiter_not_terminal m hm hwM
          simpa [f, hcond] using hne
      destroyed_permits_zero := by
        intro hdst
        have : c.destroyed = true := by simpa [st] using hdst
        rw [hdf] at this
        cases this
      destroyed_waiters_empty := by
        intro hdst
        have : c.destroyed = true := by simpa [st] using hdst
        rw [hdf] at this
        cases this
      destroyed_no_parked := by
        intro hdst
        have : c.destroyed = true := by simpa [st] using hdst
        rw [hdf] at this
        cases this
    }

private theorem cSemLimbSum_limbsGo : ∀ (fuel m : Nat), m ≤ fuel →
    cSemLimbSum (cSemPermitLimbsGo fuel m) = m := by
  intro fuel
  induction fuel with
  | zero =>
      intro m hm
      have hm0 : m = 0 := Nat.le_zero.mp hm
      subst m
      rfl
  | succ f ih =>
      intro m hm
      unfold cSemPermitLimbsGo
      by_cases h0 : m = 0
      · subst m
        simp [cSemLimbSum]
      · rw [if_neg h0]
        have hdiv_lt : m / 2 ^ 32 < m :=
          Nat.div_lt_self (Nat.pos_of_ne_zero h0) (by decide)
        have hdiv_le : m / 2 ^ 32 ≤ f := by omega
        have hrec := ih (m / 2 ^ 32) hdiv_le
        dsimp only [cSemLimbSum]
        rw [hrec, Nat.add_comm]
        exact Nat.div_add_mod m (2 ^ 32)

private theorem cSemPermitRepr_roundtrip_aux (n : Nat) :
    cSemPermitToNat (cSemPermitRepr n) = n := by
  unfold cSemPermitToNat cSemPermitRepr cSemPermitLimbs cSemPermitLow
  dsimp only
  have hlimb := cSemLimbSum_limbsGo (n / 2 ^ 64) (n / 2 ^ 64) (Nat.le_refl _)
  rw [hlimb, Nat.add_comm]
  exact Nat.div_add_mod n (2 ^ 64)

private theorem cSemCancel_inv {c c' : CSemState} {id : NodeId}
    {ret : Option CWaitDesc} (hinv : CSemInv c)
    (h : cSemCancel c id = { state := c', returned := ret }) :
    CSemInv c' := by
  unfold cSemCancel at h
  cases hget : cSemNode? c id with
  | none =>
      simp [hget] at h
      rcases h with ⟨hc, _⟩
      rw [← hc]
      exact hinv
  | some n =>
      simp only [hget] at h
      have hnmem := cSemNode?_mem hget
      have hnid := cSemNode?_id hget
      cases hstate : n.state with
      | preparing =>
          simp only [hstate] at h
          injection h with hs _
          have hc' : c' = cSemNodeUpdate c id (fun m => { m with state := .cancelled }) :=
            hs.symm
          rw [hc']
          let f : CNode → CNode := fun m => { m with state := .cancelled }
          change CSemInv (cSemNodeUpdate c id f)
          have hfid : ∀ m, (f m).id = m.id := fun m => rfl
          have idNotWaiters : id ∉ c.waiters.nodes :=
            cSemNotWaiters_of_preparing hinv hget hstate
          refine {
            permit_conservation := fun hd => by
              simpa [cSemNodeUpdate] using hinv.permit_conservation hd
            waiters_kind := hinv.waiters_kind
            waiters_len := hinv.waiters_len
            waiters_head := hinv.waiters_head
            waiters_tail := hinv.waiters_tail
            waiters_nodup := hinv.waiters_nodup
            node_nodup := by
              rw [cSemNodeUpdate_ids (f := f) hfid]
              exact hinv.node_nodup
            waiters_member := by
              intro idL hL
              rcases hinv.waiters_member idL hL with ⟨m, hm, hmid⟩
              refine ⟨(if m.id = id then f m else m), cSemNodeUpdate_mem c id f hm, ?_⟩
              have hidif : (if m.id = id then f m else m).id = m.id := by
                by_cases hmi : m.id = id <;> simp [f, hmi]
              rw [hidif]
              exact hmid
            list_nodes_sound := by
              intro m' hm' hlist'
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi] at hlist' ⊢
                have hlistId : id ∈ c.waiters.nodes := by
                  simpa [cSemNodeUpdate, f, hmi] using hlist'
                exact absurd hlistId idNotWaiters
              · rw [if_neg hmi] at hlist' ⊢
                exact hinv.list_nodes_sound m hm (by simpa [cSemNodeUpdate, f] using hlist')
            parked_linked := by
              intro m' hm' hparked
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi] at hparked ⊢
                have hstate' : (f m).state = .cancelled := rfl
                rw [hstate'] at hparked
                cases hparked
              · rw [if_neg hmi] at hparked ⊢
                exact hinv.parked_linked m hm (by simpa [cSemNodeUpdate, f] using hparked)
            linked_parked := by
              intro m' hm' hlinked
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi] at hlinked ⊢
                have hlinkedM : m.linked = true := by simpa [f] using hlinked
                have hmn : m = n :=
                  cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
                have hpark := hinv.linked_parked m hm hlinkedM
                rw [hmn, hstate] at hpark
                cases hpark
              · rw [if_neg hmi] at hlinked ⊢
                exact hinv.linked_parked m hm (by simpa [cSemNodeUpdate, f] using hlinked)
            waiters_permits_zero := hinv.waiters_permits_zero
            shell_refs_eq := by
              intro m' hm'
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi]
                simpa [f] using hinv.shell_refs_eq m hm
              · rw [if_neg hmi]
                exact hinv.shell_refs_eq m hm
            descriptor_exclusive := by
              intro m' hm' hboth
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi] at hboth
                exact hinv.descriptor_exclusive m hm (by simpa [f] using hboth)
              · rw [if_neg hmi] at hboth
                exact hinv.descriptor_exclusive m hm hboth
            detached_cleared := by
              intro m' hm'
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi]
                simpa [f] using hinv.detached_cleared m hm
              · rw [if_neg hmi]
                exact hinv.detached_cleared m hm
            waiter_not_terminal := by
              intro m' hm' hw
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi]
                simp [f]
              · rw [if_neg hmi] at hw ⊢
                exact hinv.waiter_not_terminal m hm hw
            destroyed_permits_zero := fun hd => by
              simpa [cSemNodeUpdate] using hinv.destroyed_permits_zero hd
            destroyed_waiters_empty := fun hd => by
              simpa [cSemNodeUpdate] using hinv.destroyed_waiters_empty hd
            destroyed_no_parked := by
              intro hd m' hm'
              have hdC : c.destroyed = true := by simpa [cSemNodeUpdate] using hd
              rcases cSemNodeUpdate_mem_iff.mp hm' with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · rw [if_pos hmi]
                have hmn : m = n :=
                  cNodup_map_id_eq hinv.node_nodup hm hnmem (by rw [hmi, hnid])
                have hlinkN : n.linked = false :=
                  cSemNotLinked_of_not_parked hinv hnmem (by rw [hstate]; decide)
                have hlinkM : m.linked = false := by
                  rw [hmn]
                  exact hlinkN
                simp [f, hlinkM]
              · rw [if_neg hmi]
                exact hinv.destroyed_no_parked hdC m hm
          }
      | parked =>
          simp only [hstate] at h
          let n' : CNode :=
            { n with state := .cancelled, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1 }
          let waiters' := if id ∈ c.waiters.nodes then c.waiters.unlink id else c.waiters
          injection h with hs _
          have hpk := cSemParked_props hinv hnmem hstate
          have hmemId : id ∈ c.waiters.nodes := by
            simpa [hnid] using hpk.2.2.2
          have hc' : c' =
              { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                       waiters := c.waiters.unlink id } := by
            simpa [n', waiters', hmemId] using hs.symm
          rw [hc']
          let g : CNode → CNode := fun m => if m.id = id then n' else m
          let st : CSemState :=
            { c with nodes := c.nodes.map g, waiters := c.waiters.unlink id }
          change CSemInv st
          have hdFalse : c.destroyed = false := by
            cases hdb : c.destroyed with
            | false => rfl
            | true =>
                have hempty := (hinv.destroyed_waiters_empty hdb).1
                rw [hempty] at hmemId
                cases hmemId
          have hgid : ∀ m, (g m).id = m.id := by
            intro m
            by_cases hm : m.id = id <;> simp [g, hm, n', hnid]
          have hnsh : n.shellRefs = 2 := hpk.2.2.1
          refine {
            permit_conservation := by
              intro _
              have hcons := hinv.permit_conservation hdFalse
              simpa [st] using hcons
            waiters_kind := by simpa [st, CWaiterList.unlink] using hinv.waiters_kind
            waiters_len := by simp [st, CWaiterList.unlink]
            waiters_head := by simp [st, CWaiterList.unlink]
            waiters_tail := by simp [st, CWaiterList.unlink]
            waiters_nodup := by
              have hfil := cNodup_filter hinv.waiters_nodup (fun x : NodeId => decide (x ≠ id))
              simpa [st, CWaiterList.unlink] using hfil
            node_nodup := by
              have hids : st.nodes.map CNode.id = c.nodes.map CNode.id := by
                dsimp only [st]
                rw [List.map_map]
                apply cMap_congr_mem
                intro m hm
                exact hgid m
              rw [hids]
              exact hinv.node_nodup
            waiters_member := by
              intro idL hL
              have hLun : idL ∈ (c.waiters.unlink id).nodes := by simpa [st] using hL
              have hLmem := cWaitUnlink_mem_iff.mp hLun
              rcases hinv.waiters_member idL hLmem.1 with ⟨m, hm, hmid⟩
              have hmidne : m.id ≠ id := by
                intro hEq
                exact hLmem.2 (hmid.symm.trans hEq)
              refine ⟨g m, ?_, ?_⟩
              · dsimp only [st]
                exact List.mem_map.mpr ⟨m, hm, rfl⟩
              · have hgm : g m = m := by simp [g, hmidne]
                rw [hgm]
                exact hmid
            list_nodes_sound := by
              intro m' hm' hlist'
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              have hlistUn : (g m).id ∈ (c.waiters.unlink id).nodes := by
                simpa [st] using hlist'
              have hlistMem := cWaitUnlink_mem_iff.mp hlistUn
              by_cases hmi : m.id = id
              · have hgid : (g m).id = id := by simp [g, hmi, n', hnid]
                exact absurd hgid hlistMem.2
              · have hgm : g m = m := by simp [g, hmi]
                rw [hgm] at hlistMem ⊢
                exact hinv.list_nodes_sound m hm hlistMem.1
            parked_linked := by
              intro m' hm' hparked
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hstate' : (g m).state = .cancelled := by simp [g, hmi, n']
                rw [hstate'] at hparked
                cases hparked
              · have hgm : g m = m := by simp [g, hmi]
                have hparkedM : m.state = .parked := by simpa [hgm] using hparked
                have hpk := hinv.parked_linked m hm hparkedM
                refine ⟨?_, ?_⟩
                · simpa [hgm] using hpk.1
                · have hmemUnlink : m.id ∈ (c.waiters.unlink id).nodes := by
                    rw [cWaitUnlink_mem_iff]
                    exact ⟨hpk.2, hmi⟩
                  simpa [st, hgm] using hmemUnlink
            linked_parked := by
              intro m' hm' hlinked
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hlinkFalse : (g m).linked = false := by simp [g, hmi, n']
                rw [hlinkFalse] at hlinked
                cases hlinked
              · have hgm : g m = m := by simp [g, hmi]
                have hlinkedM : m.linked = true := by simpa [hgm] using hlinked
                have hpark := hinv.linked_parked m hm hlinkedM
                simpa [hgm] using hpark
            waiters_permits_zero := by
              intro hne
              have hneOld : c.waiters.nodes ≠ [] := by
                intro hemp
                apply hne
                simp [st, CWaiterList.unlink, hemp]
              have hperm0 := hinv.waiters_permits_zero hneOld
              simpa [st] using hperm0
            shell_refs_eq := by
              intro m' hm'
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hgm : g m = n' := by simp [g, hmi]
                rw [hgm]
                simp [n', hnsh]
              · have hgm : g m = m := by simp [g, hmi]
                rw [hgm]
                exact hinv.shell_refs_eq m hm
            descriptor_exclusive := by
              intro m' hm' hboth
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hboth' : n'.waiter.isSome ∧ n'.detachedWaiter.isSome := by
                  simpa [g, hmi] using hboth
                have hdetN := hinv.detached_cleared n hnmem
                simp [n', hdetN] at hboth'
              · have hgm : g m = m := by simp [g, hmi]
                exact hinv.descriptor_exclusive m hm (by simpa [hgm] using hboth)
            detached_cleared := by
              intro m' hm'
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hgm : g m = n' := by simp [g, hmi]
                rw [hgm]
                have hdetN := hinv.detached_cleared n hnmem
                simp [n', hdetN]
              · have hgm : g m = m := by simp [g, hmi]
                rw [hgm]
                exact hinv.detached_cleared m hm
            waiter_not_terminal := by
              intro m' hm' hw
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hgm : g m = n' := by simp [g, hmi]
                rw [hgm]
                simp [n']
              · have hgm : g m = m := by simp [g, hmi]
                have hwM : m.waiter.isSome = true := by simpa [hgm] using hw
                simpa [hgm] using hinv.waiter_not_terminal m hm hwM
            destroyed_permits_zero := by
              intro hd
              have hdC : c.destroyed = true := by simpa [st] using hd
              rw [hdFalse] at hdC
              cases hdC
            destroyed_waiters_empty := by
              intro hd
              have hdC : c.destroyed = true := by simpa [st] using hd
              rw [hdFalse] at hdC
              cases hdC
            destroyed_no_parked := by
              intro hd
              have hdC : c.destroyed = true := by simpa [st] using hd
              rw [hdFalse] at hdC
              cases hdC
          }
      | taken =>
          simp [hstate] at h
          rcases h with ⟨hc, _⟩
          rw [← hc]
          exact hinv
      | done =>
          simp [hstate] at h
          rcases h with ⟨hc, _⟩
          rw [← hc]
          exact hinv
      | cancelled =>
          simp [hstate] at h
          rcases h with ⟨hc, _⟩
          rw [← hc]
          exact hinv

private theorem cSemNotWaiters_of_not_parked {c : CSemState} {id : NodeId} {n : CNode}
    (hinv : CSemInv c) (hget : cSemNode? c id = some n)
    (hnot : n.state ≠ .parked) :
    id ∉ c.waiters.nodes := by
  intro hm
  have hnid := cSemNode?_id hget
  have hls := hinv.list_nodes_sound n (cSemNode?_mem hget) (by rw [hnid]; exact hm)
  exact hnot hls.1

private theorem cSemNodeDestroy_unchanging_waiters_inv {c : CSemState} {id : NodeId}
    {n n' : CNode} (hinv : CSemInv c) (hget : cSemNode? c id = some n)
    (hn'id : n'.id = id) (hn'state : n'.state ≠ .parked)
    (hn'linked : n'.linked = false) (hn'waiter : n'.waiter = none)
    (hn'detached : n'.detachedWaiter = n.detachedWaiter)
    (hn'shell : n'.shellRefs = n.shellRefs)
    (hnoldlinked : n.linked = false)
    (hnotwaiters : id ∉ c.waiters.nodes) :
    CSemInv { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     waiters := c.waiters } := by
  let st : CSemState :=
    { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
             waiters := c.waiters }
  change CSemInv st
  have hnmem := cSemNode?_mem hget
  have hnid := cSemNode?_id hget
  have hnshell : n.shellRefs = 1 := by
    have hs := hinv.shell_refs_eq n hnmem
    rw [hnoldlinked] at hs
    simpa using hs
  have hidif : ∀ m : CNode,
      (if m.id = id then n' else m).id = m.id := by
    intro m
    by_cases hmi : m.id = id
    · simp [hmi, hn'id]
    · simp [hmi]
  refine {
    permit_conservation := fun hd => by
      simpa [st] using hinv.permit_conservation hd
    waiters_kind := by simpa [st] using hinv.waiters_kind
    waiters_len := by simpa [st] using hinv.waiters_len
    waiters_head := by simpa [st] using hinv.waiters_head
    waiters_tail := by simpa [st] using hinv.waiters_tail
    waiters_nodup := by simpa [st] using hinv.waiters_nodup
    node_nodup := by
      have hids : st.nodes.map CNode.id = c.nodes.map CNode.id := by
        dsimp only [st]
        rw [List.map_map]
        apply cMap_congr_mem
        intro m hm
        exact hidif m
      rw [hids]
      exact hinv.node_nodup
    waiters_member := by
      intro idL hL
      rcases hinv.waiters_member idL hL with ⟨m, hm, hmid⟩
      refine ⟨(if m.id = id then n' else m), ?_, ?_⟩
      · dsimp only [st]
        exact List.mem_map.mpr ⟨m, hm, rfl⟩
      · rw [hidif m]
        exact hmid
    list_nodes_sound := by
      intro m' hm' hlist'
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlist' ⊢
        have hlistId : id ∈ c.waiters.nodes := by
          simpa [st, hn'id] using hlist'
        exact absurd hlistId hnotwaiters
      · rw [if_neg hmi] at hlist' ⊢
        have hlistM : m.id ∈ c.waiters.nodes := by simpa [st] using hlist'
        exact hinv.list_nodes_sound m hm hlistM
    parked_linked := by
      intro m' hm' hparked
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hparked ⊢
        exact absurd hparked hn'state
      · rw [if_neg hmi] at hparked ⊢
        have hparkedM : m.state = .parked := by simpa [st] using hparked
        exact hinv.parked_linked m hm hparkedM
    linked_parked := by
      intro m' hm' hlinked
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hlinked ⊢
        rw [hn'linked] at hlinked
        cases hlinked
      · rw [if_neg hmi] at hlinked ⊢
        exact hinv.linked_parked m hm (by simpa [st] using hlinked)
    waiters_permits_zero := by
      simpa [st] using hinv.waiters_permits_zero
    shell_refs_eq := by
      intro m' hm'
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi]
        simp [hn'shell, hn'linked, hnshell]
      · rw [if_neg hmi]
        exact hinv.shell_refs_eq m hm
    descriptor_exclusive := by
      intro m' hm' hboth
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hboth
        simp [hn'waiter] at hboth
      · rw [if_neg hmi] at hboth
        exact hinv.descriptor_exclusive m hm (by simpa [st] using hboth)
    detached_cleared := by
      intro m' hm'
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi]
        rw [hn'detached]
        exact hinv.detached_cleared n hnmem
      · rw [if_neg hmi]
        exact hinv.detached_cleared m hm
    waiter_not_terminal := by
      intro m' hm' hw
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi] at hw
        have hwF : False := by simpa [hn'waiter] using hw
        exact hwF.elim
      · rw [if_neg hmi] at hw ⊢
        exact hinv.waiter_not_terminal m hm (by simpa [st] using hw)
    destroyed_permits_zero := fun hd => by
      simpa [st] using hinv.destroyed_permits_zero hd
    destroyed_waiters_empty := fun hd => by
      simpa [st] using hinv.destroyed_waiters_empty hd
    destroyed_no_parked := by
      intro hd m' hm'
      have hdC : c.destroyed = true := by simpa [st] using hd
      have hm_mem : m' ∈ c.nodes.map (fun m => if m.id = id then n' else m) := by
        simpa [st] using hm'
      rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
      by_cases hmi : m.id = id
      · rw [if_pos hmi]
        exact ⟨hn'state, hn'linked⟩
      · rw [if_neg hmi]
        exact hinv.destroyed_no_parked hdC m hm
  }

private theorem cSemNodeDestroy_inv {c : CSemState} {id : NodeId}
    (hinv : CSemInv c) : CSemInv (cSemNodeDestroy c id) := by
  unfold cSemNodeDestroy
  cases hget : cSemNode? c id with
  | none =>
      simp only [hget]
      exact hinv
  | some n =>
      simp only [hget]
      have hnmem := cSemNode?_mem hget
      have hnid := cSemNode?_id hget
      cases hstate : n.state with
      | preparing =>
          simp only [hstate]
          let n' : CNode :=
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
          change CSemInv { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                                   waiters := c.waiters }
          have hnotpark : n.state ≠ .parked := by rw [hstate]; decide
          have hnoldlinked : n.linked = false :=
            cSemNotLinked_of_not_parked hinv hnmem hnotpark
          have hnotwaiters : id ∉ c.waiters.nodes :=
            cSemNotWaiters_of_not_parked hinv hget hnotpark
          exact cSemNodeDestroy_unchanging_waiters_inv hinv hget
            (by simp [n', hnid])
            (by simp [n'])
            (by simpa [n'] using hnoldlinked)
            (by simp [n'])
            rfl rfl hnoldlinked hnotwaiters
      | cancelled =>
          simp only [hstate]
          let n' : CNode :=
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
          change CSemInv { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                                   waiters := c.waiters }
          have hnotpark : n.state ≠ .parked := by rw [hstate]; decide
          have hnoldlinked : n.linked = false :=
            cSemNotLinked_of_not_parked hinv hnmem hnotpark
          have hnotwaiters : id ∉ c.waiters.nodes :=
            cSemNotWaiters_of_not_parked hinv hget hnotpark
          exact cSemNodeDestroy_unchanging_waiters_inv hinv hget
            (by simp [n', hnid])
            (by simp [n'])
            (by simpa [n'] using hnoldlinked)
            (by simp [n'])
            rfl rfl hnoldlinked hnotwaiters
      | taken =>
          simp [hstate]
          let n' : CNode := { n with state := .taken, ownerLockHeld := false }
          change CSemInv { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                                   waiters := c.waiters }
          have hnotpark : n.state ≠ .parked := by rw [hstate]; decide
          have hnoldlinked : n.linked = false :=
            cSemNotLinked_of_not_parked hinv hnmem hnotpark
          have hnotwaiters : id ∉ c.waiters.nodes :=
            cSemNotWaiters_of_not_parked hinv hget hnotpark
          have hnwaiter : n.waiter = none := by
            cases hw : n.waiter with
            | none => rfl
            | some d =>
                have hwSome : n.waiter.isSome = true := by simp [hw]
                have hne := hinv.waiter_not_terminal n hnmem hwSome
                exact absurd hstate hne.2
          exact cSemNodeDestroy_unchanging_waiters_inv hinv hget
            (by simp [n', hnid])
            (by simp [n', hstate])
            (by simpa [n'] using hnoldlinked)
            (by simpa [n'] using hnwaiter)
            rfl rfl hnoldlinked hnotwaiters
      | done =>
          simp [hstate]
          let n' : CNode := { n with state := .done, ownerLockHeld := false }
          change CSemInv { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                                   waiters := c.waiters }
          have hnotpark : n.state ≠ .parked := by rw [hstate]; decide
          have hnoldlinked : n.linked = false :=
            cSemNotLinked_of_not_parked hinv hnmem hnotpark
          have hnotwaiters : id ∉ c.waiters.nodes :=
            cSemNotWaiters_of_not_parked hinv hget hnotpark
          have hnwaiter : n.waiter = none := by
            cases hw : n.waiter with
            | none => rfl
            | some d =>
                have hwSome : n.waiter.isSome = true := by simp [hw]
                have hne := hinv.waiter_not_terminal n hnmem hwSome
                exact absurd hstate hne.1
          exact cSemNodeDestroy_unchanging_waiters_inv hinv hget
            (by simp [n', hnid])
            (by simp [n', hstate])
            (by simpa [n'] using hnoldlinked)
            (by simpa [n'] using hnwaiter)
            rfl rfl hnoldlinked hnotwaiters
      | parked =>
          simp only [hstate]
          have hpk := cSemParked_props hinv hnmem hstate
          have hmemId : id ∈ c.waiters.nodes := by
            simpa [hnid] using hpk.2.2.2
          rw [if_pos hmemId]
          let n' : CNode :=
            { n with state := .done, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
          change CSemInv { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                                   waiters := c.waiters.unlink id }
          let g : CNode → CNode := fun m => if m.id = id then n' else m
          let st : CSemState :=
            { c with nodes := c.nodes.map g, waiters := c.waiters.unlink id }
          change CSemInv st
          have hdFalse : c.destroyed = false := by
            cases hdb : c.destroyed with
            | false => rfl
            | true =>
                have hempty := (hinv.destroyed_waiters_empty hdb).1
                rw [hempty] at hmemId
                cases hmemId
          have hgid : ∀ m, (g m).id = m.id := by
            intro m
            by_cases hm : m.id = id <;> simp [g, hm, n', hnid]
          have hnsh : n.shellRefs = 2 := hpk.2.2.1
          refine {
            permit_conservation := by
              intro _
              have hcons := hinv.permit_conservation hdFalse
              simpa [st] using hcons
            waiters_kind := by simpa [st, CWaiterList.unlink] using hinv.waiters_kind
            waiters_len := by simp [st, CWaiterList.unlink]
            waiters_head := by simp [st, CWaiterList.unlink]
            waiters_tail := by simp [st, CWaiterList.unlink]
            waiters_nodup := by
              have hfil := cNodup_filter hinv.waiters_nodup (fun x : NodeId => decide (x ≠ id))
              simpa [st, CWaiterList.unlink] using hfil
            node_nodup := by
              have hids : st.nodes.map CNode.id = c.nodes.map CNode.id := by
                dsimp only [st]
                rw [List.map_map]
                apply cMap_congr_mem
                intro m hm
                exact hgid m
              rw [hids]
              exact hinv.node_nodup
            waiters_member := by
              intro idL hL
              have hLun : idL ∈ (c.waiters.unlink id).nodes := by simpa [st] using hL
              have hLmem := cWaitUnlink_mem_iff.mp hLun
              rcases hinv.waiters_member idL hLmem.1 with ⟨m, hm, hmid⟩
              have hmidne : m.id ≠ id := by
                intro hEq
                exact hLmem.2 (hmid.symm.trans hEq)
              refine ⟨g m, ?_, ?_⟩
              · dsimp only [st]
                exact List.mem_map.mpr ⟨m, hm, rfl⟩
              · have hgm : g m = m := by simp [g, hmidne]
                rw [hgm]
                exact hmid
            list_nodes_sound := by
              intro m' hm' hlist'
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              have hlistUn : (g m).id ∈ (c.waiters.unlink id).nodes := by
                simpa [st] using hlist'
              have hlistMem := cWaitUnlink_mem_iff.mp hlistUn
              by_cases hmi : m.id = id
              · have hgid : (g m).id = id := by simp [g, hmi, n', hnid]
                exact absurd hgid hlistMem.2
              · have hgm : g m = m := by simp [g, hmi]
                rw [hgm] at hlistMem ⊢
                exact hinv.list_nodes_sound m hm hlistMem.1
            parked_linked := by
              intro m' hm' hparked
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hstate' : (g m).state = .done := by simp [g, hmi, n']
                rw [hstate'] at hparked
                cases hparked
              · have hgm : g m = m := by simp [g, hmi]
                have hparkedM : m.state = .parked := by simpa [hgm] using hparked
                have hpk := hinv.parked_linked m hm hparkedM
                refine ⟨?_, ?_⟩
                · simpa [hgm] using hpk.1
                · have hmemUnlink : m.id ∈ (c.waiters.unlink id).nodes := by
                    rw [cWaitUnlink_mem_iff]
                    exact ⟨hpk.2, hmi⟩
                  simpa [st, hgm] using hmemUnlink
            linked_parked := by
              intro m' hm' hlinked
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hlinkFalse : (g m).linked = false := by simp [g, hmi, n']
                rw [hlinkFalse] at hlinked
                cases hlinked
              · have hgm : g m = m := by simp [g, hmi]
                have hlinkedM : m.linked = true := by simpa [hgm] using hlinked
                have hpark := hinv.linked_parked m hm hlinkedM
                simpa [hgm] using hpark
            waiters_permits_zero := by
              intro hne
              have hneOld : c.waiters.nodes ≠ [] := by
                intro hemp
                apply hne
                simp [st, CWaiterList.unlink, hemp]
              have hperm0 := hinv.waiters_permits_zero hneOld
              simpa [st] using hperm0
            shell_refs_eq := by
              intro m' hm'
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hgm : g m = n' := by simp [g, hmi]
                rw [hgm]
                simp [n', hnsh]
              · have hgm : g m = m := by simp [g, hmi]
                rw [hgm]
                exact hinv.shell_refs_eq m hm
            descriptor_exclusive := by
              intro m' hm' hboth
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hboth' : n'.waiter.isSome ∧ n'.detachedWaiter.isSome := by
                  simpa [g, hmi] using hboth
                have hdetN := hinv.detached_cleared n hnmem
                simp [n', hdetN] at hboth'
              · have hgm : g m = m := by simp [g, hmi]
                exact hinv.descriptor_exclusive m hm (by simpa [hgm] using hboth)
            detached_cleared := by
              intro m' hm'
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hgm : g m = n' := by simp [g, hmi]
                rw [hgm]
                have hdetN := hinv.detached_cleared n hnmem
                simp [n', hdetN]
              · have hgm : g m = m := by simp [g, hmi]
                rw [hgm]
                exact hinv.detached_cleared m hm
            waiter_not_terminal := by
              intro m' hm' hw
              have hm_mem : m' ∈ c.nodes.map g := by simpa [st] using hm'
              rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
              by_cases hmi : m.id = id
              · have hgm : g m = n' := by simp [g, hmi]
                rw [hgm] at hw
                have hwaiterNone : n'.waiter = none := by simp [n']
                have hwF : False := by simpa [hwaiterNone] using hw
                exact hwF.elim
              · have hgm : g m = m := by simp [g, hmi]
                have hwM : m.waiter.isSome = true := by simpa [hgm] using hw
                simpa [hgm] using hinv.waiter_not_terminal m hm hwM
            destroyed_permits_zero := by
              intro hd
              have hdC : c.destroyed = true := by simpa [st] using hd
              rw [hdFalse] at hdC
              cases hdC
            destroyed_waiters_empty := by
              intro hd
              have hdC : c.destroyed = true := by simpa [st] using hd
              rw [hdFalse] at hdC
              cases hdC
            destroyed_no_parked := by
              intro hd
              have hdC : c.destroyed = true := by simpa [st] using hd
              rw [hdFalse] at hdC
              cases hdC
          }

private theorem cSemMapUpdate_same_const (l : List CNode) (id : NodeId) (n' : CNode)
    (hn'id : n'.id = id) :
    (l.map (fun m => if m.id = id then n' else m)).map
        (fun m => if m.id = id then n' else m) =
      l.map (fun m => if m.id = id then n' else m) := by
  rw [List.map_map]
  apply cMap_congr_mem
  intro m hm
  by_cases hmi : m.id = id
  · simp [hmi, hn'id]
  · simp [hmi]

private theorem cSemNode?_const_update {c : CSemState} {id : NodeId} {n : CNode}
    {n' : CNode} (hget : cSemNode? c id = some n) (hn'id : n'.id = id) :
    cSemNode?
      { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m) } id =
      some n' := by
  unfold cSemNode?
  dsimp only
  exact cNodeFind_map_update_same c.nodes (f := fun _ => n') (fun _ _ => hn'id) hget

private theorem cNode_update_state_own_eq {n : CNode} {s : CNodeState}
    (hstate : n.state = s) (hown : n.ownerLockHeld = false) :
    ({ n with state := s, ownerLockHeld := false } : CNode) = n := by
  cases n
  simp_all

private theorem cSemNodeDestroy_idempotent_node {c1 : CSemState} {id : NodeId} {n' : CNode}
    (hget1 : cSemNode? c1 id = some n')
    (hstate1 : n'.state = .done ∨ n'.state = .taken)
    (hn'own : n'.ownerLockHeld = false)
    (hnodes : c1.nodes.map (fun m => if m.id = id then n' else m) = c1.nodes) :
    cSemNodeDestroy c1 id = c1 := by
  unfold cSemNodeDestroy
  simp only [hget1]
  rcases hstate1 with hd | ht
  · have hrec : ({ n' with state := .done, ownerLockHeld := false } : CNode) = n' :=
      cNode_update_state_own_eq hd hn'own
    simp [hd, hrec, hnodes]
  · have hrec : ({ n' with state := .taken, ownerLockHeld := false } : CNode) = n' :=
      cNode_update_state_own_eq ht hn'own
    simp [ht, hrec, hnodes]

private theorem cSemNodeDestroy_idem (c : CSemState) (id : NodeId) :
    cSemNodeDestroy (cSemNodeDestroy c id) id = cSemNodeDestroy c id := by
  unfold cSemNodeDestroy
  cases hget : cSemNode? c id with
  | none =>
      simp only [hget]
  | some n =>
      simp only [hget]
      have hnid := cSemNode?_id hget
      cases hstate : n.state with
      | preparing =>
          simp only [hstate]
          let n' : CNode :=
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
          have hn'id : n'.id = id := by simp [n', hnid]
          let c1 : CSemState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     waiters := c.waiters }
          change cSemNodeDestroy c1 id = c1
          have hget1 := cSemNode?_const_update hget hn'id
          have hnodes : c1.nodes.map (fun m => if m.id = id then n' else m) = c1.nodes := by
            dsimp only [c1]
            exact cSemMapUpdate_same_const c.nodes id n' hn'id
          exact cSemNodeDestroy_idempotent_node hget1 (Or.inl rfl) rfl hnodes
      | cancelled =>
          simp only [hstate]
          let n' : CNode :=
            { n with state := .done, waiter := none, ownerLockHeld := false,
                     descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
          have hn'id : n'.id = id := by simp [n', hnid]
          let c1 : CSemState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     waiters := c.waiters }
          change cSemNodeDestroy c1 id = c1
          have hget1 := cSemNode?_const_update hget hn'id
          have hnodes : c1.nodes.map (fun m => if m.id = id then n' else m) = c1.nodes := by
            dsimp only [c1]
            exact cSemMapUpdate_same_const c.nodes id n' hn'id
          exact cSemNodeDestroy_idempotent_node hget1 (Or.inl rfl) rfl hnodes
      | taken =>
          simp only [hstate]
          rw [if_neg (by decide : ¬ CNodeState.taken = CNodeState.parked)]
          let n' : CNode := { n with state := .taken, ownerLockHeld := false }
          have hn'id : n'.id = id := by simp [n', hnid]
          let c1 : CSemState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     waiters := c.waiters }
          change cSemNodeDestroy c1 id = c1
          have hget1 := cSemNode?_const_update hget hn'id
          have hnodes : c1.nodes.map (fun m => if m.id = id then n' else m) = c1.nodes := by
            dsimp only [c1]
            exact cSemMapUpdate_same_const c.nodes id n' hn'id
          exact cSemNodeDestroy_idempotent_node hget1 (Or.inr rfl) rfl hnodes
      | done =>
          simp only [hstate]
          rw [if_neg (by decide : ¬ CNodeState.done = CNodeState.parked)]
          let n' : CNode := { n with state := .done, ownerLockHeld := false }
          have hn'id : n'.id = id := by simp [n', hnid]
          let c1 : CSemState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     waiters := c.waiters }
          change cSemNodeDestroy c1 id = c1
          have hget1 := cSemNode?_const_update hget hn'id
          have hnodes : c1.nodes.map (fun m => if m.id = id then n' else m) = c1.nodes := by
            dsimp only [c1]
            exact cSemMapUpdate_same_const c.nodes id n' hn'id
          exact cSemNodeDestroy_idempotent_node hget1 (Or.inl rfl) rfl hnodes
      | parked =>
          simp only [hstate]
          let n' : CNode :=
            { n with state := .done, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1,
                     descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
          have hn'id : n'.id = id := by simp [n', hnid]
          let c1 : CSemState :=
            { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                     waiters := if id ∈ c.waiters.nodes then c.waiters.unlink id else c.waiters }
          change cSemNodeDestroy c1 id = c1
          have hget1 := cSemNode?_const_update hget hn'id
          have hnodes : c1.nodes.map (fun m => if m.id = id then n' else m) = c1.nodes := by
            dsimp only [c1]
            exact cSemMapUpdate_same_const c.nodes id n' hn'id
          exact cSemNodeDestroy_idempotent_node hget1 (Or.inl rfl) rfl hnodes

private theorem cSemDestroy_inv {c : CSemState} (hinv : CSemInv c) :
    CSemInv (cSemDestroy c) := by
  unfold cSemDestroy
  by_cases hd : c.destroyed = true
  · rw [if_pos hd]
    exact hinv
  · rw [if_neg hd]
    have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
    dsimp only
    let ids := c.waiters.nodes
    let f : CNode → CNode := fun n =>
      if n.id ∈ ids then
        { n with state := .done, waiter := none, detachedWaiter := none,
                 linked := false, ownerLockHeld := false,
                 shellRefs := n.shellRefs - 1,
                 descriptorDrops := n.descriptorDrops + (if n.waiter.isSome then 1 else 0) }
      else n
    let st : CSemState :=
      { c with destroyed := true, permits := 0,
               waiters := c.waiters.empty, nodes := c.nodes.map f }
    change CSemInv st
    have hfid : ∀ m, (f m).id = m.id := by
      intro m
      by_cases hm : m.id ∈ ids <;> simp [f, hm]
    refine {
      permit_conservation := by
        intro hdst
        have hfalse : False := by simpa [st] using hdst
        exact hfalse.elim
      waiters_kind := by simpa [st, CWaiterList.empty] using hinv.waiters_kind
      waiters_len := by simp [st, CWaiterList.empty]
      waiters_head := by simp [st, CWaiterList.empty]
      waiters_tail := by simp [st, CWaiterList.empty]
      waiters_nodup := by simp [st, CWaiterList.empty]
      node_nodup := by
        have hids : st.nodes.map CNode.id = c.nodes.map CNode.id := by
          dsimp only [st]
          rw [List.map_map]
          apply cMap_congr_mem
          intro m hm
          exact hfid m
        rw [hids]
        exact hinv.node_nodup
      waiters_member := by
        intro id hm
        simp [st, CWaiterList.empty] at hm
      list_nodes_sound := by
        intro n hn hlist
        simp [st, CWaiterList.empty] at hlist
      parked_linked := by
        intro m' hm' hparked
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hstate : (f m).state = .done := by simp [f, hcond]
          rw [hstate] at hparked
          cases hparked
        · have hparkedM : m.state = .parked := by simpa [f, hcond] using hparked
          have hpk := hinv.parked_linked m hm hparkedM
          have hlistM : m.id ∈ c.waiters.nodes := by simpa [ids] using hpk.2
          exact absurd hlistM hcond
      linked_parked := by
        intro m' hm' hlinked
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hlinkFalse : (f m).linked = false := by simp [f, hcond]
          rw [hlinkFalse] at hlinked
          cases hlinked
        · have hlinkedM : m.linked = true := by simpa [f, hcond] using hlinked
          have hpark := hinv.linked_parked m hm hlinkedM
          simpa [f, hcond] using hpark
      waiters_permits_zero := by
        intro hne
        simp [st, CWaiterList.empty] at hne
      shell_refs_eq := by
        intro m' hm'
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hlistM : m.id ∈ c.waiters.nodes := by simpa [ids] using hcond
          have hls := hinv.list_nodes_sound m hm hlistM
          have hlinkM : m.linked = true := hls.2.1
          have hs := hinv.shell_refs_eq m hm
          rw [hlinkM] at hs
          have hs2 : m.shellRefs = 2 := by simpa using hs
          simp [f, hcond, hs2]
        · simpa [f, hcond] using hinv.shell_refs_eq m hm
      descriptor_exclusive := by
        intro m' hm' hboth
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hboth' : (f m).waiter.isSome ∧ (f m).detachedWaiter.isSome := by
            simpa [f, hcond] using hboth
          simp [f, hcond] at hboth'
        · exact hinv.descriptor_exclusive m hm (by simpa [f, hcond] using hboth)
      detached_cleared := by
        intro m' hm'
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · simp [f, hcond]
        · simpa [f, hcond] using hinv.detached_cleared m hm
      waiter_not_terminal := by
        intro m' hm' hw
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · have hwaiterNone : (f m).waiter = none := by simp [f, hcond]
          rw [hwaiterNone] at hw
          cases hw
        · have hwM : m.waiter.isSome = true := by simpa [f, hcond] using hw
          have hne := hinv.waiter_not_terminal m hm hwM
          simpa [f, hcond] using hne
      destroyed_permits_zero := by
        intro _
        simp [st]
      destroyed_waiters_empty := by
        simp [st, CWaiterList.empty]
      destroyed_no_parked := by
        intro _ m' hm'
        have hm_mem : m' ∈ c.nodes.map f := by simpa [st] using hm'
        rcases List.mem_map.mp hm_mem with ⟨m, hm, rfl⟩
        by_cases hcond : m.id ∈ ids
        · simp [f, hcond]
        · have hnotparked : m.state ≠ .parked := by
            intro hpark
            have hpk := hinv.parked_linked m hm hpark
            have hlistM : m.id ∈ c.waiters.nodes := by simpa [ids] using hpk.2
            exact hcond hlistM
          have hnotlinked : m.linked = false :=
            cSemNotLinked_of_not_parked hinv hm hnotparked
          simpa [f, hcond] using And.intro hnotparked hnotlinked
    }

private theorem cSemWakes_map_waiter (c : CSemState) (ids : List NodeId) :
    (ids.filterMap (fun id => (cSemNode? c id).bind CNode.waiter)).map CWaitDesc.waiter =
      ids.filterMap (fun id =>
        (cSemNode? c id).bind (fun n => n.waiter.map CWaitDesc.waiter)) := by
  induction ids with
  | nil => rfl
  | cons id rest ih =>
      cases hget : cSemNode? c id with
      | none => simp [List.filterMap_cons, hget, ih]
      | some n =>
          cases hw : n.waiter with
          | none => simp [List.filterMap_cons, hget, hw, ih]
          | some d => simp [List.filterMap_cons, hget, hw, ih]

private theorem cSemPark_parked_eq {c c' : CSemState} {id : NodeId}
    {outcome : CSemParkOutcome}
    (h : cSemPark c id = { state := c', outcome := outcome })
    (hout : outcome = .parked) :
    c' = { c with
      nodes := c.nodes.map (fun m =>
        if m.id = id then
          { m with state := .parked, linked := true,
                   ownerLockHeld := true, shellRefs := m.shellRefs + 1 }
        else m),
      waiters := c.waiters.push id } := by
  unfold cSemPark at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with _ ho
    have hEq : CSemParkOutcome.refused = .parked := by rw [ho]; exact hout
    cases hEq
  · rw [if_neg hd] at h
    cases hget : cSemNode? c id with
    | none =>
        simp only [hget] at h
        injection h with _ ho
        have hEq : CSemParkOutcome.refused = .parked := by rw [ho]; exact hout
        cases hEq
    | some n =>
        simp only [hget] at h
        by_cases hnprep : n.state ≠ .preparing
        · rw [if_pos hnprep] at h
          injection h with _ ho
          have hEq : CSemParkOutcome.refused = .parked := by rw [ho]; exact hout
          cases hEq
        · rw [if_neg hnprep] at h
          by_cases hp0 : c.permits = 0
          · rw [if_pos hp0] at h
            injection h with hs _
            exact hs.symm
          · rw [if_neg hp0] at h
            injection h with _ ho
            have hEq : CSemParkOutcome.served = .parked := by rw [ho]; exact hout
            cases hEq

private theorem cSemPark_served_eq {c c' : CSemState} {id : NodeId}
    {outcome : CSemParkOutcome}
    (h : cSemPark c id = { state := c', outcome := outcome })
    (hout : outcome = .served) :
    c' = { c with permits := c.permits - 1,
                    ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } := by
  unfold cSemPark at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with _ ho
    have hEq : CSemParkOutcome.refused = .served := by rw [ho]; exact hout
    cases hEq
  · rw [if_neg hd] at h
    cases hget : cSemNode? c id with
    | none =>
        simp only [hget] at h
        injection h with _ ho
        have hEq : CSemParkOutcome.refused = .served := by rw [ho]; exact hout
        cases hEq
    | some n =>
        simp only [hget] at h
        by_cases hnprep : n.state ≠ .preparing
        · rw [if_pos hnprep] at h
          injection h with _ ho
          have hEq : CSemParkOutcome.refused = .served := by rw [ho]; exact hout
          cases hEq
        · rw [if_neg hnprep] at h
          by_cases hp0 : c.permits = 0
          · rw [if_pos hp0] at h
            injection h with _ ho
            have hEq : CSemParkOutcome.parked = .served := by rw [ho]; exact hout
            cases hEq
          · rw [if_neg hp0] at h
            injection h with hs _
            exact hs.symm

theorem cSemInitial_inv (permits : Nat) : CSemInv (cSemNew permits) :=
  cSemNew_inv permits

theorem cSemReachable_inv {c : CSemState} (h : CSemReachable c) : CSemInv c := by
  induction h with
  | init permits => exact cSemInitial_inv permits
  | step hprev hstep ih =>
      cases hstep with
      | nodeNew hs => exact cSemNodeNew_inv ih hs
      | nodeDestroy hs => rw [hs]; exact cSemNodeDestroy_inv ih
      | tryAcquire hs => exact cSemTryAcquire_inv ih hs
      | tryAcquireLocked hs => exact cSemTryAcquireLocked_inv ih hs
      | release hs => exact cSemRelease_inv ih hs
      | park hs => exact cSemPark_inv ih hs
      | attach hs => exact cSemAttach_inv ih hs
      | cancel hs => exact cSemCancel_inv ih hs
      | destroy hs => rw [hs]; exact cSemDestroy_inv ih

theorem cSemReachable_wellFormed {c : CSemState} (h : CSemReachable c) :
    CSemModelWellFormed c := by
  exact cSemReachable_inv h

theorem cSemTryAcquire_accounting {c c' : CSemState} {ok : Bool}
    (hinv : CSemInv c)
    (h : cSemTryAcquire c = { state := c', ok := ok }) :
    (c.destroyed = true → c' = c ∧ ok = false) ∧
    (c.destroyed = false → c.permits = 0 →
      c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } ∧
      ok = false ∧ c'.permits = c.permits ∧
      c'.ghost.acquired = c.ghost.acquired) ∧
    (c.destroyed = false → 0 < c.permits →
      ok = true ∧ c'.permits = c.permits - 1 ∧
      c'.ghost.acquired = c.ghost.acquired + 1 ∧
      c'.ghost.released = c.ghost.released ∧
      c'.ghost.blocked = c.ghost.blocked ∧ CSemInv c') := by
  have hinv' := cSemTryAcquire_inv hinv h
  unfold cSemTryAcquire at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs hok
    have hc' : c' = c := hs.symm
    have hok' : ok = false := hok.symm
    refine ⟨?_, ?_, ?_⟩
    · intro _; exact ⟨hc', hok'⟩
    · intro hdf; rw [hd] at hdf; cases hdf
    · intro hdf; rw [hd] at hdf; cases hdf
  · rw [if_neg hd] at h
    have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
    by_cases hp : c.permits = 0
    · rw [if_pos hp] at h
      injection h with hs hok
      have hc' : c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } :=
        hs.symm
      have hok' : ok = false := hok.symm
      refine ⟨?_, ?_, ?_⟩
      · intro hdt; rw [hdf] at hdt; cases hdt
      · intro _ _; refine ⟨hc', hok', ?_, ?_⟩
        · simp [hc']
        · simp [hc']
      · intro _ hpos; omega
    · rw [if_neg hp] at h
      have hpos : 0 < c.permits := by omega
      injection h with hs hok
      have hc' : c' = { c with permits := c.permits - 1,
                                ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } :=
        hs.symm
      have hok' : ok = true := hok.symm
      refine ⟨?_, ?_, ?_⟩
      · intro hdt; rw [hdf] at hdt; cases hdt
      · intro _ hp0; omega
      · intro _ _
        refine ⟨hok', ?_, ?_, ?_, ?_, hinv'⟩
        · simp [hc']
        · simp [hc']
        · simp [hc']
        · simp [hc']

theorem cSemTryAcquireLocked_accounting {c c' : CSemState} {ok : Bool}
    (hinv : CSemInv c)
    (h : cSemTryAcquireLocked c = { state := c', ok := ok }) :
    (c.destroyed = true → c' = c ∧ ok = false) ∧
    (c.destroyed = false → c.permits = 0 →
      c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } ∧
      ok = false ∧ c'.permits = c.permits ∧
      c'.ghost.acquired = c.ghost.acquired) ∧
    (c.destroyed = false → 0 < c.permits →
      ok = true ∧ c'.permits = c.permits - 1 ∧
      c'.ghost.acquired = c.ghost.acquired + 1 ∧
      c'.ghost.released = c.ghost.released ∧
      c'.ghost.blocked = c.ghost.blocked ∧ CSemInv c') := by
  have hinv' := cSemTryAcquireLocked_inv hinv h
  unfold cSemTryAcquireLocked at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs hok
    have hc' : c' = c := hs.symm
    have hok' : ok = false := hok.symm
    refine ⟨?_, ?_, ?_⟩
    · intro _; exact ⟨hc', hok'⟩
    · intro hdf; rw [hd] at hdf; cases hdf
    · intro hdf; rw [hd] at hdf; cases hdf
  · rw [if_neg hd] at h
    have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
    by_cases hp : c.permits = 0
    · rw [if_pos hp] at h
      injection h with hs hok
      have hc' : c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } :=
        hs.symm
      have hok' : ok = false := hok.symm
      refine ⟨?_, ?_, ?_⟩
      · intro hdt; rw [hdf] at hdt; cases hdt
      · intro _ _; refine ⟨hc', hok', ?_, ?_⟩
        · simp [hc']
        · simp [hc']
      · intro _ hpos; omega
    · rw [if_neg hp] at h
      have hpos : 0 < c.permits := by omega
      injection h with hs hok
      have hc' : c' = { c with permits := c.permits - 1,
                                ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } :=
        hs.symm
      have hok' : ok = true := hok.symm
      refine ⟨?_, ?_, ?_⟩
      · intro hdt; rw [hdf] at hdt; cases hdt
      · intro _ hp0; omega
      · intro _ _
        refine ⟨hok', ?_, ?_, ?_, ?_, hinv'⟩
        · simp [hc']
        · simp [hc']
        · simp [hc']
        · simp [hc']

theorem cSemRelease_accounting {c c' : CSemState} {wakes : List CWaitDesc}
    (hinv : CSemInv c)
    (h : cSemRelease c = { state := c', wakes := wakes }) :
    (c.destroyed = true → c' = c ∧ wakes = []) ∧
    (c.destroyed = false →
      c' = { c with permits := c.permits + 1,
                      waiters := c.waiters.empty,
                      nodes := c.nodes.map (fun n =>
                        if n.id ∈ c.waiters.nodes then cSemDetachWaiterNode n else n),
                      ghost := { c.ghost with released := c.ghost.released + 1 } } ∧
      wakes = cSemReleaseWakes c ∧
      c'.permits = c.permits + 1 ∧
      c'.ghost.released = c.ghost.released + 1 ∧
      c'.ghost.acquired = c.ghost.acquired ∧
      c'.ghost.blocked = c.ghost.blocked ∧
      c'.waiters.nodes = [] ∧ c'.waiters.kind = .waiters ∧
      wakes.map CWaitDesc.waiter =
        c.waiters.nodes.filterMap (fun id =>
          (cSemNode? c id).bind (fun n => n.waiter.map CWaitDesc.waiter)) ∧
      (∀ n ∈ c.nodes, n.id ∈ c.waiters.nodes →
        ∃ n' ∈ c'.nodes,
          n'.id = n.id ∧ n'.state = .taken ∧ n'.waiter = none ∧
          n'.detachedWaiter = none ∧ n'.linked = false ∧
          n'.ownerLockHeld = false ∧ n'.shellRefs = n.shellRefs - 1) ∧
      CSemInv c') := by
  have hinv' := cSemRelease_inv hinv h
  unfold cSemRelease at h
  by_cases hd : c.destroyed = true
  · rw [if_pos hd] at h
    injection h with hs hw
    have hc' : c' = c := hs.symm
    have hw' : wakes = [] := hw.symm
    refine ⟨?_, ?_⟩
    · intro _; exact ⟨hc', hw'⟩
    · intro hdf; rw [hd] at hdf; cases hdf
  · rw [if_neg hd] at h
    dsimp only at h
    injection h with hs hw
    have hc' : c' = { c with permits := c.permits + 1,
                             waiters := c.waiters.empty,
                             nodes := c.nodes.map (fun n =>
                               if n.id ∈ c.waiters.nodes then cSemDetachWaiterNode n else n),
                             ghost := { c.ghost with released := c.ghost.released + 1 } } :=
      hs.symm
    have hw' : wakes = cSemReleaseWakes c := hw.symm
    refine ⟨?_, ?_⟩
    · intro hdt; exact absurd hdt hd
    · intro _
      refine ⟨hc', hw', ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, hinv'⟩
      · simp [hc']
      · simp [hc']
      · simp [hc']
      · simp [hc']
      · simpa [hc', CWaiterList.empty]
      · simpa [hc', CWaiterList.empty] using hinv.waiters_kind
      · rw [hw']
        unfold cSemReleaseWakes
        exact cSemWakes_map_waiter c c.waiters.nodes
      · intro n hn hmem
        refine ⟨cSemDetachWaiterNode n, ?_, ?_⟩
        · rw [hc']
          dsimp only
          exact List.mem_map.mpr ⟨n, hn, by simp [hmem]⟩
        · simp [cSemDetachWaiterNode]

theorem cSemPark_accounting {c c' : CSemState} {id : NodeId}
    {outcome : CSemParkOutcome}
    (hinv : CSemInv c)
    (h : cSemPark c id = { state := c', outcome := outcome }) :
    (outcome = .refused →
      c' = c ∧ (c.destroyed = true ∨
        ∀ n, cSemNode? c id = some n → n.state ≠ .preparing)) ∧
    (outcome = .parked →
      c.destroyed = false ∧ c.permits = 0 ∧
      (∃ n, cSemNode? c id = some n ∧ n.state = .preparing) ∧
      c'.waiters = c.waiters.push id ∧
      (∃ n ∈ c.nodes, n.id = id ∧
        ∃ n' ∈ c'.nodes,
          n'.id = id ∧ n'.state = .parked ∧ n'.linked = true ∧
          n'.ownerLockHeld = true ∧ n'.shellRefs = n.shellRefs + 1) ∧
      c'.permits = c.permits ∧ c'.ghost.acquired = c.ghost.acquired ∧
      CSemInv c') ∧
    (outcome = .served →
      c.destroyed = false ∧ 0 < c.permits ∧
      (∃ n, cSemNode? c id = some n ∧ n.state = .preparing) ∧
      c'.permits = c.permits - 1 ∧
      c'.ghost.acquired = c.ghost.acquired + 1 ∧
      c'.waiters = c.waiters ∧ c'.nodes = c.nodes ∧
      (∀ n' ∈ c'.nodes, n'.id = id → n'.state = .preparing) ∧
      CSemInv c') := by
  have hinv' := cSemPark_inv hinv h
  have h0 := h
  refine ⟨?_, ?_, ?_⟩
  · intro hout
    unfold cSemPark at h
    by_cases hd : c.destroyed = true
    · rw [if_pos hd] at h
      injection h with hs _
      exact ⟨hs.symm, Or.inl hd⟩
    · rw [if_neg hd] at h
      cases hget : cSemNode? c id with
      | none =>
          simp only [hget] at h
          injection h with hs _
          refine ⟨hs.symm, Or.inr ?_⟩
          intro n hn
          cases hn
      | some n =>
          simp only [hget] at h
          by_cases hnprep : n.state ≠ .preparing
          · rw [if_pos hnprep] at h
            injection h with hs _
            refine ⟨hs.symm, Or.inr ?_⟩
            intro m hm
            have hEq : n = m := by injection hm
            rw [← hEq]
            exact hnprep
          · rw [if_neg hnprep] at h
            by_cases hp0 : c.permits = 0
            · rw [if_pos hp0] at h
              injection h with _ ho
              have hEq : CSemParkOutcome.parked = .refused := by rw [ho]; exact hout
              cases hEq
            · rw [if_neg hp0] at h
              injection h with _ ho
              have hEq : CSemParkOutcome.served = .refused := by rw [ho]; exact hout
              cases hEq
  · intro hout
    unfold cSemPark at h
    by_cases hd : c.destroyed = true
    · rw [if_pos hd] at h
      injection h with _ ho
      have hEq : CSemParkOutcome.refused = .parked := by rw [ho]; exact hout
      cases hEq
    · rw [if_neg hd] at h
      have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
      cases hget : cSemNode? c id with
      | none =>
          simp only [hget] at h
          injection h with _ ho
          have hEq : CSemParkOutcome.refused = .parked := by rw [ho]; exact hout
          cases hEq
      | some n =>
          simp only [hget] at h
          by_cases hnprep : n.state ≠ .preparing
          · rw [if_pos hnprep] at h
            injection h with _ ho
            have hEq : CSemParkOutcome.refused = .parked := by rw [ho]; exact hout
            cases hEq
          · rw [if_neg hnprep] at h
            have hprep : n.state = .preparing := by cases hst : n.state <;> simp_all
            by_cases hp0 : c.permits = 0
            · rw [if_pos hp0] at h
              have hc' := cSemPark_parked_eq h0 hout
              have hnid := cSemNode?_id hget
              have hnmem := cSemNode?_mem hget
              refine ⟨hdf, hp0, ⟨n, rfl, hprep⟩, ?_, ?_, ?_, ?_, hinv'⟩
              · simp [hc']
              · refine ⟨n, hnmem, hnid, ?_⟩
                let n' : CNode :=
                  { n with state := .parked, linked := true,
                           ownerLockHeld := true, shellRefs := n.shellRefs + 1 }
                have hmem' : n' ∈ c'.nodes := by
                  rw [hc']
                  dsimp only
                  exact List.mem_map.mpr ⟨n, hnmem, by simp [n', hnid]⟩
                refine ⟨n', hmem', ?_⟩
                simp [n', hnid]
              · simp [hc']
              · simp [hc']
            · rw [if_neg hp0] at h
              injection h with _ ho
              have hEq : CSemParkOutcome.served = .parked := by rw [ho]; exact hout
              cases hEq
  · intro hout
    unfold cSemPark at h
    by_cases hd : c.destroyed = true
    · rw [if_pos hd] at h
      injection h with _ ho
      have hEq : CSemParkOutcome.refused = .served := by rw [ho]; exact hout
      cases hEq
    · rw [if_neg hd] at h
      have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
      cases hget : cSemNode? c id with
      | none =>
          simp only [hget] at h
          injection h with _ ho
          have hEq : CSemParkOutcome.refused = .served := by rw [ho]; exact hout
          cases hEq
      | some n =>
          simp only [hget] at h
          by_cases hnprep : n.state ≠ .preparing
          · rw [if_pos hnprep] at h
            injection h with _ ho
            have hEq : CSemParkOutcome.refused = .served := by rw [ho]; exact hout
            cases hEq
          · rw [if_neg hnprep] at h
            have hprep : n.state = .preparing := by cases hst : n.state <;> simp_all
            by_cases hp0 : c.permits = 0
            · rw [if_pos hp0] at h
              injection h with _ ho
              have hEq : CSemParkOutcome.parked = .served := by rw [ho]; exact hout
              cases hEq
            · rw [if_neg hp0] at h
              have hpos : 0 < c.permits := by omega
              have hc' := cSemPark_served_eq h0 hout
              have hnid := cSemNode?_id hget
              have hnmem := cSemNode?_mem hget
              refine ⟨hdf, hpos, ⟨n, rfl, hprep⟩, ?_, ?_, ?_, ?_, ?_, hinv'⟩
              · simp [hc']
              · simp [hc']
              · simp [hc']
              · simp [hc']
              · intro n' hn' hid'
                have hnC : n' ∈ c.nodes := by simpa [hc'] using hn'
                have hmn : n' = n :=
                  cNodup_map_id_eq hinv.node_nodup hnC hnmem (by rw [hid', hnid])
                rw [hmn]
                exact hprep

theorem cSemAttach_accounting {c c' : CSemState} {id : NodeId} {desc : CWaitDesc}
    {stored : Bool}
    (hinv : CSemInv c)
    (h : cSemAttach c id desc = { state := c', stored := stored }) :
    (stored = true →
      c.destroyed = false ∧
      (∃ n, cSemNode? c id = some n ∧ n.state = .preparing ∧ n.waiter = none) ∧
      c' = cSemNodeUpdate c id (fun m => { m with waiter := some desc }) ∧
      CSemInv c') ∧
    (stored = false →
      ((cSemNode? c id = none ∧ c' = c) ∨
        ∃ n, cSemNode? c id = some n ∧
          c' = cSemNodeUpdate c id
            (fun m => { m with descriptorDrops := m.descriptorDrops + 1 }) ∧
          (c.destroyed = true ∨ n.state ≠ .preparing ∨ n.waiter ≠ none) ∧
          (∀ m ∈ c'.nodes, m.id = id →
            m.descriptorDrops = n.descriptorDrops + 1)) ∧
      CSemInv c') := by
  have hinv' := cSemAttach_inv hinv h
  unfold cSemAttach at h
  cases hget : cSemNode? c id with
  | none =>
      simp only [hget] at h
      injection h with hs hst
      have hc' : c' = c := hs.symm
      have hstf : stored = false := hst.symm
      refine ⟨?_, ?_⟩
      · intro hstt
        rw [hstt] at hstf
        cases hstf
      · intro _
        exact ⟨Or.inl ⟨rfl, hc'⟩, hinv'⟩
  | some n =>
      simp only [hget] at h
      have hnmem := cSemNode?_mem hget
      have hnid := cSemNode?_id hget
      by_cases hcond : c.destroyed = false ∧ n.state = .preparing ∧ n.waiter = none
      · rw [if_pos hcond] at h
        injection h with hs hst
        have hc' : c' = cSemNodeUpdate c id (fun m => { m with waiter := some desc }) :=
          hs.symm
        have hstt : stored = true := hst.symm
        refine ⟨?_, ?_⟩
        · intro _
          rcases hcond with ⟨hd, hp, hw⟩
          exact ⟨hd, ⟨n, rfl, hp, hw⟩, hc', hinv'⟩
        · intro hstf
          rw [hstt] at hstf
          cases hstf
      · rw [if_neg hcond] at h
        injection h with hs hst
        have hc' : c' = cSemNodeUpdate c id
            (fun m => { m with descriptorDrops := m.descriptorDrops + 1 }) := hs.symm
        have hstf : stored = false := hst.symm
        refine ⟨?_, ?_⟩
        · intro hstt
          rw [hstf] at hstt
          cases hstt
        · intro _
          refine ⟨Or.inr ⟨n, rfl, hc', ?_, ?_⟩, hinv'⟩
          · by_cases hd : c.destroyed = true
            · exact Or.inl hd
            · have hdf : c.destroyed = false := by
                cases hcb : c.destroyed with
                | false => rfl
                | true => exact absurd hcb hd
              by_cases hp : n.state = .preparing
              · have hw : n.waiter ≠ none := by
                  intro hwn
                  exact hcond ⟨hdf, hp, hwn⟩
                exact Or.inr (Or.inr hw)
              · exact Or.inr (Or.inl hp)
          · intro m hm hmid
            rw [hc'] at hm
            rcases cSemNodeUpdate_mem_iff.mp hm with ⟨m0, hm0, rfl⟩
            by_cases hmi : m0.id = id
            · rw [if_pos hmi]
              have hm0n : m0 = n :=
                cNodup_map_id_eq hinv.node_nodup hm0 hnmem (by rw [hmi, hnid])
              rw [hm0n]
            · rw [if_neg hmi] at hmid
              exact absurd hmid hmi

theorem cSemCancel_accounting {c c' : CSemState} {id : NodeId}
    {ret : Option CWaitDesc}
    (hinv : CSemInv c)
    (h : cSemCancel c id = { state := c', returned := ret }) :
    (cSemNode? c id = none → c' = c ∧ ret = none) ∧
    (∀ n, cSemNode? c id = some n →
      match n.state with
      | .preparing =>
          c' = cSemNodeUpdate c id (fun m => { m with state := .cancelled }) ∧
            ret = none
      | .parked =>
          ret = n.waiter ∧
            c'.waiters =
              (if id ∈ c.waiters.nodes then c.waiters.unlink id else c.waiters) ∧
            (∃ n' ∈ c'.nodes,
              n'.id = id ∧ n'.state = .cancelled ∧ n'.waiter = none ∧
              n'.linked = false ∧ n'.ownerLockHeld = false ∧
              n'.shellRefs = n.shellRefs - 1) ∧
            CSemInv c'
      | .taken => c' = c ∧ ret = none
      | .done => c' = c ∧ ret = none
      | .cancelled => c' = c ∧ ret = none) ∧
    CSemInv c' := by
  have hinv' := cSemCancel_inv hinv h
  unfold cSemCancel at h
  cases hget : cSemNode? c id with
  | none =>
      simp only [hget] at h
      injection h with hs hret
      have hc' : c' = c := hs.symm
      have hret' : ret = none := hret.symm
      refine ⟨?_, ?_, hinv'⟩
      · intro _; exact ⟨hc', hret'⟩
      · intro n hn
        cases hn
  | some n =>
      simp only [hget] at h
      have hnmem := cSemNode?_mem hget
      have hnid := cSemNode?_id hget
      cases hstate : n.state with
      | preparing =>
          simp only [hstate] at h
          injection h with hs hret
          have hc' : c' = cSemNodeUpdate c id (fun m => { m with state := .cancelled }) :=
            hs.symm
          have hret' : ret = none := hret.symm
          refine ⟨?_, ?_, hinv'⟩
          · intro hnone; cases hnone
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            rw [hmn]
            simp only [hstate]
            exact ⟨hc', hret'⟩
      | parked =>
          simp only [hstate] at h
          let n' : CNode :=
            { n with state := .cancelled, waiter := none, linked := false,
                     ownerLockHeld := false, shellRefs := n.shellRefs - 1 }
          let waiters' := if id ∈ c.waiters.nodes then c.waiters.unlink id else c.waiters
          injection h with hs hret
          have hc' : c' =
              { c with nodes := c.nodes.map (fun m => if m.id = id then n' else m),
                       waiters := waiters' } := by
            simpa [n', waiters'] using hs.symm
          have hret' : ret = n.waiter := hret.symm
          refine ⟨?_, ?_, hinv'⟩
          · intro hnone; cases hnone
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            rw [hmn]
            simp only [hstate]
            refine ⟨hret', ?_, ?_, hinv'⟩
            · rw [hc']
            · refine ⟨n', ?_, ?_⟩
              · rw [hc']
                dsimp only
                exact List.mem_map.mpr ⟨n, hnmem, by simp [n', hnid]⟩
              · simp [n', hnid]
      | taken =>
          simp only [hstate] at h
          injection h with hs hret
          have hc' : c' = c := hs.symm
          have hret' : ret = none := hret.symm
          refine ⟨?_, ?_, hinv'⟩
          · intro hnone; cases hnone
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            rw [hmn]
            simp only [hstate]
            exact ⟨hc', hret'⟩
      | done =>
          simp only [hstate] at h
          injection h with hs hret
          have hc' : c' = c := hs.symm
          have hret' : ret = none := hret.symm
          refine ⟨?_, ?_, hinv'⟩
          · intro hnone; cases hnone
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            rw [hmn]
            simp only [hstate]
            exact ⟨hc', hret'⟩
      | cancelled =>
          simp only [hstate] at h
          injection h with hs hret
          have hc' : c' = c := hs.symm
          have hret' : ret = none := hret.symm
          refine ⟨?_, ?_, hinv'⟩
          · intro hnone; cases hnone
          · intro m hm
            have hmn : m = n := by injection hm with hEq; exact hEq.symm
            rw [hmn]
            simp only [hstate]
            exact ⟨hc', hret'⟩

theorem cSemNodeDestroy_preserves {c : CSemState} {id : NodeId}
    (hinv : CSemInv c) :
    CSemInv (cSemNodeDestroy c id) ∧
    cSemNodeDestroy (cSemNodeDestroy c id) id = cSemNodeDestroy c id :=
  ⟨cSemNodeDestroy_inv hinv, cSemNodeDestroy_idem c id⟩

theorem cSemDestroy_idempotent_drains_once {c : CSemState} (hinv : CSemInv c) :
    CSemInv (cSemDestroy c) ∧
    cSemDestroy (cSemDestroy c) = cSemDestroy c ∧
    (cSemDestroy c).destroyed = true ∧
    (cSemDestroy c).permits = 0 ∧
    (cSemDestroy c).waiters.nodes = [] ∧
    (c.destroyed = true → cSemDestroy c = c) ∧
    (c.destroyed = false → ∀ n ∈ c.nodes, n.id ∈ c.waiters.nodes →
      ∃ n' ∈ (cSemDestroy c).nodes,
        n'.id = n.id ∧ n'.state = .done ∧ n'.waiter = none ∧
        n'.detachedWaiter = none ∧ n'.linked = false ∧
        n'.shellRefs = n.shellRefs - 1 ∧
        n'.descriptorDrops = n.descriptorDrops +
          (if n.waiter.isSome then 1 else 0)) := by
  have hinvD := cSemDestroy_inv hinv
  by_cases hd : c.destroyed = true
  · have hdest : cSemDestroy c = c := by
      unfold cSemDestroy
      rw [if_pos hd]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · rw [hdest]; exact hinv
    · rw [hdest, hdest]
    · rw [hdest]; exact hd
    · rw [hdest]; exact hinv.destroyed_permits_zero hd
    · rw [hdest]; exact (hinv.destroyed_waiters_empty hd).1
    · intro _; exact hdest
    · intro hdf; rw [hd] at hdf; cases hdf
  · have hdf : c.destroyed = false := by cases hcb : c.destroyed <;> simp_all
    let d : CSemState :=
      { c with destroyed := true, permits := 0,
               waiters := c.waiters.empty,
               nodes := c.nodes.map (fun n =>
                 if n.id ∈ c.waiters.nodes then
                   { n with state := .done, waiter := none, detachedWaiter := none,
                            linked := false, ownerLockHeld := false,
                            shellRefs := n.shellRefs - 1,
                            descriptorDrops := n.descriptorDrops +
                              (if n.waiter.isSome then 1 else 0) }
                 else n) }
    have hdest : cSemDestroy c = d := by
      unfold cSemDestroy
      rw [if_neg hd]
    have hdestD : cSemDestroy d = d := by
      unfold cSemDestroy
      rw [if_pos (show d.destroyed = true from rfl)]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · exact hinvD
    · rw [hdest]
      exact hdestD
    · rw [hdest]
    · rw [hdest]
    · rw [hdest]
      simp [d, CWaiterList.empty]
    · intro hdt; exact absurd hdt hd
    · intro _ n hn hmem
      let n' : CNode :=
        { n with state := .done, waiter := none, detachedWaiter := none,
                 linked := false, ownerLockHeld := false,
                 shellRefs := n.shellRefs - 1,
                 descriptorDrops := n.descriptorDrops +
                   (if n.waiter.isSome then 1 else 0) }
      have hmem' : n' ∈ (cSemDestroy c).nodes := by
        rw [hdest]
        dsimp only [d]
        exact List.mem_map.mpr ⟨n, hn, by simp [n', hmem]⟩
      refine ⟨n', hmem', ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp [n']

theorem cSemPermitRepr_roundtrip (n : Nat) :
    cSemPermitToNat (cSemPermitRepr n) = n :=
  cSemPermitRepr_roundtrip_aux n

theorem cSemFullWidth_carry_borrow_witness :
    cSemGoodFullWidth.permits = 2 ^ 64 ∧
    cSemPermitRepr cSemGoodFullWidth.permits = { fast := 0, limbs := [1] } ∧
    cSemGoodFullWidth.ghost.initialPermits = 2 ^ 64 - 1 ∧
    cSemGoodFullWidth.ghost.released = 1 ∧
    (cSemTryAcquire cSemGoodFullWidth).ok = true ∧
    (cSemTryAcquire cSemGoodFullWidth).state.permits = 2 ^ 64 - 1 ∧
    cSemPermitRepr (cSemTryAcquire cSemGoodFullWidth).state.permits =
      { fast := 2 ^ 64 - 1, limbs := [] } ∧
    (cSemRelease (cSemNew (2 ^ 64 - 1))).state.permits = 2 ^ 64 ∧
    cSemPermitRepr (cSemRelease (cSemNew (2 ^ 64 - 1))).state.permits =
      { fast := 0, limbs := [1] } ∧
    cSemPermitRepr (2 ^ 64 + 1) = { fast := 1, limbs := [1] } := by
  decide

theorem cSem_initial_project (permits : Nat) :
    cSemProject (cSemNew permits) = SemState.initial permits := by
  rfl

theorem cSemProject_inv {c : CSemState} (hinv : CSemInv c) (hlive : cSemLive c) :
    SemInv (cSemProject c) := by
  have hdf : c.destroyed = false := by simpa [cSemLive] using hlive
  exact ⟨by simpa [cSemProject] using hinv.permit_conservation hdf⟩

private theorem cSemDestroy_always_destroyed (c : CSemState) :
    (cSemDestroy c).destroyed = true := by
  unfold cSemDestroy
  by_cases hd : c.destroyed = true
  · rw [if_pos hd]
    exact hd
  · rw [if_neg hd]

private theorem cSemStep_eq_apply {op : CSemOp} {c c' : CSemState}
    (hstep : CSemStep op c c') : c' = cSemApplyOp c op := by
  cases hstep with
  | @nodeNew c c' id h =>
      dsimp only [cSemApplyOp]
      unfold cSemNodeNew at h
      cases hget : cSemNode? c id with
      | some n => simp [hget] at h
      | none =>
          simp only [hget] at h
          injection h with hs
          rw [hs.symm]
          simp [cSemNodeNew, hget]
  | @nodeDestroy c c' id h =>
      dsimp only [cSemApplyOp]
      exact h
  | @tryAcquire c c' ok h =>
      dsimp only [cSemApplyOp]
      rw [h]
  | @tryAcquireLocked c c' ok h =>
      dsimp only [cSemApplyOp]
      rw [h]
  | @release c c' wakes h =>
      dsimp only [cSemApplyOp]
      rw [h]
  | @park c c' id outcome h =>
      dsimp only [cSemApplyOp]
      rw [h]
  | @attach c c' id desc stored h =>
      dsimp only [cSemApplyOp]
      rw [h]
  | @cancel c c' id ret h =>
      dsimp only [cSemApplyOp]
      rw [h]
  | @destroy c c' h =>
      dsimp only [cSemApplyOp]
      exact h

private theorem cSemApplyOp_destroyed_of_ne_destroy (c : CSemState) (op : CSemOp)
    (h : op ≠ .destroy) : (cSemApplyOp c op).destroyed = c.destroyed := by
  cases op with
  | nodeNew id =>
      dsimp only [cSemApplyOp]
      unfold cSemNodeNew
      cases hget : cSemNode? c id <;> simp [hget]
  | nodeDestroy id =>
      dsimp only [cSemApplyOp]
      unfold cSemNodeDestroy
      cases hget : cSemNode? c id <;> rfl
  | tryAcquire =>
      dsimp only [cSemApplyOp]
      unfold cSemTryAcquire
      by_cases hd : c.destroyed = true <;> by_cases hp : c.permits = 0 <;> simp [hd, hp]
  | tryAcquireLocked =>
      dsimp only [cSemApplyOp]
      unfold cSemTryAcquireLocked
      by_cases hd : c.destroyed = true <;> by_cases hp : c.permits = 0 <;> simp [hd, hp]
  | release =>
      dsimp only [cSemApplyOp]
      unfold cSemRelease
      by_cases hd : c.destroyed = true <;> simp [hd]
  | park id =>
      dsimp only [cSemApplyOp]
      unfold cSemPark
      by_cases hd : c.destroyed = true
      · simp [hd]
      · rw [if_neg hd]
        cases hget : cSemNode? c id with
        | none => simp [hget]
        | some n =>
            simp only [hget]
            by_cases hn : n.state ≠ .preparing
            · simp [hn]
            · simp only [if_neg hn]
              by_cases hp : c.permits = 0
              · simp [hp]
              · simp [hp]
  | attach id desc =>
      dsimp only [cSemApplyOp]
      unfold cSemAttach
      cases hget : cSemNode? c id with
      | none => simp [hget]
      | some n =>
          simp only [hget]
          by_cases hcond : c.destroyed = false ∧ n.state = .preparing ∧ n.waiter = none
          · simp [hcond, cSemNodeUpdate]
          · simp [hcond, cSemNodeUpdate]
  | cancel id =>
      dsimp only [cSemApplyOp]
      unfold cSemCancel
      cases hget : cSemNode? c id with
      | none => simp [hget]
      | some n =>
          simp only [hget]
          cases hstate : n.state <;> simp [hstate, cSemNodeUpdate]
  | destroy =>
      exact absurd rfl h

private theorem cSemStep_live_prev {op : CSemOp} {c c' : CSemState}
    (hstep : CSemStep op c c') (hlive : cSemLive c') : cSemLive c := by
  have hdf' : c'.destroyed = false := by simpa [cSemLive] using hlive
  by_cases hdop : op = .destroy
  · subst op
    cases hstep with
    | destroy h =>
        rw [h] at hdf'
        have hdt : (cSemDestroy c).destroyed = true := cSemDestroy_always_destroyed c
        rw [hdt] at hdf'
        cases hdf'
  · have hc' := cSemStep_eq_apply hstep
    rw [hc'] at hdf'
    rw [cSemApplyOp_destroyed_of_ne_destroy c op hdop] at hdf'
    simpa [cSemLive] using hdf'

theorem cSem_step_refines {op : CSemOp} {c c' : CSemState}
    (hinv : CSemInv c) (hlive : cSemLive c) (hnd : op ≠ .destroy)
    (hstep : CSemStep op c c') :
    CSemInv c' ∧
    (match op with
      | .tryAcquire =>
          cSemProject c' = (SemState.acquire (cSemProject c)).1 ∧
            (cSemTryAcquire c).ok = (SemState.acquire (cSemProject c)).2
      | .tryAcquireLocked =>
          cSemProject c' = (SemState.acquire (cSemProject c)).1 ∧
            (cSemTryAcquireLocked c).ok = (SemState.acquire (cSemProject c)).2
      | .release =>
          cSemProject c' = SemState.release (cSemProject c)
      | .nodeNew _ | .nodeDestroy _ | .attach _ _ | .cancel _ =>
          cSemProject c' = cSemProject c
      | .park id =>
          match (cSemPark c id).outcome with
          | .served =>
              cSemProject c' = (SemState.acquire (cSemProject c)).1 ∧
                (SemState.acquire (cSemProject c)).2 = true
          | .parked => cSemProject c' = cSemProject c
          | .refused => cSemProject c' = cSemProject c
      | .destroy => False) := by
  have hdf : c.destroyed = false := by simpa [cSemLive] using hlive
  cases hstep with
  | @nodeNew c c' id hnew =>
      dsimp only
      have hinv' := cSemNodeNew_inv hinv hnew
      refine ⟨hinv', ?_⟩
      unfold cSemNodeNew at hnew
      cases hget : cSemNode? c id with
      | some n => simp [hget] at hnew
      | none =>
          simp only [hget] at hnew
          injection hnew with hs
          rw [hs.symm]
          unfold cSemProject
          rfl
  | @nodeDestroy c c' id h =>
      dsimp only
      have hc' : c' = cSemNodeDestroy c id := h
      rw [hc']
      refine ⟨cSemNodeDestroy_inv hinv, ?_⟩
      unfold cSemProject cSemNodeDestroy
      cases hget : cSemNode? c id <;> rfl
  | @tryAcquire c c' ok h =>
      dsimp only
      have hinv' := cSemTryAcquire_inv hinv h
      have hacc := cSemTryAcquire_accounting hinv h
      refine ⟨hinv', ?_⟩
      by_cases hp : c.permits = 0
      · have hzero := hacc.2.1 hdf hp
        have hc' : c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } :=
          hzero.1
        have hok : ok = false := hzero.2.1
        refine ⟨?_, ?_⟩
        · rw [hc']
          unfold cSemProject SemState.acquire
          simp [hp]
        · have hokEq : (cSemTryAcquire c).ok = ok := by rw [h]
          rw [hokEq, hok]
          unfold cSemProject SemState.acquire
          simp [hp]
      · have hpos : 0 < c.permits := by omega
        have hposAcc := hacc.2.2 hdf hpos
        have hc' : c' = { c with permits := c.permits - 1,
                                  ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } := by
          unfold cSemTryAcquire at h
          rw [if_neg (by rw [hdf]; decide)] at h
          rw [if_neg hp] at h
          injection h with hs _
          exact hs.symm
        have hok : ok = true := hposAcc.1
        refine ⟨?_, ?_⟩
        · rw [hc']
          unfold cSemProject SemState.acquire
          simp [hpos]
        · have hokEq : (cSemTryAcquire c).ok = ok := by rw [h]
          rw [hokEq, hok]
          unfold cSemProject SemState.acquire
          simp [hpos]
  | @tryAcquireLocked c c' ok h =>
      dsimp only
      have hinv' := cSemTryAcquireLocked_inv hinv h
      have hacc := cSemTryAcquireLocked_accounting hinv h
      refine ⟨hinv', ?_⟩
      by_cases hp : c.permits = 0
      · have hzero := hacc.2.1 hdf hp
        have hc' : c' = { c with ghost := { c.ghost with blocked := c.ghost.blocked + 1 } } :=
          hzero.1
        have hok : ok = false := hzero.2.1
        refine ⟨?_, ?_⟩
        · rw [hc']
          unfold cSemProject SemState.acquire
          simp [hp]
        · have hokEq : (cSemTryAcquireLocked c).ok = ok := by rw [h]
          rw [hokEq, hok]
          unfold cSemProject SemState.acquire
          simp [hp]
      · have hpos : 0 < c.permits := by omega
        have hposAcc := hacc.2.2 hdf hpos
        have hc' : c' = { c with permits := c.permits - 1,
                                  ghost := { c.ghost with acquired := c.ghost.acquired + 1 } } := by
          unfold cSemTryAcquireLocked at h
          rw [if_neg (by rw [hdf]; decide)] at h
          rw [if_neg hp] at h
          injection h with hs _
          exact hs.symm
        have hok : ok = true := hposAcc.1
        refine ⟨?_, ?_⟩
        · rw [hc']
          unfold cSemProject SemState.acquire
          simp [hpos]
        · have hokEq : (cSemTryAcquireLocked c).ok = ok := by rw [h]
          rw [hokEq, hok]
          unfold cSemProject SemState.acquire
          simp [hpos]
  | @release c c' wakes h =>
      dsimp only
      have hinv' := cSemRelease_inv hinv h
      refine ⟨hinv', ?_⟩
      have hc' : c' = { c with permits := c.permits + 1,
                               waiters := c.waiters.empty,
                               nodes := c.nodes.map (fun n =>
                                 if n.id ∈ c.waiters.nodes then cSemDetachWaiterNode n else n),
                               ghost := { c.ghost with released := c.ghost.released + 1 } } := by
        unfold cSemRelease at h
        rw [if_neg (by rw [hdf]; decide)] at h
        dsimp only at h
        injection h with hs _
        exact hs.symm
      rw [hc']
      unfold cSemProject SemState.release
      rfl
  | @attach c c' id desc stored h =>
      dsimp only
      have hinv' := cSemAttach_inv hinv h
      refine ⟨hinv', ?_⟩
      unfold cSemAttach at h
      cases hget : cSemNode? c id with
      | none =>
          simp only [hget] at h
          injection h with hs _
          rw [hs.symm]
      | some n =>
          simp only [hget] at h
          by_cases hcond : c.destroyed = false ∧ n.state = .preparing ∧ n.waiter = none
          · rw [if_pos hcond] at h
            injection h with hs _
            rw [hs.symm]
            unfold cSemProject cSemNodeUpdate
            rfl
          · rw [if_neg hcond] at h
            injection h with hs _
            rw [hs.symm]
            unfold cSemProject cSemNodeUpdate
            rfl
  | @cancel c c' id ret h =>
      dsimp only
      have hinv' := cSemCancel_inv hinv h
      refine ⟨hinv', ?_⟩
      unfold cSemCancel at h
      cases hget : cSemNode? c id with
      | none =>
          simp only [hget] at h
          injection h with hs _
          rw [hs.symm]
      | some n =>
          simp only [hget] at h
          cases hstate : n.state with
          | preparing =>
              simp only [hstate] at h
              injection h with hs _
              rw [hs.symm]
              unfold cSemProject cSemNodeUpdate
              rfl
          | parked =>
              simp only [hstate] at h
              injection h with hs _
              rw [hs.symm]
              unfold cSemProject
              rfl
          | taken =>
              simp only [hstate] at h
              injection h with hs _
              rw [hs.symm]
          | done =>
              simp only [hstate] at h
              injection h with hs _
              rw [hs.symm]
          | cancelled =>
              simp only [hstate] at h
              injection h with hs _
              rw [hs.symm]
  | @park c c' id outcome h =>
      dsimp only
      have hinv' := cSemPark_inv hinv h
      have hacc := cSemPark_accounting hinv h
      have houtval : (cSemPark c id).outcome = outcome := by rw [h]
      refine ⟨hinv', ?_⟩
      rw [houtval]
      cases outcome with
      | served =>
          dsimp only
          have hserved := hacc.2.2 rfl
          have hpos : 0 < c.permits := hserved.2.1
          have hc' := cSemPark_served_eq h rfl
          refine ⟨?_, ?_⟩
          · rw [hc']
            unfold cSemProject SemState.acquire
            simp [hpos]
          · unfold cSemProject SemState.acquire
            simp [hpos]
      | parked =>
          dsimp only
          have hc' := cSemPark_parked_eq h rfl
          rw [hc']
          unfold cSemProject
          rfl
      | refused =>
          dsimp only
          have href := hacc.1 rfl
          rw [href.1]
  | @destroy c c' h =>
      exact (hnd rfl).elim

theorem cSem_reachable_refines {c : CSemState} (hreach : CSemReachable c)
    (hlive : cSemLive c) : SemReachable (cSemProject c) := by
  revert hlive
  induction hreach with
  | init permits =>
      intro _
      rw [cSem_initial_project]
      exact SemReachable.init permits
  | @step op c0 c1 hprev hstep ih =>
      intro hlive1
      have hlive0 : cSemLive c0 := cSemStep_live_prev hstep hlive1
      have hreachProj : SemReachable (cSemProject c0) := ih hlive0
      have hinv0 : CSemInv c0 := cSemReachable_inv hprev
      have hnd : op ≠ .destroy := by
        intro hEq
        have hdf1 : c1.destroyed = false := by simpa [cSemLive] using hlive1
        have hc' := cSemStep_eq_apply hstep
        rw [hc', hEq] at hdf1
        have hdt : (cSemApplyOp c0 .destroy).destroyed = true :=
          cSemDestroy_always_destroyed c0
        rw [hdt] at hdf1
        cases hdf1
      have hstepRef := cSem_step_refines hinv0 hlive0 hnd hstep
      have hinv1 := hstepRef.1
      have hmatch := hstepRef.2
      cases op with
      | tryAcquire =>
          dsimp only at hmatch
          rw [hmatch.1]
          exact SemReachable.acquire hreachProj
      | tryAcquireLocked =>
          dsimp only at hmatch
          rw [hmatch.1]
          exact SemReachable.acquire hreachProj
      | release =>
          dsimp only at hmatch
          rw [hmatch]
          exact SemReachable.release hreachProj
      | nodeNew id =>
          dsimp only at hmatch
          rw [hmatch]
          exact hreachProj
      | nodeDestroy id =>
          dsimp only at hmatch
          rw [hmatch]
          exact hreachProj
      | attach id desc =>
          dsimp only at hmatch
          rw [hmatch]
          exact hreachProj
      | cancel id =>
          dsimp only at hmatch
          rw [hmatch]
          exact hreachProj
      | park id =>
          dsimp only at hmatch
          cases hout : (cSemPark c0 id).outcome with
          | served =>
              have hm := hmatch
              rw [hout] at hm
              dsimp only at hm
              rw [hm.1]
              exact SemReachable.acquire hreachProj
          | parked =>
              have hm := hmatch
              rw [hout] at hm
              dsimp only at hm
              rw [hm]
              exact hreachProj
          | refused =>
              have hm := hmatch
              rw [hout] at hm
              dsimp only at hm
              rw [hm]
              exact hreachProj
      | destroy =>
          exact absurd rfl hnd

private theorem cSemGoodEmpty_reachable : CSemReachable cSemGoodEmpty := by
  change CSemReachable (cSemNew 0)
  exact CSemReachable.init 0

private theorem cSemGoodAcquired_reachable : CSemReachable cSemGoodAcquired := by
  let c1 := cSemRun (cSemNew 1) [.tryAcquire]
  have hs : CSemStep .tryAcquire (cSemNew 1) c1 :=
    CSemStep.tryAcquire (ok := true) (by
      dsimp only [c1, cSemRun, cSemApplyOp, cSemTryAcquire]
      decide)
  have r := CSemReachable.step (CSemReachable.init 1) hs
  change CSemReachable c1
  exact r

private theorem cSemGoodParked_reachable : CSemReachable cSemGoodParked := by
  let c0 := cSemNew 0
  let c1 := cSemRun c0 [.nodeNew (NodeId.mk 0)]
  let c2 := cSemRun c0 [.nodeNew (NodeId.mk 0),
                        .attach (NodeId.mk 0) (cSemDesc 0)]
  let c3 := cSemRun c0 [.nodeNew (NodeId.mk 0),
                        .attach (NodeId.mk 0) (cSemDesc 0),
                        .park (NodeId.mk 0)]
  have hs1 : CSemStep (.nodeNew (NodeId.mk 0)) c0 c1 := by
    apply CSemStep.nodeNew
    dsimp only [c0, c1, cSemRun, cSemApplyOp, cSemNodeNew]
    decide
  have hs2 : CSemStep (.attach (NodeId.mk 0) (cSemDesc 0)) c1 c2 := by
    apply CSemStep.attach (stored := true)
    dsimp only [c1, c2, cSemRun, cSemApplyOp]
    decide
  have hs3 : CSemStep (.park (NodeId.mk 0)) c2 c3 := by
    apply CSemStep.park (outcome := .parked)
    dsimp only [c2, c3, cSemRun, cSemApplyOp]
    decide
  have r1 := CSemReachable.step (CSemReachable.init 0) hs1
  have r2 := CSemReachable.step r1 hs2
  have r3 := CSemReachable.step r2 hs3
  change CSemReachable c3
  exact r3

private theorem cSemGoodServedPark_reachable : CSemReachable cSemGoodServedPark := by
  let c0 := cSemNew 1
  let c1 := cSemRun c0 [.nodeNew (NodeId.mk 0)]
  let c2 := cSemRun c0 [.nodeNew (NodeId.mk 0),
                        .attach (NodeId.mk 0) (cSemDesc 0)]
  let c3 := cSemRun c0 [.nodeNew (NodeId.mk 0),
                        .attach (NodeId.mk 0) (cSemDesc 0),
                        .park (NodeId.mk 0)]
  have hs1 : CSemStep (.nodeNew (NodeId.mk 0)) c0 c1 := by
    apply CSemStep.nodeNew
    dsimp only [c0, c1, cSemRun, cSemApplyOp, cSemNodeNew]
    decide
  have hs2 : CSemStep (.attach (NodeId.mk 0) (cSemDesc 0)) c1 c2 := by
    apply CSemStep.attach (stored := true)
    dsimp only [c1, c2, cSemRun, cSemApplyOp]
    decide
  have hs3 : CSemStep (.park (NodeId.mk 0)) c2 c3 := by
    apply CSemStep.park (outcome := .served)
    dsimp only [c2, c3, cSemRun, cSemApplyOp]
    decide
  have r1 := CSemReachable.step (CSemReachable.init 1) hs1
  have r2 := CSemReachable.step r1 hs2
  have r3 := CSemReachable.step r2 hs3
  change CSemReachable c3
  exact r3

private theorem cSemGoodReleasedWake_reachable : CSemReachable cSemGoodReleasedWake := by
  have hs : CSemStep .release cSemGoodParked cSemGoodReleasedWake :=
    CSemStep.release (wakes := cSemReleaseWakes cSemGoodParked) (by
      dsimp only [cSemGoodReleasedWake, cSemGoodParked, cSemRun, cSemApplyOp]
      decide)
  exact CSemReachable.step cSemGoodParked_reachable hs

private theorem cSemGoodDestroyed_reachable : CSemReachable cSemGoodDestroyed := by
  have hs : CSemStep .destroy cSemGoodParked cSemGoodDestroyed :=
    CSemStep.destroy (by
      dsimp only [cSemGoodDestroyed, cSemGoodParked, cSemRun, cSemApplyOp])
  exact CSemReachable.step cSemGoodParked_reachable hs

private theorem cSemGoodFullWidth_reachable : CSemReachable cSemGoodFullWidth := by
  let c0 := cSemNew (2 ^ 64 - 1)
  let c1 := cSemRun c0 [.release]
  have hs : CSemStep .release c0 c1 :=
    CSemStep.release (wakes := cSemReleaseWakes c0) (by
      dsimp only [c0, c1, cSemRun, cSemApplyOp]
      decide)
  change CSemReachable c1
  exact CSemReachable.step (CSemReachable.init (2 ^ 64 - 1)) hs

private theorem cSemGoodMutexIdle_reachable : CSemReachable cSemGoodMutexIdle := by
  change CSemReachable (cSemNew 1)
  exact CSemReachable.init 1

private theorem cSemGoodMutexHeld_reachable : CSemReachable cSemGoodMutexHeld := by
  change CSemReachable cSemGoodAcquired
  exact cSemGoodAcquired_reachable

private theorem cSemGoodMutexMatched_reachable : CSemReachable cSemGoodMutexMatched := by
  let c0 := cSemNew 1
  let c1 := cSemRun c0 [.tryAcquire]
  let c2 := cSemRun c0 [.tryAcquire, .release]
  have hs1 : CSemStep .tryAcquire c0 c1 :=
    CSemStep.tryAcquire (ok := true) (by
      dsimp only [c0, c1, cSemRun, cSemApplyOp, cSemTryAcquire]
      decide)
  have hs2 : CSemStep .release c1 c2 :=
    CSemStep.release (wakes := cSemReleaseWakes c1) (by
      dsimp only [c1, c2, cSemRun, cSemApplyOp]
      decide)
  have r1 := CSemReachable.step (CSemReachable.init 1) hs1
  have r2 := CSemReachable.step r1 hs2
  change CSemReachable c2
  exact r2

private theorem cSemGoodMutexUnmatchedRelease_reachable :
    CSemReachable cSemGoodMutexUnmatchedRelease := by
  let c0 := cSemNew 1
  let c1 := cSemRun c0 [.release]
  have hs : CSemStep .release c0 c1 :=
    CSemStep.release (wakes := cSemReleaseWakes c0) (by
      dsimp only [c0, c1, cSemRun, cSemApplyOp]
      decide)
  change CSemReachable c1
  exact CSemReachable.step (CSemReachable.init 1) hs

private theorem cSemGoodMutexUnmatchedTwoAcquires_reachable :
    CSemReachable cSemGoodMutexUnmatchedTwoAcquires := by
  let c0 := cSemNew 1
  let c1 := cSemRun c0 [.release]
  let c2 := cSemRun c0 [.release, .tryAcquire]
  let c3 := cSemRun c0 [.release, .tryAcquire, .tryAcquire]
  have hs1 : CSemStep .release c0 c1 :=
    CSemStep.release (wakes := cSemReleaseWakes c0) (by
      dsimp only [c0, c1, cSemRun, cSemApplyOp]
      decide)
  have hs2 : CSemStep .tryAcquire c1 c2 :=
    CSemStep.tryAcquire (ok := true) (by
      dsimp only [c1, c2, cSemRun, cSemApplyOp, cSemTryAcquire]
      decide)
  have hs3 : CSemStep .tryAcquire c2 c3 :=
    CSemStep.tryAcquire (ok := true) (by
      dsimp only [c2, c3, cSemRun, cSemApplyOp, cSemTryAcquire]
      decide)
  have r1 := CSemReachable.step (CSemReachable.init 1) hs1
  have r2 := CSemReachable.step r1 hs2
  have r3 := CSemReachable.step r2 hs3
  change CSemReachable c3
  exact r3

theorem cSemMutex_net_count_bound {c : CSemState}
    (hreach : CSemReachable c) (hslice : cSemMutexSlice c)
    (hmatched : c.ghost.released ≤ c.ghost.acquired) :
    c.permits ≤ 1 ∧ cSemOutstanding c ≤ 1 ∧
      (cSemProject c).permits ≤ 1 ∧ (cSemProject c).outstanding ≤ 1 := by
  have hinv := cSemReachable_inv hreach
  have hcons := hinv.permit_conservation hslice.2
  have hone : c.ghost.initialPermits = 1 := hslice.1
  unfold cSemOutstanding cSemProject SemState.outstanding
  dsimp only
  omega

theorem cSemMutex_matched_witness :
    CSemReachable cSemGoodMutexMatched ∧
    cSemMutexSlice cSemGoodMutexMatched ∧
    CSemInv cSemGoodMutexMatched ∧
    cSemGoodMutexMatched.permits = 1 ∧
    cSemGoodMutexMatched.ghost.acquired = 1 ∧
    cSemGoodMutexMatched.ghost.released = 1 ∧
    cSemOutstanding cSemGoodMutexMatched = 0 := by
  have hreach := cSemGoodMutexMatched_reachable
  have hinv := cSemReachable_inv hreach
  refine ⟨hreach, ?_, hinv, ?_, ?_, ?_, ?_⟩ <;> decide

theorem cSemMutex_unmatched_release_witness :
    CSemReachable cSemGoodMutexUnmatchedRelease ∧
    cSemMutexSlice cSemGoodMutexUnmatchedRelease ∧
    CSemInv cSemGoodMutexUnmatchedRelease ∧
    cSemGoodMutexUnmatchedRelease.permits = 2 ∧
    cSemGoodMutexUnmatchedRelease.ghost.acquired = 0 ∧
    cSemGoodMutexUnmatchedRelease.ghost.released = 1 ∧
    ¬ (cSemGoodMutexUnmatchedRelease.permits ≤ 1) := by
  have hreach := cSemGoodMutexUnmatchedRelease_reachable
  have hinv := cSemReachable_inv hreach
  refine ⟨hreach, ?_, hinv, ?_, ?_, ?_, ?_⟩ <;> decide

theorem cSemMutex_unmatched_release_two_acquires_witness :
    CSemReachable cSemGoodMutexUnmatchedTwoAcquires ∧
    cSemMutexSlice cSemGoodMutexUnmatchedTwoAcquires ∧
    CSemInv cSemGoodMutexUnmatchedTwoAcquires ∧
    cSemGoodMutexUnmatchedTwoAcquires.permits = 0 ∧
    cSemGoodMutexUnmatchedTwoAcquires.ghost.acquired = 2 ∧
    cSemGoodMutexUnmatchedTwoAcquires.ghost.released = 1 ∧
    cSemOutstanding cSemGoodMutexUnmatchedTwoAcquires = 1 := by
  have hreach := cSemGoodMutexUnmatchedTwoAcquires_reachable
  have hinv := cSemReachable_inv hreach
  refine ⟨hreach, ?_, hinv, ?_, ?_, ?_, ?_⟩ <;> decide

theorem cSemGoodStates_reachable_and_inv :
    CSemReachable cSemGoodEmpty ∧ CSemInv cSemGoodEmpty ∧
    CSemReachable cSemGoodAcquired ∧ CSemInv cSemGoodAcquired ∧
    CSemReachable cSemGoodParked ∧ CSemInv cSemGoodParked ∧
    CSemReachable cSemGoodServedPark ∧ CSemInv cSemGoodServedPark ∧
    CSemReachable cSemGoodReleasedWake ∧ CSemInv cSemGoodReleasedWake ∧
    CSemReachable cSemGoodDestroyed ∧ CSemInv cSemGoodDestroyed ∧
    CSemReachable cSemGoodFullWidth ∧ CSemInv cSemGoodFullWidth ∧
    CSemReachable cSemGoodMutexIdle ∧ CSemInv cSemGoodMutexIdle ∧
    CSemReachable cSemGoodMutexHeld ∧ CSemInv cSemGoodMutexHeld ∧
    CSemReachable cSemGoodMutexMatched ∧ CSemInv cSemGoodMutexMatched ∧
    CSemReachable cSemGoodMutexUnmatchedRelease ∧
      CSemInv cSemGoodMutexUnmatchedRelease ∧
    CSemReachable cSemGoodMutexUnmatchedTwoAcquires ∧
      CSemInv cSemGoodMutexUnmatchedTwoAcquires := by
  exact ⟨cSemGoodEmpty_reachable, cSemReachable_inv cSemGoodEmpty_reachable,
    cSemGoodAcquired_reachable, cSemReachable_inv cSemGoodAcquired_reachable,
    cSemGoodParked_reachable, cSemReachable_inv cSemGoodParked_reachable,
    cSemGoodServedPark_reachable, cSemReachable_inv cSemGoodServedPark_reachable,
    cSemGoodReleasedWake_reachable, cSemReachable_inv cSemGoodReleasedWake_reachable,
    cSemGoodDestroyed_reachable, cSemReachable_inv cSemGoodDestroyed_reachable,
    cSemGoodFullWidth_reachable, cSemReachable_inv cSemGoodFullWidth_reachable,
    cSemGoodMutexIdle_reachable, cSemReachable_inv cSemGoodMutexIdle_reachable,
    cSemGoodMutexHeld_reachable, cSemReachable_inv cSemGoodMutexHeld_reachable,
    cSemGoodMutexMatched_reachable, cSemReachable_inv cSemGoodMutexMatched_reachable,
    cSemGoodMutexUnmatchedRelease_reachable,
      cSemReachable_inv cSemGoodMutexUnmatchedRelease_reachable,
    cSemGoodMutexUnmatchedTwoAcquires_reachable,
      cSemReachable_inv cSemGoodMutexUnmatchedTwoAcquires_reachable⟩

theorem cSemGoodState_shapes :
    cSemGoodEmpty.destroyed = false ∧ cSemGoodEmpty.permits = 0 ∧
    cSemGoodAcquired.permits = 0 ∧ cSemGoodAcquired.ghost.acquired = 1 ∧
    cSemGoodParked.permits = 0 ∧ cSemGoodParked.waiters.kind = .waiters ∧
    cSemGoodParked.waiters.nodes = [NodeId.mk 0] ∧
    (∃ n ∈ cSemGoodParked.nodes,
      n.id = NodeId.mk 0 ∧ n.state = .parked ∧ n.linked = true ∧
      n.ownerLockHeld = true ∧ n.shellRefs = 2 ∧
      n.waiter = some (cSemDesc 0)) ∧
    cSemGoodServedPark.permits = 0 ∧ cSemGoodServedPark.ghost.acquired = 1 ∧
    (∃ n ∈ cSemGoodServedPark.nodes,
      n.id = NodeId.mk 0 ∧ n.state = .preparing ∧ n.linked = false ∧
      n.shellRefs = 1 ∧ n.waiter = some (cSemDesc 0)) ∧
    cSemGoodReleasedWake.permits = 1 ∧ cSemGoodReleasedWake.ghost.released = 1 ∧
    cSemGoodReleasedWake.waiters.nodes = [] ∧
    (∃ n ∈ cSemGoodReleasedWake.nodes,
      n.id = NodeId.mk 0 ∧ n.state = .taken ∧ n.waiter = none ∧
      n.detachedWaiter = none ∧ n.linked = false ∧ n.shellRefs = 1) ∧
    cSemGoodDestroyed.destroyed = true ∧ cSemGoodDestroyed.permits = 0 ∧
    cSemGoodDestroyed.waiters.nodes = [] ∧
    (∃ n ∈ cSemGoodDestroyed.nodes,
      n.id = NodeId.mk 0 ∧ n.state = .done ∧ n.waiter = none ∧
      n.shellRefs = 1 ∧ n.descriptorDrops = 1) ∧
    cSemGoodFullWidth.permits = 2 ^ 64 := by
  refine ⟨by decide, by decide, by decide, by decide, by decide, by decide, by decide,
    ?_, by decide, by decide, ?_, by decide, by decide, by decide, ?_,
    by decide, by decide, by decide, ?_, by decide⟩
  · refine ⟨({ id := NodeId.mk 0, state := .parked,
                waiter := some (cSemDesc 0), detachedWaiter := none,
                linked := true, ownerLockHeld := true,
                shellRefs := 2, descriptorDrops := 0 } : CNode), ?_, ?_⟩
    · decide
    · decide
  · refine ⟨({ id := NodeId.mk 0, state := .preparing,
                waiter := some (cSemDesc 0), detachedWaiter := none,
                linked := false, ownerLockHeld := false,
                shellRefs := 1, descriptorDrops := 0 } : CNode), ?_, ?_⟩
    · decide
    · decide
  · refine ⟨({ id := NodeId.mk 0, state := .taken,
                waiter := none, detachedWaiter := none,
                linked := false, ownerLockHeld := false,
                shellRefs := 1, descriptorDrops := 0 } : CNode), ?_, ?_⟩
    · decide
    · decide
  · refine ⟨({ id := NodeId.mk 0, state := .done,
                waiter := none, detachedWaiter := none,
                linked := false, ownerLockHeld := false,
                shellRefs := 1, descriptorDrops := 1 } : CNode), ?_, ?_⟩
    · decide
    · decide

theorem cSemMutants_rejected :
    ¬ CSemInv (cSemMutTruncatePermits cSemGoodFullWidth) ∧
    ¬ CSemInv (cSemMutAccounting cSemGoodAcquired) ∧
    ¬ CSemInv (cSemMutDestroyedPermits cSemGoodDestroyed) ∧
    ¬ CSemInv (cSemMutDestroyedWaiters cSemGoodParked) ∧
    ¬ CSemInv (cSemMutDropWaiters cSemGoodParked) ∧
    ¬ CSemInv (cSemMutReleaseKeepsWaiters cSemGoodParked) ∧
    ¬ CSemInv (cSemMutDoubleShellRelease cSemGoodParked) ∧
    ¬ CSemInv (cSemMutWaiterOnDone cSemGoodDestroyed) ∧
    ¬ CSemInv (cSemMutBothDescriptors cSemGoodParked) ∧
    CSemInv cSemGoodFullWidth ∧ CSemInv cSemGoodAcquired ∧
    CSemInv cSemGoodDestroyed ∧ CSemInv cSemGoodParked := by
  decide

end LeanInCoreProofs.Model.SyncCoreConcrete

end
