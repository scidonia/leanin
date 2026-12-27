module

import LeanIn

/-!
# Trace-context contract probe

Standalone public-API probe for `tests/trace-context-contract.md`. It is compiled from stdin by
`tests/trace-context-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:tracecontext|case=<TRCn>|...` line for the selected scenario. `TRC6` and `BASE` run in the shell and do
not invoke this driver.

Only public `LeanIn.TraceContext` values/helpers and public `LeanIn.Task.Local` / `Ctx` / `Async` operations are
used. No network, model, clock or filesystem value input is reached.
-/

namespace TraceContextContract

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def optStr (o : Option String) : String :=
  match o with
  | none => "none"
  | some "" => "empty"
  | some s => "some:" ++ s

private def optPresent {α : Type} (o : Option α) : String :=
  match o with
  | none => "none"
  | some _ => "some"

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def record (caseName : String) (fields : List (String × String)) : IO Unit := do
  let body := fields.foldl (fun acc (k, v) => acc ++ "|" ++ k ++ "=" ++ v) ""
  say s!"record:tracecontext|case={caseName}{body}"

private def header : String := "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

private def traceContextTc : LeanIn.TraceContext :=
  { traceIdHi := 0x4bf92f3577b34da6
    traceIdLo := 0xa3ce929d0e0e4736
    spanId := 0x00f067aa0ba902b7
    flags := 1
    traceState := "a=1" }

private def trc1 : IO Unit := do
  let zeroCtx : LeanIn.TraceContext := {}
  let zeroLocal : LeanIn.Task.Local := {}
  let flagsOnly : LeanIn.TraceContext := { flags := 1 }
  let stateOnly : LeanIn.TraceContext := { traceState := "a=1" }
  let parseEmptyParent := LeanIn.TraceContext.parseTraceparent ""
  let parseEmptyState := LeanIn.TraceContext.parseTracestate ""
  let formatEmptyState := LeanIn.TraceContext.formatTracestate ""
  record "TRC1" [
    ("zeroHi", toString zeroCtx.traceIdHi),
    ("zeroLo", toString zeroCtx.traceIdLo),
    ("zeroSpan", toString zeroCtx.spanId),
    ("zeroFlags", toString zeroCtx.flags),
    ("zeroStateLen", toString zeroCtx.traceState.length),
    ("isAbsentZero", boolText (LeanIn.TraceContext.isAbsent zeroCtx)),
    ("hasTraceZero", boolText (LeanIn.TraceContext.hasTraceId zeroCtx)),
    ("hasSpanZero", boolText (LeanIn.TraceContext.hasSpanId zeroCtx)),
    ("fmtZero", optStr (LeanIn.TraceContext.formatTraceparent zeroCtx)),
    ("localZero", boolText (zeroLocal.requestId == 0 && zeroLocal.deadline.isNone &&
      zeroLocal.trace == "" && zeroLocal.traceContext == zeroCtx)),
    ("localTraceEmpty", boolText (zeroLocal.trace == "")),
    ("parseEmptyParent", optPresent parseEmptyParent),
    ("parseEmptyStateEmpty", boolText (parseEmptyState == some "")),
    ("formatEmptyStateEmpty", boolText (formatEmptyState == some "")),
    ("flagsOnlyAbsent", boolText (LeanIn.TraceContext.isAbsent flagsOnly &&
      !LeanIn.TraceContext.hasTraceId flagsOnly && !LeanIn.TraceContext.hasSpanId flagsOnly)),
    ("stateOnlyAbsent", boolText (LeanIn.TraceContext.isAbsent stateOnly &&
      !LeanIn.TraceContext.hasTraceId stateOnly && !LeanIn.TraceContext.hasSpanId stateOnly)),
    ("flagsOnlyFmt", optStr (LeanIn.TraceContext.formatTraceparent flagsOnly)),
    ("stateOnlyFmt", optStr (LeanIn.TraceContext.formatTraceparent stateOnly))
  ]

