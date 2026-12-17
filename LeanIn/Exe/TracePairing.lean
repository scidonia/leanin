module

import LeanIn
import LeanIn.Test.TracePairing

/-!
# `tracePair` — record and pair a child's observable trace

`tracePair record --scenario <id> --base <rev> --out <path> [--column <label>=<prefix>:<field>]...
  [--stdin-file <path>] -- <cmd> [args...]`

`tracePair pair --record <path> [--scenario <id>] [--stdin-file <path>] -- <cmd> [args...]`

`tracePair shape --shape <linear|result|trycatch|machinecall|spawnawait|finalizer|timer>
  --side <compiled|cps>`

`record` runs the child once, captures stdout, stderr and exit status byte-exactly, extracts each declared
column from the captured stdout, and writes a self-describing artifact without overwriting an existing path.
`pair` replays the child against a parsed artifact, prints exactly one `trace-pair|verdict=...` summary line
before any `trace-diverge|...` lines, and exits 0 on a match or 1 on divergence. Setup failures (usage,
unparseable record, refused overwrite, spawn/IO failure, missing stdin file, scenario mismatch or
record-integrity failure) exit 2 with their diagnostic on stderr. `shape` runs one paired emission shape on the
selected side and prints its trace and arm summary.
-/

open LeanIn.Test.TracePairing

private def setupError (message : String) : IO UInt32 := do
  IO.eprintln s!"tracePair: {message}"
  (← IO.getStderr).flush
  pure 2

private def splitAtDoubleDash (args : List String) : Option (List String × List String) :=
  let rec go (acc : List String) : List String → Option (List String × List String)
    | [] => none
    | "--" :: rest => some (acc.reverse, rest)
    | x :: rest => go (x :: acc) rest
  go [] args

private def checkArgvNewlines (argv : List String) : Option Nat :=
  let rec go (i : Nat) (xs : List String) : Option Nat :=
    match xs with
    | [] => none
    | x :: rest =>
        if x.toList.any (fun c => c == '\n') then some i else go (i + 1) rest
  go 0 argv

private structure RecordState where
  scenario : Option String
  base : Option String
  out : Option String
  columns : Array ColumnDecl
  stdinFile : Option String

