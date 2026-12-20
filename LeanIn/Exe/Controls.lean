module

public import Std

public import LeanIn.Test.Control
public import LeanIn.Test.Send
public import LeanIn.Test.ExecutorNarrowing
public import LeanIn.Exe.PinnedLaneBench
public import LeanIn.Exe.SelfStdioDriver
public import LeanIn.Exe.LoopBoundaryDriver

public section

/-- Entry point for the `controls` executable: `--pinned-lane-bench` runs the pinned lane's measurement
driver (`nix develop -c lake exe controls --pinned-lane-bench`), `--self-stdio <id>` runs the self-stdio
driver modes (`SS5`–`SS8`), `--lane-handoff <case>` runs one public lane-handoff control case (or lists the
cases when no case is given; records `record:lanehandoff|case=<case>|...`, exit 0 on success, 1 on a scenario
assertion, 2 on setup error), `--vm-errors-raise-pair <case> --side <compiled|reference>` runs one
raise-pair case, `--machine-composition <case> --side <compiled|reference>` runs one machine-composition
case, `--machine-inlining <case> --side <compiled|reference>` runs one machine-inlining case,
`--machine-bracket <case> --side <compiled|reference>` runs one machine-bracket compiled/reference
or compiled-only case,
`--machine-inlining bench [--iterations N --pairs P]` runs the paired inlining/capture measurement
driver, `--machine-inlining capture` runs the capture-lifetime controls, `--refusal-message <RM1|RM2|RM3|RM4|RM5|RM6|table>`
runs the refusal-message observation mode (with `RM4` taking the `plain`, `carrier`, `nested` or `drive` leg),
and every other invocation is the bridge-axiom controls, unchanged. `--public-wake <case>` runs one
test-only public-wake contract control case (`PWC1`–`PWC8`; records `record:publicwake|case=<case>|...`), and
`--lock-hotpath <case>` runs one test-only lock/executor hot-path contract control case (`LH1`–`LH5`; records
`record:lockhotpath|case=<case>|...`). -/
def main (args : List String) : IO UInt32 :=
  match args with
  | "--pinned-lane-bench" :: rest => LeanIn.Exe.PinnedLaneBench.run rest
  | "--self-stdio" :: rest => LeanIn.Exe.SelfStdioDriver.run rest
  | "--loop-boundary" :: rest => LeanIn.Exe.LoopBoundaryDriver.run rest
  | "--vm-errors-raise-pair" :: rest => LeanIn.Test.vmErrorsRaisePair rest
  | "--machine-composition" :: rest => LeanIn.Test.machineComposition rest
  | "--machine-inlining" :: rest => LeanIn.Test.machineInlining rest
  | "--machine-bracket" :: rest => LeanIn.Test.machineBracket rest
  | "--refusal-message" :: rest => LeanIn.Test.refusalMessageRun rest
  | "--public-wake" :: rest => LeanIn.Test.main ("--public-wake" :: rest)
  | _ => LeanIn.Test.main args

end