private def trc2 : IO Unit := do
  let parsed? := LeanIn.TraceContext.parseTraceparent header
  let parsedHi := match parsed? with | some tc => toString tc.traceIdHi | none => "none"
  let parsedLo := match parsed? with | some tc => toString tc.traceIdLo | none => "none"
  let parsedSpan := match parsed? with | some tc => toString tc.spanId | none => "none"
  let parsedFlags := match parsed? with | some tc => toString tc.flags | none => "none"
  let parsedState := match parsed? with | some tc => optStr (some tc.traceState) | none => "none"
  let formatted := match parsed? with
    | some tc => optStr (LeanIn.TraceContext.formatTraceparent tc)
    | none => "none"
  let boundary : LeanIn.TraceContext :=
    { traceIdHi := 1, traceIdLo := 0, spanId := 1, flags := 0xff, traceState := "" }
  let boundaryFmt := LeanIn.TraceContext.formatTraceparent boundary
  let boundaryParsed := boundaryFmt.bind LeanIn.TraceContext.parseTraceparent
  let boundaryRoundTrip := boundaryParsed == some boundary
  let noTraceFmt := LeanIn.TraceContext.formatTraceparent { spanId := 1 }
  let noSpanFmt := LeanIn.TraceContext.formatTraceparent { traceIdHi := 1 }
  let reject (s : String) : String :=
    optPresent (LeanIn.TraceContext.parseTraceparent s)
  record "TRC2" [
    ("parsedHi", parsedHi),
    ("parsedLo", parsedLo),
    ("parsedSpan", parsedSpan),
    ("parsedFlags", parsedFlags),
    ("parsedState", parsedState),
    ("formatted", formatted),
    ("roundTrip", boolText (formatted == "some:" ++ header)),
    ("boundaryFmt", optStr boundaryFmt),
    ("boundaryRoundTrip", boolText boundaryRoundTrip),
    ("noTraceFmt", optStr noTraceFmt),
    ("noSpanFmt", optStr noSpanFmt),
    ("rejVersion01", reject "01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"),
    ("rejVersionFf", reject "ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"),
    ("rejUppercase", reject "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01"),
    ("rejWrongLen", reject "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0"),
    ("rejSeparator", reject "00_4bf92f3577b34da6a3ce929d0e0e4736_00f067aa0ba902b7_01"),
    ("rejNonHex", reject "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0g"),
    ("rejZeroTrace", reject "00-00000000000000000000000000000000-00f067aa0ba902b7-01"),
    ("rejZeroSpan", reject "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01"),
    ("rejEmpty", reject ""),
    ("rejMalformed", reject "not-a-traceparent")
  ]

private def trc3 : IO Unit := do
  let many := String.intercalate "," ((List.range 33).map fun i => s!"k{i}=v")
  let longVal := String.ofList (List.replicate 200 'a')
  let over512 := String.intercalate "," (["k0=", "k1=", "k2=", "k3="].map fun p => p ++ longVal)
  let rawOver512 := String.ofList (List.replicate 510 ' ') ++ "a=1"
  let controlStr := s!"a=b{Char.ofNat 1}c"
  let reject (s : String) : String :=
    optStr (LeanIn.TraceContext.parseTracestate s)
  let combined? := LeanIn.TraceContext.parseTraceContext header " a=1 , b=2 "
  let combinedState := match combined? with
    | some tc => optStr (some tc.traceState)
    | none => "none"
  let combinedHi := match combined? with | some tc => toString tc.traceIdHi | none => "none"
  let combinedLo := match combined? with | some tc => toString tc.traceIdLo | none => "none"
  let combinedSpan := match combined? with | some tc => toString tc.spanId | none => "none"
  let combinedFlags := match combined? with | some tc => toString tc.flags | none => "none"
  record "TRC3" [
    ("parseEmpty", optStr (LeanIn.TraceContext.parseTracestate "")),
    ("formatEmpty", optStr (LeanIn.TraceContext.formatTracestate "")),
    ("normalized", optStr (LeanIn.TraceContext.parseTracestate " a=1 , b=2 ")),
    ("formatSimple", optStr (LeanIn.TraceContext.formatTracestate "a=1,b=2")),
    ("multiTenant", optStr (LeanIn.TraceContext.formatTracestate "t@sys=1")),
    ("multiMember", optStr (LeanIn.TraceContext.formatTracestate "rojo=1,congo=t61rcWkgMzE")),
    ("rejDuplicate", reject "a=1,a=2"),
    ("rejTooMany", reject many),
    ("rejUppercaseKey", reject "A=1"),
    ("rejLeadingDigitKey", reject "1a=1"),
    ("rejInvalidKeyChar", reject "a$b=1"),
    ("rejEmptyValue", reject "a="),
    ("rejEqualsInValue", reject "a=b=c"),
    ("rejTabInValue", reject "a=b\tc"),
    ("rejControlInValue", reject controlStr),
    ("rejOver512", reject over512),
    ("rejRawOver512", reject rawOver512),
    ("formatRejDuplicate", optStr (LeanIn.TraceContext.formatTracestate "a=1,a=2")),
    ("combineState", combinedState),
    ("combineHi", combinedHi),
    ("combineLo", combinedLo),
    ("combineSpan", combinedSpan),
    ("combineFlags", combinedFlags),
    ("combineRejState", optPresent (LeanIn.TraceContext.parseTraceContext header "A=1")),
    ("combineRejHeader", optPresent (LeanIn.TraceContext.parseTraceContext "bad" "a=1"))
  ]

