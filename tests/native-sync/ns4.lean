module

public import LeanIn.Task.Sync

/-!
# NS4 — public Task.Sync surface preservation

A downstream consumer importing only `LeanIn.Task.Sync` checks that every preserved public type and
operation keeps its exact signature and typed outcomes: `Channel` and its operations, `SendResult` and
`RecvResult`, `Semaphore`, `Mutex` and `WaitGroup`. Compilation of this file is the scenario's positive
control; the representation-internal names are probed separately by the contract script and must be refused.
-/

namespace NativeSyncNs4

private abbrev Async (α : Type) := LeanIn.Task.Async α
private abbrev Item := LeanIn.Task.Item
private abbrev Channel (α : Type) := LeanIn.Task.Sync.Channel α
private abbrev SendResult := LeanIn.Task.Sync.SendResult
private abbrev RecvResult (α : Type) := LeanIn.Task.Sync.RecvResult α
private abbrev Semaphore := LeanIn.Task.Sync.Semaphore
private abbrev Mutex := LeanIn.Task.Sync.Mutex
private abbrev WaitGroup := LeanIn.Task.Sync.WaitGroup
private abbrev Push := Item → BaseIO Unit

private def channelNew (α : Type) (cap : Nat) : IO (Channel α) :=
  LeanIn.Task.Sync.Channel.new α cap

private def channelSend {α : Type} (c : Channel α) (v : α) : Async SendResult :=
  LeanIn.Task.Sync.Channel.send c v

private def channelTrySend {α : Type} (c : Channel α) (v : α) (push : Push) : IO SendResult :=
  LeanIn.Task.Sync.Channel.trySend c v push

private def channelRecv {α : Type} (c : Channel α) : Async (RecvResult α) :=
  LeanIn.Task.Sync.Channel.recv c

private def channelTryRecv {α : Type} (c : Channel α) (push : Push) : IO (RecvResult α) :=
  LeanIn.Task.Sync.Channel.tryRecv c push

private def channelDrain {α : Type} (c : Channel α) : Async (List α) :=
  LeanIn.Task.Sync.Channel.drain c

private def channelClose {α : Type} (c : Channel α) : IO Unit :=
  LeanIn.Task.Sync.Channel.close c

private def sendConstructors : List SendResult :=
  [.sent, .full, .closed]

private def sendBEq (a b : SendResult) : Bool := a == b
private def sendDecide (a b : SendResult) : Decidable (a = b) := inferInstance
private def sendRepr (r : SendResult) : String := toString (repr r)

private def recvConstructors {α : Type} (v : α) : List (RecvResult α) :=
  [.value v, .empty, .closed]

private def recvBEq {α : Type} [BEq α] (a b : RecvResult α) : Bool := a == b
private def recvRepr {α : Type} [Repr α] (r : RecvResult α) : String := toString (repr r)

private def semaphoreNew (permits : Nat) : IO Semaphore :=
  LeanIn.Task.Sync.Semaphore.new permits

private def semaphoreAcquire (s : Semaphore) : Async Unit :=
  LeanIn.Task.Sync.Semaphore.acquire s

private def semaphoreTryAcquire (s : Semaphore) : IO Bool :=
  LeanIn.Task.Sync.Semaphore.tryAcquire s

private def semaphoreRelease (s : Semaphore) (push : Push) : IO Unit :=
  LeanIn.Task.Sync.Semaphore.release s push

private def mutexNew : IO Mutex :=
  LeanIn.Task.Sync.Mutex.new

private def mutexLock (m : Mutex) : Async Unit :=
  LeanIn.Task.Sync.Mutex.lock m

private def mutexUnlock (m : Mutex) (push : Push) : IO Unit :=
  LeanIn.Task.Sync.Mutex.unlock m push

private def mutexTryLock (m : Mutex) : IO Bool :=
  LeanIn.Task.Sync.Mutex.tryLock m

private def waitGroupNew : IO WaitGroup :=
  LeanIn.Task.Sync.WaitGroup.new

private def waitGroupAdd (wg : WaitGroup) (n : Nat) : IO Unit :=
  LeanIn.Task.Sync.WaitGroup.add wg n

private def waitGroupAddDefault (wg : WaitGroup) : IO Unit :=
  LeanIn.Task.Sync.WaitGroup.add wg

private def waitGroupDone (wg : WaitGroup) : IO Unit :=
  LeanIn.Task.Sync.WaitGroup.done wg

private def waitGroupWait (wg : WaitGroup) : Async Unit :=
  LeanIn.Task.Sync.WaitGroup.wait wg

private def waitGroupPending (wg : WaitGroup) : IO Nat :=
  LeanIn.Task.Sync.WaitGroup.pending wg

private def channelIdentity {α : Type} (c : Channel α) : Channel α := c

end NativeSyncNs4
