module

public import Std
public import LeanIn.Test.AwaitControl

public section

/-- Entry point for the `awaitcontrols` executable: the typed-channel probe modes print their
`awaitable|scenario=AC1|` or `awaitable|scenario=AC2|` record, the typed spawn-and-join mode prints
`awaitable|scenario=AJ1|`, the mixed race modes print `awaitable|scenario=AR1|` or
`awaitable|scenario=AR2|`, the affinity modes print `awaitable|scenario=AA1|` or `awaitable|scenario=AA2|`, the cancellation mode prints
`awaitable|scenario=AA3|`, the select modes print `awaitable|scenario=SE1|`,
`awaitable|scenario=SE2|`, `awaitable|scenario=SE3|` or `awaitable|scenario=SE4|`, and each
`exits 0; an unknown mode exits 2. -/
def main (args : List String) : IO UInt32 :=
  LeanIn.Test.runAwaitControls args

end
