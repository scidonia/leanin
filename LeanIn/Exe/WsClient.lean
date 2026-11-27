module

import LeanIn
import LeanIn.Net.WebSocket

/-! `lake exe wsClient <port> <message>`: upgrade, send one text message, read one message, close. -/

open LeanIn

public def main (args : List String) : IO UInt32 := do
  let port : UInt16 :=
    match args with
    | p :: _ => (p.toNat?.getD 0).toUInt16
    | [] => 0
  let message : String :=
    match args with
    | _ :: m :: _ => m
    | _ => "hello"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync IO.Error Unit := do
    let ws ← Net.WebSocket.connect (Runtime.loopback port) s!"127.0.0.1:{port}" "/"
    Net.WebSocket.sendText ws message
    match ← Net.WebSocket.recv ws with
    | some (.text value) => monadLift (IO.println s!"wsClient|text={value}")
    | some (.binary value) => monadLift (IO.println s!"wsClient|binary={value.size}")
    | some (.ping _) => monadLift (IO.println "wsClient|ping")
    | some (.pong _) => monadLift (IO.println "wsClient|pong")
    | some (.close code reason) => monadLift (IO.println s!"wsClient|close={code}|{reason}")
    | none => monadLift (IO.println "wsClient|eof")
    Net.WebSocket.close ws
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
    IO.eprintln s!"wsClient|error={err}"
    return 1
