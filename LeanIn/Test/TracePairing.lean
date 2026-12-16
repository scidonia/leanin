module

public import LeanIn
public import LeanIn.Async
public import LeanIn.Net.Process
public import LeanIn.Net.BufReader
public import LeanIn.Net.Pipe

public section

/-!
# Trace-pairing harness core

The library surface behind the `tracePair` executable: the record artifact renderer and parser, the transcript
differ and field decomposer, the declared-column extractor, and the child-capture core. The artifact records a
child's observable trace at a base revision (stdout and stderr bytes, exit status, argv and declared arm-count
columns) and pairing replays the child against that artifact, reporting the first divergent line, differing
fields, column mismatches, exit status and stderr differences.

The child-capture core is written as a compiled machine so its awaits on the process, pipe and buffered-reader
surfaces are explicit shifts rather than continuation lambdas: it spawns through `LeanIn.Net.Process`, drives the
child's pipes through `LeanIn.Net.Pipe.connectedStream` and reads stdout and stderr as newline-delimited spans
through `LeanIn.Net.BufReader.recvUntil`, awaiting `Process.wait` before it returns so no live child outlives the
request.
-/

namespace LeanIn.Test.TracePairing

/-! ## Escaping and byte helpers -/

private def hexDigitLower (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Render one byte with the pinned escaping table: backslash, pipe, newline and carriage return get their
named escapes; printable ASCII stays literal; any other byte is `\xNN`. -/
private def escapeByte (b : UInt8) : String :=
  if b == 0x0A then "\\n"
  else if b == 0x0D then "\\r"
  else if b == 0x5C then "\\\\"
  else if b == 0x7C then "\\|"
  else if b >= 0x20 && b < 0x7F then String.singleton (Char.ofNat b.toNat)
  else s!"\\x{hexDigitLower (b.toNat / 16)}{hexDigitLower (b.toNat % 16)}"

/-- Render a byte sequence with the pinned escaping table, in byte order. -/
def escapeBytes (b : ByteArray) : String :=
  b.toList.foldl (fun acc x => acc ++ escapeByte x) ""

/-- Render a string as an escaped report value. -/
def escapeString (s : String) : String :=
  escapeBytes s.toUTF8

private def isDigitByte (b : UInt8) : Bool :=
  b >= 0x30 && b <= 0x39

private def isDigits (b : ByteArray) : Bool :=
  b.size > 0 && b.toList.all isDigitByte

private partial def indexOfByte (b : ByteArray) (target : UInt8) (start : Nat) : Option Nat :=
  if start >= b.size then none
  else if b.get! start == target then some start
  else indexOfByte b target (start + 1)

private partial def scanLines (b : ByteArray) (start : Nat) (acc : List ByteArray) : List ByteArray :=
  match indexOfByte b 0x0A start with
  | some idx => scanLines b (idx + 1) (acc ++ [b.extract start idx])
  | none => if start < b.size then acc ++ [b.extract start b.size] else acc

/-- Split on `\n`; a trailing newline does not produce a final empty line. -/
def linesOf (b : ByteArray) : List ByteArray :=
  scanLines b 0 []

private partial def splitTokensAux (b : ByteArray) (start : Nat) (acc : List ByteArray) : List ByteArray :=
  match indexOfByte b 0x7C start with
  | some idx => splitTokensAux b (idx + 1) (acc ++ [b.extract start idx])
  | none => acc ++ [b.extract start b.size]

/-- Split a line on the `|` separator. -/
private def splitTokens (b : ByteArray) : List ByteArray :=
  splitTokensAux b 0 []

private def bytesStartsWith (b pref : ByteArray) : Bool :=
  pref.size <= b.size &&
    (List.range pref.size).all (fun i => b.get! i == pref.get! i)

private def bytesEqualAt (b : ByteArray) (off : Nat) (target : ByteArray) : Bool :=
  off + target.size <= b.size &&
    (List.range target.size).all (fun i => b.get! (off + i) == target.get! i)

private def endsWithNewline (b : ByteArray) : Bool :=
  b.size > 0 && b.get! (b.size - 1) == 0x0A

private partial def nthOpt {α : Type} (xs : List α) (n : Nat) : Option α :=
  match xs, n with
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: rest, n + 1 => nthOpt rest n

/-! ## String splitting helpers -/

private def stripPrefix (s pref : String) : Option String :=
  if s.startsWith pref then
    match s.splitOn pref with
    | _ :: rest => some (String.intercalate pref rest)
    | [] => none
  else none

private def splitOnce (s sep : String) : Option (String × String) :=
  match s.splitOn sep with
  | [] => none
  | first :: rest =>
      if rest.isEmpty then none
      else some (first, String.intercalate sep rest)

private def splitLastColon (s : String) : Option (String × String) :=
  match (s.splitOn ":").reverse with
  | [] => none
  | last :: revInit =>
      if revInit.isEmpty then none
      else some (String.intercalate ":" revInit.reverse, last)

private partial def parseOrderedValues (rest : String) (keys : List String)
    (acc : List String) : Option (List String) :=
  match keys with
  | [] => some acc.reverse
  | k :: ks =>
      match stripPrefix rest (k ++ "=") with
      | none => none
      | some after =>
          match ks with
          | [] =>
              if after.isEmpty then none else some ((after :: acc).reverse)
          | next :: _ =>
              match splitOnce after ("|" ++ next ++ "=") with
              | none => none
              | some (v, tailNext) =>
                  if v.isEmpty then none
                  else parseOrderedValues (next ++ "=" ++ tailNext) ks (v :: acc)

/-! ## Data model -/

/-- One declared arm-count extractor: a literal stdout-line prefix and a `k=v` field on that line. -/
structure ColumnDecl where
  label : String
  linePrefix : String
  field : String
  deriving Inhabited, BEq, Repr

/-- A declared column together with its recorded decimal value. -/
structure ColumnEntry where
  decl : ColumnDecl
  value : String
  deriving Inhabited, Repr

/-- One parsed record artifact. -/
structure Record where
  scenario : String
  base : String
  exitCode : Nat
  args : Array String
  columns : Array ColumnEntry
  stdout : ByteArray
  stderr : ByteArray
  deriving Inhabited

/-- The captured observable result of one child invocation. -/
structure Capture where
  exitCode : Nat
  stdout : ByteArray
  stderr : ByteArray
  deriving Inhabited

/-- The outcome of extracting one declared column from a transcript. -/
inductive ColumnExtract where
  /-- The field was found and is a decimal integer, kept as its digit text. -/
  | ok (value : String)
  /-- No matching line or no matching field token was present. -/
  | absent
  /-- The field was present but not a decimal integer; carries its rendered value. -/
  | nonDecimal (rendered : String)
  deriving Inhabited

/-! ## Column declarations and extraction -/

/-- Parse one `--column <label>=<prefix>:<field>` declaration, splitting at the first `=` and the last `:`. -/
def parseColumnDecl (spec : String) : Except String ColumnDecl :=
  match spec.splitOn "=" with
  | label :: rest =>
      if rest.isEmpty then
        .error s!"column declaration [{spec}] has no '=' separating the label"
      else
        let wherePart := String.intercalate "=" rest
        match splitLastColon wherePart with
        | none => .error s!"column declaration [{spec}] has no ':' separating prefix and field"
        | some (pref, field) =>
            if label.isEmpty || pref.isEmpty || field.isEmpty then
              .error s!"column declaration [{spec}] has an empty label, prefix or field"
            else
              .ok { label := label, linePrefix := pref, field := field }
  | [] => .error s!"column declaration [{spec}] has no '=' separator"

/-- Extract the first `<field>=` token on the first stdout line beginning with `prefix`. -/
def extractColumn (stdout : ByteArray) (pref field : String) : ColumnExtract :=
  let prefixBytes := pref.toUTF8
  let fieldPrefix := (field ++ "=").toUTF8
  let rec findLine : List ByteArray → Option ByteArray
    | [] => none
    | line :: rest => if bytesStartsWith line prefixBytes then some line else findLine rest
  match findLine (linesOf stdout) with
  | none => .absent
  | some line =>
      let rec findToken : List ByteArray → Option ByteArray
        | [] => none
        | tok :: rest =>
            if bytesStartsWith tok fieldPrefix then
              some (tok.extract fieldPrefix.size tok.size)
            else findToken rest
      match findToken (splitTokens line) with
      | none => .absent
      | some valueBytes =>
          if isDigits valueBytes then
            .ok (String.fromUTF8! valueBytes)
          else
            .nonDecimal (escapeBytes valueBytes)

/-- Record-time extraction: the column must resolve to a decimal integer, else the label is named. -/
def requireColumnValue (stdout : ByteArray) (decl : ColumnDecl) : Except String String :=
  match extractColumn stdout decl.linePrefix decl.field with
  | .ok v => .ok v
  | .absent =>
      .error s!"column [{decl.label}]: no stdout line begins with [{decl.linePrefix}] carrying [{decl.field}=]"
  | .nonDecimal rendered =>
      .error s!"column [{decl.label}]: field [{decl.field}] is not a decimal integer: [{rendered}]"

/-! ## Artifact rendering and parsing -/

private def renderArgLines (args : List String) : String :=
  let rec go (i : Nat) (xs : List String) (acc : String) : String :=
    match xs with
    | [] => acc
    | a :: rest => go (i + 1) rest (acc ++ s!"trace-arg|{i}|{a}\n")
  go 0 args ""

private def renderColumnLines (columns : Array ColumnEntry) : String :=
  columns.toList.foldl
    (fun acc c =>
      acc ++ s!"trace-column|label={c.decl.label}|where={c.decl.linePrefix}:{c.decl.field}|value={c.value}\n")
    ""

/-- Render a record artifact: metadata header, one line per argv element, one line per declared column, then
the two raw byte sections framed by their markers and byte counts. -/
def renderRecord (r : Record) : ByteArray :=
  let header :=
    s!"trace-record|scenario={r.scenario}|base={r.base}|exit={r.exitCode}" ++
      s!"|bytes-out={r.stdout.size}|bytes-err={r.stderr.size}\n"
  let metaText := header ++ renderArgLines r.args.toList ++ renderColumnLines r.columns ++ "trace-stdout\n"
  metaText.toUTF8 ++ r.stdout ++ "trace-stderr\n".toUTF8 ++ r.stderr

private partial def collectMetaLines (bytes : ByteArray) (start : Nat) (acc : List String) :
    Except String (List String × Nat) :=
  if start >= bytes.size then
    .error "artifact ended before the trace-stdout section marker"
  else
    match indexOfByte bytes 0x0A start with
    | none => .error "artifact ended before the trace-stdout section marker"
    | some idx =>
        match String.fromUTF8? (bytes.extract start idx) with
        | none => .error "artifact metadata is not valid UTF-8"
        | some line =>
            if line == "trace-stdout" then
              .ok (acc.reverse, idx + 1)
            else
              collectMetaLines bytes (idx + 1) (line :: acc)

private structure HeaderFields where
  scenario : String
  base : String
  exitCode : Nat
  bytesOut : Nat
  bytesErr : Nat

private def parseHeader (line : String) : Except String HeaderFields :=
  match stripPrefix line "trace-record|" with
  | none => .error "artifact is missing its trace-record header"
  | some rest =>
      match parseOrderedValues rest ["scenario", "base", "exit", "bytes-out", "bytes-err"] [] with
      | some [scenario, base, exitText, outText, errText] =>
          match exitText.toNat?, outText.toNat?, errText.toNat? with
          | some exitCode, some bytesOut, some bytesErr =>
              .ok { scenario, base, exitCode, bytesOut, bytesErr }
          | _, _, _ => .error "artifact header carries a non-decimal exit or byte count"
      | _ => .error "artifact header does not carry scenario, base, exit, bytes-out and bytes-err in order"

private partial def parseMetadataLines (ls : List String) (argCount : Nat) (args : List String)
    (columns : Array ColumnEntry) :
    Except String (List String × Array ColumnEntry) :=
  match ls with
  | [] => .ok (args.reverse, columns)
  | line :: rest =>
      if line.startsWith "trace-arg|" then
        match stripPrefix line "trace-arg|" with
        | none => .error "malformed trace-arg line"
        | some after =>
            match splitOnce after "|" with
            | none => .error "malformed trace-arg line"
            | some (idxText, arg) =>
                match idxText.toNat? with
                | none => .error "trace-arg index is not a decimal integer"
                | some idx =>
                    if idx != argCount then
                      .error s!"trace-arg index {idx} is out of order (expected {argCount})"
                    else
                      parseMetadataLines rest (argCount + 1) (arg :: args) columns
      else if line.startsWith "trace-column|" then
        match stripPrefix line "trace-column|" with
        | none => .error "malformed trace-column line"
        | some after =>
            match parseOrderedValues after ["label", "where", "value"] [] with
            | some [label, whereText, value] =>
                match splitLastColon whereText with
                | none => .error s!"trace-column [{label}] has no ': separating prefix and field"
                | some (pref, field) =>
                    if label.isEmpty || pref.isEmpty || field.isEmpty then
                      .error "trace-column has an empty label, prefix or field"
                    else if !isDigits value.toUTF8 then
                      .error s!"trace-column [{label}] value [{value}] is not a decimal integer"
                    else
                      let decl : ColumnDecl := { label, linePrefix := pref, field }
                      parseMetadataLines rest argCount args (columns.push { decl, value })
            | _ => .error "malformed trace-column line"
      else
        .error s!"artifact has an unknown metadata line: [{line}]"

/-- Parse a record artifact's bytes back into its fields and raw sections. -/
def parseArtifact (bytes : ByteArray) : Except String Record := do
  let (metaLines, dataStart) ← collectMetaLines bytes 0 []
  match metaLines with
  | [] => throw "artifact is missing its trace-record header"
  | header :: rest =>
      let headerFields ← parseHeader header
      let (args, columns) ← parseMetadataLines rest 0 [] #[]
      let stdoutEnd := dataStart + headerFields.bytesOut
      if stdoutEnd > bytes.size then
        throw s!"artifact declared bytes-out={headerFields.bytesOut} past end of file"
      let stdout := bytes.extract dataStart stdoutEnd
      let stderrMarker := "trace-stderr\n".toUTF8
      if !bytesEqualAt bytes stdoutEnd stderrMarker then
        throw "artifact does not place the trace-stderr marker exactly after bytes-out bytes"
      let stderrStart := stdoutEnd + stderrMarker.size
      let stderrEnd := stderrStart + headerFields.bytesErr
      if stderrEnd > bytes.size then
        throw s!"artifact declared bytes-err={headerFields.bytesErr} past end of file"
      if stderrEnd != bytes.size then
        throw "artifact has trailing bytes after the declared stderr section"
      let stderr := bytes.extract stderrStart stderrEnd
      pure {
        scenario := headerFields.scenario
        base := headerFields.base
        exitCode := headerFields.exitCode
        args := args.toArray
        columns
        stdout
        stderr
      }

/-- Record-integrity self-check: re-extract every declared column from the artifact's own stdout section and
require it to equal the recorded value. Returns the offending label on mismatch. -/
def checkRecordIntegrity (r : Record) : Except String Unit :=
  let check (c : ColumnEntry) : Except String Unit :=
    match extractColumn r.stdout c.decl.linePrefix c.decl.field with
    | .ok v =>
        if v == c.value then .ok ()
        else .error c.decl.label
    | _ => .error c.decl.label
  let rec go (cs : List ColumnEntry) : Except String Unit :=
    match cs with
    | [] => .ok ()
    | c :: rest =>
        match check c with
        | .ok () => go rest
        | .error label => .error label
  go r.columns.toList

/-! ## Transcript differ -/

private def commonPrefixLen (a b : List ByteArray) : Nat :=
  match a, b with
  | x :: xs, y :: ys => if x == y then 1 + commonPrefixLen xs ys else 0
  | _, _ => 0

private def fieldsOfLine (line : ByteArray) : Option (List (String × String)) :=
  let rec go (ts : List ByteArray) (acc : List (String × String)) : Option (List (String × String)) :=
    match ts with
    | [] => some acc.reverse
    | tok :: rest =>
        match String.fromUTF8? tok with
        | none => none
        | some s =>
            match s.splitOn "=" with
            | [] => go rest acc
            | key :: more =>
                if more.isEmpty then go rest acc
                else if key.isEmpty then none
                else go rest ((key, String.intercalate "=" more) :: acc)
  go (splitTokens line) []

private def fieldDiffLines (index : Nat) (eLine rLine : ByteArray) : List String :=
  match fieldsOfLine eLine, fieldsOfLine rLine with
  | some ef, some rf =>
      if ef.isEmpty && rf.isEmpty then []
      else
        let eKeys := ef.map Prod.fst
        let rKeys := rf.map Prod.fst
        let keys := eKeys ++ rKeys.filter (fun k => !eKeys.contains k)
        let lookup (fields : List (String × String)) (k : String) : Option String :=
          (fields.find? (fun p => p.1 == k)).map Prod.snd
        keys.filterMap (fun k =>
          let ev := (lookup ef k).getD ""
          let rv := (lookup rf k).getD ""
          if ev != rv then
            some (s!"trace-diverge|kind=line-fields|index={index}|field={escapeString k}" ++
              s!"|expected={escapeString ev}|replayed={escapeString rv}")
          else none)
  | _, _ => []

/-- Compute the stdout divergence lines: first divergent line, field decomposition when both lines carry
`k=v` fields, trailing-newline-only difference at the final line, and line-lost / line-extra for a pure
prefix tail shape. -/
def diffStdout (expected replayed : ByteArray) : List String :=
  if expected == replayed then []
  else
    let eLines := linesOf expected
    let rLines := linesOf replayed
    let common := commonPrefixLen eLines rLines
    let eLen := eLines.length
    let rLen := rLines.length
    if common < eLen && common < rLen then
      match nthOpt eLines common, nthOpt rLines common with
      | some e, some r =>
          let idx := common + 1
          let line := s!"trace-diverge|kind=line-bytes|index={idx}" ++
            s!"|expected={escapeBytes e}|replayed={escapeBytes r}"
          line :: fieldDiffLines idx e r
      | _, _ => []
    else if common == eLen && common == rLen then
      let idx := if eLen == 0 then 1 else eLen
      let eLast := (nthOpt eLines (if eLen == 0 then 0 else eLen - 1)).getD ByteArray.empty
      let rLast := (nthOpt rLines (if rLen == 0 then 0 else rLen - 1)).getD ByteArray.empty
      let eRendered := if endsWithNewline expected then eLast ++ "\n".toUTF8 else eLast
      let rRendered := if endsWithNewline replayed then rLast ++ "\n".toUTF8 else rLast
      [s!"trace-diverge|kind=line-bytes|index={idx}|expected={escapeBytes eRendered}|replayed={escapeBytes rRendered}"]
    else if common == rLen && rLen < eLen then
      let idx := common + 1
      let eMissing := (nthOpt eLines common).getD ByteArray.empty
      [s!"trace-diverge|kind=line-lost|index={idx}|expected={escapeBytes eMissing}"]
    else if common == eLen && eLen < rLen then
      let idx := eLen + 1
      let rExtra := (nthOpt rLines eLen).getD ByteArray.empty
      [s!"trace-diverge|kind=line-extra|index={idx}|replayed={escapeBytes rExtra}"]
    else
      [s!"trace-diverge|kind=line-bytes|index=1|expected={escapeBytes expected}|replayed={escapeBytes replayed}"]

private def firstDiffByte (a b : ByteArray) : Nat :=
  let m := min a.size b.size
  let rec go (i : Nat) : Nat :=
    if i >= m then m
    else if a.get! i != b.get! i then i
    else go (i + 1)
  go 0

private def diffColumns (columns : Array ColumnEntry) (replayed : ByteArray) : List String :=
  columns.toList.filterMap (fun c =>
    match extractColumn replayed c.decl.linePrefix c.decl.field with
    | .ok v =>
        if v == c.value then none
        else
          some (s!"trace-diverge|kind=column|label={escapeString c.decl.label}" ++
            s!"|expected={escapeString c.value}|replayed={escapeString v}")
    | .absent =>
        some (s!"trace-diverge|kind=column|label={escapeString c.decl.label}" ++
          s!"|expected={escapeString c.value}|replayed=absent")
    | .nonDecimal rendered =>
        some (s!"trace-diverge|kind=column|label={escapeString c.decl.label}" ++
          s!"|expected={escapeString c.value}|replayed={rendered}"))

/-- Compare a captured replay against a record: stdout lines (with the first divergent line and differing
fields), all declared columns alongside them, the exit status, and stderr when nothing earlier failed. -/
def pairCompare (record : Record) (captured : Capture) : List String :=
  let lineDivs := diffStdout record.stdout captured.stdout
  let colDivs := diffColumns record.columns captured.stdout
  let stdoutCols := lineDivs ++ colDivs
  let exitDiv :=
    if captured.exitCode == record.exitCode then []
    else [s!"trace-diverge|kind=exit|expected={record.exitCode}|replayed={captured.exitCode}"]
  if !stdoutCols.isEmpty then stdoutCols ++ exitDiv
  else if !exitDiv.isEmpty then exitDiv
  else if record.stderr != captured.stderr then
    [s!"trace-diverge|kind=stderr|first-difference-byte={firstDiffByte record.stderr captured.stderr}|expected-bytes={record.stderr.size}|replayed-bytes={captured.stderr.size}"]
  else []

/-- The verdict line printed before any divergence lines, on both outcomes. -/
def verdictLine (record : Record) (diverged : Bool) : String :=
  let verdict := if diverged then "diverge" else "match"
  s!"trace-pair|verdict={verdict}|scenario={escapeString record.scenario}|base={escapeString record.base}"

/-! ## Child-capture core (compiled machine) -/

private def terminationExit : LeanIn.Net.Process.Termination → Nat
  | .exited status => status.toNat
  | .signalled signal => 128 + signal.toNat

private def ioErrorMessage (e : IO.Error) : String :=
  match e with
  | .userError m => m
  | other => toString other

private def spawnErrorMessage : LeanIn.Net.Process.SpawnError → String
  | .spawnFailed status name => s!"spawning [{name}] failed with libuv status {status}"
  | .refused message => s!"spawn refused: {message}"

async def writeStdin (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (conn : LeanIn.Runtime.Conn) (bytes : ByteArray) (off : Nat) : Unit := do
  if off >= bytes.size then
    return ()
  else
    let r : Except IO.Error Nat :=
      await (LeanIn.Async.awaitOp push (LeanIn.Net.Pipe.connectedStream.write conn (bytes.extract off bytes.size)))
    match r with
    | .error e => throw e
    | .ok n =>
        if n == 0 then
          throw (IO.userError "tracePair: the child stdin accepted no bytes")
        else
          if n > bytes.size - off then
            throw (IO.userError
              s!"tracePair: the child stdin accepted {n} bytes for {bytes.size - off} remaining")
          else
            let off := off + n
            recurse

async def closeStream (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (conn : LeanIn.Runtime.Conn) : Unit := do
  let r : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Net.Pipe.connectedStream.close conn))
  match r with
  | .ok () => return ()
  | .error e => throw e

private def newlineByte : ByteArray := ByteArray.mk #[0x0A]

private def captureLineBound : Nat := 1073741824

async def drainLines (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (reader : LeanIn.Net.BufReader IO.Error LeanIn.Runtime.Conn) (acc : ByteArray) : ByteArray := do
  let acc : ByteArray := acc
  let done : Bool := false
  while !done do
    let r : Except IO.Error LeanIn.Net.RecvUntilResult :=
      await (LeanIn.Async.awaitOp push (LeanIn.Net.BufReader.recvUntil reader newlineByte captureLineBound))
    match r with
    | .error e => throw e
    | .ok (.found chunk) =>
        let acc := acc ++ chunk
    | .ok (.eof chunk) =>
        let acc := acc ++ chunk
        let done := true
    | .ok .capped =>
        throw (IO.userError "tracePair: a captured output line exceeded the capture line bound")
  return acc

async def reapChild (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (p : LeanIn.Net.Process.Process) : Unit := do
  let _killed : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Net.Process.kill p 9))
  let _waited : Except IO.Error LeanIn.Net.Process.Termination :=
    await (LeanIn.Async.awaitOp push (LeanIn.Net.Process.wait p))
  return ()

async def captureChild (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (file : String) (args : Array String) (stdinBytes : Option ByteArray) : Capture := do
  let launch : Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process :=
    await (LeanIn.Async.awaitOp push (LeanIn.Net.Process.spawn file args))
  match launch with
  | .error e => throw (IO.userError s!"tracePair: {spawnErrorMessage e}")
  | .ok proc =>
      let p : LeanIn.Net.Process.Process := proc
      try
        match LeanIn.Net.Process.stdin p with
        | none =>
            throw (IO.userError "tracePair: the child stdin pipe end was absent")
        | some stdinEnd =>
            let stdinConn : LeanIn.Runtime.Conn := stdinEnd
            match stdinBytes with
            | some bytes =>
                await (writeStdin.run () push stdinConn bytes 0)
            | none => pure ()
            await (closeStream.run () push stdinConn)
        match LeanIn.Net.Process.stdout p with
        | none =>
            throw (IO.userError "tracePair: the child stdout pipe end was absent")
        | some outEnd =>
            let outConn : LeanIn.Runtime.Conn := outEnd
            match LeanIn.Net.Process.stderr p with
            | none =>
                throw (IO.userError "tracePair: the child stderr pipe end was absent")
            | some errEnd =>
                let errConn : LeanIn.Runtime.Conn := errEnd
                let outReader : LeanIn.Net.BufReader IO.Error LeanIn.Runtime.Conn :=
                  await (LeanIn.Async.awaitOp push
                    (LeanIn.Task.Async.ofIO
                      (LeanIn.Net.BufReader.create LeanIn.Net.Pipe.connectedStream outConn)))
                let outBytes : ByteArray :=
                  await (drainLines.run () push outReader ByteArray.empty)
                let errReader : LeanIn.Net.BufReader IO.Error LeanIn.Runtime.Conn :=
                  await (LeanIn.Async.awaitOp push
                    (LeanIn.Task.Async.ofIO
                      (LeanIn.Net.BufReader.create LeanIn.Net.Pipe.connectedStream errConn)))
                let errBytes : ByteArray :=
                  await (drainLines.run () push errReader ByteArray.empty)
                await (closeStream.run () push outConn)
                await (closeStream.run () push errConn)
                let term : Except IO.Error LeanIn.Net.Process.Termination :=
                  await (LeanIn.Async.awaitOp push (LeanIn.Net.Process.wait p))
                match term with
                | .error e => throw e
                | .ok t =>
                    return { exitCode := terminationExit t, stdout := outBytes, stderr := errBytes }
      catch e =>
        await (reapChild.run () push p)
        throw e

/-- Run one child under the capture core on a fresh single-carrier executor, returning its captured streams
and exit status or the typed failure. -/
def captureProcess (file : String) (args : Array String) (stdinBytes : Option ByteArray) :
    IO (Except IO.Error Capture) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  try
    let outcome : Except IO.Error Capture ←
      LeanIn.Runtime.run e (captureChild () push file args stdinBytes)
    pure outcome
  catch err => pure (.error err)

/-- Render an IO error's message for a setup diagnostic. -/
def describeError (e : IO.Error) : String := ioErrorMessage e

/-! ## Shape pairing oracle -/

/-! The seven machine emission shapes the migration exercises are paired between a compiled-side body and a
hand-written reference CPS body over one shared scripted in-process effect. Each side prints identical
`shape-step|name=<shape>|step=<label>|value=<v>` lines and ends with an identical
`shape-summary|name=<shape>|arms=<n>` line; nothing reads a live clock, spawns a process, or reaches the
network. The finalizer compiled side is a hand-written machine-shaped stand-in for the M3 target because the
compiler has no finalizer/finally source syntax at this base. -/
namespace Shapes

/-- Which side of one shape pair to run. -/
inductive ShapeSide where
  | compiled
  | cps
  deriving BEq, Repr, Inhabited

/-- Parse a `--side` value. -/
def ShapeSide.parse? (s : String) : Option ShapeSide :=
  match s with
  | "compiled" => some .compiled
  | "cps" => some .cps
  | _ => none

/-- The shape names accepted by `tracePair shape --shape`. -/
def shapeNames : List String :=
  ["linear", "result", "trycatch", "machinecall", "spawnawait", "finalizer", "timer"]

/-- Whether `name` is one of the seven paired shapes. -/
def isKnownShape (name : String) : Bool := shapeNames.contains name

/-- The trace recorder shared by both sides: it prints every recorded line and counts the scripted effect arms
that actually ran. The side is never printed, so a matching pair is byte-identical. -/
structure Recorder where
  shape : String
  arms : IO.Ref Nat

/-- Create a recorder for one shape with its arm counter at zero. -/
def Recorder.new (shape : String) : IO Recorder := do
  pure { shape := shape, arms := ← IO.mkRef 0 }

/-- Print one trace line without counting an arm (used for the finalizer outcome lines that report the
completion result rather than an executed scripted effect). -/
def Recorder.line (rec : Recorder) (label value : String) : IO Unit := do
  IO.println s!"shape-step|name={rec.shape}|step={label}|value={value}"
  (← IO.getStdout).flush

/-- Print one scripted-effect arm line and increment the arm count. -/
def Recorder.arm (rec : Recorder) (label value : String) : IO Unit := do
  rec.line label value
  rec.arms.modify (· + 1)

/-- Print the identical summary line both sides end with. -/
def Recorder.finish (rec : Recorder) : IO Unit := do
  let n ← rec.arms.get
  IO.println s!"shape-summary|name={rec.shape}|arms={n}"
  (← IO.getStdout).flush

/-- One scripted in-process effect arm as an `IO` action: records the step, counts the arm, and returns the
fixed value. No network, process, or live clock is reached. -/
def scriptedIO (rec : Recorder) (label value : String) : IO String := do
  rec.arm label value
  pure value

/-- One scripted in-process effect arm as a pending computation; both sides await the same helper. -/
def scripted (rec : Recorder) (label value : String) : LeanIn.Task.Async String :=
  LeanIn.Task.Async.ofIO (scriptedIO rec label value)

/-! ### Compiled-side bodies -/

/-- Linear shape: three sequential scripted awaits. -/
async def shapeLinear (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : Unit := do
  let _step1 : String := await (LeanIn.Async.awaitOp push (scripted rec "step1" "1"))
  let _step2 : String := await (LeanIn.Async.awaitOp push (scripted rec "step2" "2"))
  let _step3 : String := await (LeanIn.Async.awaitOp push (scripted rec "step3" "3"))
  return ()

/-- Result-bearing shape: a scripted seed, a computed result, and a scripted result line. -/
async def shapeResult (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : Nat := do
  let seed : String := await (LeanIn.Async.awaitOp push (scripted rec "seed" "20"))
  let result : Nat := (seed.toNat?).getD 0 + 22
  let _shown : String := await (LeanIn.Async.awaitOp push (scripted rec "result" s!"{result}"))
  return result

/-- Try/catch shape: a scripted body arm, a typed `IO.Error` throw, and a scripted catch arm. -/
async def shapeTryCatch (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : Unit := do
  try
    let _body : String := await (LeanIn.Async.awaitOp push (scripted rec "body" "attempt"))
    throw (IO.userError "trycatch-boom")
  catch e =>
    let _caught : String := await (LeanIn.Async.awaitOp push (scripted rec "catch" (ioErrorMessage e)))
    return ()

/-- Machine-call callee for the machine-call shape. -/
async def shapeCallee (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : Nat := do
  let s : String := await (LeanIn.Async.awaitOp push (scripted rec "child-step" "5"))
  return (s.toNat?).getD 0

/-- Machine-call shape: a parent-before arm, a machine-call await on the callee (no cell), and a
parent-after arm carrying the returned value. -/
async def shapeMachineCall (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : Nat := do
  let _pre : String := await (LeanIn.Async.awaitOp push (scripted rec "parent-before" "1"))
  let v : Nat := await (shapeCallee.run u push rec)
  let _post : String := await (LeanIn.Async.awaitOp push (scripted rec "parent-after" s!"{v}"))
  return v

/-- Spawn-await child: one scripted child step, returning the parsed value. -/
async def shapeSpawnChild (u : Unit) (rec : Recorder)
    (route : LeanIn.Task.Item → BaseIO Unit) : Nat := do
  let s : String := await (LeanIn.Async.awaitOp route (scripted rec "child-step" "5"))
  return (s.toNat?).getD 0

/-- Spawn-await shape: the parent records a pre arm, spawn-awaits the child through the generated spawn-awaiter
with the caller continuation (no cell), and records a post arm. -/
async def shapeSpawnAwait (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : Nat := do
  let _pre : String := await (LeanIn.Async.awaitOp push (scripted rec "parent-pre" "1"))
  let v : Nat := await (shapeSpawnChild.spawnAwait push () rec push)
  let _post : String := await (LeanIn.Async.awaitOp push (scripted rec "parent-post" s!"{v}"))
  return v

/-- Timer shape: a pre arm, a machine-direct `sleepRaw` on the supplied clock, and a post arm. -/
async def shapeTimer (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) (clock : LeanIn.Runtime.Clock) : Unit := do
  let _pre : String := await (LeanIn.Async.awaitOp push (scripted rec "pre" "start"))
  let _tick : Unit :=
    await (LeanIn.Runtime.Io.sleepRaw clock.schedule (5 : Std.Time.Millisecond.Offset))
  let _post : String := await (LeanIn.Async.awaitOp push (scripted rec "post" "done"))
  return ()

/-! ### Reference CPS bodies -/

/-- Linear shape reference CPS: three sequential scripted awaits. -/
def shapeLinearRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Unit := do
  let _step1 : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "step1" "1")
  let _step2 : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "step2" "2")
  let _step3 : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "step3" "3")
  return ()

/-- Result-bearing shape reference CPS: the same seed and computed result as the compiled body. -/
def shapeResultRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Nat := do
  let seed : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "seed" "20")
  let result : Nat := (seed.toNat?).getD 0 + 22
  let _shown : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "result" s!"{result}")
  return result

/-- Try/catch shape reference CPS: the same body arm, typed `IO.Error` throw, and catch arm. -/
def shapeTryCatchRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    let _body : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "body" "attempt")
    throw (IO.userError "trycatch-boom")
  catch e =>
    let _caught : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "catch" (ioErrorMessage e))
    return ()

/-- Machine-call reference callee CPS. -/
def shapeCalleeRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Nat := do
  let s : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "child-step" "5")
  return (s.toNat?).getD 0

