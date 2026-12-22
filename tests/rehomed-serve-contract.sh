#!/usr/bin/env bash
#
# The rehomed serve contract. See tests/rehomed-serve-contract.md.
#
# Select exactly one scenario, from the repository root:
#
#   nix develop -c bash tests/rehomed-serve-contract.sh RR1
#   nix develop -c bash tests/rehomed-serve-contract.sh RR2
#   nix develop -c bash tests/rehomed-serve-contract.sh RR3
#   nix develop -c bash tests/rehomed-serve-contract.sh RR4
#   nix develop -c bash tests/rehomed-serve-contract.sh RR5
#   nix develop -c bash tests/rehomed-serve-contract.sh RR6
#   nix develop -c bash tests/rehomed-serve-contract.sh RR7
#   nix develop -c bash tests/rehomed-serve-contract.sh RR8
#   nix develop -c bash tests/rehomed-serve-contract.sh RR9
#
# RR1-RR7 and RR9 compile one temporary public-API Lean caller from the embedded source below against the
# tree it sits in, link it with the filtered controls response, and run it against deterministic same-host
# loopback clients and caller-owned gates/announce/marker files under a bounded watchdog. RR8 is a pure text
# and selector check over the repository files; it builds and runs no Lean code.
#
# Exit: 0 when the selected scenario's record and same-run controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, missing/repeated/malformed record, or a detector
# self-control that did not hold).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_RR_WATCHDOG:-180}"
readonly build_watchdog="${LEANIN_RR_BUILD_WATCHDOG:-1800}"
readonly announce_bound="${LEANIN_RR_ANNOUNCE_BOUND:-30}"
readonly client_bound="${LEANIN_RR_CLIENT_BOUND:-30}"
readonly marker_bound="${LEANIN_RR_MARKER_BOUND:-30}"

case "$scenario" in
  RR1 | RR2 | RR3 | RR4 | RR5 | RR6 | RR7 | RR8 | RR9) ;;
  *)
    printf 'setup error: usage: %s RR1|RR2|RR3|RR4|RR5|RR6|RR7|RR8|RR9\n' "$0" >&2
    exit 2
    ;;
esac

tmp="$(mktemp -d "${TMPDIR:-/tmp}/rehomed-serve-contract.XXXXXX")" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
client_pid=""
cleanup() {
  local pid
  for pid in "$caller_pid" "$client_pid"; do
    if [ -n "$pid" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# tokens <record> — the |-separated fields of a record, one per line.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — the value of the record's single nonempty key= field.
field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
      "$key="*)
        n=$((n + 1))
        val="${tok#"$key="}"
        ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# record_is <record> <field>... — true when record splits into exactly these key=value fields in order.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
      "$k="?*) : ;;
      *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

# one_record <log> <literal line prefix> — the declared record after the leading head token of the single
# matching line (for a `client|tag=<n>` line, after the head token and the tag field).
one_record() {
  local log="$1" prefix="$2" count line head rest tagfield
  count="$(awk -v p="${prefix}|" 'index($0, p) == 1 { c++ } END { print c + 0 }' "$log" 2>/dev/null || true)"
  [ "$count" -eq 1 ] ||
    setup_error "expected exactly one ${prefix}| record, saw ${count}" \
      "log: $(tr '\n' ' ' <"$log" 2>/dev/null | cut -c1-500)"
  line="$(awk -v p="${prefix}|" 'index($0, p) == 1 { print; exit }' "$log")"
  head="${line%%|*}"
  rest="${line#"$head"}"
  rest="${rest#|}"
  case "$prefix" in
    client\|tag=*)
      tagfield="${rest%%|*}"
      rest="${rest#"$tagfield"}"
      rest="${rest#|}"
      ;;
  esac
  printf '%s' "$rest"
}

hex_of() {
  printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'
}

hex_field() {
  local h
  h="$(hex_of "$1")"
  if [ -n "$h" ]; then printf '%s' "$h"; else printf '%s' '-'; fi
}

byte_len() {
  printf '%s' "$1" | wc -c | tr -d ' '
}

# parse_addr <announce-file> — sets addr_port from the announced loopback address.
parse_addr() {
  local file="$1" text port
  addr_port=""
  addr_problem=""
  if [ ! -s "$file" ] || [ -n "$(tail -c 1 "$file" 2>/dev/null)" ]; then
    addr_problem="no complete announced address"
    return 1
  fi
  text="$(head -n 1 "$file" 2>/dev/null)"
  case "$text" in
    127.0.0.1:*) port="${text#127.0.0.1:}" ;;
    *)
      addr_problem="announced address [$text] is not a loopback address"
      return 1
      ;;
  esac
  case "$port" in
    '' | *[!0-9]*)
      addr_problem="announced address [$text] has no numeric port"
      return 1
      ;;
  esac
  addr_port="$port"
  return 0
}

wait_announce() {
  local file="$1" pid="$2" bound="$3" deadline=$((SECONDS + $3))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ]; then
      return 0
    fi
    if [ -n "$pid" ]; then kill -0 "$pid" 2>/dev/null || break; fi
    sleep 0.02
  done
  [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ] && return 0
  return 1
}

wait_file_complete() {
  local file="$1" bound="$2" deadline=$((SECONDS + $2))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ]; then return 0; fi
    sleep 0.02
  done
  [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ] && return 0
  return 1
}

# wait_announce_or_setup <file> — waits for the next phase's announce file.
wait_announce_or_setup() {
  local file="$1"
  if ! wait_announce "$file" "$caller_pid" "$announce_bound"; then
    setup_error "the caller did not announce a loopback address within ${announce_bound}s" \
      "announce: $file" "log: $(tr '\n' ' ' <"$caller_log" 2>/dev/null | cut -c1-500)"
  fi
  if ! parse_addr "$file"; then
    assertion_failed "$addr_problem" "the announced address is the route's own output"
  fi
}

write_client_py() {
  local file="$1"
  cat >"$file" <<'PY'
import socket
import sys
import time


def mark_present(marker_dir, name):
    try:
        with open(marker_dir + "/" + name, "r", encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        return False
    return text.endswith("\n") and text[:-1] == name


def wait_markers(marker_dir, names, bound):
    deadline = time.monotonic() + bound
    for name in names:
        while True:
            if mark_present(marker_dir, name):
                break
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.01)
    return True


def emit_simple(result_file, result, buf):
    line = "client|result=%s|len=%d|hex=%s\n" % (result, len(buf), buf.hex() or "-")
    sys.stdout.write(line)
    sys.stdout.flush()
    if result_file and result_file != "-":
        with open(result_file, "w", encoding="utf-8") as handle:
            handle.write(line)


def read_to_eof(sock, bound):
    buf = b""
    deadline = time.monotonic() + bound
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            sys.stderr.write("client: read bound expired before EOF\n")
            sys.exit(4)
        sock.settimeout(remaining)
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            sys.stderr.write("client: read bound expired before EOF\n")
            sys.exit(4)
        except OSError:
            return "reset", buf
        if not chunk:
            return "eof", buf
        buf += chunk


def main():
    mode = sys.argv[1]
    if mode == "simple":
        port = int(sys.argv[2])
        marker_dir = sys.argv[3]
        wait_csv = sys.argv[4]
        send_hex = sys.argv[5]
        bound = float(sys.argv[6])
        result_file = sys.argv[7]
        connected_file = sys.argv[8]
        names = [n for n in wait_csv.split(",") if n]
        sock = socket.socket()
        try:
            sock.settimeout(bound)
            sock.connect(("127.0.0.1", port))
        except OSError as err:
            sys.stderr.write("client: the serving listener refused the connection: %s\n" % (err,))
            emit_simple(result_file, "connect-failed", b"")
            sock.close()
            return
        if connected_file and connected_file != "-":
            with open(connected_file, "w", encoding="utf-8") as handle:
                handle.write("connected\n")
        if names and not wait_markers(marker_dir, names, bound):
            try:
                sock.close()
            except OSError:
                pass
            emit_simple(result_file, "missing-marker", b"")
            return
        if send_hex:
            try:
                sock.sendall(bytes.fromhex(send_hex))
                sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
        result, buf = read_to_eof(sock, bound)
        try:
            sock.close()
        except OSError:
            pass
        emit_simple(result_file, result, buf)
        return
    if mode == "seq":
        port = int(sys.argv[2])
        count = int(sys.argv[3])
        bound = float(sys.argv[4])
        suffix = b"rr9-reply\n"
        for tag in range(count):
            request = ("rr9-tag%d-request\n" % tag).encode()
            sock = socket.socket()
            try:
                sock.settimeout(bound)
                sock.connect(("127.0.0.1", port))
            except OSError as err:
                sys.stderr.write("client: the serving listener refused the connection: %s\n" % (err,))
                sys.stdout.write("client|tag=%d|result=connect-failed|len=0|hex=-\n" % tag)
                sys.stdout.flush()
                sock.close()
                return
            try:
                sock.sendall(request)
                sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            result, buf = read_to_eof(sock, bound)
            try:
                sock.close()
            except OSError:
                pass
            sys.stdout.write(
                "client|tag=%d|result=%s|len=%d|hex=%s\n"
                % (tag, result, len(buf), buf.hex() or "-")
            )
            sys.stdout.flush()
        return
    sys.stderr.write("client: unknown mode %s\n" % (mode,))
    sys.exit(2)


if __name__ == "__main__":
    main()
PY
}

# assert_client_simple <client-log> <expected-bytes> <label>
assert_client_simple() {
  local log="$1" expected="$2" label="$3" rec result want_len want_hex
  rec="$(one_record "$log" client)"
  record_is "$rec" result len hex ||
    setup_error "$label: the client record is not the declared field list" "record: [$rec]"
  result="$(field result "$rec")" || setup_error "$label: client result absent" "$rec"
  [ "$result" = "eof" ] ||
    assertion_failed "$label: the client observed $result, expected eof" "record: [$rec]"
  want_len="$(byte_len "$expected")"
  want_hex="$(hex_field "$expected")"
  [ "$(field len "$rec")" = "$want_len" ] && [ "$(field hex "$rec")" = "$want_hex" ] ||
    assertion_failed "$label: the client received len=$(field len "$rec") hex=$(field hex "$rec"), expected len=$want_len hex=$want_hex"
}

# assert_client_seq <client-log> <tag> <expected-bytes> <label>
assert_client_seq() {
  local log="$1" tag="$2" expected="$3" label="$4" rec result want_len want_hex
  rec="$(one_record "$log" "client|tag=$tag")"
  record_is "$rec" result len hex ||
    setup_error "$label: client tag $tag record is not the declared field list" "record: [$rec]"
  result="$(field result "$rec")" || setup_error "$label: client tag $tag result absent" "$rec"
  [ "$result" = "eof" ] ||
    assertion_failed "$label: client tag $tag observed $result, expected eof" "record: [$rec]"
  want_len="$(byte_len "$expected")"
  want_hex="$(hex_field "$expected")"
  [ "$(field len "$rec")" = "$want_len" ] && [ "$(field hex "$rec")" = "$want_hex" ] ||
    assertion_failed "$label: client tag $tag received len=$(field len "$rec") hex=$(field hex "$rec"), expected len=$want_len hex=$want_hex"
}

# require_eq <record> <key> <expected> <label>
require_eq() {
  local rec="$1" key="$2" want="$3" label="$4" got
  got="$(field "$key" "$rec")" || setup_error "$label: field '$key' absent" "record: [$rec]"
  [ "$got" = "$want" ] ||
    assertion_failed "$label: $key was '$got', expected '$want'" "record: [$rec]"
}

# require_same <record> <k1> <k2> <label>
require_same() {
  local rec="$1" k1="$2" k2="$3" label="$4" a b
  a="$(field "$k1" "$rec")" || setup_error "$label: field '$k1' absent" "record: [$rec]"
  b="$(field "$k2" "$rec")" || setup_error "$label: field '$k2' absent" "record: [$rec]"
  [ "$a" = "$b" ] ||
    assertion_failed "$label: $k1 '$a' differs from $k2 '$b'" "record: [$rec]"
}

# require_diff <record> <k1> <k2> <label>
require_diff() {
  local rec="$1" k1="$2" k2="$3" label="$4" a b
  a="$(field "$k1" "$rec")" || setup_error "$label: field '$k1' absent" "record: [$rec]"
  b="$(field "$k2" "$rec")" || setup_error "$label: field '$k2' absent" "record: [$rec]"
  [ "$a" != "$b" ] ||
    assertion_failed "$label: $k1 and $k2 are both '$a'" "record: [$rec]"
}

# require_nat <record> <label> <keys...>
require_nat() {
  local rec="$1" label="$2"
  shift 2
  local key val
  for key in "$@"; do
    val="$(field "$key" "$rec")" || setup_error "$label: field '$key' absent" "record: [$rec]"
    if [ "$val" = "none" ]; then
      assertion_failed "$label: field '$key' recorded the sentinel none, not a decimal observation" \
        "record: [$rec]"
    fi
    is_nat "$val" ||
      setup_error "$label: field '$key' is not a decimal observation (got '$val')" "record: [$rec]"
  done
}

# require_delta_at_least <record> <before-key> <after-key> <n> <label>
require_delta_at_least() {
  local rec="$1" bk="$2" ak="$3" want="$4" label="$5" b a
  b="$(field "$bk" "$rec")" || setup_error "$label: field '$bk' absent" "record: [$rec]"
  a="$(field "$ak" "$rec")" || setup_error "$label: field '$ak' absent" "record: [$rec]"
  is_nat "$b" && is_nat "$a" || setup_error "$label: non-numeric delta fields" "record: [$rec]"
  [ $((a - b)) -ge "$want" ] ||
    assertion_failed "$label: $ak - $bk = $((a - b)), expected >= $want" "record: [$rec]"
}

# require_delta_eq <record> <before-key> <after-key> <n> <label>
require_delta_eq() {
  local rec="$1" bk="$2" ak="$3" want="$4" label="$5" b a
  b="$(field "$bk" "$rec")" || setup_error "$label: field '$bk' absent" "record: [$rec]"
  a="$(field "$ak" "$rec")" || setup_error "$label: field '$ak' absent" "record: [$rec]"
  is_nat "$b" && is_nat "$a" || setup_error "$label: non-numeric delta fields" "record: [$rec]"
  [ $((a - b)) -eq "$want" ] ||
    assertion_failed "$label: $ak - $bk = $((a - b)), expected $want" "record: [$rec]"
}

# ----------------------------------------------------------------------------------------------------------
# RR8 — pure text documentation, awaitability-table and PERFORMANCE placement detector (no Lean build).
# ----------------------------------------------------------------------------------------------------------

rr8_fail() {
  rr8_failures+=("$1")
}

rr8_para_has_all() {
  local file="$1" label="$2"
  shift 2
  local -a pats=("$@")
  local line pat ok found=0
  checks=$((checks + 1))
  while IFS= read -r line; do
    ok=1
    for pat in "${pats[@]}"; do
      if ! printf '%s\n' "$line" | grep -Eiq -- "$pat"; then ok=0; break; fi
    done
    if [ "$ok" -eq 1 ]; then found=1; break; fi
  done < <(awk 'BEGIN { RS = ""; ORS = "\n" } { gsub(/\n/, " "); print }' "$file")
  [ "$found" -eq 1 ] || rr8_fail "$label: no paragraph contains all of: $*"
}

rr8_text_has() {
  local file="$1" label="$2" pattern="$3" text
  checks=$((checks + 1))
  if ! text="$(awk 'BEGIN { RS = ""; ORS = "\n" } { gsub(/\n/, " "); print }' "$file")"; then
    rr8_fail "$label: missing pattern $pattern"
    return
  fi
  if ! grep -Eiq -- "$pattern" <<< "$text"; then
    rr8_fail "$label: missing pattern $pattern"
  fi
}

rr8_control_has() {
  local file="$1" label="$2" pattern="$3"
  controls=$((controls + 1))
  if ! grep -Eq -- "$pattern" "$file"; then
    rr8_fail "control: $label is absent"
  fi
}

rr8_row_present() {
  awk -F'\t' -v n="$2" '$1 == n { found = 1 } END { exit found ? 0 : 1 }' "$1"
}

rr8_row_class() {
  local tsv="$1" name="$2" label="$3" want="$4" count cls
  checks=$((checks + 1))
  count="$(awk -F'\t' -v n="$name" '$1 == n { c++ } END { print c + 0 }' "$tsv")"
  if [ "$count" -ne 1 ]; then
    rr8_fail "$label: awaitability row $name appears $count time(s), expected 1"
    return
  fi
  cls="$(awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' "$tsv")"
  if [ "$cls" != "$want" ]; then
    rr8_fail "$label: awaitability row $name has class '$cls', expected '$want'"
  fi
}

rr8_combined_perf_detector() {
  local file="$1" a255 sec21 sec22 last a255_line sec21_line sec22_line
  local sec21_heading='## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)'
  local sec22_heading='## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)'
  a255="$(grep -c '^## A255:' "$file" || true)"
  sec21="$(grep -Fxc -- "$sec21_heading" "$file" || true)"
  sec22="$(grep -Fxc -- "$sec22_heading" "$file" || true)"
  [ "$a255" -eq 1 ] && [ "$sec21" -eq 1 ] && [ "$sec22" -eq 1 ] || return 1
  a255_line="$(grep -n '^## A255:' "$file" | head -n1 | cut -d: -f1)"
  sec21_line="$(grep -Fn -- "$sec21_heading" "$file" | head -n1 | cut -d: -f1)"
  sec22_line="$(grep -Fn -- "$sec22_heading" "$file" | head -n1 | cut -d: -f1)"
  [ -n "$a255_line" ] && [ -n "$sec21_line" ] && [ -n "$sec22_line" ] &&
    [ "$a255_line" -lt "$sec21_line" ] && [ "$sec21_line" -lt "$sec22_line" ] || return 1
  last="$(grep '^## ' "$file" | tail -n 1)"
  [ "$last" = "$sec22_heading" ] || return 1
  return 0
}

