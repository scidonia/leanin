module

public import LeanIn.Net.Error
public import LeanIn.Net.Transport
public import LeanIn.Net.Tcp
public meta import LeanIn.Net.Error
public meta import LeanIn.Net.Transport

public section
/-!
# The transport surface, checked by compilation

These definitions are compile-time witnesses for the surface the network carriers build on: the `Transport`
record (four operations plus the optional sized read), the one-slot `ReadSlot` behind `recv?`, the shared error
and TLS shapes, and `Tcp.Client.claim`. Nothing here runs: each definition either names a value at the exact type
the surface declares, or builds a computation value without stepping it, so no socket, clock, or other external
system is reached.

Changing an operation's parameter or result type, a constructor's arity, or a record field breaks this module's
compilation. That is the contract form `docs/nats-transport-plan.md` §6 records for a surface no runtime consumer
observes yet.
-/

namespace LeanIn.Test.TransportContract

open LeanIn.Net

/-! ## The four-operation transport record -/

/-- A carrier whose every operation refuses: the four fields are each built at the record's declared type, and
none of them stands in for a working carrier. -/
def refusedTransport : Transport Unit where
  recv := fun _ _ => Task.EAsync.fail .closed
  sendAll := fun _ _ => Task.EAsync.fail .closed
  recv? := fun _ _ _ _ _ => Task.EAsync.fail .closed
  close := fun _ => Task.EAsync.fail .closed

/-- Each field, read at its exact declared type, so a changed parameter or result breaks compilation. -/
def recvAt (t : Transport Unit) : Unit → UInt64 →
    Task.EAsync LeanIn.Net.Error (Option ByteArray) :=
  Transport.recv t

def sendAllAt (t : Transport Unit) : Unit → Array ByteArray →
    Task.EAsync LeanIn.Net.Error Unit :=
  Transport.sendAll t

def recv?At (t : Transport Unit) : Runtime.Hooks → Runtime.Clock → Unit →
    Task.Task Unit → Option Std.Time.Millisecond.Offset →
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  Transport.recv? t

/-- The optional size-aware read at its declared type: `none` is a carrier that cannot honor an explicit size, so
a caller must refuse rather than silently reading unsized. -/
def recvSizedAt (t : Transport Unit) :
    Option (Runtime.Hooks → Runtime.Clock → Unit → UInt64 →
      Task.Task Unit → Option Std.Time.Millisecond.Offset →
      Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))) :=
  Transport.recvSized? t

/-- The normalized maximum a sized read applies to a carrier. -/
def normalizeAt (size : UInt64) : UInt64 := LeanIn.Net.normalizeReadSize size

#guard LeanIn.Net.normalizeReadSize 0 == 65536
#guard LeanIn.Net.normalizeReadSize 1 == 1
#guard LeanIn.Net.normalizeReadSize 2 == 2
#guard LeanIn.Net.normalizeReadSize 65536 == 65536
#guard LeanIn.Net.normalizeReadSize 65537 == 65536

def closeAt (t : Transport Unit) : Unit → Task.EAsync LeanIn.Net.Error Unit :=
  Transport.close t

/-! ## The one-slot read behind `recv?` -/

/-- A fresh slot, at `ReadSlot.new`'s declared type. -/
def freshSlot : IO ReadSlot := ReadSlot.new

/-- The diagnostic readiness count the slot's runtime contract reads. -/
def readyCountAt (slot : ReadSlot) : IO Nat := ReadSlot.readyCount slot

/-- Publish a completed read's outcome into the slot. -/
def publishAt (slot : ReadSlot) (outcome : Except LeanIn.Net.Error (Option ByteArray)) :
    Task.EAsync LeanIn.Net.Error Unit :=
  ReadSlot.publish slot outcome

/-- Close the slot; idempotent at the slot's own boundary. -/
def closeSlot (slot : ReadSlot) : IO Unit := ReadSlot.close slot

/-- The cancelable read at its declared type: the injected hooks and clock, the caller's stop task, and the
optional relative deadline. -/
def slotRecvAt (slot : ReadSlot) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  ReadSlot.recv? slot hooks clock stop deadline

/-- One slot's whole lifecycle, sequenced and never run: a fresh slot, the cancelable read's computation built as
a value, a publication built as a value, and the close action. -/
def slotLifecycle (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) :
    IO (Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) ×
      Task.EAsync LeanIn.Net.Error Unit) := do
  let slot ← ReadSlot.new
  let pending := ReadSlot.recv? slot hooks clock stop deadline
  let published := ReadSlot.publish slot (.ok none)
  ReadSlot.close slot
  return (pending, published)

/-! ## The shared error channel -/

def connectError : LeanIn.Net.Error := .connect "x"

def dnsError : LeanIn.Net.Error := .dns "x"

def ioError : LeanIn.Net.Error := .io "x"

def deadlineError : LeanIn.Net.Error := .deadline

def busyError : LeanIn.Net.Error := .busy

def closedError : LeanIn.Net.Error := .closed

/-- The shared carrier-failure mapping, at its declared type. -/
def errorOfIO (e : IO.Error) : LeanIn.Net.Error := LeanIn.Net.Error.ofIO e

/-! ## The TLS config and error shapes -/

def defaultConfig : LeanIn.Net.Tls.Config := default

/- The default config verifies against the platform's CA bundle: `caFile` is `none`. A changed field default
breaks this evaluation. -/
#guard LeanIn.Test.TransportContract.defaultConfig.caFile.isNone

def configWithoutCa : LeanIn.Net.Tls.Config := LeanIn.Net.Tls.Config.mk none

def configWithCa (path : System.FilePath) : LeanIn.Net.Tls.Config :=
  LeanIn.Net.Tls.Config.mk (some path)

def caFileOf (config : LeanIn.Net.Tls.Config) : Option System.FilePath := config.caFile

def tlsConnectError : LeanIn.Net.Tls.Error := .connect "x"

def tlsTimeoutError : LeanIn.Net.Tls.Error := .timeout

def tlsIoError : LeanIn.Net.Tls.Error := .io "x"

/-- The three `Tls.Error` constructors and no others: this match is exhaustive with no wildcard, so a fourth
constructor fails to elaborate. -/
def tlsErrorCases : LeanIn.Net.Tls.Error → Bool
  | .connect _ => true
  | .timeout => true
  | .io _ => true

#check (inferInstance : Inhabited LeanIn.Net.Tls.Config)
#check (inferInstance : Repr LeanIn.Net.Tls.Error)
#check (inferInstance : BEq LeanIn.Net.Tls.Error)
#check (inferInstance : DecidableEq LeanIn.Net.Tls.Error)

#guard LeanIn.Net.Tls.Error.connect "x" == LeanIn.Net.Tls.Error.connect "x"
#guard (LeanIn.Net.Tls.Error.timeout == LeanIn.Net.Tls.Error.io "x") = false
#guard decide (LeanIn.Net.Tls.Error.io "x" = LeanIn.Net.Tls.Error.io "x")

/-! ## The exclusive TCP claim -/

/-- `Tcp.Client.claim` hands the already-connected `Runtime.Conn` out on the shared error channel, so a later
carrier owns both directions without the admission record escaping. A client with an active read, an active
write, or an earlier claim refuses with `.busy`; a closed or shut-down one refuses with `.closed`. -/
def claimAt (client : Tcp.Client) : Task.EAsync LeanIn.Net.Error LeanIn.Runtime.Conn :=
  LeanIn.Net.Tcp.claim client

end LeanIn.Test.TransportContract
end