/-- Machine-call shape reference CPS: the parent-before arm, then the CPS callee spawned and awaited through
`Task.Async.await`, and the parent-after arm carrying the returned value. -/
def shapeMachineCallRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Nat := do
  let _pre : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "parent-before" "1")
  let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (shapeCalleeRef rec))
  let childOutcome ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
  let v : Nat ←
    match childOutcome with
    | .ok v => pure v
    | .error err => throw err
  let _post : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "parent-after" s!"{v}")
  return v

/-- Spawn-await reference child CPS: one scripted child step returning the parsed value. -/
def shapeSpawnChildRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Nat := do
  let s : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "child-step" "5")
  return (s.toNat?).getD 0

/-- Spawn-await reference parent CPS: a genuine continuation lambda pushes the CPS child's first step through
the same `push` with the caller continuation, no completion cell; the child's terminal step invokes that
continuation inline, exactly as the generated spawn-awaiter does. -/
def shapeSpawnAwaitRef (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : Recorder) : LeanIn.Task.EAsync IO.Error Nat :=
  ⟨fun k ctx => do
    (scripted rec "parent-pre" "1").step (fun _ ctx' => do
      push (LeanIn.Task.Item.ofAction do
        (shapeSpawnChildRef rec).step
          (fun childOutcome ctx'' => do
            match childOutcome with
            | .ok v =>
                (scripted rec "parent-post" s!"{v}").step
                  (fun _ ctx''' => k (.ok v) ctx''') ctx''
            | .error err => k (.error err) ctx'')
          ctx')
      pure ())
      ctx⟩

/-- Finalizer reference success body CPS. -/
def shapeFinalizerBodyRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Unit := do
  let _ ← LeanIn.Task.EAsync.ofAsync (scripted rec "body-ok" "ok")
  return ()

/-- Finalizer reference typed-raise body CPS. -/
def shapeFinalizerBodyRaiseRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Unit := do
  let _ ← LeanIn.Task.EAsync.ofAsync (scripted rec "body-raise" "raise")
  throw (IO.userError "finalizer-raise-boom")

/-- Finalizer reference finalizer CPS, carrying its traced label. -/
def shapeFinalizerFinRef (rec : Recorder) (label : String) : LeanIn.Task.Async Unit := do
  let _ ← scripted rec label "ok"
  return ()

/-- Finalizer reference CPS: drives the success path and the typed-raise path through
`Task.Async.«finally»`, printing the result line and the preserved error line with the same step protocol as
the machine stand-in. -/
def shapeFinalizerRef (rec : Recorder) : LeanIn.Task.EAsync IO.Error Unit := do
  let okOutcome ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.«finally» (shapeFinalizerBodyRef rec) (shapeFinalizerFinRef rec "fin-ok"))
  match okOutcome with
  | .ok () => monadLift (rec.line "result" "ok" : IO Unit)
  | .error err => monadLift (rec.line "error" (ioErrorMessage err) : IO Unit)
  let raiseOutcome ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.«finally» (shapeFinalizerBodyRaiseRef rec)
      (shapeFinalizerFinRef rec "fin-raise"))
  match raiseOutcome with
  | .ok () => monadLift (rec.line "result" "ok" : IO Unit)
  | .error err => monadLift (rec.line "error" (ioErrorMessage err) : IO Unit)
  return ()

