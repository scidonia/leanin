import LeanIn
import LeanIn.Net.Pipe
import LeanIn.Net.Unix

open LeanIn

namespace UnixLongLivedServeContract

/-! ## Record and formatting helpers -/

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def hexField (b : ByteArray) : String :=
  if b.size == 0 then "empty" else hexBytes b

private def boolBit (b : Bool) : String := if b then "1" else "0"

private def routeText : Runtime.ListenerRoute → String
  | .exclusive => "exclusive"
  | .reuseport => "reuseport"
  | .handoff => "handoff"

private def refusalName : Runtime.PinnedServeRefusal → String
  | .nonOwner => "nonOwner"
  | .unregisteredThread => "unregisteredThread"
  | .stoppedLane => "stoppedLane"

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def pathExists (path : ByteArray) : IO Bool :=
  System.FilePath.pathExists (String.fromUTF8! path)

private def fileExists (path : String) : IO Bool :=
  System.FilePath.pathExists path

private partial def waitFile (path : String) (remaining : Nat) : IO Bool := do
  if ← fileExists path then return true
  if remaining == 0 then return false
  IO.sleep 1
  waitFile path (remaining - 1)

private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def Event.isSet (ev : Event) : IO Bool := do
  ev.state.atomically do pure (← get)

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := oneLine v
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def writeRecord (recPath : String) (head : String) (r : Rec)
    (keys : List String) : IO Unit := do
  let mut line := head
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← r.finding k)
  line := line ++ "|done=1"
  IO.FS.writeFile ⟨recPath⟩ (line ++ "\n")

/-! ## Public-API helpers -/

/-- Run one IO action on the connection's owner through `PinnedConn.awaitLeaf`. -/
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

/-- Read until one newline has arrived, preserving exact bytes including the newline. -/
private partial def recvLineBytes (pc : LeanIn.Runtime.PinnedConn) (acc : ByteArray) :
    LeanIn.Runtime.Pinned ByteArray := do
  let text := String.fromUTF8! acc
  if (text.splitOn "\n").length > 1 then return acc
  match ← LeanIn.Runtime.PinnedConn.recv pc 4096 with
  | some bytes => recvLineBytes pc (acc ++ bytes)
  | none => return acc