private def trc4 : IO Unit := do
  let emptyLocal : LeanIn.Task.Local := {}
  let tc := traceContextTc
  let explicit : LeanIn.Task.Local :=
    { requestId := 42, deadline := some 99, trace := "legacy-x", traceContext := tc }
  let updated : LeanIn.Task.Local := { explicit with requestId := 43 }
  let cancel ← LeanIn.Task.Cancel.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun _ => pure ()
  let ctx0 : LeanIn.Task.Ctx := { (LeanIn.Task.Ctx.unbound cancel push) with «local» := explicit }
  let ctxCopy : LeanIn.Task.Ctx := { ctx0 with worker := 3 }
  let ctxRebound : LeanIn.Task.Ctx := ctx0.rebind 2
  let tcDiffState : LeanIn.TraceContext := { tc with traceState := "b=2" }
  let tcDiffSpan : LeanIn.TraceContext := { tc with spanId := 0x4444444444444444 }
  let tcDiffFlags : LeanIn.TraceContext := { tc with flags := 8 }
  let legacyForm : LeanIn.Task.Local :=
    { requestId := 7, deadline := none, trace := "old" }
  record "TRC4" [
    ("defaultReqId", toString emptyLocal.requestId),
    ("defaultDeadline", optPresent emptyLocal.deadline),
    ("defaultTraceLen", toString emptyLocal.trace.length),
    ("defaultContextZero", boolText (emptyLocal.traceContext == {})),
    ("explicitPreserved", boolText (explicit.requestId == 42 && explicit.deadline == some 99 &&
      explicit.trace == "legacy-x" && explicit.traceContext == tc)),
    ("explicitTrace", explicit.trace),
    ("explicitState", optStr (some explicit.traceContext.traceState)),
    ("updatePreserved", boolText (updated.traceContext == tc && updated.trace == "legacy-x" &&
      updated.requestId == 43)),
    ("ctxCopyPreserved", boolText (ctxCopy.«local».traceContext == tc &&
      ctxCopy.«local».trace == "legacy-x")),
    ("ctxRebindPreserved", boolText (ctxRebound.«local».traceContext == tc &&
      ctxRebound.«local».trace == "legacy-x")),
    ("eqSame", boolText (tc == tc && decide (tc = tc))),
    ("eqDiffState", boolText (!(tc == tcDiffState) && !(decide (tc = tcDiffState)))),
    ("eqDiffSpan", boolText (!(tc == tcDiffSpan) && !(decide (tc = tcDiffSpan)))),
    ("eqDiffFlags", boolText (!(tc == tcDiffFlags) && !(decide (tc = tcDiffFlags)))),
    ("legacyFormPreserved", boolText (legacyForm.requestId == 7 && legacyForm.deadline.isNone &&
      legacyForm.trace == "old" && legacyForm.traceContext == {}))
  ]

