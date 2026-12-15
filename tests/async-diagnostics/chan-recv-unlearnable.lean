import LeanIn
import LeanIn.Async
import LeanIn.Task.Sync
open LeanIn

-- A channel operand the compiler cannot learn the element type from: `p.2` projects the channel out of a
-- threaded pair parameter rather than being a threaded channel parameter itself. Binding the receive result
-- un-ascribed across a second suspension must fail with the field named, never a silent placeholder.
async def trapChanRecvUnlearnable (p : Nat × LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) : Unit := do
  let chanMsg := await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv p.2))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  let _seen := chanMsg
  await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
