module

public import Std

import LeanIn
import LeanIn.Net.Pipe

public section

/-!
# Driver mode for the carrier-loop boundary contract

`lake exe controls --loop-boundary <LB1 plain|carrier>` observes the carrier-loop boundary of the self-stdio
surface at the public entries. Each invocation prints one `record:loopboundary|case=LB1|...` line on stdout,
using `|`-separated named fields. Exit 0 means the probe ran and its recorded assertions held, exit 1 means a
recorded assertion failed, and exit 2 means a setup premise (usage or an unexpected driver failure) could not
be established.

* `plain` — awaits `Runtime.selfStdout` under plain `Runtime.run` on a one-worker executor, records the
  outcome (`adopted` or `refused`), whether `Io.isAffinityNoCarrier` holds for the refusal, the error text,
  the adopted connection's `Conn.nativeContext?`, and — when adoption succeeded — a within-run send through
  `LeanIn.Net.Pipe.connectedStream`, then a post-return send driven by a later plain `Runtime.run` after the
  run that owned the loop returned.
* `carrier` — adopts `Runtime.selfStdout` under `Runtime.withCarrierLoop` + `Runtime.runOn`, records the
  outcome, the loop's native handle and the connection's `Conn.nativeContext?` side by side, and a send
  through the adopted connection.
-/

open LeanIn

namespace LeanIn.Exe.LoopBoundaryDriver

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def oneLine (s : String) : String :=
  ((s.replace "\n" " ").replace "\r" " ").replace "|" "/"

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def optU64Text : Option UInt64 → String
  | some v => toString v
  | none => "none"

private def optConnContext (conn : Runtime.Conn) : IO String := do
  pure (optU64Text (← Runtime.Conn.nativeContext? conn))

private def streamOf : LeanIn.Net.ConnectedStream IO.Error Runtime.Conn :=
  LeanIn.Net.Pipe.connectedStream

private def plainWithinToken : ByteArray := "LB1-PLAIN-WITHIN:END\n".toUTF8

private def plainPostToken : ByteArray := "LB1-PLAIN-POST:END\n".toUTF8

private def carrierWithinToken : ByteArray := "LB1-CARRIER-WITHIN:END\n".toUTF8

private structure Probe where
  variant : String
  outcome : String
  affinity : Bool
  errorText : String
  connContext : String
  withinSend : String
  withinBytes : Nat
  withinError : String
  adoptedConn : Option Runtime.Conn

private def Probe.refused (variant : String) (err : IO.Error) : Probe :=
  { variant := variant
  , outcome := "refused"
  , affinity := Runtime.Io.isAffinityNoCarrier err
  , errorText := oneLine (toString err)
  , connContext := "none"
  , withinSend := "none"
  , withinBytes := 0
  , withinError := "none"
  , adoptedConn := none }

private def probeSend (variant : String) (conn : Runtime.Conn) (token : ByteArray) :
    LeanIn.Task.EAsync IO.Error Probe := do
  let ctxText ← monadLift (optConnContext conn)
  try
    let n ← (streamOf.write conn token : LeanIn.Task.EAsync IO.Error Nat)
    pure
      { variant := variant
      , outcome := "adopted"
      , affinity := false
      , errorText := "none"
      , connContext := ctxText
      , withinSend := "ok"
      , withinBytes := n
      , withinError := "none"
      , adoptedConn := some conn }
  catch err =>
    pure
      { variant := variant
      , outcome := "adopted"
      , affinity := false
      , errorText := "none"
      , connContext := ctxText
      , withinSend := "failed"
      , withinBytes := 0
      , withinError := oneLine (toString err)
      , adoptedConn := some conn }

private def adoptionProbe (variant : String) (token : ByteArray) :
    LeanIn.Task.EAsync IO.Error Probe := do
  try
    let conn ← Runtime.selfStdout
    probeSend variant conn token
  catch err =>
    pure (Probe.refused variant err)

/-! ## LB1 plain — adoption under plain `Runtime.run` and the post-return send -/

