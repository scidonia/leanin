module

public import Std

public section
/-!
# Trace context

A pure, dependency-free representation of the W3C Trace Context fields a computation carries in
`LeanIn.Task.Local`: a fixed-width 128-bit trace id split into two `UInt64` halves, a 64-bit span id, an
8-bit trace-flags byte, and an optional W3C `tracestate` list.

Nothing here imports or depends on OpenTelemetry, HTTP, or OTLP. The module is only the value type and the
W3C `traceparent`/`tracestate` codec; a tracing backend maps this value to and from its own span context at
its own boundary.

All-zero ids mean absent: `{}` is the empty context, and absence is ids-only (`isAbsent` checks only the
trace and span ids, ignoring `flags` and `traceState`). A trace id or span id that is not present is
formatted as `none`. `traceState` is a `String` whose empty value means absent.

The codec is strict:

* `parseTraceparent` accepts only version `00` in the exact 55-character form
  `00-<32 lowercase hex>-<16 lowercase hex>-<2 lowercase hex>`, rejecting uppercase, non-`00` versions
  (including `ff`), malformed input, and all-zero trace or span ids.
* `formatTraceparent` emits lowercase hex and returns `none` when the trace id or span id is absent, so a
  formatted value round-trips through `parseTraceparent`.
* `parseTracestate`/`formatTracestate` validate the W3C list grammar (optional OWS around members, at most 32
  members, valid keys, non-empty values, no duplicate keys, and at most 512 bytes in the raw input before
  trimming) and return the canonical comma-joined form without surrounding OWS, so the canonical form round-trips
  unchanged. Empty input yields `some ""`.
-/

namespace LeanIn

/-- **A W3C trace context.** The mandatory fields are fixed-width and default to zero (absent); `traceState`
is an optional string whose empty value means absent. -/
structure TraceContext where
  /-- The high 64 bits of the 128-bit trace id; zero when absent. -/
  traceIdHi : UInt64 := 0
  /-- The low 64 bits of the 128-bit trace id; zero when absent. -/
  traceIdLo : UInt64 := 0
  /-- The 64-bit span id; zero when absent. -/
  spanId : UInt64 := 0
  /-- The W3C trace-flags byte. -/
  flags : UInt8 := 0
  /-- The W3C `tracestate` list (field name `traceState`); the empty string means absent. -/
  traceState : String := ""
  deriving Repr, BEq, DecidableEq, Inhabited

namespace TraceContext

/-- Whether a trace id is present (at least one half is non-zero). -/
def hasTraceId (tc : TraceContext) : Bool :=
  tc.traceIdHi != 0 || tc.traceIdLo != 0

/-- Whether a span id is present (non-zero). -/
def hasSpanId (tc : TraceContext) : Bool :=
  tc.spanId != 0

/-- Whether the context is absent. Absence is ids-only: the context is absent when both trace id halves and the
span id are zero, even if `flags` or `traceState` are non-zero. This agrees with `formatTraceparent` and with
reader precedence, which fall back to the legacy tracing string when the context is absent. -/
def isAbsent (tc : TraceContext) : Bool :=
  !tc.hasTraceId && !tc.hasSpanId

private def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)

private def hexVal (c : Char) : Option UInt64 :=
  if '0' <= c && c <= '9' then
    some (UInt64.ofNat (c.toNat - 48))
  else if 'a' <= c && c <= 'f' then
    some (UInt64.ofNat (c.toNat - 87))
  else
    none

private def parseHexAux : List Char → UInt64 → Option UInt64
  | [], acc => some acc
  | c :: rest, acc =>
      match hexVal c with
      | none => none
      | some d => parseHexAux rest ((acc <<< 4) ||| d)

private def parseHex16 (cs : List Char) : Option UInt64 :=
  if cs.length == 16 then parseHexAux cs 0 else none

private def parseHexByte (cs : List Char) : Option UInt8 :=
  if cs.length == 2 then
    match parseHexAux cs 0 with
    | none => none
    | some v => some v.toUInt8
  else
    none

private def hexU64Aux : Nat → UInt64 → List Char → List Char
  | 0, _, acc => acc
  | k + 1, n, acc =>
      let d := hexDigit (n &&& 0xf).toNat
      hexU64Aux k (n >>> 4) (d :: acc)

private def hexU64 (n : UInt64) : List Char :=
  hexU64Aux 16 n []

/-- Parse a W3C `traceparent` value: exact 55-character `00-<32 lowercase hex>-<16 lowercase hex>-<2 hex>`.
Rejects non-`00` versions (including `ff`), uppercase, malformed input, and all-zero trace or span ids. -/
def parseTraceparent (s : String) : Option TraceContext :=
  let cs := s.toList
  if cs.length != 55 then none
  else if (cs.drop 2).head? != some '-' || (cs.drop 35).head? != some '-' || (cs.drop 52).head? != some '-' then none
  else if cs.take 2 != ['0', '0'] then none
  else
    let traceHi := (cs.drop 3).take 16
    let traceLo := (cs.drop 19).take 16
    let span := (cs.drop 36).take 16
    let flagChars := (cs.drop 53).take 2
    match parseHex16 traceHi, parseHex16 traceLo, parseHex16 span, parseHexByte flagChars with
    | some hi, some lo, some sid, some fl =>
        if hi == 0 && lo == 0 then none
        else if sid == 0 then none
        else
          some { traceIdHi := hi, traceIdLo := lo, spanId := sid, flags := fl, traceState := "" }
    | _, _, _, _ => none