private def trc5 : IO Unit := do
  let tc := traceContextTc
  let localBoth : LeanIn.Task.Local :=
    { requestId := 5, deadline := none, trace := "legacy-both", traceContext := tc }
  let retained := localBoth.trace == "legacy-both" && localBoth.traceContext == tc &&
    localBoth.traceContext.traceState == "a=1"
  let cancel ← LeanIn.Task.Cancel.new
  let push : LeanIn.Task.Item → BaseIO Unit := fun _ => pure ()
  let ctx : LeanIn.Task.Ctx := LeanIn.Task.Ctx.unbound cancel push
  let gotRef ← IO.mkRef (none : Option LeanIn.Task.Local)
  let _ ← (LeanIn.Task.Async.withLocal localBoth LeanIn.Task.Async.«local»).step
    (fun v _ => gotRef.set (some v)) ctx
  let got? ← gotRef.get
  let runtimeRetained := match got? with
    | some v => v.trace == "legacy-both" && v.traceContext == tc
    | none => false
  record "TRC5" [
    ("bothTrace", localBoth.trace),
    ("bothState", optStr (some localBoth.traceContext.traceState)),
    ("bothIds", boolText (localBoth.traceContext.traceIdHi == tc.traceIdHi &&
      localBoth.traceContext.traceIdLo == tc.traceIdLo && localBoth.traceContext.spanId == tc.spanId &&
      localBoth.traceContext.flags == tc.flags)),
    ("retainedBoth", boolText retained),
    ("runtimeRetainsBoth", boolText runtimeRetained)
  ]

private def keysFor (id : String) : Option (List String) :=
  match id with
  | "TRC1" => some ["zeroHi", "zeroLo", "zeroSpan", "zeroFlags", "zeroStateLen", "isAbsentZero",
      "hasTraceZero", "hasSpanZero", "fmtZero", "localZero", "localTraceEmpty", "parseEmptyParent",
      "parseEmptyStateEmpty", "formatEmptyStateEmpty", "flagsOnlyAbsent", "stateOnlyAbsent",
      "flagsOnlyFmt", "stateOnlyFmt"]
  | "TRC2" => some ["parsedHi", "parsedLo", "parsedSpan", "parsedFlags", "parsedState", "formatted",
      "roundTrip", "boundaryFmt", "boundaryRoundTrip", "noTraceFmt", "noSpanFmt", "rejVersion01",
      "rejVersionFf", "rejUppercase", "rejWrongLen", "rejSeparator", "rejNonHex", "rejZeroTrace",
      "rejZeroSpan", "rejEmpty", "rejMalformed"]
  | "TRC3" => some ["parseEmpty", "formatEmpty", "normalized", "formatSimple", "multiTenant",
      "multiMember", "rejDuplicate", "rejTooMany", "rejUppercaseKey", "rejLeadingDigitKey",
      "rejInvalidKeyChar", "rejEmptyValue", "rejEqualsInValue", "rejTabInValue", "rejControlInValue",
      "rejOver512", "rejRawOver512", "formatRejDuplicate", "combineState", "combineHi", "combineLo", "combineSpan",
      "combineFlags", "combineRejState", "combineRejHeader"]
  | "TRC4" => some ["defaultReqId", "defaultDeadline", "defaultTraceLen", "defaultContextZero",
      "explicitPreserved", "explicitTrace", "explicitState", "updatePreserved", "ctxCopyPreserved",
      "ctxRebindPreserved", "eqSame", "eqDiffState", "eqDiffSpan", "eqDiffFlags",
      "legacyFormPreserved"]
  | "TRC5" => some ["bothTrace", "bothState", "bothIds", "retainedBoth", "runtimeRetainsBoth"]
  | _ => none

private def runScenario (id : String) : IO UInt32 := do
  match keysFor id with
  | none =>
      IO.eprintln s!"usage: traceContextContract TRC1|TRC2|TRC3|TRC4|TRC5"
      return 2
  | some _ =>
      try
        match id with
        | "TRC1" => trc1
        | "TRC2" => trc2
        | "TRC3" => trc3
        | "TRC4" => trc4
        | "TRC5" => trc5
        | _ => pure ()
        return 0
      catch err =>
        let msg := ((toString err).replace "|" "/").replace "\n" " "
        IO.eprintln s!"trace-context-contract: SETUP ERROR: {msg}"
        return 2

end TraceContextContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] => TraceContextContract.runScenario id
  | _ =>
      IO.eprintln s!"usage: traceContextContract TRC1|TRC2|TRC3|TRC4|TRC5"
      return 2
