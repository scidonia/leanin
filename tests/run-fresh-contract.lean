module

import LeanIn
import LeanIn.Net.Tcp

/-!
# RF1 — the explicit fresh-loop entry with a listener already bound

A standalone LeanIn application caller, run from `tests/run-fresh-contract.sh`. It binds a default-context
loopback listener before either entry, then makes one `Runtime.runFresh` call and two plain `Runtime.run` calls
against a deterministic local echo peer:

1. inside `Runtime.runFresh`, a client connects, sends request `fresh-1`, and reads its reply; the call returns
   that client;
2. after the call returned, one more public send is attempted on that client, inside a plain `Runtime.run`;
3. inside a plain `Runtime.run`, a second client connects, sends request `plain-1`, and reads its reply; the call
   returns that client;
4. inside a later plain `Runtime.run`, the same second client sends request `plain-2` and reads its reply.

Each exchange is reported as one `rf1|exchange` record carrying the `who`, the id and the reply that exchange's
own public call produced, and the post-return attempt as one `rf1|postReturn` record. Nothing here reads a loop
registry, a client field, or the reason a submission was refused: the last record carries the failure as a
value, and its text is reported rather than asserted.
-/

open LeanIn

namespace RunFreshContract

/-- Print one record line and flush, so a caller that ends abruptly still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

/-- A record value is a single `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

/-- The request line an exchange id and its body make. This is the canonical text the peer strips its framing
from and the fixture derives its expected reply from; it carries no line feed. -/
private def requestLine (id body : String) : String := s!"rf1 {id} {body}"

/-- The bytes a request is sent as: the canonical request text plus the line feed the peer's line framing
requires. Only the wire form ends in a line feed. -/
private def wireLine (id body : String) : String := (requestLine id body) ++ "\n"

/-- Read until one complete reply line has arrived. The peer terminates every reply with a newline and leaves
the connection open, so the first line is this exchange's reply. -/
private partial def recvReply (c : Net.Tcp.Client) (acc : String) :
    LeanIn.Task.EAsync IO.Error String := do
  if (acc.splitOn "\n").length > 1 then
    return (acc.splitOn "\n").headD acc
  match ← Net.Tcp.recv c 4096 none with
  | some bytes => recvReply c (acc ++ String.fromUTF8! bytes)
  | none => throw (.userError s!"rf1: the peer closed before the reply line ended: [{acc}]")

/-- One request/response exchange on a connected client. -/
private def exchange (c : Net.Tcp.Client) (id body : String) :
    LeanIn.Task.EAsync IO.Error String := do
  Net.Tcp.sendAll c #[(wireLine id body).toUTF8]
  recvReply c ""

/-- Emit one exchange record: the id the exchange used and the reply its own call returned. A failure is
reported as `ERR` here and its text on a separate note line, so a failed exchange cannot bind a value that
looks like a reply. -/
private def emitExchange (who id reply : String) : IO Unit :=
  say s!"rf1|exchange|who={who}|id={id}|reply={oneLine reply}"

/-- The `Runtime.runFresh` program: connect, exchange request `fresh-1`, return the client and the reply. -/
private def freshStep (port : UInt16) :
    LeanIn.Task.EAsync IO.Error (Net.Tcp.Client × String) := do
  let c ← Net.Tcp.connect (Runtime.loopback port)
  let reply ← exchange c "fresh-1" "payload-fresh-1"
  return (c, reply)

/-- The first plain `Runtime.run` program: connect a second client and exchange request `plain-1`. -/
private def plainOpen (port : UInt16) :
    LeanIn.Task.EAsync IO.Error (Net.Tcp.Client × String) := do
  let c ← Net.Tcp.connect (Runtime.loopback port)
  let reply ← exchange c "plain-1" "payload-plain-1"
  return (c, reply)

/-- The later plain `Runtime.run` program: exchange request `plain-2` over the retained client. -/
private def plainAgain (c : Net.Tcp.Client) : LeanIn.Task.EAsync IO.Error String :=
  exchange c "plain-2" "payload-plain-2"

/-- The caller. `args` holds the peer's loopback port. -/
def RF1 (args : List String) : IO UInt32 := do
  let port : UInt16 :=
    match args with
    | p :: _ => (p.toNat?.getD 0).toUInt16
    | [] => 0
  if port == 0 then
    IO.eprintln "rf1Driver: the peer port is absent"
    return 2
  say "rf1Driver|started"

  -- The listener-bound state exists before either entry, and carries no traffic of its own.
  let _listener ← Runtime.Listener.bind (Runtime.loopback 0)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1

  -- 1. The fresh entry, with the listener already bound.
  let mut fresh : Option (Net.Tcp.Client × String) := none
  try
    match ← Runtime.runFresh e (freshStep port) with
    | .ok pair => fresh := some pair
    | .error err => say s!"rf1note|fresh-failed|{oneLine (toString err)}"
  catch err =>
    say s!"rf1note|fresh-threw|{oneLine (toString err)}"
  emitExchange "fresh" "fresh-1" (match fresh with
    | some (_, reply) => reply
    | none => "ERR")

  -- 2. One more public send on that client, after the entry returned. The call that a fresh client's loop
  -- owned is over, so this attempt must not succeed; which failure it reports is not part of the outcome.
  let mut postResult := "no-client"
  let mut postDetail := "the fresh entry returned no client"
  if let some (c, _) := fresh then
    try
      match ← Runtime.run e
          (Net.Tcp.sendAll c #[(wireLine "postreturn" "payload-postreturn").toUTF8]) with
      | .ok () => do
        postResult := "ok"
        postDetail := "accepted"
      | .error err => do
        postResult := "refused"
        postDetail := oneLine (toString err)
    catch err =>
      postResult := "refused"
      postDetail := oneLine (toString err)
  say s!"rf1|postReturn|result={postResult}|detail={postDetail}"

  -- 3. The listener-bound plain entry: a client created and used inside one call.
  let mut plain : Option (Net.Tcp.Client × String) := none
  try
    match ← Runtime.run e (plainOpen port) with
    | .ok pair => plain := some pair
    | .error err => say s!"rf1note|plain1-failed|{oneLine (toString err)}"
  catch err =>
    say s!"rf1note|plain1-threw|{oneLine (toString err)}"
  emitExchange "plain-1" "plain-1" (match plain with
    | some (_, reply) => reply
    | none => "ERR")

  -- 4. The same client, used by a later plain entry.
  let mut plainReply := "ERR"
  if let some (c, _) := plain then
    try
      match ← Runtime.run e (plainAgain c) with
      | .ok reply => plainReply := reply
      | .error err => say s!"rf1note|plain2-failed|{oneLine (toString err)}"
    catch err =>
      say s!"rf1note|plain2-threw|{oneLine (toString err)}"
  emitExchange "plain-2" "plain-2" plainReply

  Runtime.Io.stop
  say "rf1Driver|done"
  return 0

end RunFreshContract

public def main (args : List String) : IO UInt32 := RunFreshContract.RF1 args