/-- Format a context as a lowercase W3C `traceparent` (`00-...-...-..`), or `none` when the trace id or span
id is absent. Round-trips through `parseTraceparent`. -/
def formatTraceparent (tc : TraceContext) : Option String :=
  if !tc.hasTraceId || !tc.hasSpanId then none
  else
    let traceHex := String.ofList (hexU64 tc.traceIdHi ++ hexU64 tc.traceIdLo)
    let spanHex := String.ofList (hexU64 tc.spanId)
    let flagsHex := String.ofList [hexDigit (tc.flags.toNat / 16), hexDigit (tc.flags.toNat % 16)]
    some s!"00-{traceHex}-{spanHex}-{flagsHex}"

private def isOws (c : Char) : Bool :=
  c == ' ' || c == '\t'

private def dropOwsFront : List Char → List Char
  | c :: rest => if isOws c then dropOwsFront rest else c :: rest
  | [] => []

private def trimOws (cs : List Char) : List Char :=
  dropOwsFront (List.reverse (dropOwsFront (List.reverse cs)))

private def splitCommaAux : List Char → List Char → List (List Char) → List (List Char)
  | [], cur, acc => List.reverse (List.reverse cur :: acc)
  | ',' :: rest, cur, acc => splitCommaAux rest [] (List.reverse cur :: acc)
  | c :: rest, cur, acc => splitCommaAux rest (c :: cur) acc

private def splitComma (cs : List Char) : List (List Char) :=
  splitCommaAux cs [] []

private def splitFirstEq : List Char → Option (List Char × List Char)
  | [] => none
  | '=' :: rest => some ([], rest)
  | c :: rest =>
      match splitFirstEq rest with
      | none => none
      | some (l, r) => some (c :: l, r)

private def splitFirstAt : List Char → Option (List Char × List Char)
  | [] => none
  | '@' :: rest => some ([], rest)
  | c :: rest =>
      match splitFirstAt rest with
      | none => none
      | some (l, r) => some (c :: l, r)

private def isLowerAlpha (c : Char) : Bool :=
  'a' <= c && c <= 'z'

private def isLowerAlphaDigit (c : Char) : Bool :=
  isLowerAlpha c || ('0' <= c && c <= '9')

private def isKeyChar (c : Char) : Bool :=
  isLowerAlphaDigit c || c == '_' || c == '-' || c == '*' || c == '/'

private def validSimpleKey (k : List Char) : Bool :=
  match k with
  | [] => false
  | c :: rest => isLowerAlpha c && rest.length <= 255 && rest.all isKeyChar

private def validMultiTenantKey (k : List Char) : Bool :=
  match splitFirstAt k with
  | none => false
  | some (tenant, system) =>
      match tenant, system with
      | t :: tRest, s :: sRest =>
          isLowerAlphaDigit t && tRest.length <= 240 && tRest.all isKeyChar &&
          isLowerAlpha s && sRest.length <= 13 && sRest.all isKeyChar
      | _, _ => false

private def validKey (k : List Char) : Bool :=
  if k.any (fun c => c == '@') then validMultiTenantKey k else validSimpleKey k

private def isValidValueChar (c : Char) : Bool :=
  let n := c.toNat
  (0x20 <= n && n <= 0x2B) || (0x2D <= n && n <= 0x3C) || (0x3E <= n && n <= 0x7E)

private def validValue (v : List Char) : Bool :=
  !v.isEmpty && v.length <= 255 && v.all isValidValueChar

private def parseMember (m : List Char) : Option (String × String) :=
  match splitFirstEq m with
  | none => none
  | some (k, v) =>
      if validKey k && validValue v then
        some (String.ofList k, String.ofList v)
      else
        none

private def parseMembers : List (List Char) → List (String × String) → Option (List (String × String))
  | [], acc => some acc.reverse
  | m :: rest, acc =>
      match parseMember (trimOws m) with
      | none => none
      | some (k, v) =>
          if acc.any (fun entry => entry.1 == k) then none
          else parseMembers rest ((k, v) :: acc)

private def joinMembers : List (String × String) → String
  | [] => ""
  | [(k, v)] => k ++ "=" ++ v
  | (k, v) :: rest => k ++ "=" ++ v ++ "," ++ joinMembers rest

/-- Parse and normalize a W3C `tracestate` field: comma-separated `key=value` members with optional OWS
around members, at most 32 members, valid key grammar, non-empty values, no duplicate keys, and at most 512
bytes in the raw input before trimming/normalization. Returns the canonical comma-joined form without
surrounding OWS (`some ""` for empty input), or `none` when the value is invalid. -/
def parseTracestate (s : String) : Option String :=
  if s.toList.length > 512 then none
  else
    let cs := trimOws s.toList
    if cs.isEmpty then some ""
    else
      let members := splitComma cs
      if members.length > 32 then none
      else
        match parseMembers members [] with
        | none => none
        | some pairs =>
            let normalized := joinMembers pairs
            if normalized.length <= 512 then some normalized else none

/-- Validate and normalize a W3C `tracestate` value; `none` when invalid and `some ""` for empty input. -/
def formatTracestate (s : String) : Option String :=
  parseTracestate s

/-- Parse a combined `traceparent` and optional `tracestate` into a `TraceContext`. -/
def parseTraceContext (traceparent : String) (tracestate : String := "") : Option TraceContext := do
  let tc ← parseTraceparent traceparent
  let ts ← parseTracestate tracestate
  pure { tc with traceState := ts }

end TraceContext

end LeanIn

end
