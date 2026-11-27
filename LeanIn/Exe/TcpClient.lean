module

import LeanIn
import LeanIn.Net.Tcp

/-! `lake exe tcpClient <port> <message>`: connect to `127.0.0.1:<port>`, send one message, read one reply,
and print `tcpClient|sent=<n>|received=<text>`. The test fixture runs it against a local echo server. -/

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
  let idleTimeout : Option Std.Time.Millisecond.Offset :=
    match args with
    | _ :: _ :: t :: _ => t.toNat?.map (fun n => Std.Time.Millisecond.Offset.ofNat n)
    | _ => none
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync IO.Error Unit := do
    Net.Tcp.withClient (Runtime.loopback port) fun c => do
      Net.Tcp.send c message.toUTF8
      match ← Net.Tcp.recv c 4096 idleTimeout with
      | some bytes =>
        monadLift (IO.println s!"tcpClient|sent={message.toUTF8.size}|received={String.fromUTF8! bytes}")
      | none =>
        monadLift (IO.println "tcpClient|eof")
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
    IO.eprintln s!"tcpClient|error={err}"
    return 1