private def lb1Plain : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let adoption : Except IO.Error Probe ←
    try
      Runtime.run e (adoptionProbe "plain" plainWithinToken)
    catch err =>
      IO.eprintln
        s!"loopboundary|case=LB1|variant=plain|setup_error=plain Runtime.run threw: {oneLine (toString err)}"
      return 2
  let probe ← match adoption with
    | .ok p => pure p
    | .error err =>
        IO.eprintln
          s!"loopboundary|case=LB1|variant=plain|setup_error=adoption probe failed: {oneLine (toString err)}"
        return 2
  let mut postSend := "none"
  let mut postError := "none"
  match probe.adoptedConn with
  | none => pure ()
  | some conn =>
      -- A later plain `Runtime.run` supplies a live driver; the adopted connection still names the loop the
      -- first run created and released.
      let post : Except IO.Error Nat ←
        try
          Runtime.run e (streamOf.write conn plainPostToken)
        catch err =>
          IO.eprintln
            s!"loopboundary|case=LB1|variant=plain|setup_error=post-return Runtime.run threw: {oneLine (toString err)}"
          return 2
      match post with
      | .ok _ =>
          postSend := "ok"
      | .error err =>
          postSend := "failed"
          postError := oneLine (toString err)
  say
    (s!"record:loopboundary|case=LB1|variant=plain|outcome={probe.outcome}" ++
      s!"|isAffinityNoCarrier={yesNo probe.affinity}|error={probe.errorText}" ++
      s!"|loopContext={probe.connContext}|withinRunSend={probe.withinSend}" ++
      s!"|withinRunBytes={probe.withinBytes}|withinRunError={probe.withinError}" ++
      s!"|postReturnSend={postSend}|postReturnError={postError}")
  let consistent :=
    probe.outcome == "refused" || probe.withinSend == "ok"
  pure (if consistent then 0 else 1)

/-! ## LB1 carrier — adoption under `withCarrierLoop` + `runOn` -/

private def lb1Carrier : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let carried : Except IO.Error (UInt64 × Probe) ←
    try
      Runtime.withCarrierLoop fun lp => do
        let probe ← Runtime.runOn lp e (adoptionProbe "carrier" carrierWithinToken)
        match probe with
        | .ok p => pure (.ok (lp.nativeHandle, p))
        | .error err =>
            pure (.error (.userError s!"carrier run failed: {err}"))
    catch err =>
      IO.eprintln
        s!"loopboundary|case=LB1|variant=carrier|setup_error=carrier loop run threw: {oneLine (toString err)}"
      return 2
  match carried with
  | .error err =>
      IO.eprintln
        s!"loopboundary|case=LB1|variant=carrier|setup_error=adoption probe failed: {oneLine (toString err)}"
      pure 2
  | .ok (loopHandle, probe) =>
      let sameContext :=
        probe.connContext != "none" && probe.connContext == toString loopHandle
      say
        (s!"record:loopboundary|case=LB1|variant=carrier|outcome={probe.outcome}" ++
          s!"|isAffinityNoCarrier={yesNo probe.affinity}|error={probe.errorText}" ++
          s!"|loopContext={loopHandle}|connContext={probe.connContext}" ++
          s!"|sameContext={yesNo sameContext}|withinRunSend={probe.withinSend}" ++
          s!"|withinRunBytes={probe.withinBytes}|withinRunError={probe.withinError}")
      let consistent :=
        probe.outcome == "refused" || probe.withinSend == "ok"
      pure (if consistent then 0 else 1)

/-- Entry point for the `--loop-boundary` controls arm. -/
def run (args : List String) : IO UInt32 := do
  let code ← match args with
    | ["LB1", "plain"] => lb1Plain
    | ["LB1", "carrier"] => lb1Carrier
    | _ =>
        IO.eprintln "usage: controls --loop-boundary <LB1 plain|carrier>"
        pure 2
  try
    Runtime.Io.stop
  catch _ => pure ()
  pure code

end LeanIn.Exe.LoopBoundaryDriver

end
