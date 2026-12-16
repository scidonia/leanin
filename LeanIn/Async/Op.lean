module

public import Std


public section

namespace LeanIn.Async.Op

abbrev ReadResult := Option (Except IO.Error (Option ByteArray))

structure Interface where
  readFn : Std.Time.Millisecond.Offset → UInt64 → (ReadResult → IO Unit) → IO Unit
  sendFn : ByteArray → (Except IO.Error Unit → IO Unit) → IO Unit
  sendAllFn : Array ByteArray → (Except IO.Error Unit → IO Unit) → IO Unit
  closeFn : (Bool → IO Unit) → IO Unit

/-- **Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def read (ops : Interface) (duration : Std.Time.Millisecond.Offset) (maxBytes : UInt64)
    (resume : ReadResult → IO Unit) : IO Unit :=
  ops.readFn duration maxBytes resume

/-- **Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def send (ops : Interface) (bytes : ByteArray) (resume : Except IO.Error Unit → IO Unit) : IO Unit :=
  ops.sendFn bytes resume

/-- **Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def sendAll (ops : Interface) (chunks : Array ByteArray)
    (resume : Except IO.Error Unit → IO Unit) : IO Unit :=
  ops.sendAllFn chunks resume

/-- **Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def close (ops : Interface) (resume : Bool → IO Unit) : IO Unit :=
  ops.closeFn resume

end LeanIn.Async.Op

end
