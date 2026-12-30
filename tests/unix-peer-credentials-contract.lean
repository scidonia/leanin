import LeanIn
import LeanIn.Net.Pipe
import LeanIn.Net.Unix

open LeanIn

namespace UpcContract

/-! ## Record helpers -/

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-- Await a credential query as its `Except` value inside the driver's `IO.Error` channel. -/
private def awaitCred
    (a : LeanIn.Task.EAsync LeanIn.Net.Unix.PeerCredentialsError
      LeanIn.Net.Unix.PeerCredentials) :
    LeanIn.Task.EAsync IO.Error
      (Except LeanIn.Net.Unix.PeerCredentialsError LeanIn.Net.Unix.PeerCredentials) :=
  ⟨fun k ctx => a.step (fun v ctx' => k (.ok v) ctx') ctx⟩

private def addField (fields : IO.Ref (List String)) (field : String) : IO Unit :=
  fields.modify (fun fs => fs ++ [field])

private def addFields (fields : IO.Ref (List String)) (more : List String) : IO Unit :=
  fields.modify (fun fs => fs ++ more)

private def addFailure (fields : IO.Ref (List String)) (detail : String) : IO Unit := do
  let fs ← fields.get
  unless fs.any (fun f => f.startsWith "failure=") do
    addField fields s!"failure={detail}"

private def credKey (p : String) (cap low : String) : String :=
  if p.isEmpty then low else p ++ cap

private def outcomeFields (p : String)
    (r : Except LeanIn.Net.Unix.PeerCredentialsError LeanIn.Net.Unix.PeerCredentials) :
    List String :=
  let kc := credKey p "Cred" "cred"
  let ku := credKey p "Uid" "uid"
  let kg := credKey p "Gid" "gid"
  let kp := credKey p "Pid" "pid"
  let ka := credKey p "Cause" "cause"
  match r with
  | .ok c =>
      [s!"{kc}=ok", s!"{ku}={c.uid.toNat}", s!"{kg}={c.gid.toNat}",
       s!"{kp}={c.pid.toNat}", s!"{ka}=none"]
  | .error .unsupported =>
      [s!"{kc}=unsupported", s!"{ku}=none", s!"{kg}=none", s!"{kp}=none",
       s!"{ka}=none"]
  | .error (.unavailable cause) =>
      [s!"{kc}=unavailable", s!"{ku}=none", s!"{kg}=none", s!"{kp}=none",
       s!"{ka}={oneLine cause}"]

private def missingOutcomeFields (p : String) : List String :=
  let kc := credKey p "Cred" "cred"
  let ku := credKey p "Uid" "uid"
  let kg := credKey p "Gid" "gid"
  let kp := credKey p "Pid" "pid"
  let ka := credKey p "Cause" "cause"
  [s!"{kc}=threw", s!"{ku}=none", s!"{kg}=none", s!"{kp}=none", s!"{ka}=none"]

private def recordLine (scenario : String) (fields : List String) : String :=
  s!"upc|{scenario}|{String.intercalate "|" fields}|done=1"

private def writeRecord (recPath : String) (scenario : String)
    (fields : IO.Ref (List String)) : IO Unit := do
  let fs ← fields.get
  IO.FS.writeFile ⟨recPath⟩ (recordLine scenario fs ++ "\n")

/-! ## Executor and pinned helpers -/

/-- A one-shot completion latch, so the driver thread waits without a clock. -/
private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

/-- The worker-lane push used where a continuation must resume on a chosen worker's pinned lane. -/
private def lanePush {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat) :
    LeanIn.Task.Item → BaseIO Unit :=
  fun it => do
    match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable it).val with
    | .accepted => pure ()
    | .refused  => pure ()

/-- Await a spawned task's value as a value of the error-channel computation rather than throwing it. -/
private def awaitTaskResult {α : Type} (t : LeanIn.Task.Task α) :
    LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await t)

