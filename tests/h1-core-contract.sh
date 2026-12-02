#!/usr/bin/env bash
#
# Checks for the runtime-neutral H1 core and the public `LeanIn.Http` route. The contract is stated in
# `tests/h1-core-contract.md`.
#
# A setup failure -- a module that does not build, a probe that does not elaborate, a missing record, or a
# closure control that does not hold -- exits 2. A check's own assertion exits 1.
#
# Usage, from the repository root:
#   nix develop -c bash tests/h1-core-contract.sh            # C1, C2, C3 and CORE1
#   nix develop -c bash tests/h1-core-contract.sh CORE1      # the response-head scenario only

set -uo pipefail
cd "$(dirname "$0")/.." || {
  echo "setup error: cannot enter the repository" >&2
  exit 2
}
repo="$PWD"

mode="${1:-all}"
case "$mode" in
all | C1 | C2 | C3 | CORE1) ;;
*)
  echo "setup error: usage: $0 [C1|C2|C3|CORE1]" >&2
  exit 2
  ;;
esac
selected() { [[ "$mode" == all || "$mode" == "$1" ]]; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The checks import the library's modules, so they must be compiled first. A build failure is setup, not an
# assertion: no probe has run yet.
build_log="$tmp/build.log"
if ! lake build LeanIn.Http >"$build_log" 2>&1; then
  echo "setup error: LeanIn.Http did not build" >&2
  cat "$build_log" >&2
  exit 2
fi

# A probe that elaborated prints a record beginning with its own name; a probe that did not elaborate prints
# nothing of the kind, and that is a setup failure rather than an assertion.
probe_record() { # $1 record prefix, $2 probe output file
  grep -q "^$1|" "$2"
}

run_probe() { # $1 lean source, $2 output file
  lake env lean --run "$1" >"$2" 2>&1
}

# C1, first half: walk a source's imports through the repository's Lake build tree, following each repository
# module to its source. `lean --deps` prints an input's direct imports only, so the walk is what makes the
# closure transitive. A module the repository does not own ends that branch. Prints the first `LeanIn` module
# reached, or nothing.
closure_hit() { # $1 source file
  local start="$1"
  local -a queue=("$start")
  local -A seen=()
  local src deps path rel mod dep_src
  while ((${#queue[@]})); do
    src="${queue[0]}"
    queue=("${queue[@]:1}")
    [[ -n "${seen[$src]:-}" ]] && continue
    seen["$src"]=1
    if [[ ! -f "$src" ]]; then
      echo "setup error: no source for module $src" >&2
      return 2
    fi
    if ! deps="$(lake env lean --deps "$src" 2>"$tmp/deps.log")"; then
      echo "setup error: lean --deps failed for $src" >&2
      cat "$tmp/deps.log" >&2
      return 2
    fi
    while IFS= read -r path; do
      [[ "$path" == *.olean ]] || continue
      case "$path" in
      "$repo"/.lake/build/lib/lean/*)
        rel="${path#"$repo"/.lake/build/lib/lean/}"
        mod="${rel%.olean}"
        mod="${mod//\//.}"
        case "$mod" in
        LeanIn.*)
          printf '%s\n' "$mod"
          return 0
          ;;
        esac
        dep_src="${mod//.//}.lean"
        [[ -f "$dep_src" ]] && queue+=("$dep_src")
        ;;
      esac
    done <<<"$deps"
  done
  return 0
}

if selected C1; then
  # The direct import list is the source's own declarations, exactly. The closure walk below stops at every
  # module the repository does not own, so it cannot see an added direct import of a toolchain module.
  if [[ ! -f LeanIn/Http/Core.lean ]]; then
    echo "setup error: LeanIn/Http/Core.lean is absent" >&2
    exit 2
  fi
  direct="$(
    awk '
      /^[[:space:]]*(public[[:space:]]+)?import[[:space:]]+/ {
        line = $0
        sub(/^[[:space:]]*(public[[:space:]]+)?import[[:space:]]+/, "", line)
        sub(/[[:space:]].*$/, "", line)
        print line
      }
    ' LeanIn/Http/Core.lean | sort
  )"
  if [[ "$direct" != "Std" ]]; then
    echo "C1: Core's direct imports are not exactly Std:" >&2
    printf '%s\n' "$direct" >&2
    exit 1
  fi
  echo "C1: Core declares only Std"

  if ! hit="$(closure_hit LeanIn/Http/Core.lean)"; then
    exit 2
  fi
  if [[ -n "$hit" ]]; then
    echo "C1: the core's import closure reaches $hit" >&2
    exit 1
  fi
  if ! control="$(closure_hit LeanIn/Http/StdHandler.lean)"; then
    exit 2
  fi
  if [[ -z "$control" ]]; then
    echo "setup error: the closure control did not detect a LeanIn import" >&2
    exit 2
  fi
  echo "C1: the closure control detected $control"

  cat >"$tmp/h1CoreCodec.lean" <<'LEAN'
import LeanIn.Http.Core

open LeanIn.Http.H1

private def isIncomplete (buf : ByteArray) : Bool :=
  match parseHead buf 0 {} with
  | .incomplete => true
  | _ => false

private def isBadRequest (buf : ByteArray) : Bool :=
  match parseHead buf 0 {} with
  | .failed .badRequest => true
  | _ => false

private def responseProbe : IO (Bool × String) := do
  let bytes : ByteArray := "HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\r\n".toUTF8
  match parseResponseHead bytes 0 {} with
  | .ok head _rest =>
    let reason := (Slice.toString? head.buf head.reason).getD ""
    let length := contentLength? head.buf head.headers
    let ok :=
      head.version == Version.v11 && head.status == 404 && reason == "Not Found" && length == some 3
    let fields :=
      s!"responseVersion={head.version}|responseStatus={head.status}|responseReason={reason}|responseContentLength={repr length}"
    return (ok, fields)
  | .incomplete => return (false, "response=incomplete")
  | .failed err => return (false, s!"response=failed:{repr err}")

def main : IO UInt32 := do
  let req : ByteArray :=
    "POST /a%20b?x=1 HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n".toUTF8
  let rh : ResponseHead := { status := 404, reason := "Not Found", headers := #[("Content-Length", "3")] }
  let expectedResponse : ByteArray := "HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\r\n".toUTF8
  let truncated : ByteArray := "POST / HTTP/1.1\r\nHost: h\r\n".toUTF8
  let badHeader : ByteArray := "GET / HTTP/1.1\r\nBadHeader\r\n\r\n".toUTF8
  let response ← responseProbe
  let responseOk := response.1
  let responseFields := response.2
  match parseHead req 0 {} with
  | .ok head rest =>
    let path := (head.path?).getD ""
    let query := (head.query?).getD ""
    let host := (Head.headerValue? head "host".toUTF8).getD ""
    let length := (contentLength? head.buf head.headers).getD 0
    let chunkSize := (chunkSize? "1a;ext".toUTF8 0 6).getD 0
    let encodeOk := encodeResponseHead rh == expectedResponse
    let ok :=
      rest == req.size &&
      head.method == Method.post &&
      path == "/a b" &&
      query == "x=1" &&
      host == "h" &&
      length == 3 &&
      chunked? head &&
      expectsContinue head &&
      wantsClose head.buf head &&
      chunkSize == 26 &&
      encodeOk &&
      isIncomplete truncated &&
      isBadRequest badHeader &&
      responseOk
    IO.println
      s!"C1|method={head.method}|path={path}|query={query}|host={host}|contentLength={length}|encode={encodeOk}|chunked={chunked? head}|expectsContinue={expectsContinue head}|close={wantsClose head.buf head}|chunkSize={chunkSize}|incomplete={isIncomplete truncated}|badRequest={isBadRequest badHeader}|{responseFields}"
    return if ok then 0 else 1
  | _ =>
    IO.eprintln "C1: the request head did not parse"
    IO.println s!"C1|request=unparsed|{responseFields}"
    return 1
LEAN

  if ! run_probe "$tmp/h1CoreCodec.lean" "$tmp/h1CoreCodec.log"; then
    cat "$tmp/h1CoreCodec.log" >&2
  else
    cat "$tmp/h1CoreCodec.log"
  fi
  if ! probe_record C1 "$tmp/h1CoreCodec.log"; then
    echo "setup error: the C1 codec probe did not elaborate" >&2
    exit 2
  fi
  if ! grep -qxF 'C1|method=POST|path=/a b|query=x=1|host=h|contentLength=3|encode=true|chunked=true|expectsContinue=true|close=true|chunkSize=26|incomplete=true|badRequest=true|responseVersion=HTTP/1.1|responseStatus=404|responseReason=Not Found|responseContentLength=some 3' "$tmp/h1CoreCodec.log"; then
    echo "C1: the codec's parsed fields, response head or framing values do not match" >&2
    exit 1
  fi
  echo "C1: passed"
fi

if selected C2 || selected C3; then
  h1_witness="$(cat <<'LEAN'
#check LeanIn.Http.H1.Slice
#check LeanIn.Http.H1.Slice.size
#check LeanIn.Http.H1.Slice.toByteArray
#check LeanIn.Http.H1.Slice.toString?
#check LeanIn.Http.H1.Slice.eqBytes
#check LeanIn.Http.H1.Slice.eqBytesCI
#check LeanIn.Http.H1.Slice.mk
#check LeanIn.Http.H1.Slice.start
#check LeanIn.Http.H1.Slice.stop
#check LeanIn.Http.H1.Method
#check LeanIn.Http.H1.Method.get
#check LeanIn.Http.H1.Method.head
#check LeanIn.Http.H1.Method.post
#check LeanIn.Http.H1.Method.put
#check LeanIn.Http.H1.Method.delete
#check LeanIn.Http.H1.Method.options
#check LeanIn.Http.H1.Method.patch
#check LeanIn.Http.H1.Method.trace
#check LeanIn.Http.H1.Method.connect
#check LeanIn.Http.H1.Method.other
#check LeanIn.Http.H1.Method.toString
#check LeanIn.Http.H1.Version
#check LeanIn.Http.H1.Version.v10
#check LeanIn.Http.H1.Version.v11
#check LeanIn.Http.H1.Version.toString
#check LeanIn.Http.H1.Head
#check LeanIn.Http.H1.Head.mk
#check LeanIn.Http.H1.Head.buf
#check LeanIn.Http.H1.Head.method
#check LeanIn.Http.H1.Head.methodToken
#check LeanIn.Http.H1.Head.version
#check LeanIn.Http.H1.Head.target
#check LeanIn.Http.H1.Head.headers
#check LeanIn.Http.H1.Head.targetString?
#check LeanIn.Http.H1.Head.targetString
#check LeanIn.Http.H1.Head.decodePercent
#check LeanIn.Http.H1.Head.path?
#check LeanIn.Http.H1.Head.query?
#check LeanIn.Http.H1.Head.headerSlice?
#check LeanIn.Http.H1.Head.methodTokenString?
#check LeanIn.Http.H1.Head.methodTokenString
#check LeanIn.Http.H1.Head.headerValue?
#check LeanIn.Http.H1.HeadError
#check LeanIn.Http.H1.HeadError.badRequest
#check LeanIn.Http.H1.HeadError.headersTooLarge
#check LeanIn.Http.H1.HeadError.bodyTooLarge
#check LeanIn.Http.H1.ChunkState
#check LeanIn.Http.H1.ChunkState.sizeLine
#check LeanIn.Http.H1.ChunkState.data
#check LeanIn.Http.H1.ChunkState.dataCRLF
#check LeanIn.Http.H1.ChunkState.trailers
#check LeanIn.Http.H1.ChunkState.done
#check LeanIn.Http.H1.Limits
#check LeanIn.Http.H1.Limits.mk
#check LeanIn.Http.H1.Limits.maxHeaders
#check LeanIn.Http.H1.Limits.maxMessages
#check LeanIn.Http.H1.Limits.maxBody
#check LeanIn.Http.H1.Limits.autoContinue
#check LeanIn.Http.H1.HeadResult
#check LeanIn.Http.H1.HeadResult.incomplete
#check LeanIn.Http.H1.HeadResult.ok
#check LeanIn.Http.H1.HeadResult.failed
#check LeanIn.Http.H1.findLF
#check LeanIn.Http.H1.methodOf
#check LeanIn.Http.H1.trimOWS
#check LeanIn.Http.H1.parseRequestLine
#check LeanIn.Http.H1.HeadersResult
#check LeanIn.Http.H1.HeadersResult.incomplete
#check LeanIn.Http.H1.HeadersResult.ok
#check LeanIn.Http.H1.HeadersResult.failed
#check LeanIn.Http.H1.parseHeaders
#check LeanIn.Http.H1.parseHead
#check LeanIn.Http.H1.Output
#check LeanIn.Http.H1.Output.mk
#check LeanIn.Http.H1.Output.data
#check LeanIn.Http.H1.Output.size
#check LeanIn.Http.H1.ResponseHead
#check LeanIn.Http.H1.ResponseHead.mk
#check LeanIn.Http.H1.ResponseHead.status
#check LeanIn.Http.H1.ResponseHead.reason
#check LeanIn.Http.H1.ResponseHead.headers
#check LeanIn.Http.H1.Event
#check LeanIn.Http.H1.Event.endHeaders
#check LeanIn.Http.H1.Event.bodyChunk
#check LeanIn.Http.H1.Event.needMoreData
#check LeanIn.Http.H1.Event.failed
#check LeanIn.Http.H1.StepResult
#check LeanIn.Http.H1.StepResult.mk
#check LeanIn.Http.H1.StepResult.output
#check LeanIn.Http.H1.StepResult.events
#check LeanIn.Http.H1.encodeResponseHead
#check LeanIn.Http.H1.contentLength?
#check LeanIn.Http.H1.hexDigit
#check LeanIn.Http.H1.chunkSize?
#check LeanIn.Http.H1.chunked?
#check LeanIn.Http.H1.expectsContinue
#check LeanIn.Http.H1.continueBytes
#check LeanIn.Http.H1.wantsClose
#check LeanIn.Http.H1.Machine
#check LeanIn.Http.H1.Machine.mk
#check LeanIn.Http.H1.Machine.limits
#check LeanIn.Http.H1.Machine.buf
#check LeanIn.Http.H1.Machine.pos
#check LeanIn.Http.H1.Machine.head?
#check LeanIn.Http.H1.Machine.bodyRemaining
#check LeanIn.Http.H1.Machine.chunkState
#check LeanIn.Http.H1.Machine.bodyDone
#check LeanIn.Http.H1.Machine.reqBody
#check LeanIn.Http.H1.Machine.buffered
#check LeanIn.Http.H1.Machine.out
#check LeanIn.Http.H1.Machine.keepAlive
#check LeanIn.Http.H1.Machine.messageCount
#check LeanIn.Http.H1.Machine.closing
#check LeanIn.Http.H1.Machine.halted
#check LeanIn.Http.H1.Machine.err?
#check LeanIn.Http.H1.Machine.feed
#check LeanIn.Http.H1.Machine.failBody
#check LeanIn.Http.H1.Machine.stepFixed
#check LeanIn.Http.H1.Machine.stepChunked
#check LeanIn.Http.H1.Machine.step
#check LeanIn.Http.H1.Machine.takeRequest
#check LeanIn.Http.H1.Machine.send
#check LeanIn.Http.H1.Machine.closeWithError
#check LeanIn.Http.H1.Machine.sendData
#check LeanIn.Http.H1.Machine.userClosedBody
#check LeanIn.Http.H1.Machine.noMoreInput
#synth ToString LeanIn.Http.H1.Method
#synth ToString LeanIn.Http.H1.Version
LEAN
  )"
  if [[ -z "$h1_witness" ]]; then
    echo "setup error: the H1 declaration witness is empty" >&2
    exit 2
  fi
fi

if selected C2; then
  {
    echo 'import LeanIn.Http.H1'
    printf '%s\n' "$h1_witness"
  } >"$tmp/h1ApiWitness.lean"

  if ! witness="$(lake env lean "$tmp/h1ApiWitness.lean" 2>&1)"; then
    echo "C2: the H1 public declarations did not all resolve" >&2
    printf '%s\n' "$witness" >&2
    exit 1
  fi
  echo "C2: passed"
fi

if selected C3; then
  {
    echo 'import LeanIn.Http'
    printf '%s\n' "$h1_witness"
    cat <<'LEAN'
#check LeanIn.Http.HandlerM
#check LeanIn.Http.withHeader
#check LeanIn.Http.readAllBody
#check LeanIn.Http.Server.Handler
#check LeanIn.Http.Server.Config
#check LeanIn.Http.Server.serveConn
#check LeanIn.Http.StdHandler
#check LeanIn.Http.StdHandler.toStream
#check LeanIn.Http.Compat.ofStock
#check LeanIn.Http.Stock.Handler
LEAN
  } >"$tmp/h1RouteWitness.lean"

  if ! witness="$(lake env lean "$tmp/h1RouteWitness.lean" 2>&1)"; then
    echo "C3: the public route does not expose the HTTP surface" >&2
    printf '%s\n' "$witness" >&2
    exit 1
  fi
  echo "C3: passed"
fi

if selected CORE1; then
  cat >"$tmp/h1CoreScenario.lean" <<'LEAN'
import LeanIn.Http

open LeanIn.Http.H1

def main : IO UInt32 := do
  let bytes : ByteArray := "HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\r\n".toUTF8
  match parseResponseHead bytes 0 {} with
  | .ok head _rest =>
    let reason := (Slice.toString? head.buf head.reason).getD ""
    let length := contentLength? head.buf head.headers
    let versionOk := head.version == Version.v11
    let statusOk := head.status == 404
    let reasonOk := reason == "Not Found"
    let lengthOk := length == some 3
    IO.println s!"CORE1|version={head.version}|status={head.status}|reason={reason}|contentLength={repr length}"
    unless versionOk && statusOk && reasonOk && lengthOk do
      IO.eprintln
        s!"CORE1: the parsed head does not match: version={versionOk} status={statusOk} reason={reasonOk} contentLength={lengthOk}"
    return if versionOk && statusOk && reasonOk && lengthOk then 0 else 1
  | .incomplete =>
    IO.println "CORE1|result=incomplete"
    return 1
  | .failed err =>
    IO.println s!"CORE1|result=failed:{repr err}"
    return 1
LEAN

  if ! run_probe "$tmp/h1CoreScenario.lean" "$tmp/h1CoreScenario.log"; then
    cat "$tmp/h1CoreScenario.log" >&2
  else
    cat "$tmp/h1CoreScenario.log"
  fi
  if ! probe_record CORE1 "$tmp/h1CoreScenario.log"; then
    echo "setup error: the CORE1 response-head probe did not elaborate" >&2
    exit 2
  fi
  if ! grep -qxF 'CORE1|version=HTTP/1.1|status=404|reason=Not Found|contentLength=some 3' "$tmp/h1CoreScenario.log"; then
    echo "CORE1: the parsed response head does not match" >&2
    exit 1
  fi
  echo "CORE1: passed"
fi
