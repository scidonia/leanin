module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Clock
public import LeanIn.Runtime.Net
public import LeanIn.Runtime.VM
public import LeanIn.Sched.Executor
public import LeanIn.Task.Basic
public import LeanIn.Async
public import LeanIn.Async.Op

open LeanIn

namespace Own13CompiledProbe

public async def carriedWith (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock) : Unit := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 8, deadline := none, stop := none }))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def carriedAsync (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 8))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def carriedWithMachine (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock) : Unit := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.Machine.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 8, deadline := none, stop := none }))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def storedWith (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock) : Unit := do
  let op := Runtime.PinnedConn.recvWith? c clock { size := 8, deadline := none, stop := none }
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push op)
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def storedAsync (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let op := Runtime.PinnedConn.recvAsync c 8
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push op)
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def aliasedWith (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock) : Unit := do
  let c2 := c
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c2 clock { size := 8, deadline := none, stop := none }))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def aliasedAsync (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let c2 := c
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c2 8))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def ascribedWith (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock) : Unit := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      ((Runtime.PinnedConn.recvWith? c clock { size := 8, deadline := none, stop := none } :
        LeanIn.Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)))))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def ascribedAsync (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push
      ((Runtime.PinnedConn.recvAsync c 8 :
        LeanIn.Task.EAsync LeanIn.Net.Error (Option ByteArray))))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def differentPcWith (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (other : Runtime.PinnedConn) : Unit := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? other clock { size := 8, deadline := none, stop := none }))
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def differentPcAsync (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (other : Runtime.PinnedConn) : Unit := do
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync other 8))
  (do let _ := c; pure ())
  (do match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def nonPinnedWith (u : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (pc : Runtime.PinnedConn) : Unit := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? pc clock { size := 8, deadline := none, stop := none }))
  (do let _ := u; match r with | .ok _ => pure () | .error _ => pure ())
  return ()

public async def nonPinnedAsync (u : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (pc : Runtime.PinnedConn) : Unit := do
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync pc 8))
  (do let _ := u; match r with | .ok _ => pure () | .error _ => pure ())
  return ()

end Own13CompiledProbe

namespace Own13CompiledProbeReport

open Lean

meta partial def constCounts (e : Expr) (acc : NameMap Nat) : NameMap Nat :=
  match e with
  | .const c _ => acc.insert c ((acc.find? c).getD 0 + 1)
  | .app f a => constCounts a (constCounts f acc)
  | .lam _ t b _ => constCounts b (constCounts t acc)
  | .forallE _ t b _ => constCounts b (constCounts t acc)
  | .letE _ t v b _ => constCounts b (constCounts v (constCounts t acc))
  | .mdata _ b => constCounts b acc
  | .proj _ _ b => constCounts b acc
  | _ => acc

end Own13CompiledProbeReport

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← getEnv
  let specs : List (String × Name) := [
    ("carriedWith", `Own13CompiledProbe.carriedWith),
    ("carriedAsync", `Own13CompiledProbe.carriedAsync),
    ("carriedWithMachine", `Own13CompiledProbe.carriedWithMachine),
    ("storedWith", `Own13CompiledProbe.storedWith),
    ("storedAsync", `Own13CompiledProbe.storedAsync),
    ("aliasedWith", `Own13CompiledProbe.aliasedWith),
    ("aliasedAsync", `Own13CompiledProbe.aliasedAsync),
    ("ascribedWith", `Own13CompiledProbe.ascribedWith),
    ("ascribedAsync", `Own13CompiledProbe.ascribedAsync),
    ("differentPcWith", `Own13CompiledProbe.differentPcWith),
    ("differentPcAsync", `Own13CompiledProbe.differentPcAsync),
    ("nonPinnedWith", `Own13CompiledProbe.nonPinnedWith),
    ("nonPinnedAsync", `Own13CompiledProbe.nonPinnedAsync)
  ]
  for (name, root) in specs do
    let famPrefix := root.toString
    let mut counts : NameMap Nat := {}
    let mut found := false
    for (cn, ci) in env.constants.toList do
      let s := cn.toString
      if s == famPrefix || s.startsWith (famPrefix ++ ".") then
        found := true
        match ci with
        | .defnInfo v => counts := Own13CompiledProbeReport.constCounts v.value counts
        | .thmInfo v => counts := Own13CompiledProbeReport.constCounts v.value counts
        | .opaqueInfo v => counts := Own13CompiledProbeReport.constCounts v.value counts
        | _ => pure ()
    if !found then
      throwError "missing compiled probe family {famPrefix}"
    let eagerWith := (counts.find? `LeanIn.Runtime.PinnedConn.awaitEagerRecvWith?).getD 0
    let eagerAsync := (counts.find? `LeanIn.Runtime.PinnedConn.awaitEagerRecvAsync).getD 0
    let routeAwait := (counts.find? `LeanIn.Runtime.PinnedConnRoute.awaitOp).getD 0
    let route := (counts.find? `LeanIn.Runtime.PinnedConn.route).getD 0
    let machineAwait := (counts.find? `LeanIn.Async.Machine.awaitOp).getD 0
    let asyncAwait := (counts.find? `LeanIn.Async.awaitOp).getD 0
    logInfo m!"own13probe|case={name}|eagerWith={eagerWith}|eagerAsync={eagerAsync}|routeAwait={routeAwait}|route={route}|machineAwait={machineAwait}|asyncAwait={asyncAwait}"
