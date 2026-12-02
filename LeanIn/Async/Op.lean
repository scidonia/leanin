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

def read (ops : Interface) (duration : Std.Time.Millisecond.Offset) (maxBytes : UInt64)
    (resume : ReadResult → IO Unit) : IO Unit :=
  ops.readFn duration maxBytes resume

def send (ops : Interface) (bytes : ByteArray) (resume : Except IO.Error Unit → IO Unit) : IO Unit :=
  ops.sendFn bytes resume

def sendAll (ops : Interface) (chunks : Array ByteArray)
    (resume : Except IO.Error Unit → IO Unit) : IO Unit :=
  ops.sendAllFn chunks resume

def close (ops : Interface) (resume : Bool → IO Unit) : IO Unit :=
  ops.closeFn resume

end LeanIn.Async.Op

end