/-- Run one computation as an item on `worker`'s pinned lane and await it. -/
private def runOnLaneOn {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let cancel ← liftIO LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => do
      try
        LeanIn.Runtime.fired cancel e act
          (fun v _ => LeanIn.Task.Join.resolveFirst cell (lanePush e worker) v) i
      catch err =>
        LeanIn.Task.Join.resolveFirst cell (lanePush e worker) (.error err))
  match ← liftM (LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => throw (.userError "unix-peer-credentials-contract: the lane item was refused")
  let waitCancel ← liftIO LeanIn.Task.Cancel.new
  let waitTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, waitCancel⟩
  let _ ← LeanIn.Task.Async.await waitTask
  pure ()

/-- Run one `IO` action on the pinned connection's carrier. -/
private def ownerIO {α : Type} (pc : LeanIn.Runtime.PinnedConn) (act : IO α) :
    LeanIn.Runtime.Pinned α := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private abbrev DoneResume := LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit

/-- A one-shot signal for a pinned body parked on `PinnedConn.awaitLeaf`. -/
private structure DoneGate where
  state : Std.Mutex (Bool × Option DoneResume)

private def DoneGate.new : IO DoneGate := do
  return ⟨← Std.Mutex.new (false, (none : Option DoneResume))⟩

private def DoneGate.register (g : DoneGate) (resume : DoneResume) : IO Unit := do
  let already ← g.state.atomically do
    let st ← get
    if st.1 then return true
    else
      set (false, (some resume : Option DoneResume))
      return false
  if already then resume (.value ()) else pure ()

private def DoneGate.signal (g : DoneGate) : IO Unit := do
  let cb? ← g.state.atomically do
    let st ← get
    if st.1 then return (none : Option DoneResume)
    else
      set (true, (none : Option DoneResume))
      return st.2
  match cb? with
  | some cb => cb (.value ())
  | none => pure ()

/-- Accept one connection on the calling worker's loop through the public listener capability and serve it
pinned on that worker. -/
private def withSharedPush {α : Type} (push : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.EAsync IO.Error α) : LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => a.step k { ctx with resumeShared := push }⟩

private def acceptAndServe {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (path : ByteArray) (body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit)
    : LeanIn.Task.EAsync IO.Error Unit :=
  withSharedPush (lanePush e worker) do
    let l ← LeanIn.Net.Unix.listener.bind path
    try
      let c ← LeanIn.Net.Unix.listener.accept l
      LeanIn.Runtime.Conn.servePinned e c body
      let _ ← LeanIn.Net.Unix.listener.close l
      pure ()
    catch err =>
      let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
      throw err

private def stopJoin {cap : Nat} (fields : IO.Ref (List String))
    (c : LeanIn.Runtime.Carriers cap) : IO Unit := do
  try
    LeanIn.Runtime.Carriers.stop c
    LeanIn.Runtime.Carriers.join c
  catch err => addFailure fields (errorKind err ++ ":" ++ errorText err)

private def stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn :=
  LeanIn.Net.Pipe.connectedStream

/-! ## UPC1 — accepted AF_UNIX connection reports its peer's credentials -/

private def upc1Program (path : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path
  let c ← LeanIn.Net.Unix.listener.accept l
  let outcome ← awaitCred (LeanIn.Net.Unix.peerCredentials c)
  let _ ← try stream.close c catch _ => pure ()
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  liftIO (addFields fields (outcomeFields "" outcome))

private def runUpc1 (path : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc1Program path fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  writeRecord recPath "UPC1" fields
  return 0

/-! ## UPC2 — outbound AF_UNIX connection reports its server credentials -/

private def upc2Program (serverPath listenerPath : ByteArray)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let out ← LeanIn.Net.Unix.connector.connect serverPath
  let outOutcome ← awaitCred (LeanIn.Net.Unix.peerCredentials out)
  let l ← LeanIn.Net.Unix.listener.bind listenerPath
  let ctl ← LeanIn.Net.Unix.listener.accept l
  let ctlOutcome ← awaitCred (LeanIn.Net.Unix.peerCredentials ctl)
  let _ ← try stream.close out catch _ => pure ()
  let _ ← try stream.close ctl catch _ => pure ()
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  liftIO (addFields fields (outcomeFields "out" outOutcome ++ outcomeFields "ctl" ctlOutcome))

private def runUpc2 (serverPath listenerPath : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc2Program serverPath listenerPath fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  writeRecord recPath "UPC2" fields
  return 0

/-! ## UPC3 — a closed connection refuses and a fresh connection works -/

private def upc3Program (path : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path
  let old ← LeanIn.Net.Unix.listener.accept l
  let pre ← awaitCred (LeanIn.Net.Unix.peerCredentials old)
  let _ ← try stream.close old catch _ => pure ()
  let post ← awaitCred (LeanIn.Net.Unix.peerCredentials old)
  let freshConn ← LeanIn.Net.Unix.listener.accept l
  let fresh ← awaitCred (LeanIn.Net.Unix.peerCredentials freshConn)
  let oldAfter ← awaitCred (LeanIn.Net.Unix.peerCredentials old)
  let _ ← try stream.close freshConn catch _ => pure ()
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  liftIO (addFields fields
    (outcomeFields "preClose" pre ++ outcomeFields "postClose" post ++
     outcomeFields "fresh" fresh ++ outcomeFields "oldAfterFresh" oldAfter))

private def runUpc3 (path : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc3Program path fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  writeRecord recPath "UPC3" fields
  return 0

/-! ## UPC4 — a non-Unix TCP socket fails closed as unavailable -/

private def upc4Program (port : UInt16) (listenerPath : ByteArray)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind listenerPath
  let tcp ← LeanIn.Runtime.Io.connect (LeanIn.Runtime.loopback port)
  let tcpOutcome ← awaitCred (LeanIn.Net.Unix.peerCredentials tcp)
  let ctl ← LeanIn.Net.Unix.listener.accept l
  let ctlOutcome ← awaitCred (LeanIn.Net.Unix.peerCredentials ctl)
  let _ ← try stream.close tcp catch _ => pure ()
  let _ ← try stream.close ctl catch _ => pure ()
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  liftIO (addFields fields (outcomeFields "tcp" tcpOutcome ++ outcomeFields "ctl" ctlOutcome))

private def runUpc4 (port : UInt16) (listenerPath : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc4Program port listenerPath fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  writeRecord recPath "UPC4" fields
  return 0

/-! ## UPC5 — an adopted FIFO stdout fails closed through getsockopt -/

private def upc5Program (listenerPath : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind listenerPath
  let ctl ← LeanIn.Net.Unix.listener.accept l
  let ctlOutcome ← awaitCred (LeanIn.Net.Unix.peerCredentials ctl)
  let selfConn ← LeanIn.Runtime.selfStdout
  let selfOutcome ← awaitCred (LeanIn.Net.Unix.peerCredentials selfConn)
  let _ ← try stream.close selfConn catch _ => pure ()
  let _ ← try stream.close ctl catch _ => pure ()
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()
  liftIO (addFields fields (outcomeFields "self" selfOutcome ++ outcomeFields "ctl" ctlOutcome))

private def runUpc5 (listenerPath : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc5Program listenerPath fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
  let outcome : Except IO.Error Unit ←
    try
      LeanIn.Runtime.withCarrierLoop fun lp => do
        match ← LeanIn.Runtime.runOn lp e guarded with
        | .ok () => pure (Except.ok ())
        | .error err => pure (.error err)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure ()
  | .error err => addFailure fields (errorKind err ++ ":" ++ errorText err)
  writeRecord recPath "UPC5" fields
  return 0

/-! ## UPC6 — owner-lane pinned query preserves typed errors as values -/

private def upc6Body (fields : IO.Ref (List String)) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  let pre : Option (Except LeanIn.Net.Unix.PeerCredentialsError
      LeanIn.Net.Unix.PeerCredentials) × Bool ←
    try
      let o ← LeanIn.Net.Unix.pinnedPeerCredentials pc
      pure (some o, false)
    catch _ =>
      pure (none, true)
  let closeOk ←
    try
      LeanIn.Runtime.PinnedConn.close pc
      pure true
    catch _ =>
      pure false
  let post : Option (Except LeanIn.Net.Unix.PeerCredentialsError
      LeanIn.Net.Unix.PeerCredentials) × Bool ←
    try
      let o ← LeanIn.Net.Unix.pinnedPeerCredentials pc
      pure (some o, false)
    catch _ =>
      pure (none, true)
  let preFields := match pre.1 with
    | some o => outcomeFields "preClose" o
    | none => missingOutcomeFields "preClose"
  let postFields := match post.1 with
    | some o => outcomeFields "postClose" o
    | none => missingOutcomeFields "postClose"
  ownerIO pc do
    addFields fields preFields
    addField fields s!"preThrew={yesNo pre.2}"
    addFields fields postFields
    addField fields s!"postThrew={yesNo post.2}"
    unless closeOk do addFailure fields "PinnedConn.close failed"

private def upc6Program {cap : Nat} (e : LeanIn.Runtime.Executor cap) (path : ByteArray)
    (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let serveTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (LeanIn.Net.Unix.servePinned e hooks l 1 (upc6Body fields)))
  let serveResult ← awaitTaskResult serveTask
  match serveResult with
  | .ok () => pure ()
  | .error err => liftIO (addFailure fields ("serve:" ++ errorKind err ++ ":" ++ errorText err))
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()

private def runUpc6 (path : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc6Program e path fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields carriers
  writeRecord recPath "UPC6" fields
  return 0

/-! ## UPC7 — pinned owner guard refuses foreign and same-index cross-executor callers -/

private def upc7OwnerBody {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String))
    (readyCell : LeanIn.Task.Join (Except IO.Error Unit))
    (doneGate : DoneGate) : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  let outcome ← LeanIn.Net.Unix.pinnedPeerCredentials pc
  ownerIO pc do
    addField fields "ownerWorker=0"
    addField fields "foreignLane=1"
    addField fields "crossExecLane=0"
    addFields fields (outcomeFields "" outcome)
    pcRef.set (some pc)
  ownerIO pc (LeanIn.Task.Join.resolveFirst readyCell (lanePush e 0) (.ok ()))
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => doneGate.register resume)
  pure ()

private def upc7AttemptBody (pcRef : IO.Ref (Option LeanIn.Runtime.PinnedConn))
    (fields : IO.Ref (List String)) (tag : String) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun ownPc => do
  let stored? ← ownerIO ownPc pcRef.get
  match stored? with
  | none =>
      ownerIO ownPc do
        addField fields (tag ++ "Attempt=missing")
        addField fields (tag ++ "Kind=none")
        addField fields (tag ++ "Text=none")
  | some stored =>
      try
        let _ ← LeanIn.Net.Unix.pinnedPeerCredentials stored
        ownerIO ownPc do
          addField fields (tag ++ "Attempt=ok")
          addField fields (tag ++ "Kind=none")
          addField fields (tag ++ "Text=none")
      catch err =>
        ownerIO ownPc do
          addField fields (tag ++ "Attempt=refused")
          addField fields (tag ++ "Kind=" ++ errorKind err)
          addField fields (tag ++ "Text=" ++ errorText err)

private def upc7Program {cap : Nat} (e e2 : LeanIn.Runtime.Executor cap)
    (ownerPath foreignPath crossPath : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind ownerPath
  let pcRef ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.PinnedConn))
  let readyCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let doneGate ← liftIO DoneGate.new
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let serveTask ← liftIO (LeanIn.Runtime.Spawn.spawnCallerLane e
    (LeanIn.Net.Unix.servePinned e hooks l 1
      (upc7OwnerBody e pcRef fields readyCell doneGate)))
  let readyCancel ← liftIO LeanIn.Task.Cancel.new
  let readyTask : LeanIn.Task.Task (Except IO.Error Unit) := ⟨readyCell, readyCancel⟩
  let _ ← LeanIn.Task.Async.await readyTask
  runOnLaneOn e 1 (acceptAndServe e 1 foreignPath (upc7AttemptBody pcRef fields "foreign"))
  runOnLaneOn e2 0 (acceptAndServe e2 0 crossPath (upc7AttemptBody pcRef fields "cross"))
  liftIO doneGate.signal
  let serveResult ← awaitTaskResult serveTask
  match serveResult with
  | .ok () => pure ()
  | .error err => liftIO (addFailure fields ("serve:" ++ errorKind err ++ ":" ++ errorText err))
  let _ ← try LeanIn.Net.Unix.listener.close l catch _ => pure ()

private def runUpc7 (ownerPath foreignPath crossPath : ByteArray) (recPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cE ← LeanIn.Runtime.startCarriers e 2
  let cE2 ← LeanIn.Runtime.startCarriers e2 1
  let fields ← IO.mkRef ([] : List String)
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      upc7Program e e2 ownerPath foreignPath crossPath fields
    catch err =>
      liftIO (addFailure fields (errorKind err ++ ":" ++ errorText err))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait
  stopJoin fields cE
  stopJoin fields cE2
  writeRecord recPath "UPC7" fields
  return 0

end UpcContract

public def main (args : List String) : IO UInt32 :=
  let bytes (s : String) : ByteArray := s.toUTF8
  match args with
  | ["UPC1", rec, path] =>
      UpcContract.runUpc1 (bytes path) rec
  | ["UPC2", rec, serverPath, listenerPath] =>
      UpcContract.runUpc2 (bytes serverPath) (bytes listenerPath) rec
  | ["UPC3", rec, path] =>
      UpcContract.runUpc3 (bytes path) rec
  | ["UPC4", rec, portText, path] =>
      UpcContract.runUpc4 (UInt16.ofNat ((portText.toNat?).getD 0)) (bytes path) rec
  | ["UPC5", rec, path] =>
      UpcContract.runUpc5 (bytes path) rec
  | ["UPC6", rec, path] =>
      UpcContract.runUpc6 (bytes path) rec
  | ["UPC7", rec, ownerPath, foreignPath, crossPath] =>
      UpcContract.runUpc7 (bytes ownerPath) (bytes foreignPath) (bytes crossPath) rec
  | _ => do
      IO.eprintln "usage: unixPeerCredentialsContract <UPC1..UPC7> <recordPath> <paths...>"
      return 2