/-- Timer shape reference CPS: the same pre/post scripted arms with `Runtime.Time.sleep` on the supplied
clock. -/
def shapeTimerRef (rec : Recorder) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let _pre : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "pre" "start")
  let _tick : Unit ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Runtime.Time.sleep clock (5 : Std.Time.Millisecond.Offset))
  let _post : String ← LeanIn.Task.EAsync.ofAsync (scripted rec "post" "done")
  return ()

/-! ### Finalizer machine-shaped stand-in (M3 target) -/

/-! Hand-written machine-shaped stand-in for the finalizer shape's compiled side. The compiler has no
finalizer/finally source syntax at this base, so this is explicitly not compiler output: it mirrors the
state/step/run and `CompletionOf` shape a generated machine uses, running the body arm then the finalizer arm
in the same order as `Task.Async.«finally»`. M3 replaces it with generated completion-callback code. -/
namespace ShapeFinalizerMachine

/-- The stand-in's two machine states: body, then finalizer. -/
inductive State where
  | body (rec : Recorder) (raise : Bool)
  | finalize (rec : Recorder) (raise : Bool)

/-- Run one state: the scripted body arm then the scripted finalizer arm, ending through the completion. -/
partial def step (c : Unit) (st : State)
    (done : LeanIn.Async.CompletionOf IO.Error Unit) : IO Unit := do
  match st with
  | .body rec raise =>
      if raise then
        let _ ← scriptedIO rec "body-raise" "raise"
        step c (.finalize rec raise) done
      else
        let _ ← scriptedIO rec "body-ok" "ok"
        step c (.finalize rec raise) done
  | .finalize rec raise =>
      if raise then
        let _ ← scriptedIO rec "fin-raise" "ok"
        done.fail (IO.userError "finalizer-raise-boom")
      else
        let _ ← scriptedIO rec "fin-ok" "ok"
        done.done ()

