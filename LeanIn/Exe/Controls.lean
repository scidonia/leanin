module

public import Std

public import LeanIn.Test.Control
public import LeanIn.Test.Send
public import LeanIn.Test.ExecutorNarrowing
public import LeanIn.Exe.PinnedLaneBench

public section

/-- Entry point for the `controls` executable: `--pinned-lane-bench` runs the pinned lane's measurement
driver (`nix develop -c lake exe controls --pinned-lane-bench`), and every other invocation is the
bridge-axiom controls, unchanged. -/
def main (args : List String) : IO UInt32 :=
  match args with
  | "--pinned-lane-bench" :: rest => LeanIn.Exe.PinnedLaneBench.run rest
  | _ => LeanIn.Test.main args

end