run_rr8() {
  local file
  for file in docs/interface.md docs/design/04-pinning.md docs/PERFORMANCE.md AGENTS.md README.md \
    tests/rehomed-serve-contract.md tests/rehomed-serve-contract.sh \
    tests/pinned-placement-entry-contract.sh tests/machine-direct-connection-contract.sh; do
    [ -f "$file" ] || setup_error "RR8 required file is absent: $file"
  done
  checks=0
  controls=0
  rr8_failures=()

  # Same-run affirmative controls: existing headings, rows, selectors and the existing MD limits phrase.
  rr8_control_has docs/interface.md "existing heading '### Awaitability table'" '^### Awaitability table$'
  rr8_control_has docs/interface.md "existing heading '## 9. Refusal messages'" '^## 9\. Refusal messages$'
  rr8_control_has docs/interface.md "existing MD limits phrase" 'timing or throughput'
  rr8_control_has docs/interface.md "existing refusal row MT22" '^\| MT[0-9]'
  rr8_control_has tests/pinned-placement-entry-contract.sh "existing fixture selector PE1" 'PE1'
  rr8_control_has tests/machine-direct-connection-contract.sh "existing fixture selector MD1" 'MD1'
  rr8_control_has docs/PERFORMANCE.md "existing heading '## 20.'" '^## 20\. '
  rr8_control_has docs/PERFORMANCE.md "existing heading '## P280:'" '^## P280:'
  rr8_control_has docs/PERFORMANCE.md "existing heading '## A255:'" '^## A255:'
  rr8_control_has docs/PERFORMANCE.md "existing heading '## 21.'" '^## 21\. '
  rr8_control_has docs/PERFORMANCE.md "existing heading '## 22.'" '^## 22\. '

  # Combined A255/§21/§22 detector control: a fixture-owned document with A255 once before the exact §21
  # heading, the exact §22 heading after §21 and §22 as the last top-level heading is matched, and
  # later-heading/order near-misses are rejected.
  printf '## 20. control\n\nbody\n\n## P280: control\n\nbody\n\n## L293: control measured on feeder\n\nlimits\n\n## A255: control heading\n\n## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)\n\nbody\n\n## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)\n\nbody\n' >"$tmp/rr8.combined.control"
  controls=$((controls + 1))
  rr8_combined_perf_detector "$tmp/rr8.combined.control" ||
    rr8_fail "control: combined A255/§21/§22 detector did not match a fixture-owned properly placed document"
  printf '## A255: control heading\n\n## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)\n\n## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)\n\n## Later: heading\n' >"$tmp/rr8.combined.negative"
  controls=$((controls + 1))
  if rr8_combined_perf_detector "$tmp/rr8.combined.negative"; then
    rr8_fail "control: combined A255/§21/§22 detector accepted a document with a later top-level heading"
  fi
  printf '## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)\n\n## A255: control heading\n\n## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)\n' >"$tmp/rr8.combined.order.negative"
  controls=$((controls + 1))
  if rr8_combined_perf_detector "$tmp/rr8.combined.order.negative"; then
    rr8_fail "control: combined A255/§21/§22 detector accepted A255 after §21"
  fi
  printf '## A255: control heading\n\n## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)\n\n## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)\n' >"$tmp/rr8.combined.sec22.order.negative"
  controls=$((controls + 1))
  if rr8_combined_perf_detector "$tmp/rr8.combined.sec22.order.negative"; then
    rr8_fail "control: combined A255/§21/§22 detector accepted §22 before §21"
  fi

  # Interface awaitability table region and rows.
  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    docs/interface.md >"$tmp/rr8.iface.table"
  local region_rows headings leanin_rows
  region_rows="$(grep -c '^| ' "$tmp/rr8.iface.table" || true)"
  headings="$(grep -c '^#### ' "$tmp/rr8.iface.table" || true)"
  awk -F'|' '
    /^\|/ {
      name=$2; cls=$3
      gsub(/^[ \t]+|[ \t]+$/, "", name); gsub(/`/, "", name)
      gsub(/^[ \t]+|[ \t]+$/, "", cls)
      if (name ~ /^LeanIn\./) print name "\t" cls
    }' "$tmp/rr8.iface.table" >"$tmp/rr8.iface.rows.tsv"
  leanin_rows="$(wc -l <"$tmp/rr8.iface.rows.tsv" | tr -d ' ')"
  checks=$((checks + 1))
  [ "$region_rows" -eq 681 ] ||
    rr8_fail "awaitability table region row count is $region_rows, expected 681"
  checks=$((checks + 1))
  [ "$headings" -eq 10 ] ||
    rr8_fail "awaitability table class heading count is $headings, expected 10"
  checks=$((checks + 1))
  [ "$leanin_rows" -eq 661 ] ||
    rr8_fail "awaitability table LeanIn data rows are $leanin_rows, expected 661"

  rr8_row_class "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.Spawn.spawnOn" "required row" "task-op"
  rr8_row_class "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.serveRehomed" "required row" "io"
  rr8_row_class "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.Carriers.homeWakeCounts" "required row" "io"
  rr8_row_class "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.wakeCarrierLoopIfRegistered" "required row" "plumbing"
  rr8_row_class "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.Carriers.loopObservations" "control row" "io"
  rr8_row_class "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.serveSingleOwner" "control row" "io"

  # Row-absence detector controls and queries.
  printf 'LeanIn.Runtime.Carriers.loopFor?\tpure\n' >"$tmp/rr8.row.loopfor"
  controls=$((controls + 1))
  rr8_row_present "$tmp/rr8.row.loopfor" "LeanIn.Runtime.Carriers.loopFor?" ||
    rr8_fail "control: row query did not find a fixture-owned Carriers.loopFor? row"
  checks=$((checks + 1))
  if rr8_row_present "$tmp/rr8.iface.rows.tsv" "LeanIn.Runtime.Carriers.loopFor?"; then
    rr8_fail "Carriers.loopFor? must not appear as an awaitability effect row"
  fi
  local helper
  for helper in installHomeWake clearHomeWake 'startedLoopHandle?' tryPushHomeRaw pushHome homeWakeCount; do
    printf 'LeanIn.Sched.Executor.%s\tio\n' "$helper" >"$tmp/rr8.row.helper"
    controls=$((controls + 1))
    rr8_row_present "$tmp/rr8.row.helper" "LeanIn.Sched.Executor.$helper" ||
      rr8_fail "control: row query did not find a fixture-owned LeanIn.Sched.Executor.$helper row"
    checks=$((checks + 1))
    if rr8_row_present "$tmp/rr8.iface.rows.tsv" "LeanIn.Sched.Executor.$helper"; then
      rr8_fail "internal plumbing LeanIn.Sched.Executor.$helper must not appear as an awaitability row"
    fi
  done

  # docs/interface.md serveRehomed narrative.
  local iface="docs/interface.md"
  rr8_para_has_all "$iface" "interface preflight order and refusal classes narrative" \
    'serveRehomed' '(fixed order|order)' 'invalidWorker' 'foreignWorker' 'stoppedLane' \
    '(before|bind|announce)'
  rr8_para_has_all "$iface" "interface acceptor precondition narrative" \
    'serveRehomed' 'withCarrierLoop' '(owner-tid|owner tid|owner)' \
    '(released|outside contract|same-thread|same thread)'
  rr8_para_has_all "$iface" "interface worker-0 acceptor reservation narrative" \
    'serveRehomed' '(worker 0|worker-0)' '(reserv|acceptor)'
  rr8_para_has_all "$iface" "interface non-empty unique started target narrative" \
    'serveRehomed' '(non-empty|nonempty)' '(unique|duplicate)' 'started' '(>= ?1|>=1|at least 1|worker 1|index 1|non-zero|nonzero|≥ ?1)'
  rr8_para_has_all "$iface" "interface target-owner pre-check and close-once narrative" \
    'serveRehomed' '(pre-check|precheck|launch)' '(startedLoopHandle|handle)' 'foreignWorker' \
    'stoppedLane' 'failed' '(close|closes).*(once|exactly once)'
  rr8_para_has_all "$iface" "interface round-robin accepted ordinal narrative" \
    'serveRehomed' 'round-robin' 'accepted ordinal' '(stop-retired|consume[s]? no ordinal|not consume|retired.*ordinal|no ordinal)'
  rr8_para_has_all "$iface" "interface direct view and setDelivery refusal narrative" \
    'serveRehomed' 'directViewPlan' 'before' 'setDelivery' '(direct single-owner view|refus)'
  rr8_para_has_all "$iface" "interface stop-safe fallback and MD limits narrative" \
    'serveRehomed' '(stop-safe|owner-poll|owner poll|offerOwnerItem|offer refused)' \
    '(fallback|general)' '(MD|timing or throughput|limits)'
  rr8_para_has_all "$iface" "interface inline body shape and async limit narrative" \
    'serveRehomed' 'CompletionOf IO\.Error Unit' 'IO Unit' 'inline' '(async|asynchronous)'
  rr8_para_has_all "$iface" "interface post-terminal throw narrative" \
    'serveRehomed' '(post-terminal|after the terminal)' '(caught|catch|records)' \
    '(target carrier|carrier)' '(death|dies|alive|remain|usable|without ending)'
  rr8_para_has_all "$iface" "interface no body cancellation narrative" \
    'serveRehomed' '(no body cancellation|no cancel|cancellation)' \
    '(stop drains|drains|not cancel|never cancel)'
  rr8_para_has_all "$iface" "interface worker-0 owner-poll no-loss narrative" \
    'serveRehomed' '(owner-poll|owner poll)' '(worker 0|worker-0)' '(drain|no-loss|no loss|session)'
  rr8_para_has_all "$iface" "interface target-carrier-alive limit narrative" \
    '(serveRehomed|rehomed)' '(target carrier|target-carrier)' '(remain alive|alive|exits|exit)' 'limit'
  rr8_para_has_all "$iface" "interface target-owner close-pump prompt peer EOF narrative" \
    '(serveRehomed|rehomed)' '(target-owner|target owner)' '(home-lane|home lane)' 'pump' \
    '(close|terminal)' '(peer|EOF|eof)' '(without waiting|does not wait|no wait|prompt)' \
    'connection' 'wake' 'stop' 'teardown'
  rr8_text_has "$iface" "interface no-throughput-guarantee narrative" \
    'serveRehomed.*no (timing or )?throughput|no (timing or )?throughput.*serveRehomed'

  # docs/design/04-pinning.md narrative equivalents.
  local design="docs/design/04-pinning.md"
  rr8_para_has_all "$design" "design placement and wake narrative" \
    '(serveRehomed|spawnOn|chosen-worker|chosen worker)' '(PinnedCell|pinned cell)' \
    '(wakeCarrierLoopIfRegistered|targeted wake|targeted per-worker wake|home wake)'
  rr8_para_has_all "$design" "design rehome round-robin narrative" \
    'serveRehomed' 'round-robin' '(target|targets)'
  rr8_para_has_all "$design" "design preflight narrative" \
    'serveRehomed' '(preflight|pre-check|precheck)' '(invalidWorker|foreignWorker|stoppedLane)'
  rr8_para_has_all "$design" "design worker-0 acceptor narrative" \
    'serveRehomed' '(worker 0|worker-0)' '(acceptor|reserv)'
  rr8_para_has_all "$design" "design inline body narrative" \
    'serveRehomed' 'CompletionOf IO\.Error Unit' '(inline|body)'
  rr8_para_has_all "$design" "design direct fallback publication narrative" \
    'serveRehomed' 'direct' '(fallback|general)' '(publication|route|stop-safe|owner-poll|owner poll)'
  rr8_para_has_all "$design" "design terminal throw narrative" \
    '(serveRehomed|rehomed)' '(post-terminal|terminal)' '(close|closes|throw)' '(carrier|once)'
  rr8_para_has_all "$design" "design limits narrative" \
    '(serveRehomed|rehome|chosen-worker|chosen worker|placement)' '(limit|limits)'
  rr8_para_has_all "$design" "design target-owner close-pump prompt peer EOF narrative" \
    '(serveRehomed|rehomed)' '(target-owner|target owner)' '(home-lane|home lane)' 'pump' \
    '(close|terminal)' '(peer|EOF|eof)' '(without waiting|does not wait|no wait|prompt)' \
    'connection' 'wake' 'stop' 'teardown'

  # AGENTS.md test decision.
  rr8_para_has_all AGENTS.md "AGENTS.md rehomed contract, selectors and no-clock/loopback decision" \
    'rehomed-serve-contract' 'RR[1-9]' '(loopback|no-clock|no clock|live clock)'

  # README.md unchanged outside the single exact historical 0.29.0 changelog bullet line carrying
  # chosen-worker (present at base, README.md line 354 on the current tree, base edc92e5 line 353),
  # excluded by exact full-line equality and asserted to occur exactly once; the forbidden-token
  # regex is unchanged. Same-run controls: the regex matches a fixture-owned probe, the exact-line
  # filter accepts a history-only fixture and rejects it beside a separate forbidden line, and a
  # one-character near-miss historical line and a mixed fixture remain flagged.
  local readme_forbidden='L293|serveRehomed|RehomedServeFailure|Spawn\.spawnOn|chosen-worker'
  local readme_history_line='- **0.29.0** — downstream performance follow-ups: netuv event-ready/parked wake handshake (#291), owner-origin commit/TLS lane/targeted wake (#290), pinned owner-lane primitives (#292), chosen-worker placement/rehome/direct-slot lanes (#293), async/executor primitives (#294), plus the `leanin-core`/`leanin-core-proofs` package split (#285) and carried 0.28.1 patch; #278 formalization deferred. Released as `v0.29.0` ([`docs/releases/0.29.0.md`](docs/releases/0.29.0.md)).'
  local readme_history_0300_line='- **0.30.0** — proxy and streaming primitives: owner-lane non-blocking readiness/select over socket events and stream queues (#303), public Pinned owner-lane client streaming exchange (#304), per-carrier client actor/session ownership and chosen-worker stream jobs (#305), bounded native stream-job queue (#298), plus the v0.29.3 eager receive/settlement patch (#300). Released as `v0.30.0` ([`docs/releases/0.30.0.md`](docs/releases/0.30.0.md)).'
  printf '%s\n' 'serveRehomed' >"$tmp/rr8.readme.probe"
  controls=$((controls + 1))
  grep -Eq -- "$readme_forbidden" "$tmp/rr8.readme.probe" ||
    rr8_fail "control: README forbidden-token detector did not match a fixture-owned token line"
  local readme_history_count
  checks=$((checks + 1))
  readme_history_count="$(grep -Fxc -- "$readme_history_line" README.md || true)"
  [ "$readme_history_count" -eq 1 ] ||
    rr8_fail "README.md historical 0.29.0 release-note line appears $readme_history_count time(s), expected exactly 1"
  local readme_history_0300_count
  checks=$((checks + 1))
  readme_history_0300_count="$(grep -Fxc -- "$readme_history_0300_line" README.md || true)"
  [ "$readme_history_0300_count" -eq 1 ] ||
    rr8_fail "README.md historical 0.30.0 release-note line appears $readme_history_0300_count time(s), expected exactly 1"
  printf '%s\n' "$readme_history_line" >"$tmp/rr8.readme.history"
  printf '%s\n%s\n' "$readme_history_line" 'serveRehomed' >"$tmp/rr8.readme.history-plus"
  controls=$((controls + 1))
  if grep -Fxv -- "$readme_history_line" "$tmp/rr8.readme.history" | grep -Eq -- "$readme_forbidden"; then
    rr8_fail "control: filtered README detector flagged only the exact historical line"
  fi
  controls=$((controls + 1))
  if ! grep -Fxv -- "$readme_history_line" "$tmp/rr8.readme.history-plus" | grep -Eq -- "$readme_forbidden"; then
    rr8_fail "control: filtered README detector did not flag a separate forbidden-token line beside the exact historical line"
  fi
  printf '%s' "$readme_history_line" | sed 's/#293/#294/' >"$tmp/rr8.readme.nearmiss"
  controls=$((controls + 1))
  if [ "$(cat "$tmp/rr8.readme.nearmiss")" = "$readme_history_line" ] ||
    ! grep -Eq -- "$readme_forbidden" "$tmp/rr8.readme.nearmiss"; then
    rr8_fail "control: README near-miss historical line was excluded or not matched by the forbidden-token regex"
  fi
  printf '%s\n%s\n' "$readme_history_line" 'serveRehomed' >"$tmp/rr8.readme.mixed"
  controls=$((controls + 1))
  if ! grep -Fxv -- "$readme_history_line" "$tmp/rr8.readme.mixed" | grep -Eq -- "$readme_forbidden"; then
    rr8_fail "control: exact historical line exclusion dropped the accompanying forbidden line"
  fi
  controls=$((controls + 1))
  [ "$(grep -Fxc -- "$readme_history_line" "$tmp/rr8.readme.mixed" || true)" -eq 1 ] ||
    rr8_fail "control: exact historical line count did not find the seeded line once"
  checks=$((checks + 1))
  if grep -Fxv -e "$readme_history_line" -e "$readme_history_0300_line" README.md | grep -Eq -- "$readme_forbidden"; then
    rr8_fail "README.md carries a new L293/serveRehomed/Spawn.spawnOn/chosen-worker headline"
  fi

  # Refusal table unchanged: 82 rows and the existing identity hash.
  awk '/^## 9\. Refusal messages/{f=1} f && /^\| MT/{print}' docs/interface.md >"$tmp/rr8.refusal.mt"
  local mt_rows mt_sha
  mt_rows="$(wc -l <"$tmp/rr8.refusal.mt" | tr -d ' ')"
  mt_sha="$(sha256sum "$tmp/rr8.refusal.mt" | awk '{print $1}')"
  checks=$((checks + 1))
  [ "$mt_rows" -eq 82 ] || rr8_fail "refusal table rows are $mt_rows, expected 82"
  checks=$((checks + 1))
  [ "$mt_sha" = "1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719" ] ||
    rr8_fail "refusal table identity hash changed: $mt_sha"
  controls=$((controls + 1))
  [ "$mt_rows" -gt 0 ] || rr8_fail "control: refusal row detector found no rows"

  # docs/PERFORMANCE.md placement: 22 numbered sections 1..22, one L293 section before A255,
  # A255 once before the exact §21 heading, exact §22 after §21, and §22 last top-level.
  local perf="docs/PERFORMANCE.md" perf_numbers perf_numbered perf_ok=1
  perf_numbers="$(grep -E '^## [0-9]+\. ' "$perf" | sed -E 's/^## ([0-9]+)\..*/\1/' | tr '\n' ' ' | sed 's/ $//')"
  perf_numbered="$(grep -cE '^## [0-9]+\. ' "$perf" || true)"
  local want_numbers
  want_numbers="1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22"
  checks=$((checks + 1))
  if [ "$perf_numbered" -ne 22 ] || [ "$perf_numbers" != "$want_numbers" ]; then
    perf_ok=0
    rr8_fail "PERFORMANCE numbered headings are [$perf_numbers] (count $perf_numbered), expected 1..22 in order"
  fi
  local sec21_heading='## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)'
  local sec22_heading='## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)'
  local a255_count sec21_count sec22_count a255_before_sec21=1 sec21_before_sec22=1 sec22_last=1
  a255_count="$(grep -c '^## A255:' "$perf" || true)"
  checks=$((checks + 1))
  [ "$a255_count" -eq 1 ] || { a255_before_sec21=0; rr8_fail "PERFORMANCE ## A255: heading occurs $a255_count time(s), expected 1"; }
  sec21_count="$(grep -Fxc -- "$sec21_heading" "$perf" || true)"
  checks=$((checks + 1))
  [ "$sec21_count" -eq 1 ] || { sec21_before_sec22=0; rr8_fail "PERFORMANCE exact §21 heading occurs $sec21_count time(s), expected 1"; }
  sec22_count="$(grep -Fxc -- "$sec22_heading" "$perf" || true)"
  checks=$((checks + 1))
  [ "$sec22_count" -eq 1 ] || { sec21_before_sec22=0; sec22_last=0; rr8_fail "PERFORMANCE exact §22 heading occurs $sec22_count time(s), expected 1"; }
  checks=$((checks + 1))
  if ! rr8_combined_perf_detector "$perf"; then
    a255_before_sec21=0
    sec21_before_sec22=0
    sec22_last=0
    rr8_fail "PERFORMANCE ## A255: is not once before exact ## 21. and exact ## 22. as the last top-level ## heading"
  fi

  local l20 lp280 ll293 la255 l293_count l293_head
  l20="$(grep -nE '^## 20\. ' "$perf" | head -n1 | cut -d: -f1)"
  lp280="$(grep -n '^## P280:' "$perf" | head -n1 | cut -d: -f1)"
  la255="$(grep -n '^## A255:' "$perf" | head -n1 | cut -d: -f1)"
  ll293="$(grep -nE '^## .*L293' "$perf" | head -n1 | cut -d: -f1)"
  l293_count="$(grep -cE '^## .*L293' "$perf" || true)"
  l293_head="$(grep -nE '^## .*L293' "$perf" | head -n1 | cut -d: -f1)"
  local l293_ok=1
  checks=$((checks + 1))
  [ "$l293_count" -eq 1 ] && [ -n "$l293_head" ] ||
    { l293_ok=0; rr8_fail "PERFORMANCE has $l293_count unnumbered L293 section heading(s), expected 1"; }
  checks=$((checks + 1))
  if [ -z "$l20" ] || [ -z "$lp280" ] || [ -z "$ll293" ] || [ -z "$la255" ] ||
    [ "$l20" -ge "$ll293" ] || [ "$lp280" -ge "$ll293" ] || [ "$ll293" -ge "$la255" ]; then
    l293_ok=0
    rr8_fail "PERFORMANCE L293 section is not between the section 20/P280 content and ## A255:"
  fi
  if [ -n "$ll293" ] && [ -n "$la255" ]; then
    awk -v start="$ll293" -v stop="$la255" 'NR >= start && NR < stop { print }' "$perf" >"$tmp/rr8.l293.section"
    checks=$((checks + 1))
    grep -Eiq 'measured (on|against).*[0-9a-f]{7,40}|[0-9a-f]{7,40}.*measured (on|against)' \
      "$tmp/rr8.l293.section" ||
      { l293_ok=0; rr8_fail "PERFORMANCE L293 section lacks a measured commit"; }
    checks=$((checks + 1))
    grep -Eiq 'limit|limits' "$tmp/rr8.l293.section" ||
      { l293_ok=0; rr8_fail "PERFORMANCE L293 section lacks limits"; }
  else
    l293_ok=0
  fi

  # Position detector control: a fixture-owned document with the same placement is accepted.
  printf '## 20. control\n\nbody\n\n## P280: control\n\nbody\n\n## L293: control measured on feeder\n\nlimits\n\n## A255: control\n\n%s\n\nbody\n\n%s\n\nbody\n' \
    "$sec21_heading" "$sec22_heading" >"$tmp/rr8.l293.control"
  local c20 cp280 cl293 ca255
  c20="$(grep -nE '^## 20\. ' "$tmp/rr8.l293.control" | head -n1 | cut -d: -f1)"
  cp280="$(grep -n '^## P280:' "$tmp/rr8.l293.control" | head -n1 | cut -d: -f1)"
  cl293="$(grep -nE '^## .*L293' "$tmp/rr8.l293.control" | head -n1 | cut -d: -f1)"
  ca255="$(grep -n '^## A255:' "$tmp/rr8.l293.control" | head -n1 | cut -d: -f1)"
  controls=$((controls + 1))
  if [ -z "$c20" ] || [ -z "$cp280" ] || [ -z "$cl293" ] || [ -z "$ca255" ] ||
    [ "$c20" -ge "$cl293" ] || [ "$cp280" -ge "$cl293" ] || [ "$cl293" -ge "$ca255" ] ||
    ! rr8_combined_perf_detector "$tmp/rr8.l293.control"; then
    rr8_fail "control: L293 placement detector rejected a fixture-owned properly placed document"
  fi

  # Fixture selectors and no timing/throughput assertion token.
  local self="$repo_root/tests/rehomed-serve-contract.sh" usage_out usage_rc=0
  usage_out="$(bash "$self" RR-BOGUS 2>&1)" || usage_rc=$?
  checks=$((checks + 1))
  [ "$usage_rc" -eq 2 ] || rr8_fail "unknown selector exited $usage_rc, expected 2"
  local sel
  for sel in RR1 RR2 RR3 RR4 RR5 RR6 RR7 RR8 RR9; do
    checks=$((checks + 1))
    printf '%s\n' "$usage_out" | grep -q "$sel" ||
      rr8_fail "fixture usage does not expose selector $sel"
  done
  checks=$((checks + 1))
  grep -q 'RR1|RR2|RR3|RR4|RR5|RR6|RR7|RR8|RR9' "$self" ||
    rr8_fail "fixture usage/help line lacks the RR1-RR9 selector list"
  local bad_timing='mono''NanosNow|busy''Nanos|ns/''op|through''put='
  printf '%s\n' 'ns/''op' >"$tmp/rr8.timing.probe"
  controls=$((controls + 1))
  grep -Eq -- "$bad_timing" "$tmp/rr8.timing.probe" ||
    rr8_fail "control: timing token detector did not match a fixture-owned token line"
  checks=$((checks + 1))
  if grep -Eq -- "$bad_timing" "$self"; then
    rr8_fail "fixture carries a timing/throughput assertion token"
  fi

  if [ "${#rr8_failures[@]}" -gt 0 ]; then
    local line
    for line in "${rr8_failures[@]}"; do
      printf 'rr8|failed|%s\n' "$line" >&2
    done
    exit 1
  fi
  printf 'rr8|status=ok|checks=%s|controls=%s|awaitabilityRows=%s|awaitabilityLeanInRows=%s|awaitabilityClasses=%s|perfNumbered=%s|a255BeforeSec21=%s|sec21BeforeSec22=%s|sec22Last=%s|l293BeforeA255=%s|refusalRows=%s|refusalSha=%s\n' \
    "$checks" "$controls" "$region_rows" "$leanin_rows" "$headings" "$perf_numbered" \
    "$a255_before_sec21" "$sec21_before_sec22" "$sec22_last" "$l293_ok" "$mt_rows" "$mt_sha"
}

if [ "$scenario" = "RR8" ]; then
  run_rr8
  exit 0
fi

# ----------------------------------------------------------------------------------------------------------
# RR1-RR7 and RR9 — temporary public-API Lean caller.
# ----------------------------------------------------------------------------------------------------------

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
[[ -d .lake ]] ||
  setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first"

caller_source() {
  cat >"$tmp/RehomedServeContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Async.Machine

open LeanIn

namespace RehomedServeContract

private abbrev Item := LeanIn.Task.Item

/-- One-shot event: a flag under a lock and a condition variable to park on. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def bumpIO (m : Std.Mutex Nat) : IO Nat := do
  m.atomically do
    let x ← get
    set (x + 1)
    pure (x + 1)

private def getMutex (m : Std.Mutex Nat) : IO Nat := m.atomically do pure (← get)

private def setMutex (m : Std.Mutex Nat) (n : Nat) : IO Unit := m.atomically do set n

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def textOr (text : String) : String :=
  if text.isEmpty then "none" else oneLine text

private def hexOr (text : String) : String :=
  if text.isEmpty then "none" else oneLine text

private def optNat : Option Nat → String
  | some n => toString n
  | none   => "none"

private def tidText (n : Nat) : String :=
  if n == 0 then "none" else toString n

private def boolText (b : Bool) : String := if b then "1" else "0"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def containsSub (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def addrText (addr : Std.Net.SocketAddress) : String :=
  match addr with
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := (v.replace "|" "/").replace "\n" " "
  let value := if clean.isEmpty then "none" else clean
  r.m.atomically do
    set ((k, value) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def emitRecord (head : String) (r : Rec) (keys : List String) : IO Unit := do
  let mut line := head
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← r.finding k)
  say line

private def refusalName : Runtime.WorkerPlacementRefusal → String
  | .invalidWorker => "invalidWorker"
  | .foreignWorker => "foreignWorker"
  | .stoppedLane   => "stoppedLane"

/-- `ok`, `refused_<reason>`, or `failed:<text>`. -/
private def serveOkText : Except Runtime.RehomedServeFailure Unit → String
  | .ok () => "ok"
  | .error (.refused r) => "refused_" ++ refusalName r
  | .error (.failed err) => "failed:" ++ errorText err

/-- `ok` or `wrong:<kind>`. -/
private def serveExpectOk : Except Runtime.RehomedServeFailure Unit → String
  | .ok () => "ok"
  | .error (.refused r) => "wrong:refused_" ++ refusalName r
  | .error (.failed err) => "wrong:failed:" ++ errorText err

/-- `failed` for a `.failed` result, `ok`, or a distinct wrong marker. -/
private def rr7ServeTag : Except Runtime.RehomedServeFailure Unit → String
  | .ok () => "ok"
  | .error (.failed _) => "failed"
  | .error (.refused r) => "wrong:refused_" ++ refusalName r

private def rr7Cause : Except Runtime.RehomedServeFailure Unit → String
  | .error (.failed err) => errorText err
  | _ => "none"

private def rr4Kind : Except Runtime.RehomedServeFailure Unit → String
  | .error (.refused .invalidWorker) => "invalidWorker"
  | .ok () => "wrong:ok"
  | .error (.refused r) => "wrong:" ++ refusalName r
  | .error (.failed err) => "wrong:failed:" ++ errorText err

private def rr5PreflightKind : Except Runtime.RehomedServeFailure Unit → String
  | .error (.refused .foreignWorker) => "foreignWorker"
  | .ok () => "wrong:ok"
  | .error (.refused r) => "wrong:" ++ refusalName r
  | .error (.failed err) => "wrong:failed:" ++ errorText err

private def rr5LaunchKind : Except Runtime.RehomedServeFailure Unit → String
  | .error (.refused .foreignWorker) => "refused_foreignWorker"
  | .ok () => "wrong:ok"
  | .error (.refused r) => "wrong:" ++ refusalName r
  | .error (.failed err) => "wrong:failed:" ++ errorText err

private def rr6Kind : Except Runtime.RehomedServeFailure Unit → String
  | .error (.refused .stoppedLane) => "refused_stoppedLane"
  | .ok () => "wrong:ok"
  | .error (.refused r) => "wrong:" ++ refusalName r
  | .error (.failed err) => "wrong:failed:" ++ errorText err

private def waitOwnerTid {cap : Nat} (c : Runtime.Carriers cap) (worker : Nat) : IO Nat := do
  let mut found : Option Nat := none
  let mut fuel := 30000
  while found.isNone && 0 < fuel do
    fuel := fuel - 1
    let obs ← Runtime.Carriers.loopObservations c
    match obs.find? (fun o => o.workerIndex == worker) with
    | some o =>
        match o.ownerTid with
        | some tid => found := some tid
        | none => IO.sleep 1
    | none => IO.sleep 1
  match found with
  | some tid => pure tid
  | none => throw (IO.userError s!"setup: carrier worker {worker} did not record an owner tid")

private def ownerTidFor {cap : Nat} (c : Runtime.Carriers cap) (w : Nat) : IO Nat := do
  let rows ← Runtime.Carriers.loopObservations c
  match rows.find? (fun o => o.workerIndex == w) with
  | some o =>
      match o.ownerTid with
      | some t => pure t
      | none => throw (IO.userError s!"setup: carrier worker {w} recorded no owner tid")
  | none => throw (IO.userError s!"setup: carrier worker {w} has no observation row")

private def loopOf {cap : Nat} (c : Runtime.Carriers cap) (w : Nat) : IO Runtime.Io.CarrierLoop := do
  match Runtime.Carriers.loopFor? c w with
  | some l => pure l
  | none => throw (IO.userError s!"setup: carrier worker {w} has no started loop handle")

private partial def waitFileLine (path : String) (fuel : Nat) : IO String := do
  if fuel == 0 then
    throw (IO.userError s!"setup: fixture file {path} was not written within the bound")
  else
    let text? ← try
      let t ← IO.FS.readFile ⟨path⟩
      pure (some t)
    catch _ => pure none
    match text? with
    | some t =>
        if t.endsWith "\n" && t.length > 0 then
          pure t
        else do
          IO.sleep 1
          waitFileLine path (fuel - 1)
    | none => do
        IO.sleep 1
        waitFileLine path (fuel - 1)

private def lineField (line key : String) : String :=
  let parts := line.splitOn "|"
  match parts.find? (fun p => p.startsWith (key ++ "=")) with
  | some p => p.replace (key ++ "=") ""
  | none => "none"

private def resultOfFile (path : String) : IO String := do
  let line ← waitFileLine path 30000
  pure (lineField line "result")

private def connectedMarker (path : String) : IO Bool := do
  try
    let t ← IO.FS.readFile ⟨path⟩
    pure (t.startsWith "connected")
  catch _ => pure false

private def writeMarker (dir name : String) : IO Unit :=
  IO.FS.writeFile ⟨dir ++ "/" ++ name⟩ (name ++ "\n")

private def rebindAfter {cap : Nat} (lp : Runtime.Io.CarrierLoop) (e : Runtime.Executor cap)
    (addr? : Option Std.Net.SocketAddress) : IO String := do
  match addr? with
  | none => pure "noaddr"
  | some addr =>
      try
        let _ ← Runtime.runOn lp e (pure ())
        let l2 ← Runtime.Listener.bind addr
        Runtime.Listener.close l2
        let _ ← Runtime.runOn lp e (pure ())
        pure "ok"
      catch err => pure ("failed:" ++ errorText err)

private structure EchoObs where
  bodyBodies : Nat := 0
  doneCount : Nat := 0
  failCount : Nat := 0
  bodyTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  acceptedLoop : Option Nat := none
  requestHex : String := ""
  responseHex : String := ""
  failText : String := "none"
  setDeliveryRejected : Bool := false
deriving Inhabited

private partial def recvLine (c : Runtime.Conn) (acc : ByteArray)
    (onLine : ByteArray → IO Unit) (onErr : IO.Error → IO Unit) : IO Unit := do
  Runtime.Io.recvRaw c 1024 (fun r => do
    match r with
    | .error err => onErr err
    | .ok none => onErr (IO.userError "eof before framed request")
    | .ok (some bytes) =>
        let acc' := acc ++ bytes
        if acc'.toList.any (fun b : UInt8 => b == 10) then
          onLine acc'
        else
          recvLine c acc' onLine onErr)

private def mkEchoBody (obs : Std.Mutex EchoObs) (suffix : String) (probeSetDelivery : Bool) :
    Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit :=
  fun c completion => do
    try
      let tid ← (do return (← IO.getTID).toNat)
      let accLoop ← Runtime.Conn.acceptedLoopId? c
      obs.atomically do modify (fun o => { o with
        bodyBodies := o.bodyBodies + 1
        bodyTid := tid
        acceptedLoop := accLoop })
      if probeSetDelivery then
        let rejected ← try
            Runtime.Conn.setDelivery c
              (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
              (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
            pure false
          catch err => do
            let txt := errorText err
            pure (errorKind err == "userError" &&
              containsSub txt "direct single-owner view" &&
              containsSub txt "no installable delivery route")
        obs.atomically do modify (fun o => { o with setDeliveryRejected := rejected })
      recvLine c ByteArray.empty
        (fun req => do
          let rtid ← (do return (← IO.getTID).toNat)
          let reply := req ++ suffix.toUTF8
          obs.atomically do modify (fun o => { o with
            readTid := rtid
            requestHex := hexBytes req
            responseHex := hexBytes reply })
          Runtime.Io.sendAllRaw c #[reply] (fun w => do
            let wtid ← (do return (← IO.getTID).toNat)
            match w with
            | .error err =>
                obs.atomically do modify (fun o => { o with
                  writeTid := wtid
                  failCount := o.failCount + 1
                  failText := errorText err })
                completion.fail err
            | .ok () =>
                obs.atomically do modify (fun o => { o with
                  writeTid := wtid
                  doneCount := o.doneCount + 1 })
                completion.done ()))
        (fun err => do
          obs.atomically do modify (fun o => { o with
            failCount := o.failCount + 1
            failText := errorText err })
          completion.fail err)
    catch err => do
      obs.atomically do modify (fun o => { o with
        failCount := o.failCount + 1
        failText := errorText err })
      completion.fail err

private def tidNow : IO Nat := do return (← IO.getTID).toNat

-- RR1 -------------------------------------------------------------------------------------------------------

private def runRR1 (announce1 announce2 : String) : IO UInt32 := do
  let suffix := "rr1-reply\n"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 2
  let c ← Runtime.startCarriersFrom e 1 1
  let targetTid ← waitOwnerTid c 1
  let target ← loopOf c 1
  let obs1 ← Std.Mutex.new ({} : EchoObs)
  let obs2 ← Std.Mutex.new ({} : EchoObs)
  let announce1Count ← Std.Mutex.new (0 : Nat)
  let acceptorTid ← tidNow
  let rec1 ← Rec.new [("phase", "rehomed"), ("serve", "none"), ("announceCount", "0"),
    ("bodyBodies", "0"), ("doneCount", "0"), ("failCount", "0"), ("bodyTid", "none"),
    ("acceptedLoop", "none"), ("targetOwnerTid", "none"), ("acceptorOwnerTid", "none"),
    ("postServeTid", "none"), ("requestHex", "none"), ("responseHex", "none"), ("rebind", "none")]
  let rec2 ← Rec.new [("phase", "control"), ("serve", "none"), ("bodyBodies", "0"),
    ("bodyTid", "none"), ("acceptorOwnerTid", "none"), ("requestHex", "none"), ("responseHex", "none")]
  Runtime.withCarrierLoop fun acceptor => do
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce1Cb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let _ ← bumpIO announce1Count
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announce1⟩ (addrText addr ++ "\n")
    let r1 ← Runtime.serveRehomed e acceptor [(1, target)] hooks (Runtime.loopback 0) (some 1)
      announce1Cb (mkEchoBody obs1 suffix false)
    let postTid ← tidNow
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← rebindAfter acceptor e addr?
    let o ← obs1.atomically do pure (← get)
    rec1.put "serve" (serveOkText r1)
    rec1.put "announceCount" (toString (← getMutex announce1Count))
    rec1.put "bodyBodies" (toString o.bodyBodies)
    rec1.put "doneCount" (toString o.doneCount)
    rec1.put "failCount" (toString o.failCount)
    rec1.put "bodyTid" (tidText o.bodyTid)
    rec1.put "acceptedLoop" (optNat o.acceptedLoop)
    rec1.put "targetOwnerTid" (toString targetTid)
    rec1.put "acceptorOwnerTid" (toString acceptorTid)
    rec1.put "postServeTid" (toString postTid)
    rec1.put "requestHex" (hexOr o.requestHex)
    rec1.put "responseHex" (hexOr o.responseHex)
    rec1.put "rebind" rebind
    emitRecord "rr1" rec1 ["phase", "serve", "announceCount", "bodyBodies", "doneCount",
      "failCount", "bodyTid", "acceptedLoop", "targetOwnerTid", "acceptorOwnerTid",
      "postServeTid", "requestHex", "responseHex", "rebind"]
  Runtime.withCarrierLoop fun controlAcceptor => do
    let announce2Cb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announce2⟩ (addrText addr ++ "\n")
    let r2 ← Runtime.serveSingleOwner controlAcceptor e hooks (Runtime.loopback 0) (some 1)
      announce2Cb (mkEchoBody obs2 suffix false)
    let serve2 := match r2 with
      | .ok () => "ok"
      | .error err => "failed:" ++ errorText err
    let o2 ← obs2.atomically do pure (← get)
    rec2.put "serve" serve2
    rec2.put "bodyBodies" (toString o2.bodyBodies)
    rec2.put "bodyTid" (tidText o2.bodyTid)
    rec2.put "acceptorOwnerTid" (toString acceptorTid)
    rec2.put "requestHex" (hexOr o2.requestHex)
    rec2.put "responseHex" (hexOr o2.responseHex)
    emitRecord "rr1" rec2 ["phase", "serve", "bodyBodies", "bodyTid", "acceptorOwnerTid",
      "requestHex", "responseHex"]
  Runtime.Carriers.stop c
  Runtime.Carriers.join c
  return 0

-- RR2 -------------------------------------------------------------------------------------------------------

private def runRR2 (announce1 announce2 : String) : IO UInt32 := do
  let suffix := "rr2-reply\n"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 2
  let c ← Runtime.startCarriersFrom e 1 1
  let targetTid ← waitOwnerTid c 1
  let target ← loopOf c 1
  let obs1 ← Std.Mutex.new ({} : EchoObs)
  let obs2 ← Std.Mutex.new ({} : EchoObs)
  let announce1Count ← Std.Mutex.new (0 : Nat)
  let acceptorTid ← tidNow
  let (bh0, bf0) ← Runtime.Io.CarrierLoop.directOpCounts target
  let rec1 ← Rec.new [("phase", "rehomed"), ("serve", "none"), ("announceCount", "0"),
    ("bodyBodies", "0"), ("bodyTid", "none"), ("readTid", "none"), ("writeTid", "none"),
    ("acceptedLoop", "none"), ("targetOwnerTid", "none"), ("acceptorOwnerTid", "none"),
    ("requestHex", "none"), ("responseHex", "none"), ("directSetDeliveryRejected", "0"),
    ("beforeHits", "0"), ("beforeFallbacks", "0"), ("afterHits", "0"), ("afterFallbacks", "0"),
    ("rebind", "none")]
  let rec2 ← Rec.new [("phase", "control"), ("serve", "none"), ("bodyTid", "none"),
    ("readTid", "none"), ("writeTid", "none"), ("acceptorOwnerTid", "none"), ("requestHex", "none"),
    ("responseHex", "none"), ("beforeHits", "0"), ("beforeFallbacks", "0"), ("afterHits", "0"),
    ("afterFallbacks", "0")]
  Runtime.withCarrierLoop fun acceptor => do
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce1Cb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let _ ← bumpIO announce1Count
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announce1⟩ (addrText addr ++ "\n")
    let r1 ← Runtime.serveRehomed e acceptor [(1, target)] hooks (Runtime.loopback 0) (some 1)
      announce1Cb (mkEchoBody obs1 suffix true)
    let (ah1, af1) ← Runtime.Io.CarrierLoop.directOpCounts target
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← rebindAfter acceptor e addr?
    let o ← obs1.atomically do pure (← get)
    rec1.put "serve" (serveOkText r1)
    rec1.put "announceCount" (toString (← getMutex announce1Count))
    rec1.put "bodyBodies" (toString o.bodyBodies)
    rec1.put "bodyTid" (tidText o.bodyTid)
    rec1.put "readTid" (tidText o.readTid)
    rec1.put "writeTid" (tidText o.writeTid)
    rec1.put "acceptedLoop" (optNat o.acceptedLoop)
    rec1.put "targetOwnerTid" (toString targetTid)
    rec1.put "acceptorOwnerTid" (toString acceptorTid)
    rec1.put "requestHex" (hexOr o.requestHex)
    rec1.put "responseHex" (hexOr o.responseHex)
    rec1.put "directSetDeliveryRejected" (boolText o.setDeliveryRejected)
    rec1.put "beforeHits" (toString bh0)
    rec1.put "beforeFallbacks" (toString bf0)
    rec1.put "afterHits" (toString ah1)
    rec1.put "afterFallbacks" (toString af1)
    rec1.put "rebind" rebind
    emitRecord "rr2" rec1 ["phase", "serve", "announceCount", "bodyBodies", "bodyTid",
      "readTid", "writeTid", "acceptedLoop", "targetOwnerTid", "acceptorOwnerTid", "requestHex",
      "responseHex", "directSetDeliveryRejected", "beforeHits", "beforeFallbacks", "afterHits",
      "afterFallbacks", "rebind"]
  Runtime.withCarrierLoop fun controlAcceptor => do
    let (bh2, bf2) ← Runtime.Io.CarrierLoop.directOpCounts controlAcceptor
    let announce2Cb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announce2⟩ (addrText addr ++ "\n")
    let r2 ← Runtime.serveSingleOwner controlAcceptor e hooks (Runtime.loopback 0) (some 1)
      announce2Cb (mkEchoBody obs2 suffix true)
    let (ah2, af2) ← Runtime.Io.CarrierLoop.directOpCounts controlAcceptor
    let serve2 := match r2 with
      | .ok () => "ok"
      | .error err => "failed:" ++ errorText err
    let o2 ← obs2.atomically do pure (← get)
    rec2.put "serve" serve2
    rec2.put "bodyTid" (tidText o2.bodyTid)
    rec2.put "readTid" (tidText o2.readTid)
    rec2.put "writeTid" (tidText o2.writeTid)
    rec2.put "acceptorOwnerTid" (toString acceptorTid)
    rec2.put "requestHex" (hexOr o2.requestHex)
    rec2.put "responseHex" (hexOr o2.responseHex)
    rec2.put "beforeHits" (toString bh2)
    rec2.put "beforeFallbacks" (toString bf2)
    rec2.put "afterHits" (toString ah2)
    rec2.put "afterFallbacks" (toString af2)
    emitRecord "rr2" rec2 ["phase", "serve", "bodyTid", "readTid", "writeTid",
      "acceptorOwnerTid", "requestHex", "responseHex", "beforeHits", "beforeFallbacks", "afterHits",
      "afterFallbacks"]
  Runtime.Carriers.stop c
  Runtime.Carriers.join c
  return 0

-- RR3 -------------------------------------------------------------------------------------------------------

private structure OccObs where
  bodyTid : Nat := 0
  cb1Tid : Nat := 0
  cb2Tid : Nat := 0
  okCount : Nat := 0
  failText : String := "none"
deriving Inhabited

private structure XObs where
  bodyTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  foreignCallerTid : Nat := 0
  readHex : String := ""
  readOk : Bool := false
  writeOk : Bool := false
  completed : Bool := false
  failText : String := "none"
deriving Inhabited

private structure CtrlObs where
  bodyTid : Nat := 0
  cbTid : Nat := 0
  requestHex : String := ""
  responseHex : String := ""
  failText : String := "none"
deriving Inhabited

private def runRR3Occupied (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 2
  let c ← Runtime.startCarriersFrom e 1 1
  let targetTid ← waitOwnerTid c 1
  let target ← loopOf c 1
  let obs ← Std.Mutex.new ({} : OccObs)
  let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
  let (bh, bf) ← Runtime.Io.CarrierLoop.directOpCounts target
  let rec ← Rec.new [("arm", "occupied"), ("serve", "none"), ("bodyTid", "none"),
    ("cb1Tid", "none"), ("cb2Tid", "none"), ("targetOwnerTid", "none"), ("okCount", "0"),
    ("failText", "none"), ("beforeHits", "0"), ("beforeFallbacks", "0"), ("afterHits", "0"),
    ("afterFallbacks", "0")]
  Runtime.withCarrierLoop fun acceptor => do
    let announceCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun conn completion => do
      try
        let tid ← tidNow
        obs.atomically do modify (fun o => { o with bodyTid := tid })
        let finish (idx : Nat) (r : Except IO.Error Unit) : IO Unit := do
          let ctid ← tidNow
          match r with
          | .error err =>
              obs.atomically do modify (fun o => { o with failText := errorText err })
              completion.fail err
          | .ok () =>
              let n ← obs.atomically do
                let o ← get
                if idx == 1 then
                  set { o with cb1Tid := ctid, okCount := o.okCount + 1 }
                else
                  set { o with cb2Tid := ctid, okCount := o.okCount + 1 }
                let o2 ← get
                pure o2.okCount
              if n == 2 then completion.done ()
        Runtime.Io.sendRaw conn "A".toUTF8 (finish 1)
        Runtime.Io.sendRaw conn "B".toUTF8 (finish 2)
        pure ()
      catch err =>
        obs.atomically do modify (fun o => { o with failText := errorText err })
        completion.fail err
    let r ← Runtime.serveRehomed e acceptor [(1, target)] hooks (Runtime.loopback 0) (some 1)
      announceCb body
    let (ah, af) ← Runtime.Io.CarrierLoop.directOpCounts target
    let o ← obs.atomically do pure (← get)
    rec.put "serve" (serveOkText r)
    rec.put "bodyTid" (tidText o.bodyTid)
    rec.put "cb1Tid" (tidText o.cb1Tid)
    rec.put "cb2Tid" (tidText o.cb2Tid)
    rec.put "targetOwnerTid" (toString targetTid)
    rec.put "okCount" (toString o.okCount)
    rec.put "failText" (textOr o.failText)
    rec.put "beforeHits" (toString bh)
    rec.put "beforeFallbacks" (toString bf)
    rec.put "afterHits" (toString ah)
    rec.put "afterFallbacks" (toString af)
  Runtime.Carriers.stop c
  Runtime.Carriers.join c
  emitRecord "rr3" rec ["arm", "serve", "bodyTid", "cb1Tid", "cb2Tid", "targetOwnerTid",
    "okCount", "failText", "beforeHits", "beforeFallbacks", "afterHits", "afterFallbacks"]
  return 0

private def runRR3CrossThread (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 2
  let c ← Runtime.startCarriersFrom e 1 1
  let targetTid ← waitOwnerTid c 1
  let target ← loopOf c 1
  let obs ← Std.Mutex.new ({} : XObs)
  let (bh, bf) ← Runtime.Io.CarrierLoop.directOpCounts target
  let rec ← Rec.new [("arm", "cross-thread"), ("serve", "none"), ("bodyTid", "none"),
    ("readTid", "none"), ("writeTid", "none"), ("foreignCallerTid", "none"),
    ("targetOwnerTid", "none"), ("readHex", "none"), ("readOk", "0"), ("writeOk", "0"),
    ("failText", "none"), ("beforeHits", "0"), ("beforeFallbacks", "0"), ("afterHits", "0"),
    ("afterFallbacks", "0")]
  Runtime.withCarrierLoop fun acceptor => do
    let announceCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun conn completion => do
      try
        let btid ← tidNow
        obs.atomically do modify (fun o => { o with bodyTid := btid })
        let checkFinish : IO Unit := do
          let ready ← obs.atomically do
            let o ← get
            if o.readOk && o.writeOk && !o.completed then
              set { o with completed := true }
              pure true
            else
              pure false
          if ready then completion.done ()
        Runtime.Io.recvRaw conn 1 (fun r => do
          let rtid ← tidNow
          match r with
          | .error err =>
              obs.atomically do modify (fun o => { o with failText := errorText err })
              completion.fail err
          | .ok none =>
              obs.atomically do modify (fun o => { o with failText := "eof" })
              completion.fail (IO.userError "rr3: eof before client byte")
          | .ok (some bytes) =>
              obs.atomically do modify (fun o => { o with
                readTid := rtid
                readHex := hexBytes bytes
                readOk := true })
              checkFinish)
        writeMarker markerDir "rr3-read-armed"
        let gate ← IO.Promise.new (α := Unit)
        let _ ← IO.asTask (do
            let _ ← IO.wait (IO.Promise.result? gate)
            let ftid ← tidNow
            obs.atomically do modify (fun o => { o with foreignCallerTid := ftid })
            Runtime.Io.sendRaw conn "rr3-foreign\n".toUTF8 (fun w => do
              let wtid ← tidNow
              match w with
              | .error err =>
                  obs.atomically do modify (fun o => { o with failText := errorText err })
                  completion.fail err
              | .ok () =>
                  obs.atomically do modify (fun o => { o with
                    writeTid := wtid
                    writeOk := true })
                  checkFinish)) _root_.Task.Priority.dedicated
        IO.Promise.resolve () gate
        pure ()
      catch err =>
        obs.atomically do modify (fun o => { o with failText := errorText err })
        completion.fail err
    let r ← Runtime.serveRehomed e acceptor [(1, target)] hooks (Runtime.loopback 0) (some 1)
      announceCb body
    let (ah, af) ← Runtime.Io.CarrierLoop.directOpCounts target
    let o ← obs.atomically do pure (← get)
    rec.put "serve" (serveOkText r)
    rec.put "bodyTid" (tidText o.bodyTid)
    rec.put "readTid" (tidText o.readTid)
    rec.put "writeTid" (tidText o.writeTid)
    rec.put "foreignCallerTid" (tidText o.foreignCallerTid)
    rec.put "targetOwnerTid" (toString targetTid)
    rec.put "readHex" (hexOr o.readHex)
    rec.put "readOk" (boolText o.readOk)
    rec.put "writeOk" (boolText o.writeOk)
    rec.put "failText" (textOr o.failText)
    rec.put "beforeHits" (toString bh)
    rec.put "beforeFallbacks" (toString bf)
    rec.put "afterHits" (toString ah)
    rec.put "afterFallbacks" (toString af)
  Runtime.Carriers.stop c
  Runtime.Carriers.join c
  emitRecord "rr3" rec ["arm", "serve", "bodyTid", "readTid", "writeTid", "foreignCallerTid",
    "targetOwnerTid", "readHex", "readOk", "writeOk", "failText", "beforeHits", "beforeFallbacks",
    "afterHits", "afterFallbacks"]
  return 0

private def runRR3DirectControl (announcePath : String) : IO UInt32 := do
  let suffix := "rr3-reply\n"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 2
  let c ← Runtime.startCarriersFrom e 1 1
  let targetTid ← waitOwnerTid c 1
  let target ← loopOf c 1
  let obs ← Std.Mutex.new ({} : CtrlObs)
  let (bh, bf) ← Runtime.Io.CarrierLoop.directOpCounts target
  let rec ← Rec.new [("arm", "direct-control"), ("serve", "none"), ("bodyTid", "none"),
    ("cbTid", "none"), ("targetOwnerTid", "none"), ("requestHex", "none"), ("responseHex", "none"),
    ("beforeHits", "0"), ("beforeFallbacks", "0"), ("afterHits", "0"), ("afterFallbacks", "0")]
  Runtime.withCarrierLoop fun acceptor => do
    let announceCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun conn completion => do
      try
        let btid ← tidNow
        obs.atomically do modify (fun o => { o with bodyTid := btid })
        recvLine conn ByteArray.empty
          (fun req => do
            let reply := req ++ suffix.toUTF8
            obs.atomically do modify (fun o => { o with
              requestHex := hexBytes req
              responseHex := hexBytes reply })
            Runtime.Io.sendAllRaw conn #[reply] (fun w => do
              let ctid ← tidNow
              match w with
              | .error err =>
                  obs.atomically do modify (fun o => { o with failText := errorText err })
                  completion.fail err
              | .ok () =>
                  obs.atomically do modify (fun o => { o with cbTid := ctid })
                  completion.done ()))
          (fun err => do
            obs.atomically do modify (fun o => { o with failText := errorText err })
            completion.fail err)
        pure ()
      catch err =>
        obs.atomically do modify (fun o => { o with failText := errorText err })
        completion.fail err
    let r ← Runtime.serveRehomed e acceptor [(1, target)] hooks (Runtime.loopback 0) (some 1)
      announceCb body
    let (ah, af) ← Runtime.Io.CarrierLoop.directOpCounts target
    let o ← obs.atomically do pure (← get)
    rec.put "serve" (serveOkText r)
    rec.put "bodyTid" (tidText o.bodyTid)
    rec.put "cbTid" (tidText o.cbTid)
    rec.put "targetOwnerTid" (toString targetTid)
    rec.put "requestHex" (hexOr o.requestHex)
    rec.put "responseHex" (hexOr o.responseHex)
    rec.put "beforeHits" (toString bh)
    rec.put "beforeFallbacks" (toString bf)
    rec.put "afterHits" (toString ah)
    rec.put "afterFallbacks" (toString af)
  Runtime.Carriers.stop c
  Runtime.Carriers.join c
  emitRecord "rr3" rec ["arm", "serve", "bodyTid", "cbTid", "targetOwnerTid", "requestHex",
    "responseHex", "beforeHits", "beforeFallbacks", "afterHits", "afterFallbacks"]
  return 0

-- RR4 -------------------------------------------------------------------------------------------------------

private def runRR4 (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let eA ← Sched.Executor.new Item 0 3
  let cA ← Runtime.startCarriersFrom eA 1 1
  let l1 ← do
    let _ ← waitOwnerTid cA 1
    loopOf cA 1
  let eB ← Sched.Executor.new Item 0 2
  let cB ← Runtime.startCarriersFrom eB 1 1
  let lB ← do
    let _ ← waitOwnerTid cB 1
    loopOf cB 1
  let eDup ← Sched.Executor.new Item 0 3
  let cDup ← Runtime.startCarriersFrom eDup 1 2
  let lD1 ← do
    let _ ← waitOwnerTid cDup 1
    let _ ← waitOwnerTid cDup 2
    loopOf cDup 1
  let unbound ← Runtime.Io.CarrierLoop.newUnbound
  let invalidAnnounce ← Std.Mutex.new (0 : Nat)
  let invalidBody ← Std.Mutex.new (0 : Nat)
  let controlAnnounce ← Std.Mutex.new (0 : Nat)
  let obs ← Std.Mutex.new ({} : EchoObs)
  let rec ← Rec.new [("empty", "none"), ("outOfRange", "none"), ("workerZero", "none"),
    ("dupPair", "none"), ("dupHandle", "none"), ("unbound", "none"), ("unstarted", "none"),
    ("announceCount", "0"), ("bodyBodies", "0"), ("controlServe", "none"),
    ("controlAnnounce", "0"), ("controlBodyBodies", "0"), ("controlRequestHex", "none"),
    ("controlResponseHex", "none"), ("controlRebind", "none")]
  try
    let announceInv : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ => do
      let _ ← bumpIO invalidAnnounce
      pure ()
    let bodyInv : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ _ => do
      let _ ← bumpIO invalidBody
      pure ()
    Runtime.withCarrierLoop fun acceptor => do
      let rEmpty ← Runtime.serveRehomed eA acceptor [] hooks (Runtime.loopback 0) (some 1)
        announceInv bodyInv
      rec.put "empty" (rr4Kind rEmpty)
      let rRange ← Runtime.serveRehomed eA acceptor [(99, l1)] hooks (Runtime.loopback 0) (some 1)
        announceInv bodyInv
      rec.put "outOfRange" (rr4Kind rRange)
      let rZero ← Runtime.serveRehomed eA acceptor [(0, l1)] hooks (Runtime.loopback 0) (some 1)
        announceInv bodyInv
      rec.put "workerZero" (rr4Kind rZero)
      let rPair ← Runtime.serveRehomed eA acceptor [(1, l1), (1, l1)] hooks (Runtime.loopback 0)
        (some 1) announceInv bodyInv
      rec.put "dupPair" (rr4Kind rPair)
      let rDup ← Runtime.serveRehomed eDup acceptor [(1, lD1), (2, lD1)] hooks (Runtime.loopback 0)
        (some 1) announceInv bodyInv
      rec.put "dupHandle" (rr4Kind rDup)
      let rUnbound ← Runtime.serveRehomed eA acceptor [(1, unbound)] hooks (Runtime.loopback 0)
        (some 1) announceInv bodyInv
      rec.put "unbound" (rr4Kind rUnbound)
      let rUnstarted ← Runtime.serveRehomed eA acceptor [(2, lB)] hooks (Runtime.loopback 0)
        (some 1) announceInv bodyInv
      rec.put "unstarted" (rr4Kind rUnstarted)
      rec.put "announceCount" (toString (← getMutex invalidAnnounce))
      rec.put "bodyBodies" (toString (← getMutex invalidBody))
      let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
      let announceCtl : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
        let _ ← bumpIO controlAnnounce
        addrRef.atomically do set (some addr)
        IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
      let rCtl ← Runtime.serveRehomed eA acceptor [(1, l1)] hooks (Runtime.loopback 0) (some 1)
        announceCtl (mkEchoBody obs "rr4-reply\n" false)
      let addr? ← addrRef.atomically do pure (← get)
      let rebind ← rebindAfter acceptor eA addr?
      let o ← obs.atomically do pure (← get)
      rec.put "controlServe" (serveExpectOk rCtl)
      rec.put "controlAnnounce" (toString (← getMutex controlAnnounce))
      rec.put "controlBodyBodies" (toString o.bodyBodies)
      rec.put "controlRequestHex" (hexOr o.requestHex)
      rec.put "controlResponseHex" (hexOr o.responseHex)
      rec.put "controlRebind" rebind
    Runtime.Carriers.stop cA
    Runtime.Carriers.join cA
    Runtime.Carriers.stop cB
    Runtime.Carriers.join cB
    Runtime.Carriers.stop cDup
    Runtime.Carriers.join cDup
    emitRecord "rr4" rec ["empty", "outOfRange", "workerZero", "dupPair", "dupHandle",
      "unbound", "unstarted", "announceCount", "bodyBodies", "controlServe", "controlAnnounce",
      "controlBodyBodies", "controlRequestHex", "controlResponseHex", "controlRebind"]
    return 0
  finally
    try Runtime.Io.CarrierLoop.shutdownAndFree unbound catch _ => pure ()

-- RR5 -------------------------------------------------------------------------------------------------------

private def runRR5 (launchAnnouncePath launchResultPath controlAnnouncePath : String) : IO UInt32 := do
  let eA ← Sched.Executor.new Item 0 3
  let cA ← Runtime.startCarriersFrom eA 1 2
  let _ ← waitOwnerTid cA 1
  let _ ← waitOwnerTid cA 2
  let lA ← loopOf cA 1
  let lA2 ← loopOf cA 2
  let eB ← Sched.Executor.new Item 0 2
  let cB ← Runtime.startCarriersFrom eB 1 1
  let _ ← waitOwnerTid cB 1
  let lB ← loopOf cB 1
  let eL ← Sched.Executor.new Item 0 2
  let cL ← Runtime.startCarriersFrom eL 1 1
  let _ ← waitOwnerTid cL 1
  let lL ← loopOf cL 1
  let eC ← Sched.Executor.new Item 0 2
  let cC ← Runtime.startCarriersFrom eC 1 1
  let _ ← waitOwnerTid cC 1
  let lC ← loopOf cC 1
  let hooksPF ← Runtime.Hooks.new
  let pfAnnounce ← Std.Mutex.new (0 : Nat)
  let pfBody ← Std.Mutex.new (0 : Nat)
  let announcePF : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ => do
    let _ ← bumpIO pfAnnounce
    pure ()
  let bodyPF : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ _ => do
    let _ ← bumpIO pfBody
    pure ()
  let rec ← Rec.new [("noLoop", "none"), ("foreignAcceptor", "none"), ("otherExecutor", "none"),
    ("otherWorker", "none"), ("equalAcceptor", "none"), ("preflightAnnounceCount", "0"),
    ("preflightBodyBodies", "0"), ("launchServe", "none"), ("launchAnnounceCount", "0"),
    ("launchBodyBodies", "0"), ("launchPeer", "none"), ("launchRebind", "none"),
    ("controlServe", "none"), ("controlAnnounceCount", "0"), ("controlBodyBodies", "0"),
    ("controlRequestHex", "none"), ("controlResponseHex", "none"), ("controlRebind", "none")]
  let unboundAcceptor ← Runtime.Io.CarrierLoop.newUnbound
  let noLoopRes ← Runtime.serveRehomed eA unboundAcceptor [(1, lA)] hooksPF (Runtime.loopback 0)
    (some 1) announcePF bodyPF
  Runtime.Io.CarrierLoop.shutdownAndFree unboundAcceptor
  rec.put "noLoop" (rr5PreflightKind noLoopRes)
  let helperLoopCell ← IO.Promise.new (α := Option Runtime.Io.CarrierLoop)
  let releaseHelper ← Event.new
  let helperErr ← Std.Mutex.new (none : Option String)
  let helper ← IO.asTask (do
      try
        Runtime.withCarrierLoop fun hLoop => do
          IO.Promise.resolve (some hLoop) helperLoopCell
          Event.wait releaseHelper
      catch err =>
        helperErr.atomically do set (some (errorText err))
        IO.Promise.resolve (none : Option Runtime.Io.CarrierLoop) helperLoopCell)
    _root_.Task.Priority.dedicated
  let helperLoop? ← IO.wait (IO.Promise.result? helperLoopCell)
  let helperLoop ← match helperLoop? with
    | some (some l) => pure l
    | _ => throw (IO.userError "setup: helper acceptor loop was not created")
  Runtime.withCarrierLoop fun mainLoop => do
    let rForeign ← Runtime.serveRehomed eA helperLoop [(1, lA)] hooksPF (Runtime.loopback 0)
      (some 1) announcePF bodyPF
    rec.put "foreignAcceptor" (rr5PreflightKind rForeign)
    Event.signal releaseHelper
    let _ ← IO.wait helper
    let herr? ← helperErr.atomically do pure (← get)
    match herr? with
    | some msg => throw (IO.userError ("setup: helper acceptor thread failed: " ++ msg))
    | none => pure ()
    let rOtherExec ← Runtime.serveRehomed eA mainLoop [(1, lB)] hooksPF (Runtime.loopback 0)
      (some 1) announcePF bodyPF
    rec.put "otherExecutor" (rr5PreflightKind rOtherExec)
    let rOtherWorker ← Runtime.serveRehomed eA mainLoop [(1, lA2)] hooksPF (Runtime.loopback 0)
      (some 1) announcePF bodyPF
    rec.put "otherWorker" (rr5PreflightKind rOtherWorker)
    let rEqual ← Runtime.serveRehomed eA mainLoop [(1, mainLoop)] hooksPF (Runtime.loopback 0)
      (some 1) announcePF bodyPF
    rec.put "equalAcceptor" (rr5PreflightKind rEqual)
    rec.put "preflightAnnounceCount" (toString (← getMutex pfAnnounce))
    rec.put "preflightBodyBodies" (toString (← getMutex pfBody))

    let hooksLaunch ← Runtime.Hooks.new
    let launchAnnounceCount ← Std.Mutex.new (0 : Nat)
    let launchBodyBodies ← Std.Mutex.new (0 : Nat)
    let launchAddrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announceLaunch : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      Sched.Executor.clearHomeWake eL 1 lL.nativeHandle
      let _ ← bumpIO launchAnnounceCount
      launchAddrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨launchAnnouncePath⟩ (addrText addr ++ "\n")
    let bodyLaunch : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ _ => do
      let _ ← bumpIO launchBodyBodies
      pure ()
    let rLaunch ← Runtime.serveRehomed eL mainLoop [(1, lL)] hooksLaunch (Runtime.loopback 0)
      (some 1) announceLaunch bodyLaunch
    rec.put "launchServe" (rr5LaunchKind rLaunch)
    rec.put "launchAnnounceCount" (toString (← getMutex launchAnnounceCount))
    rec.put "launchBodyBodies" (toString (← getMutex launchBodyBodies))
    let launchPeer ← resultOfFile launchResultPath
    rec.put "launchPeer" launchPeer
    let launchAddr? ← launchAddrRef.atomically do pure (← get)
    let launchRebind ← rebindAfter mainLoop eL launchAddr?
    rec.put "launchRebind" launchRebind

  Runtime.withCarrierLoop fun ctrlLoop => do
    let hooksCtrl ← Runtime.Hooks.new
    let controlAnnounceCount ← Std.Mutex.new (0 : Nat)
    let controlAddrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let obsCtrl ← Std.Mutex.new ({} : EchoObs)
    let announceCtrl : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let _ ← bumpIO controlAnnounceCount
      controlAddrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨controlAnnouncePath⟩ (addrText addr ++ "\n")
    let rCtrl ← Runtime.serveRehomed eC ctrlLoop [(1, lC)] hooksCtrl (Runtime.loopback 0)
      (some 1) announceCtrl (mkEchoBody obsCtrl "rr5-reply\n" false)
    let ctrlAddr? ← controlAddrRef.atomically do pure (← get)
    let controlRebind ← rebindAfter ctrlLoop eC ctrlAddr?
    let oCtrl ← obsCtrl.atomically do pure (← get)
    rec.put "controlServe" (serveExpectOk rCtrl)
    rec.put "controlAnnounceCount" (toString (← getMutex controlAnnounceCount))
    rec.put "controlBodyBodies" (toString oCtrl.bodyBodies)
    rec.put "controlRequestHex" (hexOr oCtrl.requestHex)
    rec.put "controlResponseHex" (hexOr oCtrl.responseHex)
    rec.put "controlRebind" controlRebind
  Runtime.Carriers.stop cA
  Runtime.Carriers.join cA
  Runtime.Carriers.stop cB
  Runtime.Carriers.join cB
  Runtime.Carriers.stop cL
  Runtime.Carriers.join cL
  Runtime.Carriers.stop cC
  Runtime.Carriers.join cC
  emitRecord "rr5" rec ["noLoop", "foreignAcceptor", "otherExecutor", "otherWorker",
    "equalAcceptor", "preflightAnnounceCount", "preflightBodyBodies", "launchServe",
    "launchAnnounceCount", "launchBodyBodies", "launchPeer", "launchRebind", "controlServe",
    "controlAnnounceCount", "controlBodyBodies", "controlRequestHex", "controlResponseHex",
    "controlRebind"]
  return 0

-- RR6 -------------------------------------------------------------------------------------------------------

private def runRR6 (stopIssuedMarker announceBPath resultAPath resultBPath connectedBPath : String) :
    IO UInt32 := do
  let hooksA ← Runtime.Hooks.new
  let eA ← Sched.Executor.new Item 0 2
  let cA ← Runtime.startCarriersFrom eA 1 1
  let _ ← waitOwnerTid cA 1
  let lA ← loopOf cA 1
  let startedA ← Event.new
  let releaseA ← Event.new
  let blocker : LeanIn.Task.Async Unit := do
    LeanIn.Task.Async.ofIO (Event.signal startedA)
    LeanIn.Task.Async.ofIO (Event.wait releaseA)
    pure ()
  match ← Runtime.Spawn.spawnOn eA 1 blocker with
  | .ok _ => pure ()
  | .error _ => throw (IO.userError "setup: preflight blocker spawn was refused")
  Event.wait startedA
  Sched.Executor.stop eA
  let pfAnnounce ← Std.Mutex.new (0 : Nat)
  let pfBody ← Std.Mutex.new (0 : Nat)
  let preflightServe ← Runtime.withCarrierLoop fun lp => do
    let probe ← Runtime.Listener.bind (Runtime.loopback 0)
    let addr ← Runtime.Listener.sockName probe
    let announcePF : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ => do
      let _ ← bumpIO pfAnnounce
      pure ()
    let bodyPF : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ _ => do
      let _ ← bumpIO pfBody
      pure ()
    let r ← Runtime.serveRehomed eA lp [(1, lA)] hooksA addr (some 1) announcePF bodyPF
    Runtime.Listener.close probe
    pure (rr6Kind r)
  Event.signal releaseA
  Runtime.Carriers.join cA
  let pfA ← getMutex pfAnnounce
  let pfB ← getMutex pfBody
  let rec1 ← Rec.new [("phase", "preflight-stopped"), ("serve", preflightServe),
    ("announceCount", toString pfA), ("bodyBodies", toString pfB)]
  emitRecord "rr6" rec1 ["phase", "serve", "announceCount", "bodyBodies"]

  let hooksB ← Runtime.Hooks.new
  let eB ← Sched.Executor.new Item 0 2
  let cB ← Runtime.startCarriersFrom eB 1 1
  let targetTidB ← waitOwnerTid cB 1
  let lB ← loopOf cB 1
  let bodyCount ← Std.Mutex.new (0 : Nat)
  let bodyDoneCount ← Std.Mutex.new (0 : Nat)
  let bodyTidM ← Std.Mutex.new (0 : Nat)
  let enteredB ← Event.new
  let releaseB ← Event.new
  let stopBeforeRelease ← Std.Mutex.new (0 : Nat)
  let helperErr ← Std.Mutex.new (none : Option String)
  let helperB ← IO.asTask (do
      try
        Event.wait enteredB
        Sched.Executor.stop eB
        IO.FS.writeFile ⟨stopIssuedMarker⟩ "stop-issued\n"
        setMutex stopBeforeRelease 1
        Event.signal releaseB
      catch err =>
        helperErr.atomically do set (some (errorText err))
        Event.signal releaseB) _root_.Task.Priority.dedicated
  let bodyA : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ completion => do
    try
      let tid ← tidNow
      let _ ← bumpIO bodyCount
      bodyTidM.atomically do set tid
      Event.signal enteredB
      Event.wait releaseB
      let _ ← bumpIO bodyDoneCount
      completion.done ()
    catch err => completion.fail err
  let announceCountB ← Std.Mutex.new (0 : Nat)
  let addrRefB ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
  let acceptorTidB ← tidNow
  let (serveB, rebindB) ← Runtime.withCarrierLoop fun lp => do
    let announceB : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let _ ← bumpIO announceCountB
      addrRefB.atomically do set (some addr)
      IO.FS.writeFile ⟨announceBPath⟩ (addrText addr ++ "\n")
    let r ← Runtime.serveRehomed eB lp [(1, lB)] hooksB (Runtime.loopback 0) none announceB bodyA
    let addr? ← addrRefB.atomically do pure (← get)
    let eRebind ← Sched.Executor.new Item 0 1
    let rebind ← rebindAfter lp eRebind addr?
    pure (rr6Kind r, rebind)
  let peerA ← resultOfFile resultAPath
  let peerB ← resultOfFile resultBPath
  let connectedB ← connectedMarker connectedBPath
  let stopBefore ← getMutex stopBeforeRelease
  let postStop := if connectedB && stopBefore == 1 then "1" else "0"
  let herr? ← helperErr.atomically do pure (← get)
  match herr? with
  | some msg => throw (IO.userError ("setup: stop helper failed: " ++ msg))
  | none => pure ()
  let _ ← IO.wait helperB
  Runtime.Carriers.join cB
  let annB ← getMutex announceCountB
  let bodB ← getMutex bodyCount
  let doneB ← getMutex bodyDoneCount
  let tidB ← getMutex bodyTidM
  let rec2 ← Rec.new [("phase", "stop-during-accept"), ("serve", serveB),
    ("announceCount", toString annB), ("bodyBodies", toString bodB), ("bodyDone", toString doneB),
    ("bodyTid", tidText tidB), ("targetOwnerTid", toString targetTidB),
    ("acceptorOwnerTid", toString acceptorTidB), ("stopBeforeRelease", toString stopBefore),
    ("postStopAccepted", postStop), ("peerA", textOr peerA), ("peerB", textOr peerB),
    ("rebind", rebindB)]
  emitRecord "rr6" rec2 ["phase", "serve", "announceCount", "bodyBodies", "bodyDone", "bodyTid",
    "targetOwnerTid", "acceptorOwnerTid", "stopBeforeRelease", "postStopAccepted", "peerA", "peerB",
    "rebind"]
  return 0

-- RR7 -------------------------------------------------------------------------------------------------------

private structure PhaseObs where
  bodyBodies : Nat := 0
  doneCount : Nat := 0
  failCount : Nat := 0
deriving Inhabited

private def runRR7 (announceA announceB announceC announceFollow announceD : String)
    (resultA resultB resultC resultFollow resultD : String) : IO UInt32 := do
  -- Phase A: pre-terminal raw throw.
  let hooksA ← Runtime.Hooks.new
  let eA ← Sched.Executor.new Item 0 2
  let cA ← Runtime.startCarriersFrom eA 1 1
  let _ ← waitOwnerTid cA 1
  let lA ← loopOf cA 1
  let obsA ← Std.Mutex.new ({} : PhaseObs)
  let announceACb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announceA⟩ (addrText addr ++ "\n")
  let bodyA : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ _ => do
    obsA.atomically do modify (fun o => { o with bodyBodies := o.bodyBodies + 1 })
    throw (IO.userError "rr7-pre-terminal")
  let serveA ← Runtime.withCarrierLoop fun lp =>
    Runtime.serveRehomed eA lp [(1, lA)] hooksA (Runtime.loopback 0) (some 1) announceACb bodyA
  let peerA ← resultOfFile resultA
  let oA ← obsA.atomically do pure (← get)
  let recA ← Rec.new [("phase", "pre-terminal-throw"), ("serve", rr7ServeTag serveA),
    ("cause", rr7Cause serveA), ("bodyBodies", toString oA.bodyBodies),
    ("doneCount", toString oA.doneCount), ("failCount", toString oA.failCount),
    ("peer", textOr peerA)]
  emitRecord "rr7" recA ["phase", "serve", "cause", "bodyBodies", "doneCount", "failCount", "peer"]
  Runtime.Carriers.stop cA
  Runtime.Carriers.join cA

  -- Phase B: completion.fail.
  let hooksB ← Runtime.Hooks.new
  let eB ← Sched.Executor.new Item 0 2
  let cB ← Runtime.startCarriersFrom eB 1 1
  let _ ← waitOwnerTid cB 1
  let lB ← loopOf cB 1
  let obsB ← Std.Mutex.new ({} : PhaseObs)
  let announceBCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announceB⟩ (addrText addr ++ "\n")
  let bodyB : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ completion => do
    obsB.atomically do modify (fun o => { o with bodyBodies := o.bodyBodies + 1 })
    obsB.atomically do modify (fun o => { o with failCount := o.failCount + 1 })
    completion.fail (IO.userError "rr7-fail")
  let serveB ← Runtime.withCarrierLoop fun lp =>
    Runtime.serveRehomed eB lp [(1, lB)] hooksB (Runtime.loopback 0) (some 1) announceBCb bodyB
  let peerB ← resultOfFile resultB
  let oB ← obsB.atomically do pure (← get)
  let recB ← Rec.new [("phase", "completion-fail"), ("serve", rr7ServeTag serveB),
    ("cause", rr7Cause serveB), ("bodyBodies", toString oB.bodyBodies),
    ("doneCount", toString oB.doneCount), ("failCount", toString oB.failCount),
    ("peer", textOr peerB)]
  emitRecord "rr7" recB ["phase", "serve", "cause", "bodyBodies", "doneCount", "failCount", "peer"]
  Runtime.Carriers.stop cB
  Runtime.Carriers.join cB

  -- Phase C: completion.done then raw throw, then a clean follow-up on the same target carrier.
  let hooksC ← Runtime.Hooks.new
  let eC ← Sched.Executor.new Item 0 2
  let cC ← Runtime.startCarriersFrom eC 1 1
  let targetTidC ← waitOwnerTid cC 1
  let lC ← loopOf cC 1
  let obsC ← Std.Mutex.new ({} : PhaseObs)
  let obsF ← Std.Mutex.new ({} : EchoObs)
  let announceCCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announceC⟩ (addrText addr ++ "\n")
  let announceFollowCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announceFollow⟩ (addrText addr ++ "\n")
  let serveCRef ← Std.Mutex.new "none"
  let causeCRef ← Std.Mutex.new "none"
  let anyFinRef ← Std.Mutex.new (0 : Nat)
  let peerCRef ← Std.Mutex.new "none"
  let serveFRef ← Std.Mutex.new "none"
  let peerFRef ← Std.Mutex.new "none"
  let bodyC : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ completion => do
    obsC.atomically do modify (fun o => { o with
      bodyBodies := o.bodyBodies + 1
      doneCount := o.doneCount + 1 })
    completion.done ()
    throw (IO.userError "rr7-post-terminal")
  Runtime.withCarrierLoop fun lp => do
    let rC ← Runtime.serveRehomed eC lp [(1, lC)] hooksC (Runtime.loopback 0) (some 1)
      announceCCb bodyC
    serveCRef.atomically do set (rr7ServeTag rC)
    causeCRef.atomically do set (rr7Cause rC)
    let anyFin ← Runtime.Carriers.anyFinished cC
    anyFinRef.atomically do set (if anyFin then 1 else 0)
    let peerC ← resultOfFile resultC
    peerCRef.atomically do set (textOr peerC)
  Runtime.withCarrierLoop fun lp => do
    let rF ← Runtime.serveRehomed eC lp [(1, lC)] hooksC (Runtime.loopback 0) (some 1)
      announceFollowCb (mkEchoBody obsF "rr7-reply\n" false)
    serveFRef.atomically do set (serveOkText rF)
    let peerF ← resultOfFile resultFollow
    peerFRef.atomically do set (textOr peerF)
  let oC ← obsC.atomically do pure (← get)
  let serveC ← serveCRef.atomically do pure (← get)
  let causeC ← causeCRef.atomically do pure (← get)
  let anyFin ← anyFinRef.atomically do pure (← get)
  let peerC ← peerCRef.atomically do pure (← get)
  let recC ← Rec.new [("phase", "done-then-throw"), ("serve", serveC), ("cause", causeC),
    ("bodyBodies", toString oC.bodyBodies), ("doneCount", toString oC.doneCount),
    ("failCount", toString oC.failCount), ("peer", peerC), ("anyFinished", toString anyFin)]
  emitRecord "rr7" recC ["phase", "serve", "cause", "bodyBodies", "doneCount", "failCount",
    "peer", "anyFinished"]
  let oF ← obsF.atomically do pure (← get)
  let serveF ← serveFRef.atomically do pure (← get)
  let peerF ← peerFRef.atomically do pure (← get)
  let recF ← Rec.new [("phase", "followup-clean"), ("serve", serveF),
    ("bodyBodies", toString oF.bodyBodies), ("bodyTid", tidText oF.bodyTid),
    ("targetOwnerTid", toString targetTidC), ("requestHex", hexOr oF.requestHex),
    ("responseHex", hexOr oF.responseHex), ("peer", peerF)]
  emitRecord "rr7" recF ["phase", "serve", "bodyBodies", "bodyTid", "targetOwnerTid",
    "requestHex", "responseHex", "peer"]
  Runtime.Carriers.stop cC
  Runtime.Carriers.join cC

  -- Phase D: clean double completion and a fail after done (ignored).
  let hooksD ← Runtime.Hooks.new
  let eD ← Sched.Executor.new Item 0 2
  let cD ← Runtime.startCarriersFrom eD 1 1
  let _ ← waitOwnerTid cD 1
  let lD ← loopOf cD 1
  let obsD ← Std.Mutex.new ({} : PhaseObs)
  let announceDCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announceD⟩ (addrText addr ++ "\n")
  let bodyD : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun _ completion => do
    obsD.atomically do modify (fun o => { o with
      bodyBodies := o.bodyBodies + 1
      doneCount := o.doneCount + 1 })
    completion.done ()
    obsD.atomically do modify (fun o => { o with doneCount := o.doneCount + 1 })
    completion.done ()
    obsD.atomically do modify (fun o => { o with failCount := o.failCount + 1 })
    completion.fail (IO.userError "rr7-ignored")
  let serveD ← Runtime.withCarrierLoop fun lp =>
    Runtime.serveRehomed eD lp [(1, lD)] hooksD (Runtime.loopback 0) (some 1) announceDCb bodyD
  let peerD ← resultOfFile resultD
  let oD ← obsD.atomically do pure (← get)
  let recD ← Rec.new [("phase", "double-completion"), ("serve", serveOkText serveD),
    ("bodyBodies", toString oD.bodyBodies), ("doneCount", toString oD.doneCount),
    ("failCount", toString oD.failCount), ("peer", textOr peerD)]
  emitRecord "rr7" recD ["phase", "serve", "bodyBodies", "doneCount", "failCount", "peer"]
  Runtime.Carriers.stop cD
  Runtime.Carriers.join cD
  return 0

-- RR9 -------------------------------------------------------------------------------------------------------

private structure TagObs where
  tag : Nat
  tid : Nat
  accepted : Option Nat
  reqHex : String
  respHex : String
deriving Inhabited

private def tagOfBytes (req : ByteArray) : Nat :=
  let cs := (String.fromUTF8! req).toList
  match cs.drop 7 with
  | c :: _ =>
      let n := c.toNat
      if n >= 48 && n <= 57 then n - 48 else 99
  | [] => 99

private def mkTagBody (obs : Std.Mutex (List TagObs)) (bodyCount : Std.Mutex Nat)
    (suffix : String) :
    Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
  try
    let tid ← tidNow
    let accLoop ← Runtime.Conn.acceptedLoopId? c
    let _ ← bumpIO bodyCount
    recvLine c ByteArray.empty
      (fun req => do
        let tag := tagOfBytes req
        let reply := req ++ suffix.toUTF8
        let entry : TagObs :=
          { tag := tag, tid := tid, accepted := accLoop,
            reqHex := hexBytes req, respHex := hexBytes reply }
        obs.atomically do
          modify (fun xs => xs.filter (fun x => x.tag != tag) ++ [entry])
        Runtime.Io.sendAllRaw c #[reply] (fun w => do
          match w with
          | .ok () => completion.done ()
          | .error err => completion.fail err))
      (fun err => completion.fail err)
  catch err => completion.fail err

private def runRR9Arm (phase : String) (targetCount connCount : Nat) (announcePath : String) :
    IO UInt32 := do
  let suffix := "rr9-reply\n"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new Item 0 3
  let c ← Runtime.startCarriersFrom e 1 2
  let _ ← waitOwnerTid c 1
  let _ ← waitOwnerTid c 2
  let w1Tid ← ownerTidFor c 1
  let w2Tid ← ownerTidFor c 2
  let l1 ← loopOf c 1
  let l2 ← loopOf c 2
  let targets : List (Nat × Runtime.Io.CarrierLoop) :=
    if targetCount == 2 then [(1, l1), (2, l2)] else [(1, l1)]
  let obs ← Std.Mutex.new ([] : List TagObs)
  let bodyCount ← Std.Mutex.new (0 : Nat)
  let acceptorTid ← tidNow
  Runtime.withCarrierLoop fun acceptor => do
    let announceCb : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let r ← Runtime.serveRehomed e acceptor targets hooks (Runtime.loopback 0) (some connCount)
      announceCb (mkTagBody obs bodyCount suffix)
    let entries ← obs.atomically do pure (← get)
    let bodies ← getMutex bodyCount
    let entry (tag : Nat) := entries.find? (fun x => x.tag == tag)
    let defaults : List (String × String) :=
      [("phase", phase), ("serve", serveOkText r), ("accepted", toString bodies),
       ("bodyBodies", toString bodies), ("w1Tid", toString w1Tid), ("w2Tid", toString w2Tid),
       ("acceptorOwnerTid", toString acceptorTid)]
    let tags := if phase == "multi" then [0, 1, 2, 3] else [0, 1]
    let mut defaults := defaults
    for tag in tags do
      let pfx := s!"tag{tag}"
      match entry tag with
      | some x =>
          defaults := defaults ++
            [(pfx ++ "Tid", tidText x.tid), (pfx ++ "Accepted", optNat x.accepted),
             (pfx ++ "ReqHex", hexOr x.reqHex), (pfx ++ "RespHex", hexOr x.respHex)]
      | none =>
          defaults := defaults ++
            [(pfx ++ "Tid", "none"), (pfx ++ "Accepted", "none"),
             (pfx ++ "ReqHex", "none"), (pfx ++ "RespHex", "none")]
    let rec ← Rec.new defaults
    let mut keys := ["phase", "serve", "accepted", "bodyBodies", "w1Tid", "w2Tid",
      "acceptorOwnerTid"]
    for tag in tags do
      let pfx := s!"tag{tag}"
      keys := keys ++ [pfx ++ "Tid", pfx ++ "Accepted", pfx ++ "ReqHex", pfx ++ "RespHex"]
    emitRecord "rr9" rec keys
  Runtime.Carriers.stop c
  Runtime.Carriers.join c
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["RR1", a1, a2] => runRR1 a1 a2
  | ["RR2", a1, a2] => runRR2 a1 a2
  | ["RR3", "occupied", a] => runRR3Occupied a
  | ["RR3", "cross-thread", a, m] => runRR3CrossThread a m
  | ["RR3", "direct-control", a] => runRR3DirectControl a
  | ["RR4", a] => runRR4 a
  | ["RR5", la, lr, ca] => runRR5 la lr ca
  | ["RR6", sm, ab, ra, rb, cb] => runRR6 sm ab ra rb cb
  | ["RR7", a1, a2, a3, a4, a5, r1, r2, r3, r4, r5] =>
      runRR7 a1 a2 a3 a4 a5 r1 r2 r3 r4 r5
  | ["RR9", "multi", a] => runRR9Arm "multi" 2 4 a
  | ["RR9", "single", a] => runRR9Arm "single" 1 2 a
  | _ =>
      say "rr|usage=RR1|RR2|RR3|RR4|RR5|RR6|RR7|RR9"
      return 2


end RehomedServeContract

public def main (args : List String) : IO UInt32 :=
  try
    RehomedServeContract.main args
  catch err =>
    IO.eprintln s!"rehomed-serve-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

build_driver() {
  local exe="$1"
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name atomic_obj netuv_lib loader
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Net Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf \
    Runtime/Clock Runtime/Time Runtime/AtomicUInt64 Task/Basic Task/Send Task/Error \
    Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  loader="$tmp/lp-atomic.so"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  caller_source
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c \
    "$tmp/RehomedServeContract.c" \
    <"$tmp/RehomedServeContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 80 "$tmp/lean.log")"
  [ -s "$tmp/RehomedServeContract.c" ] ||
    setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$exe" \
    "$tmp/RehomedServeContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$exe" ] ||
    setup_error "the scenario caller was not produced"
}

write_client_py "$tmp/client.py"

start_caller() {
  local log="$1"
  shift
  rm -f "$log"
  timeout -k 5 "$watchdog" "$driver" "$@" >"$log" 2>&1 &
  caller_pid=$!
}

# wait_phase_announce <file> — wait for an announce file and set addr_port; uses caller_log.
wait_phase_announce() {
  local file="$1"
  if ! wait_announce "$file" "$caller_pid" "$announce_bound"; then
    setup_error "the caller did not announce a loopback address within ${announce_bound}s" \
      "announce: $file" "log: $(tr '\n' ' ' <"$caller_log" 2>/dev/null | cut -c1-500)"
  fi
  if ! parse_addr "$file"; then
    assertion_failed "$addr_problem" "the announced address is the route's own output"
  fi
}

finish_caller() {
  local log="$1" status=0
  wait "$caller_pid" || status=$?
  caller_pid=""
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "the caller did not return within ${watchdog}s (bounded invocation)" \
      "log: $(tr '\n' ' ' <"$log" 2>/dev/null | cut -c1-500)"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the scenario caller exited $status" "$(tail -n 40 "$log" | tr '\n' ' ' | cut -c1-800)"
}

run_client_simple() {
  local port="$1" mdir="$2" waits="$3" send_hex="$4" log="$5" result_file="$6" connected_file="$7" status=0
  timeout "$client_bound" python3 "$tmp/client.py" simple "$port" "$mdir" "$waits" "$send_hex" \
    "$client_bound" "$result_file" "$connected_file" >"$log" 2>"$log.err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the client did not finish within ${client_bound}s" "stderr: $(tr '\n' ' ' <"$log.err" | cut -c1-300)"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the client exited $status before reporting its exchange" \
      "stderr: $(tr '\n' ' ' <"$log.err" | cut -c1-300)"
}

run_client_seq() {
  local port="$1" count="$2" log="$3" status=0
  timeout "$client_bound" python3 "$tmp/client.py" seq "$port" "$count" "$client_bound" \
    >"$log" 2>"$log.err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the sequential client did not finish within ${client_bound}s" \
      "stderr: $(tr '\n' ' ' <"$log.err" | cut -c1-300)"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the sequential client exited $status before reporting its exchange" \
      "stderr: $(tr '\n' ' ' <"$log.err" | cut -c1-300)"
}

# RR1 --------------------------------------------------------------------------------------------------------

run_rr1() {
  local a1="$tmp/rr1.announce1" a2="$tmp/rr1.announce2"
  local c1="$tmp/rr1.client1" c2="$tmp/rr1.client2"
  local request=$'rr1-request\n' suffix=$'rr1-reply\n' expected r1 r2
  expected="${request}${suffix}"
  start_caller "$caller_log" RR1 "$a1" "$a2"
  wait_phase_announce "$a1"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$c1" "-" "-"
  wait_phase_announce "$a2"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$c2" "-" "-"
  finish_caller "$caller_log"
  r1="$(one_record "$caller_log" "rr1|phase=rehomed")"
  record_is "$r1" phase serve announceCount bodyBodies doneCount failCount bodyTid acceptedLoop \
    targetOwnerTid acceptorOwnerTid postServeTid requestHex responseHex rebind ||
    setup_error "RR1 rehomed record is not the declared field list" "record: [$r1]"
  r2="$(one_record "$caller_log" "rr1|phase=control")"
  record_is "$r2" phase serve bodyBodies bodyTid acceptorOwnerTid requestHex responseHex ||
    setup_error "RR1 control record is not the declared field list" "record: [$r2]"

  require_eq "$r1" phase rehomed "RR1 rehomed"
  require_eq "$r1" serve ok "RR1 rehomed serveRehomed result"
  require_eq "$r1" announceCount 1 "RR1 rehomed announce callback count"
  require_eq "$r1" bodyBodies 1 "RR1 rehomed body count"
  require_eq "$r1" doneCount 1 "RR1 rehomed completion done count"
  require_eq "$r1" failCount 0 "RR1 rehomed completion fail count"
  require_nat "$r1" "RR1 rehomed" bodyTid acceptedLoop targetOwnerTid acceptorOwnerTid postServeTid
  require_same "$r1" bodyTid targetOwnerTid "RR1 rehomed body did not run on the target owner"
  require_same "$r1" acceptedLoop targetOwnerTid "RR1 rehomed connection loop id is not the target owner"
  require_diff "$r1" bodyTid acceptorOwnerTid "RR1 rehomed body ran on the acceptor thread"
  require_diff "$r1" targetOwnerTid acceptorOwnerTid "RR1 target owner equals acceptor owner"
  require_same "$r1" postServeTid acceptorOwnerTid "RR1 serveRehomed did not return on the acceptor thread"
  require_eq "$r1" requestHex "$(hex_field "$request")" "RR1 rehomed body request bytes"
  require_eq "$r1" responseHex "$(hex_field "$expected")" "RR1 rehomed body response bytes"
  require_eq "$r1" rebind ok "RR1 rehomed listener rebind"
  assert_client_simple "$c1" "$expected" "RR1 rehomed client"

  require_eq "$r2" phase control "RR1 control"
  require_eq "$r2" serve ok "RR1 control serveSingleOwner result"
  require_eq "$r2" bodyBodies 1 "RR1 control body count"
  require_nat "$r2" "RR1 control" bodyTid acceptorOwnerTid
  require_same "$r2" bodyTid acceptorOwnerTid "RR1 control body did not run on the acceptor thread"
  require_eq "$r2" requestHex "$(hex_field "$request")" "RR1 control body request bytes"
  require_eq "$r2" responseHex "$(hex_field "$expected")" "RR1 control body response bytes"
  assert_client_simple "$c2" "$expected" "RR1 control client"
  printf '%s\n%s\n' "$r1" "$r2"
}

# RR2 --------------------------------------------------------------------------------------------------------

run_rr2() {
  local a1="$tmp/rr2.announce1" a2="$tmp/rr2.announce2"
  local c1="$tmp/rr2.client1" c2="$tmp/rr2.client2"
  local request=$'rr2-request\n' suffix=$'rr2-reply\n' expected r1 r2
  expected="${request}${suffix}"
  start_caller "$caller_log" RR2 "$a1" "$a2"
  wait_phase_announce "$a1"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$c1" "-" "-"
  wait_phase_announce "$a2"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$c2" "-" "-"
  finish_caller "$caller_log"
  r1="$(one_record "$caller_log" "rr2|phase=rehomed")"
  record_is "$r1" phase serve announceCount bodyBodies bodyTid readTid writeTid acceptedLoop \
    targetOwnerTid acceptorOwnerTid requestHex responseHex directSetDeliveryRejected beforeHits \
    beforeFallbacks afterHits afterFallbacks rebind ||
    setup_error "RR2 rehomed record is not the declared field list" "record: [$r1]"
  r2="$(one_record "$caller_log" "rr2|phase=control")"
  record_is "$r2" phase serve bodyTid readTid writeTid acceptorOwnerTid requestHex responseHex \
    beforeHits beforeFallbacks afterHits afterFallbacks ||
    setup_error "RR2 control record is not the declared field list" "record: [$r2]"

  require_eq "$r1" phase rehomed "RR2 rehomed"
  require_eq "$r1" serve ok "RR2 rehomed serveRehomed result"
  require_eq "$r1" announceCount 1 "RR2 rehomed announce callback count"
  require_eq "$r1" bodyBodies 1 "RR2 rehomed body count"
  require_nat "$r1" "RR2 rehomed" bodyTid readTid writeTid acceptedLoop targetOwnerTid \
    acceptorOwnerTid beforeHits beforeFallbacks afterHits afterFallbacks
  require_same "$r1" bodyTid targetOwnerTid "RR2 rehomed body did not run on the target owner"
  require_same "$r1" readTid targetOwnerTid "RR2 rehomed raw read callback did not run on the target owner"
  require_same "$r1" writeTid targetOwnerTid "RR2 rehomed raw write callback did not run on the target owner"
  require_same "$r1" acceptedLoop targetOwnerTid "RR2 rehomed accepted loop id is not the target owner"
  require_diff "$r1" bodyTid acceptorOwnerTid "RR2 rehomed body ran on the acceptor thread"
  require_eq "$r1" requestHex "$(hex_field "$request")" "RR2 rehomed body request bytes"
  require_eq "$r1" responseHex "$(hex_field "$expected")" "RR2 rehomed body response bytes"
  require_eq "$r1" directSetDeliveryRejected 1 "RR2 direct view did not refuse Conn.setDelivery"
  require_delta_at_least "$r1" beforeHits afterHits 2 "RR2 target loop direct hits"
  require_delta_eq "$r1" beforeFallbacks afterFallbacks 0 "RR2 target loop direct fallbacks"
  require_eq "$r1" rebind ok "RR2 rehomed listener rebind"
  assert_client_simple "$c1" "$expected" "RR2 rehomed client"

  require_eq "$r2" phase control "RR2 control"
  require_eq "$r2" serve ok "RR2 control serveSingleOwner result"
  require_nat "$r2" "RR2 control" bodyTid readTid writeTid acceptorOwnerTid beforeHits \
    beforeFallbacks afterHits afterFallbacks
  require_same "$r2" bodyTid acceptorOwnerTid "RR2 control body did not run on the acceptor thread"
  require_same "$r2" readTid acceptorOwnerTid "RR2 control raw read callback did not run on the acceptor thread"
  require_same "$r2" writeTid acceptorOwnerTid "RR2 control raw write callback did not run on the acceptor thread"
  require_eq "$r2" requestHex "$(hex_field "$request")" "RR2 control body request bytes"
  require_eq "$r2" responseHex "$(hex_field "$expected")" "RR2 control body response bytes"
  require_delta_at_least "$r2" beforeHits afterHits 1 "RR2 control loop direct hits"
  require_delta_eq "$r2" beforeFallbacks afterFallbacks 0 "RR2 control loop direct fallbacks"
  assert_client_simple "$c2" "$expected" "RR2 control client"
  printf '%s\n%s\n' "$r1" "$r2"
}

# RR3 --------------------------------------------------------------------------------------------------------

run_rr3() {
  local a="$tmp/rr3.occupied.announce" clog="$tmp/rr3.occupied.client" rec
  local mdir="$tmp/rr3.cross.markers" foreign=$'rr3-foreign\n'
  local request=$'rr3-request\n' suffix=$'rr3-reply\n' expected

  start_caller "$caller_log" RR3 occupied "$a"
  wait_phase_announce "$a"
  run_client_simple "$addr_port" "" "" "" "$clog" "-" "-"
  finish_caller "$caller_log"
  assert_client_simple "$clog" "AB" "RR3 occupied client"
  rec="$(one_record "$caller_log" "rr3|arm=occupied")"
  record_is "$rec" arm serve bodyTid cb1Tid cb2Tid targetOwnerTid okCount failText beforeHits \
    beforeFallbacks afterHits afterFallbacks ||
    setup_error "RR3 occupied record is not the declared field list" "record: [$rec]"
  require_eq "$rec" arm occupied "RR3 occupied"
  require_eq "$rec" serve ok "RR3 occupied serveRehomed result"
  require_eq "$rec" okCount 2 "RR3 occupied write callback count"
  require_eq "$rec" failText none "RR3 occupied write failure"
  require_nat "$rec" "RR3 occupied" bodyTid cb1Tid cb2Tid targetOwnerTid beforeHits \
    beforeFallbacks afterHits afterFallbacks
  require_same "$rec" bodyTid targetOwnerTid "RR3 occupied body did not run on the target owner"
  require_same "$rec" cb1Tid targetOwnerTid "RR3 occupied first callback did not run on the target owner"
  require_same "$rec" cb2Tid targetOwnerTid "RR3 occupied second callback did not run on the target owner"
  require_delta_at_least "$rec" beforeHits afterHits 1 "RR3 occupied target loop direct hits"
  require_delta_at_least "$rec" beforeFallbacks afterFallbacks 1 "RR3 occupied target loop direct fallbacks"
  local rec_occ="$rec"

  a="$tmp/rr3.cross.announce"
  clog="$tmp/rr3.cross.client"
  mkdir -p "$mdir"
  start_caller "$caller_log" RR3 cross-thread "$a" "$mdir"
  wait_phase_announce "$a"
  run_client_simple "$addr_port" "$mdir" "rr3-read-armed" "$(hex_of 'Z')" "$clog" "-" "-"
  finish_caller "$caller_log"
  assert_client_simple "$clog" "$foreign" "RR3 cross-thread client"
  rec="$(one_record "$caller_log" "rr3|arm=cross-thread")"
  record_is "$rec" arm serve bodyTid readTid writeTid foreignCallerTid targetOwnerTid readHex \
    readOk writeOk failText beforeHits beforeFallbacks afterHits afterFallbacks ||
    setup_error "RR3 cross-thread record is not the declared field list" "record: [$rec]"
  require_eq "$rec" arm cross-thread "RR3 cross-thread"
  require_eq "$rec" serve ok "RR3 cross-thread serveRehomed result"
  require_nat "$rec" "RR3 cross-thread" bodyTid readTid writeTid foreignCallerTid targetOwnerTid \
    beforeHits beforeFallbacks afterHits afterFallbacks
  require_same "$rec" bodyTid targetOwnerTid "RR3 cross-thread body did not run on the target owner"
  require_same "$rec" readTid targetOwnerTid "RR3 cross-thread read callback did not run on the target owner"
  require_same "$rec" writeTid targetOwnerTid "RR3 cross-thread write callback did not run on the target owner"
  require_diff "$rec" foreignCallerTid targetOwnerTid "RR3 foreign caller ran on the target owner thread"
  require_eq "$rec" readHex "$(hex_of 'Z')" "RR3 cross-thread read bytes"
  require_eq "$rec" readOk 1 "RR3 cross-thread read result"
  require_eq "$rec" writeOk 1 "RR3 cross-thread write result"
  require_eq "$rec" failText none "RR3 cross-thread failure"
  require_delta_at_least "$rec" beforeHits afterHits 1 "RR3 cross-thread target loop direct hits"
  require_delta_at_least "$rec" beforeFallbacks afterFallbacks 1 "RR3 cross-thread target loop direct fallbacks"
  local rec_cross="$rec"

  a="$tmp/rr3.direct.announce"
  clog="$tmp/rr3.direct.client"
  expected="${request}${suffix}"
  start_caller "$caller_log" RR3 direct-control "$a"
  wait_phase_announce "$a"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$clog" "-" "-"
  finish_caller "$caller_log"
  assert_client_simple "$clog" "$expected" "RR3 direct-control client"
  rec="$(one_record "$caller_log" "rr3|arm=direct-control")"
  record_is "$rec" arm serve bodyTid cbTid targetOwnerTid requestHex responseHex beforeHits \
    beforeFallbacks afterHits afterFallbacks ||
    setup_error "RR3 direct-control record is not the declared field list" "record: [$rec]"
  require_eq "$rec" arm direct-control "RR3 direct-control"
  require_eq "$rec" serve ok "RR3 direct-control serveRehomed result"
  require_nat "$rec" "RR3 direct-control" bodyTid cbTid targetOwnerTid beforeHits \
    beforeFallbacks afterHits afterFallbacks
  require_same "$rec" bodyTid targetOwnerTid "RR3 direct-control body did not run on the target owner"
  require_same "$rec" cbTid targetOwnerTid "RR3 direct-control callback did not run on the target owner"
  require_eq "$rec" requestHex "$(hex_field "$request")" "RR3 direct-control request bytes"
  require_eq "$rec" responseHex "$(hex_field "$expected")" "RR3 direct-control response bytes"
  require_delta_at_least "$rec" beforeHits afterHits 1 "RR3 direct-control target loop direct hits"
  require_delta_eq "$rec" beforeFallbacks afterFallbacks 0 "RR3 direct-control target loop direct fallbacks"
  printf '%s\n%s\n%s\n' "$rec_occ" "$rec_cross" "$rec"
}

# RR4 --------------------------------------------------------------------------------------------------------

run_rr4() {
  local a="$tmp/rr4.announce" clog="$tmp/rr4.client"
  local request=$'rr4-request\n' suffix=$'rr4-reply\n' expected rec key
  expected="${request}${suffix}"
  start_caller "$caller_log" RR4 "$a"
  wait_phase_announce "$a"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$clog" "-" "-"
  finish_caller "$caller_log"
  assert_client_simple "$clog" "$expected" "RR4 control client"
  rec="$(one_record "$caller_log" "rr4")"
  record_is "$rec" empty outOfRange workerZero dupPair dupHandle unbound unstarted announceCount \
    bodyBodies controlServe controlAnnounce controlBodyBodies controlRequestHex controlResponseHex \
    controlRebind ||
    setup_error "RR4 record is not the declared field list" "record: [$rec]"
  for key in empty outOfRange workerZero dupPair dupHandle unbound unstarted; do
    require_eq "$rec" "$key" invalidWorker "RR4 invalid target-list shape $key"
  done
  require_eq "$rec" announceCount 0 "RR4 invalid calls announced a listener"
  require_eq "$rec" bodyBodies 0 "RR4 invalid calls ran a body"
  require_eq "$rec" controlServe ok "RR4 accepted control result"
  require_eq "$rec" controlAnnounce 1 "RR4 control announce count"
  require_eq "$rec" controlBodyBodies 1 "RR4 control body count"
  require_eq "$rec" controlRequestHex "$(hex_field "$request")" "RR4 control request bytes"
  require_eq "$rec" controlResponseHex "$(hex_field "$expected")" "RR4 control response bytes"
  require_eq "$rec" controlRebind ok "RR4 control listener rebind"
  printf '%s\n' "$rec"
}

# RR5 --------------------------------------------------------------------------------------------------------

run_rr5() {
  local la="$tmp/rr5.launch.announce" lr="$tmp/rr5.launch.result"
  local lc="$tmp/rr5.launch.client" ca="$tmp/rr5.control.announce" cc="$tmp/rr5.control.client"
  local request=$'rr5-request\n' suffix=$'rr5-reply\n' expected rec key
  expected="${request}${suffix}"
  start_caller "$caller_log" RR5 "$la" "$lr" "$ca"
  wait_phase_announce "$la"
  run_client_simple "$addr_port" "" "" "" "$lc" "$lr" "-"
  wait_phase_announce "$ca"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$cc" "-" "-"
  finish_caller "$caller_log"
  assert_client_simple "$lc" "" "RR5 launch client"
  assert_client_simple "$cc" "$expected" "RR5 control client"
  rec="$(one_record "$caller_log" "rr5")"
  record_is "$rec" noLoop foreignAcceptor otherExecutor otherWorker equalAcceptor \
    preflightAnnounceCount preflightBodyBodies launchServe launchAnnounceCount launchBodyBodies \
    launchPeer launchRebind controlServe controlAnnounceCount controlBodyBodies \
    controlRequestHex controlResponseHex controlRebind ||
    setup_error "RR5 record is not the declared field list" "record: [$rec]"
  for key in noLoop foreignAcceptor otherExecutor otherWorker equalAcceptor; do
    require_eq "$rec" "$key" foreignWorker "RR5 preflight refusal $key"
  done
  require_eq "$rec" preflightAnnounceCount 0 "RR5 preflight calls announced a listener"
  require_eq "$rec" preflightBodyBodies 0 "RR5 preflight calls ran a body"
  require_eq "$rec" launchServe refused_foreignWorker "RR5 launch handle mismatch result"
  require_eq "$rec" launchAnnounceCount 1 "RR5 launch announce count"
  require_eq "$rec" launchBodyBodies 0 "RR5 launch mismatch ran a body"
  require_eq "$rec" launchPeer eof "RR5 launch peer outcome"
  require_eq "$rec" launchRebind ok "RR5 launch listener rebind"
  require_eq "$rec" controlServe ok "RR5 accepted control result"
  require_eq "$rec" controlAnnounceCount 1 "RR5 control announce count"
  require_eq "$rec" controlBodyBodies 1 "RR5 control body count"
  require_eq "$rec" controlRequestHex "$(hex_field "$request")" "RR5 control request bytes"
  require_eq "$rec" controlResponseHex "$(hex_field "$expected")" "RR5 control response bytes"
  require_eq "$rec" controlRebind ok "RR5 control listener rebind"
  printf '%s\n' "$rec"
}

# RR6 --------------------------------------------------------------------------------------------------------

run_rr6() {
  local stop_marker="$tmp/rr6.stop-issued" ab="$tmp/rr6.announce"
  local ra="$tmp/rr6.a.result" rb="$tmp/rr6.b.result" cb="$tmp/rr6.b.connected"
  local ca="$tmp/rr6.a.client" ccb="$tmp/rr6.b.client"
  local status=0 rec1 rec2
  start_caller "$caller_log" RR6 "$stop_marker" "$ab" "$ra" "$rb" "$cb"
  wait_phase_announce "$ab"
  timeout "$client_bound" python3 "$tmp/client.py" simple "$addr_port" "" "" "" \
    "$client_bound" "$ra" "-" >"$ca" 2>"$ca.err" &
  client_pid=$!
  if ! wait_file_complete "$stop_marker" "$marker_bound"; then
    setup_error "the stop-issued marker was not written within ${marker_bound}s"
  fi
  run_client_simple "$addr_port" "" "" "" "$ccb" "$rb" "$cb"
  wait "$client_pid" || status=$?
  client_pid=""
  if [ "$status" -eq 124 ]; then
    setup_error "client A did not finish within ${client_bound}s"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "client A exited $status" "$(tail -n 10 "$ca.err" | tr '\n' ' ' | cut -c1-400)"
  finish_caller "$caller_log"
  assert_client_simple "$ca" "" "RR6 client A"
  assert_client_simple "$ccb" "" "RR6 client B"
  rec1="$(one_record "$caller_log" "rr6|phase=preflight-stopped")"
  record_is "$rec1" phase serve announceCount bodyBodies ||
    setup_error "RR6 preflight-stopped record is not the declared field list" "record: [$rec1]"
  rec2="$(one_record "$caller_log" "rr6|phase=stop-during-accept")"
  record_is "$rec2" phase serve announceCount bodyBodies bodyDone bodyTid targetOwnerTid \
    acceptorOwnerTid stopBeforeRelease postStopAccepted peerA peerB rebind ||
    setup_error "RR6 stop-during-accept record is not the declared field list" "record: [$rec2]"
  require_eq "$rec1" phase preflight-stopped "RR6 preflight"
  require_eq "$rec1" serve refused_stoppedLane "RR6 preflight stopped-lane result"
  require_eq "$rec1" announceCount 0 "RR6 preflight stopped-lane announce count"
  require_eq "$rec1" bodyBodies 0 "RR6 preflight stopped-lane body count"
  require_eq "$rec2" phase stop-during-accept "RR6 stop-during-accept"
  require_eq "$rec2" serve refused_stoppedLane "RR6 stop-during-accept result"
  require_eq "$rec2" announceCount 1 "RR6 stop-during-accept announce count"
  require_eq "$rec2" bodyBodies 1 "RR6 stop-during-accept body count"
  require_eq "$rec2" bodyDone 1 "RR6 stop-during-accept body done count"
  require_nat "$rec2" "RR6 stop-during-accept" bodyTid targetOwnerTid acceptorOwnerTid
  require_same "$rec2" bodyTid targetOwnerTid "RR6 body A did not run on the target owner"
  require_diff "$rec2" bodyTid acceptorOwnerTid "RR6 body A ran on the acceptor thread"
  require_eq "$rec2" stopBeforeRelease 1 "RR6 stop ordering before body release"
  require_eq "$rec2" postStopAccepted 1 "RR6 post-stop client connection acceptance"
  require_eq "$rec2" peerA eof "RR6 body A peer outcome"
  require_eq "$rec2" peerB eof "RR6 post-stop peer outcome"
  require_eq "$rec2" rebind ok "RR6 stop-during-accept listener rebind"
  printf '%s\n%s\n' "$rec1" "$rec2"
}

# RR7 --------------------------------------------------------------------------------------------------------

run_rr7() {
  local aA="$tmp/rr7.a.announce" aB="$tmp/rr7.b.announce" aC="$tmp/rr7.c.announce"
  local aF="$tmp/rr7.follow.announce" aD="$tmp/rr7.d.announce"
  local rA="$tmp/rr7.a.result" rB="$tmp/rr7.b.result" rC="$tmp/rr7.c.result"
  local rF="$tmp/rr7.follow.result" rD="$tmp/rr7.d.result"
  local cA="$tmp/rr7.a.client" cB="$tmp/rr7.b.client" cC="$tmp/rr7.c.client"
  local cF="$tmp/rr7.follow.client" cD="$tmp/rr7.d.client"
  local request=$'rr7-request\n' suffix=$'rr7-reply\n' expected recA recB recC recF recD
  expected="${request}${suffix}"
  start_caller "$caller_log" RR7 "$aA" "$aB" "$aC" "$aF" "$aD" "$rA" "$rB" "$rC" "$rF" "$rD"
  wait_phase_announce "$aA"
  run_client_simple "$addr_port" "" "" "" "$cA" "$rA" "-"
  wait_phase_announce "$aB"
  run_client_simple "$addr_port" "" "" "" "$cB" "$rB" "-"
  wait_phase_announce "$aC"
  run_client_simple "$addr_port" "" "" "" "$cC" "$rC" "-"
  wait_phase_announce "$aF"
  run_client_simple "$addr_port" "" "" "$(hex_of "$request")" "$cF" "$rF" "-"
  wait_phase_announce "$aD"
  run_client_simple "$addr_port" "" "" "" "$cD" "$rD" "-"
  finish_caller "$caller_log"
  assert_client_simple "$cA" "" "RR7 A client"
  assert_client_simple "$cB" "" "RR7 B client"
  assert_client_simple "$cC" "" "RR7 C client"
  assert_client_simple "$cF" "$expected" "RR7 follow-up client"
  assert_client_simple "$cD" "" "RR7 D client"
  recA="$(one_record "$caller_log" "rr7|phase=pre-terminal-throw")"
  record_is "$recA" phase serve cause bodyBodies doneCount failCount peer ||
    setup_error "RR7 pre-terminal-throw record is not the declared field list" "record: [$recA]"
  recB="$(one_record "$caller_log" "rr7|phase=completion-fail")"
  record_is "$recB" phase serve cause bodyBodies doneCount failCount peer ||
    setup_error "RR7 completion-fail record is not the declared field list" "record: [$recB]"
  recC="$(one_record "$caller_log" "rr7|phase=done-then-throw")"
  record_is "$recC" phase serve cause bodyBodies doneCount failCount peer anyFinished ||
    setup_error "RR7 done-then-throw record is not the declared field list" "record: [$recC]"
  recF="$(one_record "$caller_log" "rr7|phase=followup-clean")"
  record_is "$recF" phase serve bodyBodies bodyTid targetOwnerTid requestHex responseHex peer ||
    setup_error "RR7 followup-clean record is not the declared field list" "record: [$recF]"
  recD="$(one_record "$caller_log" "rr7|phase=double-completion")"
  record_is "$recD" phase serve bodyBodies doneCount failCount peer ||
    setup_error "RR7 double-completion record is not the declared field list" "record: [$recD]"
  require_eq "$recA" phase pre-terminal-throw "RR7 A"
  require_eq "$recA" serve failed "RR7 A serveRehomed result constructor"
  require_eq "$recA" cause rr7-pre-terminal "RR7 A unchanged error text"
  require_eq "$recA" bodyBodies 1 "RR7 A body count"
  require_eq "$recA" doneCount 0 "RR7 A done count"
  require_eq "$recA" failCount 0 "RR7 A fail count"
  require_eq "$recA" peer eof "RR7 A peer"
  require_eq "$recB" phase completion-fail "RR7 B"
  require_eq "$recB" serve failed "RR7 B serveRehomed result constructor"
  require_eq "$recB" cause rr7-fail "RR7 B unchanged error text"
  require_eq "$recB" bodyBodies 1 "RR7 B body count"
  require_eq "$recB" doneCount 0 "RR7 B done count"
  require_eq "$recB" failCount 1 "RR7 B fail count"
  require_eq "$recB" peer eof "RR7 B peer"
  require_eq "$recC" phase done-then-throw "RR7 C"
  require_eq "$recC" serve failed "RR7 C serveRehomed result constructor"
  require_eq "$recC" cause rr7-post-terminal "RR7 C post-terminal error text"
  require_eq "$recC" bodyBodies 1 "RR7 C body count"
  require_eq "$recC" doneCount 1 "RR7 C done count"
  require_eq "$recC" failCount 0 "RR7 C fail count"
  require_eq "$recC" peer eof "RR7 C peer"
  require_eq "$recC" anyFinished 0 "RR7 C target carrier finished before follow-up"
  require_eq "$recF" phase followup-clean "RR7 follow-up"
  require_eq "$recF" serve ok "RR7 follow-up serveRehomed result"
  require_eq "$recF" bodyBodies 1 "RR7 follow-up body count"
  require_nat "$recF" "RR7 follow-up" bodyTid targetOwnerTid
  require_same "$recF" bodyTid targetOwnerTid "RR7 follow-up body did not run on the target owner"
  require_eq "$recF" requestHex "$(hex_field "$request")" "RR7 follow-up request bytes"
  require_eq "$recF" responseHex "$(hex_field "$expected")" "RR7 follow-up response bytes"
  require_eq "$recF" peer eof "RR7 follow-up peer"
  require_eq "$recD" phase double-completion "RR7 D"
  require_eq "$recD" serve ok "RR7 D serveRehomed result"
  require_eq "$recD" bodyBodies 1 "RR7 D body count"
  require_eq "$recD" doneCount 2 "RR7 D done count"
  require_eq "$recD" failCount 1 "RR7 D fail count"
  require_eq "$recD" peer eof "RR7 D peer"
  printf '%s\n%s\n%s\n%s\n%s\n' "$recA" "$recB" "$recC" "$recF" "$recD"
}

# RR9 --------------------------------------------------------------------------------------------------------

run_rr9() {
  local suffix=$'rr9-reply\n' recM recS
  local aM="$tmp/rr9.multi.announce" cM="$tmp/rr9.multi.client"
  local aS="$tmp/rr9.single.announce" cS="$tmp/rr9.single.client"
  local tag req reply req_hex resp_hex want_tid

  start_caller "$caller_log" RR9 multi "$aM"
  wait_phase_announce "$aM"
  run_client_seq "$addr_port" 4 "$cM"
  finish_caller "$caller_log"
  recM="$(one_record "$caller_log" "rr9|phase=multi")"
  record_is "$recM" phase serve accepted bodyBodies w1Tid w2Tid acceptorOwnerTid \
    tag0Tid tag0Accepted tag0ReqHex tag0RespHex \
    tag1Tid tag1Accepted tag1ReqHex tag1RespHex \
    tag2Tid tag2Accepted tag2ReqHex tag2RespHex \
    tag3Tid tag3Accepted tag3ReqHex tag3RespHex ||
    setup_error "RR9 multi record is not the declared field list" "record: [$recM]"
  require_eq "$recM" phase multi "RR9 multi"
  require_eq "$recM" serve ok "RR9 multi serveRehomed result"
  require_eq "$recM" accepted 4 "RR9 multi accepted count"
  require_eq "$recM" bodyBodies 4 "RR9 multi body count"
  require_nat "$recM" "RR9 multi" w1Tid w2Tid acceptorOwnerTid \
    tag0Tid tag0Accepted tag1Tid tag1Accepted tag2Tid tag2Accepted tag3Tid tag3Accepted
  require_diff "$recM" w1Tid w2Tid "RR9 target worker owner tids"
  for tag in 0 1 2 3; do
    req="rr9-tag${tag}-request"$'\n'
    reply="${req}${suffix}"
    req_hex="$(hex_field "$req")"
    resp_hex="$(hex_field "$reply")"
    if [ $((tag % 2)) -eq 0 ]; then
      want_tid="$(field w1Tid "$recM")"
    else
      want_tid="$(field w2Tid "$recM")"
    fi
    require_eq "$recM" "tag${tag}Tid" "$want_tid" "RR9 multi tag $tag body tid"
    require_eq "$recM" "tag${tag}Accepted" "$want_tid" "RR9 multi tag $tag accepted loop id"
    require_diff "$recM" "tag${tag}Tid" acceptorOwnerTid "RR9 multi tag $tag ran on the acceptor"
    require_eq "$recM" "tag${tag}ReqHex" "$req_hex" "RR9 multi tag $tag request bytes"
    require_eq "$recM" "tag${tag}RespHex" "$resp_hex" "RR9 multi tag $tag response bytes"
    assert_client_seq "$cM" "$tag" "$reply" "RR9 multi client"
  done

  start_caller "$caller_log" RR9 single "$aS"
  wait_phase_announce "$aS"
  run_client_seq "$addr_port" 2 "$cS"
  finish_caller "$caller_log"
  recS="$(one_record "$caller_log" "rr9|phase=single")"
  record_is "$recS" phase serve accepted bodyBodies w1Tid w2Tid acceptorOwnerTid \
    tag0Tid tag0Accepted tag0ReqHex tag0RespHex \
    tag1Tid tag1Accepted tag1ReqHex tag1RespHex ||
    setup_error "RR9 single record is not the declared field list" "record: [$recS]"
  require_eq "$recS" phase single "RR9 single"
  require_eq "$recS" serve ok "RR9 single serveRehomed result"
  require_eq "$recS" accepted 2 "RR9 single accepted count"
  require_eq "$recS" bodyBodies 2 "RR9 single body count"
  require_nat "$recS" "RR9 single" w1Tid w2Tid acceptorOwnerTid \
    tag0Tid tag0Accepted tag1Tid tag1Accepted
  require_diff "$recS" w1Tid w2Tid "RR9 single target worker owner tids"
  for tag in 0 1; do
    req="rr9-tag${tag}-request"$'\n'
    reply="${req}${suffix}"
    req_hex="$(hex_field "$req")"
    resp_hex="$(hex_field "$reply")"
    require_eq "$recS" "tag${tag}Tid" "$(field w1Tid "$recS")" "RR9 single tag $tag body tid"
    require_eq "$recS" "tag${tag}Accepted" "$(field w1Tid "$recS")" "RR9 single tag $tag accepted loop id"
    require_diff "$recS" "tag${tag}Tid" w2Tid "RR9 single tag $tag ran on worker 2"
    require_diff "$recS" "tag${tag}Tid" acceptorOwnerTid "RR9 single tag $tag ran on the acceptor"
    require_eq "$recS" "tag${tag}ReqHex" "$req_hex" "RR9 single tag $tag request bytes"
    require_eq "$recS" "tag${tag}RespHex" "$resp_hex" "RR9 single tag $tag response bytes"
    assert_client_seq "$cS" "$tag" "$reply" "RR9 single client"
  done
  printf '%s\n%s\n' "$recM" "$recS"
}

caller_source
driver="$tmp/rehomedServe"
build_driver "$driver"
caller_log="$tmp/$scenario.log"

case "$scenario" in
  RR1) run_rr1 ;;
  RR2) run_rr2 ;;
  RR3) run_rr3 ;;
  RR4) run_rr4 ;;
  RR5) run_rr5 ;;
  RR6) run_rr6 ;;
  RR7) run_rr7 ;;
  RR9) run_rr9 ;;
  *)
    setup_error "unhandled selector $scenario"
    ;;
esac

exit 0