/-- Run the stand-in from its body state with the caller's completion. -/
def run (rec : Recorder) (raise : Bool)
    (done : LeanIn.Async.CompletionOf IO.Error Unit) : IO Unit :=
  step () (.body rec raise) done

end ShapeFinalizerMachine

/-! ### Drivers -/

/-- Run one `EAsync` program on a fresh single-worker executor with the executor's shared push. -/
private def runCompiled {α : Type}
    (build : (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.EAsync IO.Error α) : IO α := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  match ← LeanIn.Runtime.run e (build push) with
  | .ok v => pure v
  | .error err => throw (IO.userError s!"tracePair shape: {ioErrorMessage err}")

/-- Run one timer program under `Runtime.runVirtual` on a fresh single-worker executor and fresh
`HarnessClock`; the deadline fires only through the virtual idle step. -/
private def runTimer {α : Type}
    (build : (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Runtime.Clock →
      LeanIn.Task.EAsync IO.Error α) : IO α := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← LeanIn.Runtime.HarnessClock.new
  let clock := LeanIn.Runtime.HarnessClock.clock hc
  let push := LeanIn.Runtime.sharedPush e
  match ← LeanIn.Runtime.runVirtual hc e (build push clock) with
  | .ok v => pure v
  | .error err => throw (IO.userError s!"tracePair shape: {ioErrorMessage err}")

/-- Drive the finalizer stand-in's both paths on one executor: success then typed raise, printing the result
and preserved-error lines through the shared recorder. -/
private def runFinalizerCompiled (rec : Recorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let runPath (raise : Bool) : IO (Except IO.Error Unit) := do
    let prog : LeanIn.Task.EAsync IO.Error Unit :=
      ⟨fun k ctx =>
        ShapeFinalizerMachine.run rec raise
          { done := fun () => k (.ok ()) ctx
            fail := fun err => k (.error err) ctx }⟩
    LeanIn.Runtime.run e prog
  match ← runPath false with
  | .ok () => rec.line "result" "ok"
  | .error err => rec.line "error" (ioErrorMessage err)
  match ← runPath true with
  | .ok () => rec.line "result" "ok"
  | .error err => rec.line "error" (ioErrorMessage err)

/-- Drive the finalizer reference CPS through both paths on one executor. -/
private def runFinalizerRef (rec : Recorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  match ← LeanIn.Runtime.run e (shapeFinalizerRef rec) with
  | .ok () => pure ()
  | .error err => throw (IO.userError s!"tracePair shape: {ioErrorMessage err}")

/-- Run one paired shape on the requested side, printing its trace and summary. Returns 0 for a known shape
and 2 with a stderr diagnostic for an unknown one. -/
def runShape (shape : String) (side : ShapeSide) : IO UInt32 := do
  if !isKnownShape shape then
    IO.eprintln s!"tracePair: unknown shape [{shape}]"
    (← IO.getStderr).flush
    return 2
  let rec ← Recorder.new shape
  match shape with
  | "linear" =>
      match side with
      | .compiled =>
          let _ ← runCompiled (fun push => shapeLinear () push rec)
          pure ()
      | .cps =>
          let _ ← runCompiled (fun _ => shapeLinearRef rec)
          pure ()
  | "result" =>
      match side with
      | .compiled =>
          let _ ← runCompiled (fun push => shapeResult () push rec)
          pure ()
      | .cps =>
          let _ ← runCompiled (fun _ => shapeResultRef rec)
          pure ()
  | "trycatch" =>
      match side with
      | .compiled =>
          let _ ← runCompiled (fun push => shapeTryCatch () push rec)
          pure ()
      | .cps =>
          let _ ← runCompiled (fun _ => shapeTryCatchRef rec)
          pure ()
  | "machinecall" =>
      match side with
      | .compiled =>
          let _ ← runCompiled (fun push => shapeMachineCall () push rec)
          pure ()
      | .cps =>
          let _ ← runCompiled (fun _ => shapeMachineCallRef rec)
          pure ()
  | "spawnawait" =>
      match side with
      | .compiled =>
          let _ ← runCompiled (fun push => shapeSpawnAwait () push rec)
          pure ()
      | .cps =>
          let _ ← runCompiled (fun push => shapeSpawnAwaitRef push rec)
          pure ()
  | "finalizer" =>
      match side with
      | .compiled => runFinalizerCompiled rec
      | .cps => runFinalizerRef rec
  | "timer" =>
      match side with
      | .compiled =>
          let _ ← runTimer (fun push clock => shapeTimer () push rec clock)
          pure ()
      | .cps =>
          let _ ← runTimer (fun _ clock => shapeTimerRef rec clock)
          pure ()
  | _ => pure ()
  rec.finish
  pure 0

end Shapes

end LeanIn.Test.TracePairing

end