private def emptyRecordState : RecordState :=
  { scenario := none, base := none, out := none, columns := #[], stdinFile := none }

private partial def parseRecordFlags (flags : List String) (st : RecordState) :
    Except String RecordState :=
  match flags with
  | [] => .ok st
  | "--scenario" :: v :: rest =>
      if st.scenario.isSome then .error "duplicate --scenario"
      else parseRecordFlags rest { st with scenario := some v }
  | "--base" :: v :: rest =>
      if st.base.isSome then .error "duplicate --base"
      else parseRecordFlags rest { st with base := some v }
  | "--out" :: v :: rest =>
      if st.out.isSome then .error "duplicate --out"
      else parseRecordFlags rest { st with out := some v }
  | "--stdin-file" :: v :: rest =>
      if st.stdinFile.isSome then .error "duplicate --stdin-file"
      else parseRecordFlags rest { st with stdinFile := some v }
  | "--column" :: v :: rest =>
      match parseColumnDecl v with
      | .ok decl => parseRecordFlags rest { st with columns := st.columns.push decl }
      | .error m => .error m
  | flag :: _ => .error s!"unknown or incomplete record flag [{flag}]"

private structure PairState where
  recordPath : Option String
  scenario : Option String
  stdinFile : Option String

private def emptyPairState : PairState :=
  { recordPath := none, scenario := none, stdinFile := none }

private partial def parsePairFlags (flags : List String) (st : PairState) :
    Except String PairState :=
  match flags with
  | [] => .ok st
  | "--record" :: v :: rest =>
      if st.recordPath.isSome then .error "duplicate --record"
      else parsePairFlags rest { st with recordPath := some v }
  | "--scenario" :: v :: rest =>
      if st.scenario.isSome then .error "duplicate --scenario"
      else parsePairFlags rest { st with scenario := some v }
  | "--stdin-file" :: v :: rest =>
      if st.stdinFile.isSome then .error "duplicate --stdin-file"
      else parsePairFlags rest { st with stdinFile := some v }
  | "--column" :: _ => .error "pair takes no --column flags; column declarations travel in the record"
  | flag :: _ => .error s!"unknown or incomplete pair flag [{flag}]"

private def readOptionalStdin (path? : Option String) : IO (Except String (Option ByteArray)) := do
  match path? with
  | none => pure (.ok none)
  | some path =>
      try
        let bytes ← IO.FS.readBinFile ⟨path⟩
        pure (.ok (some bytes))
      catch e => pure (.error s!"cannot read stdin file [{path}]: {e}")

private def readFileBytes (path : String) : IO (Except String ByteArray) := do
  try
    pure (.ok (← IO.FS.readBinFile ⟨path⟩))
  catch e => pure (.error s!"cannot read [{path}]: {e}")

private def writeFileBytes (path : String) (bytes : ByteArray) : IO (Except String Unit) := do
  try
    IO.FS.writeBinFile ⟨path⟩ bytes
    pure (.ok ())
  catch e => pure (.error s!"cannot write [{path}]: {e}")

private structure RecordOpts where
  scenario : String
  base : String
  out : String
  columns : Array ColumnDecl
  stdinFile : Option String
  child : List String

private def collectColumns (stdout : ByteArray) (decls : List ColumnDecl)
    (acc : Array ColumnEntry) : Except String (Array ColumnEntry) :=
  match decls with
  | [] => .ok acc
  | d :: rest =>
      match requireColumnValue stdout d with
      | .ok v => collectColumns stdout rest (acc.push { decl := d, value := v })
      | .error m => .error m

private def runRecord (opts : RecordOpts) : IO UInt32 := do
  match checkArgvNewlines opts.child with
  | some idx => setupError s!"record: argv[{idx}] contains a literal newline"
  | none =>
      if ← System.FilePath.pathExists ⟨opts.out⟩ then
        setupError s!"record: refusing to overwrite existing record [{opts.out}]"
      else
        match ← readOptionalStdin opts.stdinFile with
        | .error msg => setupError s!"record: {msg}"
        | .ok stdinBytes =>
            match opts.child with
            | [] => setupError "record: missing child command after --"
            | file :: argList =>
                match ← captureProcess file argList.toArray stdinBytes with
                | .error e => setupError s!"record: {describeError e}"
                | .ok cap =>
                    match collectColumns cap.stdout opts.columns.toList #[] with
                    | .error m => setupError s!"record: {m}"
                    | .ok cols =>
                        let record : Record := {
                          scenario := opts.scenario
                          base := opts.base
                          exitCode := cap.exitCode
                          args := opts.child.toArray
                          columns := cols
                          stdout := cap.stdout
                          stderr := cap.stderr
                        }
                        match ← writeFileBytes opts.out (renderRecord record) with
                        | .error m => setupError s!"record: {m}"
                        | .ok () => pure 0

private structure PairOpts where
  recordPath : String
  scenario : Option String
  stdinFile : Option String
  child : List String

private def pairWithRecord (opts : PairOpts) (record : Record) : IO UInt32 := do
  match checkRecordIntegrity record with
  | .error label =>
      IO.eprintln s!"record-integrity|label={label}"
      (← IO.getStderr).flush
      pure 2
  | .ok () =>
      match ← readOptionalStdin opts.stdinFile with
      | .error msg => setupError s!"pair: {msg}"
      | .ok stdinBytes =>
          match opts.child with
          | [] => setupError "pair: missing child command after --"
          | file :: argList =>
              match ← captureProcess file argList.toArray stdinBytes with
              | .error e => setupError s!"pair: {describeError e}"
              | .ok cap =>
                  let divs := pairCompare record cap
                  let diverged := !divs.isEmpty
                  IO.println (verdictLine record diverged)
                  for line in divs do
                    IO.println line
                  (← IO.getStdout).flush
                  if diverged then pure 1 else pure 0

private def runPair (opts : PairOpts) : IO UInt32 := do
  match ← readFileBytes opts.recordPath with
  | .error msg => setupError s!"pair: {msg}"
  | .ok bytes =>
      match parseArtifact bytes with
      | .error msg => setupError s!"pair: {msg}"
      | .ok record =>
          match opts.scenario with
          | some s =>
              if s != record.scenario then
                setupError s!"pair: --scenario [{s}] does not match record scenario [{record.scenario}]"
              else pairWithRecord opts record
          | none => pairWithRecord opts record

private def runRecordCli (rest : List String) : IO UInt32 := do
  match splitAtDoubleDash rest with
  | none => setupError "record: flags must be followed by '--' and the child argv"
  | some (flags, child) =>
      if child.isEmpty then setupError "record: missing child command after --"
      else
        match parseRecordFlags flags emptyRecordState with
        | .error m => setupError s!"record: {m}"
        | .ok st =>
            match st.scenario, st.base, st.out with
            | some scenario, some base, some out =>
                runRecord {
                  scenario := scenario
                  base := base
                  out := out
                  columns := st.columns
                  stdinFile := st.stdinFile
                  child := child
                }
            | _, _, _ => setupError "record: --scenario, --base and --out are required"

private def runPairCli (rest : List String) : IO UInt32 := do
  match splitAtDoubleDash rest with
  | none => setupError "pair: flags must be followed by '--' and the child argv"
  | some (flags, child) =>
      if child.isEmpty then setupError "pair: missing child command after --"
      else
        match parsePairFlags flags emptyPairState with
        | .error m => setupError s!"pair: {m}"
        | .ok st =>
            match st.recordPath with
            | some recordPath =>
                runPair {
                  recordPath := recordPath
                  scenario := st.scenario
                  stdinFile := st.stdinFile
                  child := child
                }
            | none => setupError "pair: --record is required"

private structure ShapeState where
  shape : Option String
  side : Option String

private def emptyShapeState : ShapeState :=
  { shape := none, side := none }

private partial def parseShapeFlags (flags : List String) (st : ShapeState) :
    Except String ShapeState :=
  match flags with
  | [] => .ok st
  | "--shape" :: v :: rest =>
      if st.shape.isSome then .error "duplicate --shape"
      else parseShapeFlags rest { st with shape := some v }
  | "--side" :: v :: rest =>
      if st.side.isSome then .error "duplicate --side"
      else parseShapeFlags rest { st with side := some v }
  | "--shape" :: [] => .error "missing value for --shape"
  | "--side" :: [] => .error "missing value for --side"
  | flag :: _ => .error s!"unknown or unexpected argument [{flag}]"

private def runShapeCli (rest : List String) : IO UInt32 := do
  match parseShapeFlags rest emptyShapeState with
  | .error m => setupError s!"shape: {m}"
  | .ok st =>
      match st.shape, st.side with
      | some shape, some sideText =>
          if !Shapes.isKnownShape shape then
            setupError s!"shape: unknown shape [{shape}] (expected one of {Shapes.shapeNames})"
          else
            match Shapes.ShapeSide.parse? sideText with
            | none =>
                setupError s!"shape: unknown side [{sideText}] (expected compiled or cps)"
            | some side => Shapes.runShape shape side
      | none, _ => setupError "shape: --shape is required"
      | _, none => setupError "shape: --side is required"

public def main (args : List String) : IO UInt32 := do
  match args with
  | "record" :: rest => runRecordCli rest
  | "pair" :: rest => runPairCli rest
  | "shape" :: rest => runShapeCli rest
  | _ =>
      setupError ("usage: tracePair record --scenario <id> --base <rev> --out <path> " ++
        "[--column <label>=<prefix>:<field>]... [--stdin-file <path>] -- <cmd> [args...]; " ++
        "tracePair pair --record <path> [--scenario <id>] [--stdin-file <path>] -- <cmd> [args...]; " ++
        "tracePair shape --shape <linear|result|trycatch|machinecall|spawnawait|finalizer|timer> " ++
        "--side <compiled|cps>")