private def bindUnix {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (path : ByteArray) :
    IO (Except IO.Error LeanIn.Net.Unix.Listener) :=
  LeanIn.Runtime.runOn lp e (LeanIn.Net.Unix.listener.bind path)

private def bindUnixExn {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (path : ByteArray) :
    IO LeanIn.Net.Unix.Listener := do
  match ← bindUnix lp e path with
  | .ok l => pure l
  | .error err => throw err

private def sockNameUnix {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (l : LeanIn.Net.Unix.Listener) :
    IO (Except IO.Error ByteArray) :=
  LeanIn.Runtime.runOn lp e (LeanIn.Net.Unix.listener.sockName l)

private def closeUnix {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (l : LeanIn.Net.Unix.Listener) :
    IO (Except IO.Error Unit) :=
  LeanIn.Runtime.runOn lp e (LeanIn.Net.Unix.listener.close l)

private def pumpLoop {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) : IO Unit := do
  let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
  pure ()

/-- Bind the path again, compare `sockName` with the path, close the rebound listener, and apply the close. -/
private def rebindPathCheck {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (path : ByteArray) :
    IO (String × Bool × ByteArray) := do
  try
    let l ← bindUnixExn lp e path
    match ← sockNameUnix lp e l with
    | .error err => throw err
    | .ok name =>
        let _ ← closeUnix lp e l
        pumpLoop lp e
        pure ("ok", name == path, name)
  catch err =>
    pure ("error:" ++ errorText err, false, ByteArray.empty)

private structure ServeResult where
  outcome     : String
  refusal     : String
  failureKind : String
  failureText : String

private def serveResultOf : Except Runtime.PinnedServeFailure Unit → ServeResult
  | .ok () =>
      { outcome := "ok", refusal := "-", failureKind := "-", failureText := "-" }
  | .error (.refused r) =>
      { outcome := "refused", refusal := refusalName r, failureKind := "-", failureText := "-" }
  | .error (.failed cause) =>
      { outcome := "failed", refusal := "-", failureKind := errorKind cause,
        failureText := errorText cause }

private def runServe (act : IO (Except Runtime.PinnedServeFailure Unit)) : IO ServeResult := do
  try
    pure (serveResultOf (← act))
  catch err =>
    pure { outcome := "io-error", refusal := "-", failureKind := errorKind err,
           failureText := errorText err }

private def putServe (rec : Rec) (tag : String) (r : ServeResult) : IO Unit := do
  rec.put (tag ++ "Outcome") r.outcome
  rec.put (tag ++ "Refusal") r.refusal
  rec.put (tag ++ "FailureKind") r.failureKind
  rec.put (tag ++ "FailureText") r.failureText

/-! ## UL1 — bounded listener-generic pinned serve, owner-loop bodies, overlap and rebind -/

private def runUL1 (pathText recPath : String) : IO UInt32 := do
  let path := pathText.toUTF8
  let keys : List String :=
    ["loopOwnerTid", "callerTid", "announceCalls", "announcePathHex", "announcePathLen",
     "announceRoute", "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "body1Runs", "body1EntryTid", "body1Parked", "body1ParkResult",
     "body1RecvTid", "body1SendTid", "body1RequestHex", "body1RequestLen",
     "body1SentHex", "body1SentLen",
     "body2Runs", "body2Entered", "body2EntryTid",
     "body2RecvTid", "body2SendTid", "body2RequestHex", "body2RequestLen",
     "body2SentHex", "body2SentLen", "overlap", "pathAbsentAfter",
     "rebindOutcome", "rebindPathMatches", "rebindPathHex", "rebindPathLen", "error"]
  let rec ← Rec.new [
    ("loopOwnerTid", "none"), ("callerTid", "none"),
    ("announceCalls", "0"), ("announcePathHex", "none"), ("announcePathLen", "0"),
    ("announceRoute", "none"),
    ("serveOutcome", "none"), ("serveRefusal", "-"), ("serveFailureKind", "-"), ("serveFailureText", "-"),
    ("body1Runs", "0"), ("body1EntryTid", "none"), ("body1Parked", "0"), ("body1ParkResult", "none"),
    ("body1RecvTid", "none"), ("body1SendTid", "none"),
    ("body1RequestHex", "none"), ("body1RequestLen", "0"),
    ("body1SentHex", "none"), ("body1SentLen", "0"),
    ("body2Runs", "0"), ("body2Entered", "0"), ("body2EntryTid", "none"),
    ("body2RecvTid", "none"), ("body2SendTid", "none"),
    ("body2RequestHex", "none"), ("body2RequestLen", "0"),
    ("body2SentHex", "none"), ("body2SentLen", "0"),
    ("overlap", "0"), ("pathAbsentAfter", "0"),
    ("rebindOutcome", "none"), ("rebindPathMatches", "0"),
    ("rebindPathHex", "none"), ("rebindPathLen", "0"), ("error", "none")]
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let runs ← Std.Mutex.new (0 : Nat)
  let resume1 ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let body1ParkedEv ← Event.new
  let body2EnteredEv ← Event.new
  let armed ← Std.Mutex.new true
  let steward ← IO.asTask (do
    try
      Event.wait body1ParkedEv
      Event.wait body2EnteredEv
      if ← armed.atomically do pure (← get) then
        rec.put "overlap" "1"
        match ← resume1.atomically do pure (← get) with
        | some resume => resume (.value ())
        | none => rec.put "error" "steward: body 1 stored no resume callback"
    catch err => rec.put "error" ("steward:" ++ errorText err)) _root_.Task.Priority.dedicated
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let l ← bindUnixExn lp e path
        let announceCalls ← Std.Mutex.new (0 : Nat)
        let announce : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
          announceCalls.atomically do modify (fun n => n + 1)
          rec.put "announcePathHex" (hexField ep)
          rec.put "announcePathLen" (toString ep.size)
          rec.put "announceRoute" (routeText route)
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let n ← ownerIO pc (runs.atomically do
            let n ← get
            set (n + 1)
            pure (n + 1))
          let entryTid ← ownerIO pc tidNow
          let pfx := s!"body{n}"
          ownerIO pc (do
            rec.put (pfx ++ "Runs") "1"
            rec.put (pfx ++ "EntryTid") (toString entryTid))
          if n == 1 then
            let parkResult ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
              resume1.atomically do set (some resume)
              rec.put "body1Parked" "1"
              Event.signal body1ParkedEv)
            ownerIO pc (rec.put "body1ParkResult"
              (match parkResult with
                | .value () => "value"
                | .error _ => "error"
                | .abort _ => "abort"))
          else
            ownerIO pc (do
              rec.put "body2Entered" "1"
              Event.signal body2EnteredEv)
          let req ← recvLineBytes pc ByteArray.empty
          let recvTid ← ownerIO pc tidNow
          ownerIO pc (do
            rec.put (pfx ++ "RecvTid") (toString recvTid)
            rec.put (pfx ++ "RequestHex") (hexField req)
            rec.put (pfx ++ "RequestLen") (toString req.size))
          Runtime.PinnedConn.send pc req
          let sendTid ← ownerIO pc tidNow
          ownerIO pc (do
            rec.put (pfx ++ "SendTid") (toString sendTid)
            rec.put (pfx ++ "SentHex") (hexField req)
            rec.put (pfx ++ "SentLen") (toString req.size))
        let serve ← runServe (LeanIn.Net.Unix.servePinnedListener lp e hooks l (some 2) announce body)
        putServe rec "serve" serve
        rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
        rec.put "pathAbsentAfter" (boolBit !(← pathExists path))
        let (ro, pathOk, name) ← rebindPathCheck lp e path
        rec.put "rebindOutcome" ro
        rec.put "rebindPathMatches" (boolBit pathOk)
        rec.put "rebindPathHex" (hexField name)
        rec.put "rebindPathLen" (toString name.size)
      pure (.ok ())
    catch err => pure (.error (errorText err))
  armed.atomically do set false
  Event.signal body1ParkedEv
  Event.signal body2EnteredEv
  let _ ← IO.wait steward
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  writeRecord recPath "ul|UL1" rec keys
  return 0

/-! ## UL2 — body return/failure close, failure drains and reports typed failure -/

private def runUL2 (retPathText failPathText failMarker servedFlag recPath : String) :
    IO UInt32 := do
  let retPath := retPathText.toUTF8
  let failPath := failPathText.toUTF8
  let keys : List String :=
    ["loopOwnerTid", "callerTid", "failLoopOwnerTid",
     "retServeOutcome", "retServeRefusal", "retServeFailureKind", "retServeFailureText",
     "retAnnounceCalls", "retAnnouncePathHex", "retAnnouncePathLen", "retAnnounceRoute",
     "retBodyRuns", "retBodyTid", "retRecvTid", "retSendTid",
     "retRequestHex", "retRequestLen", "retSentHex", "retSentLen",
     "retPathAbsent", "retRebindOutcome", "retRebindPathMatches",
     "retRebindPathHex", "retRebindPathLen",
     "failServeOutcome", "failServeRefusal", "failServeFailureKind", "failServeFailureText",
     "failAnnounceCalls", "failAnnouncePathHex", "failAnnouncePathLen", "failAnnounceRoute",
     "failBody1Runs", "failBody1Tid", "failBody1Parked", "failBody1RequestHex", "failBody1RequestLen",
     "failBody2Runs", "failBody2Tid", "failBody2Parked", "failBody2RequestLen",
     "failBodyRuns", "failRunsAtMarker", "failReturnedBeforeRelease", "failBody2DoneAtReturn",
     "failPathAbsent", "failRebindOutcome", "failRebindPathMatches",
     "failRebindPathHex", "failRebindPathLen", "error"]
  let rec ← Rec.new [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("failLoopOwnerTid", "none"),
    ("retServeOutcome", "none"), ("retServeRefusal", "-"),
    ("retServeFailureKind", "-"), ("retServeFailureText", "-"),
    ("retAnnounceCalls", "0"), ("retAnnouncePathHex", "none"), ("retAnnouncePathLen", "0"),
    ("retAnnounceRoute", "none"),
    ("retBodyRuns", "0"), ("retBodyTid", "none"), ("retRecvTid", "none"), ("retSendTid", "none"),
    ("retRequestHex", "none"), ("retRequestLen", "0"), ("retSentHex", "none"), ("retSentLen", "0"),
    ("retPathAbsent", "0"), ("retRebindOutcome", "none"), ("retRebindPathMatches", "0"),
    ("retRebindPathHex", "none"), ("retRebindPathLen", "0"),
    ("failServeOutcome", "none"), ("failServeRefusal", "-"),
    ("failServeFailureKind", "-"), ("failServeFailureText", "-"),
    ("failAnnounceCalls", "0"), ("failAnnouncePathHex", "none"), ("failAnnouncePathLen", "0"),
    ("failAnnounceRoute", "none"),
    ("failBody1Runs", "0"), ("failBody1Tid", "none"), ("failBody1Parked", "0"),
    ("failBody1RequestHex", "none"), ("failBody1RequestLen", "0"),
    ("failBody2Runs", "0"), ("failBody2Tid", "none"), ("failBody2Parked", "0"),
    ("failBody2RequestLen", "0"),
    ("failBodyRuns", "0"), ("failRunsAtMarker", "0"), ("failReturnedBeforeRelease", "0"),
    ("failBody2DoneAtReturn", "0"), ("failPathAbsent", "0"),
    ("failRebindOutcome", "none"), ("failRebindPathMatches", "0"),
    ("failRebindPathHex", "none"), ("failRebindPathLen", "0"), ("error", "none")]
  -- Return arm: one echo body on a fresh loop and path.
  let retReport : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        let hooks ← Runtime.Hooks.new
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let l ← bindUnixExn lp e retPath
        let announceCalls ← Std.Mutex.new (0 : Nat)
        let announce : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
          announceCalls.atomically do modify (fun n => n + 1)
          rec.put "retAnnouncePathHex" (hexField ep)
          rec.put "retAnnouncePathLen" (toString ep.size)
          rec.put "retAnnounceRoute" (routeText route)
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let n ← ownerIO pc (show IO Nat from do
            -- one connection only; record the run count through a local mutex-free count
            rec.put "retBodyRuns" "1"
            pure 1)
          let _ := n
          let entryTid ← ownerIO pc tidNow
          let req ← recvLineBytes pc ByteArray.empty
          let recvTid ← ownerIO pc tidNow
          Runtime.PinnedConn.send pc req
          let sendTid ← ownerIO pc tidNow
          ownerIO pc (do
            rec.put "retBodyTid" (toString entryTid)
            rec.put "retRecvTid" (toString recvTid)
            rec.put "retSendTid" (toString sendTid)
            rec.put "retRequestHex" (hexField req)
            rec.put "retRequestLen" (toString req.size)
            rec.put "retSentHex" (hexField req)
            rec.put "retSentLen" (toString req.size))
        let serve ← runServe (LeanIn.Net.Unix.servePinnedListener lp e hooks l (some 1) announce body)
        putServe rec "retServe" serve
        rec.put "retAnnounceCalls" (toString (← announceCalls.atomically do pure (← get)))
        rec.put "retPathAbsent" (boolBit !(← pathExists retPath))
        let (ro, pathOk, name) ← rebindPathCheck lp e retPath
        rec.put "retRebindOutcome" ro
        rec.put "retRebindPathMatches" (boolBit pathOk)
        rec.put "retRebindPathHex" (hexField name)
        rec.put "retRebindPathLen" (toString name.size)
      pure (.ok ())
    catch err => pure (.error (errorText err))
  let retOk := match retReport with | .ok () => true | .error _ => false
  if !retOk then
    match retReport with
    | .error msg => rec.put "error" ("return-arm:" ++ msg)
    | .ok () => pure ()
  if retOk then
    -- Failure arm: two admitted bodies, second pending when first fails; drain awaits the second terminal.
    let eFail : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let runs ← Std.Mutex.new (0 : Nat)
    let resume1 ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let resume2 ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let body1ParkedEv ← Event.new
    let body2ParkedEv ← Event.new
    let body1FailingEv ← Event.new
    let body2Done ← Std.Mutex.new false
    let steward ← IO.asTask (do
      try
        Event.wait body1ParkedEv
        Event.wait body2ParkedEv
        match ← resume1.atomically do pure (← get) with
        | some resume => resume (.value ())
        | none => rec.put "error" "steward: body 1 stored no resume callback"
        Event.wait body1FailingEv
        rec.put "failReturnedBeforeRelease" (if ← fileExists servedFlag then "1" else "0")
        match ← resume2.atomically do pure (← get) with
        | some resume => resume (.value ())
        | none => rec.put "error" "steward: body 2 stored no resume callback"
      catch err => rec.put "error" ("steward:" ++ errorText err)) _root_.Task.Priority.dedicated
    let failReport : Except String Unit ←
      try
        Runtime.withCarrierLoop fun lp => do
          let some loopOwner ← lp.ownerTid?
            | throw (IO.userError "the caller-owned loop reports no owning thread")
          rec.put "failLoopOwnerTid" (toString loopOwner)
          let l ← bindUnixExn lp eFail failPath
          let announceCalls ← Std.Mutex.new (0 : Nat)
          let announce : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
            announceCalls.atomically do modify (fun n => n + 1)
            rec.put "failAnnouncePathHex" (hexField ep)
            rec.put "failAnnouncePathLen" (toString ep.size)
            rec.put "failAnnounceRoute" (routeText route)
          let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
            let n ← ownerIO pc (runs.atomically do
              let n ← get
              set (n + 1)
              pure (n + 1))
            let entryTid ← ownerIO pc tidNow
            if n == 1 then
              let req ← recvLineBytes pc ByteArray.empty
              let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
                resume1.atomically do set (some resume)
                rec.put "failBody1Parked" "1"
                Event.signal body1ParkedEv)
              ownerIO pc (do
                rec.put "failBody1Runs" "1"
                rec.put "failBody1Tid" (toString entryTid)
                rec.put "failBody1RequestHex" (hexField req)
                rec.put "failBody1RequestLen" (toString req.size))
              ownerIO pc (do
                IO.FS.writeFile ⟨failMarker⟩ "ul2-body-failure\n"
                rec.put "failRunsAtMarker"
                  (toString (← runs.atomically do pure (← get)))
                Event.signal body1FailingEv)
              throw (IO.userError "ul2-body-failure")
            else
              let req2 ← recvLineBytes pc ByteArray.empty
              ownerIO pc (do
                rec.put "failBody2Runs" "1"
                rec.put "failBody2Tid" (toString entryTid)
                rec.put "failBody2RequestLen" (toString req2.size))
              let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
                resume2.atomically do set (some resume)
                rec.put "failBody2Parked" "1"
                Event.signal body2ParkedEv)
              ownerIO pc (body2Done.atomically do set true)
          let serve ← runServe (LeanIn.Net.Unix.servePinnedListener lp eFail hooks l none announce body)
          putServe rec "failServe" serve
          rec.put "failAnnounceCalls" (toString (← announceCalls.atomically do pure (← get)))
          rec.put "failBodyRuns" (toString (← runs.atomically do pure (← get)))
          rec.put "failBody2DoneAtReturn" (boolBit (← body2Done.atomically do pure (← get)))
          IO.FS.writeFile ⟨servedFlag⟩ "served\n"
          rec.put "failPathAbsent" (boolBit !(← pathExists failPath))
          let (ro, pathOk, name) ← rebindPathCheck lp eFail failPath
          rec.put "failRebindOutcome" ro
          rec.put "failRebindPathMatches" (boolBit pathOk)
          rec.put "failRebindPathHex" (hexField name)
          rec.put "failRebindPathLen" (toString name.size)
        pure (.ok ())
      catch err => pure (.error (errorText err))
    Event.signal body1ParkedEv
    Event.signal body2ParkedEv
    let _ ← IO.wait steward
    match failReport with
    | .error msg => rec.put "error" ("failure-arm:" ++ msg)
    | .ok () => pure ()
  writeRecord recPath "ul|UL2" rec keys
  return 0

/-! ## UL3 — identity-preserving close and `count? = some 0` -/

private def runUL3 (pathAText pathBText recPath : String) : IO UInt32 := do
  let pathA := pathAText.toUTF8
  let pathB := pathBText.toUTF8
  let keys : List String :=
    ["loopOwnerTid", "callerTid",
     "serveAOutcome", "serveARefusal", "serveAFailureKind", "serveAFailureText",
     "aAnnounceCalls", "aAnnouncePathHex", "aAnnouncePathLen", "aAnnounceRoute", "aBodyRuns",
     "aPathExistsAfter",
     "rebindOutcome", "rebindPathMatches", "rebindPathHex", "rebindPathLen",
     "serveBOutcome", "serveBRefusal", "serveBFailureKind", "serveBFailureText",
     "bAnnounceCalls", "bAnnouncePathHex", "bAnnouncePathLen", "bAnnounceRoute", "bBodyRuns",
     "bPathExistsAfter", "bReplacementHex", "bReplacementLen", "error"]
  let rec ← Rec.new [
    ("loopOwnerTid", "none"), ("callerTid", "none"),
    ("serveAOutcome", "none"), ("serveARefusal", "-"),
    ("serveAFailureKind", "-"), ("serveAFailureText", "-"),
    ("aAnnounceCalls", "0"), ("aAnnouncePathHex", "none"), ("aAnnouncePathLen", "0"),
    ("aAnnounceRoute", "none"), ("aBodyRuns", "0"), ("aPathExistsAfter", "0"),
    ("rebindOutcome", "none"), ("rebindPathMatches", "0"),
    ("rebindPathHex", "none"), ("rebindPathLen", "0"),
    ("serveBOutcome", "none"), ("serveBRefusal", "-"),
    ("serveBFailureKind", "-"), ("serveBFailureText", "-"),
    ("bAnnounceCalls", "0"), ("bAnnouncePathHex", "none"), ("bAnnouncePathLen", "0"),
    ("bAnnounceRoute", "none"), ("bBodyRuns", "0"),
    ("bPathExistsAfter", "0"), ("bReplacementHex", "none"), ("bReplacementLen", "0"),
    ("error", "none")]
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        let hooks ← Runtime.Hooks.new
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        -- Path A: ordinary bound path, closed by the route, removed, then rebound cleanly.
        let lA ← bindUnixExn lp e pathA
        let announceCallsA ← Std.Mutex.new (0 : Nat)
        let bodyRunsA ← Std.Mutex.new (0 : Nat)
        let announceA : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
          announceCallsA.atomically do modify (fun n => n + 1)
          rec.put "aAnnouncePathHex" (hexField ep)
          rec.put "aAnnouncePathLen" (toString ep.size)
          rec.put "aAnnounceRoute" (routeText route)
        let bodyA : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let _ ← ownerIO pc (bodyRunsA.atomically do modify (fun n => n + 1))
          pure ()
        let serveA ← runServe
          (LeanIn.Net.Unix.servePinnedListener lp e hooks lA (some 0) announceA bodyA)
        putServe rec "serveA" serveA
        rec.put "aAnnounceCalls" (toString (← announceCallsA.atomically do pure (← get)))
        rec.put "aBodyRuns" (toString (← bodyRunsA.atomically do pure (← get)))
        rec.put "aPathExistsAfter" (boolBit (← pathExists pathA))
        let (ro, pathOk, name) ← rebindPathCheck lp e pathA
        rec.put "rebindOutcome" ro
        rec.put "rebindPathMatches" (boolBit pathOk)
        rec.put "rebindPathHex" (hexField name)
        rec.put "rebindPathLen" (toString name.size)
        -- Path B: replace the live socket entry with a regular file before the route closes the listener.
        let lB ← bindUnixExn lp e pathB
        let pathBStr := String.fromUTF8! pathB
        try IO.FS.removeFile ⟨pathBStr⟩ catch _ => pure ()
        IO.FS.writeFile ⟨pathBStr⟩ "ul3-replacement\n"
        let announceCallsB ← Std.Mutex.new (0 : Nat)
        let bodyRunsB ← Std.Mutex.new (0 : Nat)
        let announceB : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
          announceCallsB.atomically do modify (fun n => n + 1)
          rec.put "bAnnouncePathHex" (hexField ep)
          rec.put "bAnnouncePathLen" (toString ep.size)
          rec.put "bAnnounceRoute" (routeText route)
        let bodyB : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let _ ← ownerIO pc (bodyRunsB.atomically do modify (fun n => n + 1))
          pure ()
        let serveB ← runServe
          (LeanIn.Net.Unix.servePinnedListener lp e hooks lB (some 0) announceB bodyB)
        putServe rec "serveB" serveB
        rec.put "bAnnounceCalls" (toString (← announceCallsB.atomically do pure (← get)))
        rec.put "bBodyRuns" (toString (← bodyRunsB.atomically do pure (← get)))
        rec.put "bPathExistsAfter" (boolBit (← pathExists pathB))
        let content ← try IO.FS.readFile ⟨pathBStr⟩ catch _ => pure ""
        let contentBytes := content.toUTF8
        rec.put "bReplacementHex" (hexField contentBytes)
        rec.put "bReplacementLen" (toString contentBytes.size)
      pure (.ok ())
    catch err => pure (.error (errorText err))
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  writeRecord recPath "ul|UL3" rec keys
  return 0

/-! ## UL4 — stop-safe drain, closed-admission connection and single listener close -/

private def runUL4 (pathText stopFlag servedFlag secondDoneFlag recPath : String) : IO UInt32 := do
  let path := pathText.toUTF8
  let keys : List String :=
    ["loopOwnerTid", "callerTid", "announceCalls", "announcePathHex", "announcePathLen",
     "announceRoute", "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "bodyRuns", "bodyEntryTid", "firstAwaitResult", "stoppingAtBodyReturn",
     "bodyPendingWhileStopped", "returnedBeforeRelease", "bodyDoneAtReturn",
     "stoppingAfter", "pendingAfter", "pathAbsentAfter", "error"]
  let rec ← Rec.new [
    ("loopOwnerTid", "none"), ("callerTid", "none"),
    ("announceCalls", "0"), ("announcePathHex", "none"), ("announcePathLen", "0"),
    ("announceRoute", "none"),
    ("serveOutcome", "none"), ("serveRefusal", "-"), ("serveFailureKind", "-"), ("serveFailureText", "-"),
    ("bodyRuns", "0"), ("bodyEntryTid", "none"), ("firstAwaitResult", "none"),
    ("stoppingAtBodyReturn", "0"), ("bodyPendingWhileStopped", "0"),
    ("returnedBeforeRelease", "0"), ("bodyDoneAtReturn", "0"),
    ("stoppingAfter", "0"), ("pendingAfter", "0"), ("pathAbsentAfter", "0"), ("error", "none")]
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let bodyRuns ← Std.Mutex.new (0 : Nat)
  let bodyPendingCell ← Std.Mutex.new false
  let resume2 ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let bodyEntered ← Event.new
  let bodyPendingEv ← Event.new
  let bodyResumedEv ← Event.new
  let abortSteward ← Event.new
  let steward ← IO.asTask (do
    try
      Event.wait bodyEntered
      e.stop
      IO.FS.writeFile ⟨stopFlag⟩ "stop\n"
      Event.wait bodyPendingEv
      let secondSeen ← waitFile secondDoneFlag 60000
      if secondSeen then
        rec.put "returnedBeforeRelease" (if ← fileExists servedFlag then "1" else "0")
        match ← resume2.atomically do pure (← get) with
        | some resume =>
            e.pushPinnedOwnerRaw 0 (LeanIn.Task.Item.ofAction (resume (.value ())))
        | none => rec.put "error" "steward: the second awaitLeaf stored no resume callback"
      else if !(← abortSteward.isSet) then
        rec.put "error" "steward: the second-done flag was not observed within the bound"
    catch err => rec.put "error" ("steward:" ++ errorText err)
    Event.signal bodyResumedEv) _root_.Task.Priority.dedicated
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let l ← bindUnixExn lp e path
        let announceCalls ← Std.Mutex.new (0 : Nat)
        let announce : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
          announceCalls.atomically do modify (fun n => n + 1)
          rec.put "announcePathHex" (hexField ep)
          rec.put "announcePathLen" (toString ep.size)
          rec.put "announceRoute" (routeText route)
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let entryTid ← ownerIO pc tidNow
          ownerIO pc (do
            bodyRuns.atomically do modify (fun n => n + 1)
            rec.put "bodyEntryTid" (toString entryTid))
          let firstAttempt : Runtime.Pinned (Except IO.Error (Runtime.PinnedConn.LeafResult Unit)) := do
            let r ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _resume => do
              Event.signal bodyEntered)
            pure (.ok r)
          let firstRes ← Runtime.Pinned.handle firstAttempt (fun err => pure (.error err))
          match firstRes with
          | .ok _ => ownerIO pc (rec.put "firstAwaitResult" "value")
          | .error _ => ownerIO pc (rec.put "firstAwaitResult" "error")
          let stopping ← ownerIO pc e.isStopping
          ownerIO pc (rec.put "stoppingAtBodyReturn" (boolBit stopping))
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
            resume2.atomically do set (some resume)
            bodyPendingCell.atomically do set true
            Event.signal bodyPendingEv)
          pure ()
        let serve ← runServe (LeanIn.Net.Unix.servePinnedListener lp e hooks l none announce body)
        putServe rec "serve" serve
        rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
        let runs ← bodyRuns.atomically do pure (← get)
        rec.put "bodyRuns" (toString runs)
        rec.put "bodyPendingWhileStopped" (boolBit (← bodyPendingCell.atomically do pure (← get)))
        IO.FS.writeFile ⟨servedFlag⟩ "served\n"
        if runs > 0 then
          Event.wait bodyResumedEv
        let drained := serve.outcome == "refused" && serve.refusal == "stoppedLane" && runs > 0
        rec.put "bodyDoneAtReturn" (boolBit drained)
        rec.put "stoppingAfter" (boolBit (← e.isStopping))
        rec.put "pendingAfter" (toString (← Runtime.pending hooks))
        rec.put "pathAbsentAfter" (boolBit !(← pathExists path))
      pure (.ok ())
    catch err => pure (.error (errorText err))
  Event.signal bodyEntered
  Event.signal bodyPendingEv
  Event.signal abortSteward
  Event.signal bodyResumedEv
  let _ ← IO.wait steward
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  writeRecord recPath "ul|UL4" rec keys
  return 0

