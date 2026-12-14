module

public import Std
public import LeanIn.Test.AwaitControl

public section

/-- Entry point for the `awaitcontrols` executable: the two typed-channel probe modes print their
`awaitable|scenario=AC1|` or `awaitable|scenario=AC2|` record and exit 0; an unknown mode exits 2. -/
def main (args : List String) : IO UInt32 :=
  LeanIn.Test.runAwaitControls args

end