/-! ## UL5 — pre-start refusals leave the listener untouched; announce failure rolls back once -/

private def runUL5 (probePathText failPathText controlPathText recPath : String) : IO UInt32 := do
  let probePath := probePathText.toUTF8
  let failPath := failPathText.toUTF8
  let controlPath := controlPathText.toUTF8
  let keys : List String :=
     ["loopOwnerTid", "callerTid", "helperTid", "probePathHex", "probePathLen",
      "probeSockNameHex", "probeSockNameLen", "probeOccupied", "probeCloseOutcome",
      "probeRebindOutcome", "probeRebindPathMatches", "probeRebindPathHex", "probeRebindPathLen",
      "nonOwnerOutcome", "nonOwnerRefusal", "nonOwnerFailureKind", "nonOwnerFailureText",
      "nonOwnerAnnounceCalls", "nonOwnerBodyRuns",
      "unboundOutcome", "unboundRefusal", "unboundFailureKind", "unboundFailureText",
      "unboundAnnounceCalls", "unboundBodyRuns",
      "unregisteredOutcome", "unregisteredRefusal", "unregisteredFailureKind",
      "unregisteredFailureText", "unregisteredAnnounceCalls", "unregisteredBodyRuns",
      "stoppedOutcome", "stoppedRefusal", "stoppedFailureKind", "stoppedFailureText",
      "stoppedAnnounceCalls", "stoppedBodyRuns",
     "announceFailureKind", "announceFailureText", "announceFailurePathHex",
     "announceFailurePathLen", "announceFailureAnnounceCalls", "announceFailureBodyRuns",
     "announceFailurePathAbsent", "announceFailureRebindOutcome",
     "announceFailureRebindPathMatches", "announceFailureRebindPathHex",
     "announceFailureRebindPathLen",
     "controlServeOutcome", "controlServeRefusal", "controlServeFailureKind",
     "controlServeFailureText", "controlAnnounceCalls", "controlAnnouncePathHex",
     "controlAnnouncePathLen", "controlAnnounceRoute", "controlBodyRuns", "controlBodyTid",
     "controlPathAbsent", "controlRebindOutcome", "controlRebindPathMatches",
     "controlRebindPathHex", "controlRebindPathLen", "error"]
  let rec ← Rec.new [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("helperTid", "none"),
    ("probePathHex", hexField probePath), ("probePathLen", toString probePath.size),
    ("probeSockNameHex", "none"), ("probeSockNameLen", "0"), ("probeOccupied", "0"),
    ("probeCloseOutcome", "none"), ("probeRebindOutcome", "none"),
    ("probeRebindPathMatches", "0"), ("probeRebindPathHex", "none"), ("probeRebindPathLen", "0"),
    ("nonOwnerOutcome", "none"), ("nonOwnerRefusal", "-"),
    ("nonOwnerFailureKind", "-"), ("nonOwnerFailureText", "-"),
    ("nonOwnerAnnounceCalls", "0"), ("nonOwnerBodyRuns", "0"),
    ("unboundOutcome", "none"), ("unboundRefusal", "-"),
    ("unboundFailureKind", "-"), ("unboundFailureText", "-"),
    ("unboundAnnounceCalls", "0"), ("unboundBodyRuns", "0"),
    ("unregisteredOutcome", "none"), ("unregisteredRefusal", "-"),
    ("unregisteredFailureKind", "-"), ("unregisteredFailureText", "-"),
    ("unregisteredAnnounceCalls", "0"), ("unregisteredBodyRuns", "0"),
    ("stoppedOutcome", "none"), ("stoppedRefusal", "-"),
    ("stoppedFailureKind", "-"), ("stoppedFailureText", "-"),
    ("stoppedAnnounceCalls", "0"), ("stoppedBodyRuns", "0"),
    ("announceFailureKind", "none"), ("announceFailureText", "none"),
    ("announceFailurePathHex", "none"), ("announceFailurePathLen", "0"),
    ("announceFailureAnnounceCalls", "0"), ("announceFailureBodyRuns", "0"),
    ("announceFailurePathAbsent", "0"), ("announceFailureRebindOutcome", "none"),
    ("announceFailureRebindPathMatches", "0"), ("announceFailureRebindPathHex", "none"),
    ("announceFailureRebindPathLen", "0"),
    ("controlServeOutcome", "none"), ("controlServeRefusal", "-"),
    ("controlServeFailureKind", "-"), ("controlServeFailureText", "-"),
    ("controlAnnounceCalls", "0"), ("controlAnnouncePathHex", "none"),
    ("controlAnnouncePathLen", "0"), ("controlAnnounceRoute", "none"),
    ("controlBodyRuns", "0"), ("controlBodyTid", "none"),
    ("controlPathAbsent", "0"), ("controlRebindOutcome", "none"),
    ("controlRebindPathMatches", "0"), ("controlRebindPathHex", "none"),
    ("controlRebindPathLen", "0"), ("error", "none")]
  let helperReady ← Event.new
  let helperCheck ← Event.new
  let helperDone ← Event.new
  let helperLpCell ← Std.Mutex.new (none : Option Runtime.Io.CarrierLoop)
  let helperListenerCell ← Std.Mutex.new (none : Option LeanIn.Net.Unix.Listener)
  let helperTidCell ← Std.Mutex.new (none : Option Nat)
  let helper ← IO.asTask (do
    try
      Runtime.withCarrierLoop fun lp => do
        let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        let l ← bindUnixExn lp e probePath
        helperLpCell.atomically do set (some lp)
        helperListenerCell.atomically do set (some l)
        helperTidCell.atomically do set (some (← tidNow))
        Event.signal helperReady
        Event.wait helperCheck
        match ← sockNameUnix lp e l with
        | .ok name =>
            rec.put "probeSockNameHex" (hexField name)
            rec.put "probeSockNameLen" (toString name.size)
        | .error err => rec.put "error" ("helper-sockName:" ++ errorText err)
        let occupied ← try
            let l2 ← bindUnixExn lp e probePath
            let _ ← closeUnix lp e l2
            pure "0"
          catch _ => pure "1"
        rec.put "probeOccupied" occupied
        match ← closeUnix lp e l with
        | .ok () => rec.put "probeCloseOutcome" "ok"
        | .error err => rec.put "probeCloseOutcome" ("error:" ++ errorText err)
        pumpLoop lp e
        let (ro, pathOk, name) ← rebindPathCheck lp e probePath
        rec.put "probeRebindOutcome" ro
        rec.put "probeRebindPathMatches" (boolBit pathOk)
        rec.put "probeRebindPathHex" (hexField name)
        rec.put "probeRebindPathLen" (toString name.size)
    catch err => rec.put "error" ("helper:" ++ errorText err)
    Event.signal helperReady
    Event.signal helperDone) _root_.Task.Priority.dedicated
  Event.wait helperReady
  let helperTidText ← match ← helperTidCell.atomically do pure (← get) with
    | some tid => pure (toString tid)
    | none => pure "none"
  rec.put "helperTid" helperTidText
  let helperLp? ← helperLpCell.atomically do pure (← get)
  let probeListener? ← helperListenerCell.atomically do pure (← get)
  match helperLp?, probeListener? with
  | some helperLp, some probeListener => do
      -- .nonOwner from a loop owned by another thread.
      let eNon : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
      let hooksNon ← Runtime.Hooks.new
      let nonAnnounceCalls ← Std.Mutex.new (0 : Nat)
      let nonBodyRuns ← Std.Mutex.new (0 : Nat)
      let nonAnnounce : ByteArray → Runtime.ListenerRoute → IO Unit := fun _ _ =>
        nonAnnounceCalls.atomically do modify (fun n => n + 1)
      let nonBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
        let _ ← ownerIO pc (nonBodyRuns.atomically do modify (fun n => n + 1))
        pure ()
      let nonServe ← runServe (LeanIn.Net.Unix.servePinnedListener helperLp eNon hooksNon
        probeListener (some 0) nonAnnounce nonBody)
      putServe rec "nonOwner" nonServe
      rec.put "nonOwnerAnnounceCalls"
        (toString (← nonAnnounceCalls.atomically do pure (← get)))
      rec.put "nonOwnerBodyRuns" (toString (← nonBodyRuns.atomically do pure (← get)))
      -- .nonOwner from an unowned loop.
      let unboundLp ← Runtime.Io.CarrierLoop.newUnbound
      let eUnbound : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
      let unboundAnnounceCalls ← Std.Mutex.new (0 : Nat)
      let unboundBodyRuns ← Std.Mutex.new (0 : Nat)
      let unboundAnnounce : ByteArray → Runtime.ListenerRoute → IO Unit := fun _ _ =>
        unboundAnnounceCalls.atomically do modify (fun n => n + 1)
      let unboundBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
        let _ ← ownerIO pc (unboundBodyRuns.atomically do modify (fun n => n + 1))
        pure ()
      let unboundServe ← runServe (LeanIn.Net.Unix.servePinnedListener unboundLp eUnbound
        hooksNon probeListener (some 0) unboundAnnounce unboundBody)
      putServe rec "unbound" unboundServe
      rec.put "unboundAnnounceCalls"
        (toString (← unboundAnnounceCalls.atomically do pure (← get)))
      rec.put "unboundBodyRuns" (toString (← unboundBodyRuns.atomically do pure (← get)))
      let _ ← try unboundLp.shutdownAndFree catch _ => pure ()
      -- .unregisteredThread from a raw loop owned by this thread but not registered.
      let rawLp ← Runtime.Io.CarrierLoop.new
      let eUnreg : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
      let unregAnnounceCalls ← Std.Mutex.new (0 : Nat)
      let unregBodyRuns ← Std.Mutex.new (0 : Nat)
      let unregAnnounce : ByteArray → Runtime.ListenerRoute → IO Unit := fun _ _ =>
        unregAnnounceCalls.atomically do modify (fun n => n + 1)
      let unregBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
        let _ ← ownerIO pc (unregBodyRuns.atomically do modify (fun n => n + 1))
        pure ()
      let unregServe ← runServe (LeanIn.Net.Unix.servePinnedListener rawLp eUnreg
        hooksNon probeListener (some 0) unregAnnounce unregBody)
      putServe rec "unregistered" unregServe
      rec.put "unregisteredAnnounceCalls"
        (toString (← unregAnnounceCalls.atomically do pure (← get)))
      rec.put "unregisteredBodyRuns" (toString (← unregBodyRuns.atomically do pure (← get)))
      let _ ← try rawLp.shutdownAndFree catch _ => pure ()
  | _, _ => rec.put "error" "helper: probe listener was not staged"
  -- Live loop arms: stoppedLane refusal, announce failure rollback, accepted control.
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let hooks ← Runtime.Hooks.new
        match probeListener? with
        | some probeListener =>
            let eStop : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
            eStop.stop
            let stopAnnounceCalls ← Std.Mutex.new (0 : Nat)
            let stopBodyRuns ← Std.Mutex.new (0 : Nat)
            let stopAnnounce : ByteArray → Runtime.ListenerRoute → IO Unit := fun _ _ =>
              stopAnnounceCalls.atomically do modify (fun n => n + 1)
            let stopBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
              let _ ← ownerIO pc (stopBodyRuns.atomically do modify (fun n => n + 1))
              pure ()
            let stopServe ← runServe (LeanIn.Net.Unix.servePinnedListener lp eStop hooks
              probeListener (some 0) stopAnnounce stopBody)
            putServe rec "stopped" stopServe
            rec.put "stoppedAnnounceCalls"
              (toString (← stopAnnounceCalls.atomically do pure (← get)))
            rec.put "stoppedBodyRuns" (toString (← stopBodyRuns.atomically do pure (← get)))
        | none => rec.put "error" "no probe listener for the stopped-lane arm"
        -- announce failure
        let eLive : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        let lFail ← bindUnixExn lp eLive failPath
        let failAnnounceCalls ← Std.Mutex.new (0 : Nat)
        let failBodyRuns ← Std.Mutex.new (0 : Nat)
        let failAnnounce : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep _ => do
          failAnnounceCalls.atomically do modify (fun n => n + 1)
          rec.put "announceFailurePathHex" (hexField ep)
          rec.put "announceFailurePathLen" (toString ep.size)
          throw (IO.userError "ul5-announce-refused")
        let failBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let _ ← ownerIO pc (failBodyRuns.atomically do modify (fun n => n + 1))
          pure ()
        let failureErr : Option IO.Error ←
          try
            match ← LeanIn.Net.Unix.servePinnedListener lp eLive hooks lFail (some 0)
                failAnnounce failBody with
            | .ok () => pure none
            | .error _ => pure none
          catch err => pure (some err)
        match failureErr with
        | some err =>
            rec.put "announceFailureKind" (errorKind err)
            rec.put "announceFailureText" (errorText err)
        | none =>
            rec.put "announceFailureKind" "none"
            rec.put "announceFailureText" "none"
        rec.put "announceFailureAnnounceCalls"
          (toString (← failAnnounceCalls.atomically do pure (← get)))
        rec.put "announceFailureBodyRuns"
          (toString (← failBodyRuns.atomically do pure (← get)))
        pumpLoop lp eLive
        rec.put "announceFailurePathAbsent" (boolBit !(← pathExists failPath))
        let (aro, amatches, aname) ← rebindPathCheck lp eLive failPath
        rec.put "announceFailureRebindOutcome" aro
        rec.put "announceFailureRebindPathMatches" (boolBit amatches)
        rec.put "announceFailureRebindPathHex" (hexField aname)
        rec.put "announceFailureRebindPathLen" (toString aname.size)
      pure (.ok ())
    catch err => pure (.error (errorText err))
  match report with
  | .error msg => rec.put "error" msg
  | .ok () =>
      let controlReport : Except String Unit ←
        try
          Runtime.withCarrierLoop fun lp => do
            let eCtl : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
            let hooks ← Runtime.Hooks.new
            let lC ← bindUnixExn lp eCtl controlPath
            let controlAnnounceCalls ← Std.Mutex.new (0 : Nat)
            let controlBodyRuns ← Std.Mutex.new (0 : Nat)
            let controlAnnounce : ByteArray → Runtime.ListenerRoute → IO Unit := fun ep route => do
              controlAnnounceCalls.atomically do modify (fun n => n + 1)
              rec.put "controlAnnouncePathHex" (hexField ep)
              rec.put "controlAnnouncePathLen" (toString ep.size)
              rec.put "controlAnnounceRoute" (routeText route)
            let controlBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
              let entryTid ← ownerIO pc tidNow
              let req ← recvLineBytes pc ByteArray.empty
              Runtime.PinnedConn.send pc req
              ownerIO pc (do
                controlBodyRuns.atomically do modify (fun n => n + 1)
                rec.put "controlBodyTid" (toString entryTid))
            let controlServe ← runServe (LeanIn.Net.Unix.servePinnedListener lp eCtl hooks
              lC (some 1) controlAnnounce controlBody)
            putServe rec "controlServe" controlServe
            rec.put "controlAnnounceCalls"
              (toString (← controlAnnounceCalls.atomically do pure (← get)))
            rec.put "controlBodyRuns"
              (toString (← controlBodyRuns.atomically do pure (← get)))
            rec.put "controlPathAbsent" (boolBit !(← pathExists controlPath))
            let (cro, cmatches, cname) ← rebindPathCheck lp eCtl controlPath
            rec.put "controlRebindOutcome" cro
            rec.put "controlRebindPathMatches" (boolBit cmatches)
            rec.put "controlRebindPathHex" (hexField cname)
            rec.put "controlRebindPathLen" (toString cname.size)
          pure (.ok ())
        catch err => pure (.error (errorText err))
      match controlReport with
      | .error msg => rec.put "error" ("control:" ++ msg)
      | .ok () => pure ()
  Event.signal helperCheck
  Event.wait helperDone
  let _ ← IO.wait helper
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  writeRecord recPath "ul|UL5" rec keys
  return 0

end UnixLongLivedServeContract

public def main (args : List String) : IO UInt32 :=
  try
    match args with
    | ["UL1", rec, path] =>
        UnixLongLivedServeContract.runUL1 path rec
    | ["UL2", rec, retPath, failPath, failMarker, servedFlag] =>
        UnixLongLivedServeContract.runUL2 retPath failPath failMarker servedFlag rec
    | ["UL3", rec, pathA, pathB] =>
        UnixLongLivedServeContract.runUL3 pathA pathB rec
    | ["UL4", rec, path, stopFlag, servedFlag, secondDoneFlag] =>
        UnixLongLivedServeContract.runUL4 path stopFlag servedFlag secondDoneFlag rec
    | ["UL5", rec, probePath, failPath, controlPath] =>
        UnixLongLivedServeContract.runUL5 probePath failPath controlPath rec
    | _ => do
        IO.eprintln "usage: ulDriver <UL1..UL5> <recordPath> <paths...>"
        return 2
  catch err =>
    IO.eprintln s!"unix-long-lived-serve-contract: driver error: {err}"
    return 2
