#!/usr/bin/env bash
# Verified TLS client contract checks: see tests/tls-client-contract.md.
#
#   nix develop -c bash tests/tls-client-contract.sh S1
#   nix develop -c bash tests/tls-client-contract.sh S1 S2 S3 S4 S5 S6 S7 S8 S9
#   nix develop -c bash tests/tls-client-contract.sh --read-size
#
# Manual by policy (the socket fixtures in .github/workflows/ci.yml stay out of CI). The fixtures are local
# loopback only, and each run generates its own CA and certificate. A watchdog bounds a hang; it does not
# establish timing or causality.
set -u -o pipefail

readonly EXE=".lake/build/bin/tlsClient"
readonly HERE="$(dirname "${BASH_SOURCE[0]}")"
readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
failures=0

setup_error() {
  printf 'tls-client-contract: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build tlsClient"

# shellcheck source=tests/tls-fixture.sh
source "$HERE/tls-fixture.sh"

tmp="$(mktemp -d)"
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

tls_generate_certs "$tmp/certs"
readonly CA="$tmp/certs/ca.crt"
readonly OTHER="$tmp/certs/other.crt"

out=""
rc=0
run_client() {
  local mode="$1"
  shift
  out="$(bounded "$EXE" "$mode" "$@" 2>"$tmp/client.err")"
  rc=$?
}

wait_port() {
  local file="$1"
  for _ in $(seq 1 200); do
    [ -s "$file" ] && return 0
    sleep 0.05
  done
  return 1
}

stop_peer() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  peer_pid=""
}

need_result() {
  local file="$1" n="$2" want="$3" id="$4"
  tls_wait_results "$file" "$n" || { note "$id: fixture produced fewer than $n results"; cat "$tmp/peer.err" >&2; return 1; }
  local got
  got="$(sed -n "${n}p" "$file")"
  [ "$got" = "$want" ] || { note "$id: fixture line $n: [$got] expected [$want]"; return 1; }
}

need_present_re() {
  local file="$1" pattern="$2" id="$3"
  grep -Eq "$pattern" "$file" || { note "$id: no line matching [$pattern]"; return 1; }
}

need_present() {
  local file="$1" want="$2" id="$3"
  grep -Fxq "$want" "$file" || { note "$id: [$want] was not recorded"; return 1; }
}

need_line() {
  local id="$1" got="$2" want="$3"
  [ "$got" = "$want" ] || { note "$id: got [$got] expected [$want]"; return 1; }
}

need_contains() {
  local id="$1" got="$2" want="$3"
  case "$got" in
    *"$want"*) return 0 ;;
    *) note "$id: [$got] does not contain [$want]"; return 1 ;;
  esac
}

s1() {
  local port out1 out2 rc1 rc2
  tls_start_peer echo "$tmp/s1.port" "$tmp/s1.res" 2
  wait_port "$tmp/s1.port" || setup_error "the echo fixture did not report its port"
  port="$(head -n 1 "$tmp/s1.port")"
  run_client exchange "$CA" "$port" hello
  rc1=$rc; out1=$out
  run_client hostname "$CA" "$port" localhost hello
  rc2=$rc; out2=$out
  stop_peer
  [ "$rc1" -eq 0 ] || { note "S1 control exit=$rc1 out=[$out1]"; cat "$tmp/client.err" >&2; return 1; }
  [ "$rc2" -eq 0 ] || { note "S1 hostname exit=$rc2 out=[$out2]"; cat "$tmp/client.err" >&2; return 1; }
  need_line S1 "$out1" 'tlsClient|exchange|received=hello|close2=ok' || return 1
  need_line S1 "$out2" 'tlsClient|hostname|received=hello|close2=ok' || return 1
  need_result "$tmp/s1.res" 1 'conn0|sni=|handshake=ok|echoed=5' S1 || return 1
  need_result "$tmp/s1.res" 2 'conn1|sni=localhost|handshake=ok|echoed=5' S1 || return 1
  note "S1|ok|$(sed -n '1p;2p' "$tmp/s1.res" | tr '\n' ' ')"
}

s2() {
  local port cout coutrc tout toutrc plain plainrc
  tls_start_peer relayecho "$tmp/s2.port" "$tmp/s2.res" 3
  wait_port "$tmp/s2.port" || setup_error "the echo fixture did not report its port"
  port="$(head -n 1 "$tmp/s2.port")"
  run_client exchange "$CA" "$port" ctl
  coutrc=$rc; cout=$out
  run_client exchange "$OTHER" "$port" tgt
  toutrc=$rc; tout=$out
  run_client rawconnect "$port"
  plainrc=$rc; plain=$out
  tls_wait_results "$tmp/s2.res" 6 || { note "S2 fixture produced fewer than six results"; return 1; }
  stop_peer
  [ "$coutrc" -eq 0 ] || { note "S2 control exit=$coutrc out=[$cout]"; return 1; }
  need_line S2 "$cout" 'tlsClient|exchange|received=ctl|close2=ok' || return 1
  [ "$toutrc" -ne 0 ] || { note "S2 expected the wrong CA to refuse, got exit 0: [$tout]"; return 1; }
  need_contains S2 "$tout" 'tlsClient|error=connect|' || return 1
  need_contains S2 "$tout" 'certificate chain did not verify' || return 1
  [ "$plainrc" -eq 0 ] || { note "S2 plain control exit=$plainrc out=[$plain]"; cat "$tmp/client.err" >&2; cat "$tmp/peer.err" >&2; return 1; }
  need_present "$tmp/s2.res" 'conn0|sni=|handshake=ok|echoed=3' S2 || return 1
  need_present_re "$tmp/s2.res" '^relay0\|tls=yes\|connect=no\|app=yes\|records=' S2 || return 1
  local target_wire control_wire
  target_wire="$(grep '^relay1|' "$tmp/s2.res" || true)"
  control_wire="$(grep '^relay2|' "$tmp/s2.res" || true)"
  case "$target_wire" in
    relay1\|tls=yes\|connect=no\|app=no\|records=22\|parsed=*\|bytes=*) ;;
    *) note "S2 target wire is not exactly one handshake record: [$target_wire]"; return 1 ;;
  esac
  local parsed captured
  parsed="$(printf '%s' "$target_wire" | sed -n 's/.*parsed=\([0-9][0-9]*\).*/\1/p')"
  captured="$(printf '%s' "$target_wire" | sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p')"
  [ -n "$parsed" ] && [ "$parsed" = "$captured" ] || {
    note "S2 target wire has bytes outside its TLS records: [$target_wire]"; return 1; }
  case "$control_wire" in
    relay2\|tls=no\|connect=yes\|app=no\|records=*\|parsed=*\|bytes=27) ;;
    *) note "S2 CONNECT detector control did not fire: [$control_wire]"; return 1 ;;
  esac
  need_present "$tmp/s2.res" 'conn1|sni=|handshake=fail' S2 || return 1
  note "S2|ok|$tout|$target_wire|$control_wire"
}

s3() {
  local port cout coutrc tout toutrc plain plainrc
  tls_start_peer relayecho "$tmp/s3.port" "$tmp/s3.res" 3
  wait_port "$tmp/s3.port" || setup_error "the echo fixture did not report its port"
  port="$(head -n 1 "$tmp/s3.port")"
  run_client hostname "$CA" "$port" 127.0.0.1 ctl
  coutrc=$rc; cout=$out
  run_client hostname "$CA" "$port" 127.0.0.2 tgt
  toutrc=$rc; tout=$out
  run_client rawconnect "$port"
  plainrc=$rc; plain=$out
  tls_wait_results "$tmp/s3.res" 6 || { note "S3 fixture produced fewer than six results"; return 1; }
  stop_peer
  [ "$coutrc" -eq 0 ] || { note "S3 control exit=$coutrc out=[$cout]"; return 1; }
  need_line S3 "$cout" 'tlsClient|hostname|received=ctl|close2=ok' || return 1
  [ "$toutrc" -ne 0 ] || { note "S3 expected the name mismatch to refuse, got exit 0: [$tout]"; return 1; }
  need_contains S3 "$tout" 'tlsClient|error=connect|' || return 1
  need_contains S3 "$tout" 'does not match 127.0.0.2' || return 1
  [ "$plainrc" -eq 0 ] || { note "S3 plain control exit=$plainrc out=[$plain]"; cat "$tmp/client.err" >&2; cat "$tmp/peer.err" >&2; return 1; }
  need_present "$tmp/s3.res" 'conn0|sni=|handshake=ok|echoed=3' S3 || return 1
  need_present_re "$tmp/s3.res" '^relay0\|tls=yes\|connect=no\|app=yes\|records=' S3 || return 1
  local target_wire control_wire
  target_wire="$(grep '^relay1|' "$tmp/s3.res" || true)"
  control_wire="$(grep '^relay2|' "$tmp/s3.res" || true)"
  case "$target_wire" in
    relay1\|tls=yes\|connect=no\|app=no\|records=22\|parsed=*\|bytes=*) ;;
    *) note "S3 target wire is not exactly one handshake record: [$target_wire]"; return 1 ;;
  esac
  local parsed captured
  parsed="$(printf '%s' "$target_wire" | sed -n 's/.*parsed=\([0-9][0-9]*\).*/\1/p')"
  captured="$(printf '%s' "$target_wire" | sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p')"
  [ -n "$parsed" ] && [ "$parsed" = "$captured" ] || {
    note "S3 target wire has bytes outside its TLS records: [$target_wire]"; return 1; }
  case "$control_wire" in
    relay2\|tls=no\|connect=yes\|app=no\|records=*\|parsed=*\|bytes=27) ;;
    *) note "S3 CONNECT detector control did not fire: [$control_wire]"; return 1 ;;
  esac
  need_present "$tmp/s3.res" 'conn1|sni=|handshake=fail' S3 || return 1
  note "S3|ok|$tout|$target_wire|$control_wire"
}

s4() {
  local port elapsed
  tls_start_peer stall "$tmp/s4.port" "$tmp/s4.res"
  wait_port "$tmp/s4.port" || setup_error "the stall fixture did not report its port"
  port="$(head -n 1 "$tmp/s4.port")"
  run_client stall "$CA" "$port" 2000
  stop_peer
  [ "$rc" -eq 0 ] || { note "S4 exit=$rc out=[$out]"; return 1; }
  need_contains S4 "$out" 'tlsClient|error=timeout|' || return 1
  elapsed="$(printf '%s' "$out" | sed -n 's/.*elapsedMs=\([0-9][0-9]*\).*/\1/p')"
  [ -n "$elapsed" ] || { note "S4 no elapsed value in [$out]"; return 1; }
  [ "$elapsed" -le 2250 ] || { note "S4 timed out after ${elapsed}ms, bound is 2250ms"; return 1; }
  tls_wait_results "$tmp/s4.res" 1 || { note "S4 fixture produced no result"; return 1; }
  local observed bytes
  observed="$(sed -n '1p' "$tmp/s4.res")"
  case "$observed" in
    stall\|tls=yes\|bytes=*) ;;
    *) note "S4 fixture did not record a TLS handshake: [$observed]"; return 1 ;;
  esac
  bytes="$(printf '%s' "$observed" | sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p')"
  [ -n "$bytes" ] && [ "$bytes" -gt 0 ] || { note "S4 recorded no handshake bytes: [$observed]"; return 1; }
  note "S4|ok|$out|$observed"
}

s5() {
  local cport tport cout tout
  # The affirmative control and the target are two fixtures of the same shape, differing only in close_notify.
  tls_start_peer cleanclose "$tmp/s5c.port" "$tmp/s5c.res"
  wait_port "$tmp/s5c.port" || setup_error "the clean-close control did not report its port"
  cport="$(head -n 1 "$tmp/s5c.port")"
  run_client cleanclose "$CA" "$cport"
  cout=$out
  stop_peer
  need_line S5-control "$cout" 'tlsClient|data=pong|eof|second=eof' || return 1
  need_result "$tmp/s5c.res" 1 'cleanclose|notify=sent' S5-control || return 1
  tls_start_peer cut "$tmp/s5.port" "$tmp/s5.res"
  wait_port "$tmp/s5.port" || setup_error "the cut fixture did not report its port"
  tport="$(head -n 1 "$tmp/s5.port")"
  run_client cut "$CA" "$tport"
  tout=$out
  stop_peer
  [ "$rc" -eq 0 ] || { note "S5 exit=$rc out=[$tout]"; return 1; }
  need_line S5 "$tout" 'tlsClient|data=pong|error=io|the TLS stream ended without a close_notify (truncated)|second=io|the TLS stream ended without a close_notify (truncated)' || return 1
  need_result "$tmp/s5.res" 1 'cut|notify=none' S5 || return 1
  note "S5|ok|$tout"
}

s6() {
  local port
  tls_start_peer cleanclose "$tmp/s6.port" "$tmp/s6.res"
  wait_port "$tmp/s6.port" || setup_error "the clean-close fixture did not report its port"
  port="$(head -n 1 "$tmp/s6.port")"
  run_client cleanclose "$CA" "$port"
  stop_peer
  [ "$rc" -eq 0 ] || { note "S6 exit=$rc out=[$out]"; return 1; }
  need_line S6 "$out" 'tlsClient|data=pong|eof|second=eof' || return 1
  need_result "$tmp/s6.res" 1 'cleanclose|notify=sent' S6 || return 1
  note "S6|ok|$out"
}

s7() {
  local port line
  tls_start_peer preface "$tmp/s7.port" "$tmp/s7.res"
  wait_port "$tmp/s7.port" || setup_error "the preface fixture did not report its port"
  port="$(head -n 1 "$tmp/s7.port")"
  run_client preface "$CA" "$port"
  stop_peer
  [ "$rc" -eq 0 ] || { note "S7 exit=$rc out=[$out]"; return 1; }
  local greeting_hex connect_hex expected
  greeting_hex="$(printf '%s\r\n' 'INFO {"max_payload":1048576,"tls_required":false}' | od -An -v -tx1 | tr -d ' \n')"
  connect_hex="$(printf '%s\r\n' 'CONNECT {"verbose":false}' | od -An -v -tx1 | tr -d ' \n')"
  [ -n "$greeting_hex" ] && [ -n "$connect_hex" ] || { note "S7 could not encode the expected lines"; return 1; }
  expected="tlsClient|prefaceBytes=51|prefaceHex=$greeting_hex|upgraded|received=OK"
  need_line S7 "$out" "$expected" || return 1
  need_result "$tmp/s7.res" 1 "preface|upgraded|connectHex=$connect_hex" S7 || return 1
  need_result "$tmp/s7.res" 2 'preface|after=' S7 || return 1
  note "S7|ok|$out"
}

s8() {
  local port
  tls_start_peer writes "$tmp/s8.port" "$tmp/s8.res"
  wait_port "$tmp/s8.port" || setup_error "the writes fixture did not report its port"
  port="$(head -n 1 "$tmp/s8.port")"
  run_client writes "$CA" "$port"
  stop_peer
  [ "$rc" -eq 0 ] || { note "S8 exit=$rc out=[$out]"; cat "$tmp/client.err" >&2; return 1; }
  need_line S8 "$out" 'tlsClient|busy=busy|ordered=abc' || return 1
  need_result "$tmp/s8.res" 1 'writes|drained=16777216|echoed=abc' S8 || return 1
  note "S8|ok|$out"
}

s9() {
  local port tls ctl tgt
  tls_start_peer tailserver "$tmp/s9.port" "$tmp/s9.res"
  wait_port "$tmp/s9.port" || setup_error "the tail fixture did not report its port"
  port="$(head -n 1 "$tmp/s9.port")"
  # Control 1: a real TLS ClientHello, recorded by the same TLS-record detector. The probe's own outcome is
  # irrelevant here — it reports whatever the plain peer did — so this control is independent of the timeout
  # scenario's typed outcome.
  run_client tlsprobe "$CA" "$port"
  tls=$out
  [ "$rc" -eq 0 ] || { note "S9 TLS control exit=$rc out=[$tls]"; return 1; }
  need_line S9-control-tls "$tls" 'tlsClient|probe|sent-client-hello' || return 1
  # Control 2: a literal CONNECT line, recorded by the same line detector.
  run_client rawconnect "$port"
  ctl=$out
  [ "$rc" -eq 0 ] || { note "S9 CONNECT control exit=$rc out=[$ctl]"; return 1; }
  need_line S9-control "$ctl" 'tlsClient|rawconnect|sent=CONNECT' || return 1
  # Target: the plaintext suffix after the greeting must be refused before any TLS byte.
  run_client tail "$CA" "$port"
  tgt=$out
  stop_peer
  [ "$rc" -ne 0 ] || { note "S9 expected the tail to be refused, got exit 0: [$tgt]"; return 1; }
  need_contains S9 "$tgt" 'tlsClient|error=connect|' || return 1
  need_contains S9 "$tgt" 'bytes after the plaintext line' || return 1
  tls_wait_results "$tmp/s9.res" 3 || { note "S9 fixture produced fewer than three results"; return 1; }
  local first second third handshake
  first="$(sed -n '1p' "$tmp/s9.res")"
  second="$(sed -n '2p' "$tmp/s9.res")"
  third="$(sed -n '3p' "$tmp/s9.res")"
  case "$first" in
    tail0\|tls=yes\|connect=no\|bytes=*) ;;
    *) note "S9 the TLS-record detector did not recognize the control: [$first]"; return 1 ;;
  esac
  handshake="$(printf '%s' "$first" | sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p')"
  [ -n "$handshake" ] && [ "$handshake" -gt 0 ] || { note "S9 the TLS control sent no bytes: [$first]"; return 1; }
  need_result "$tmp/s9.res" 2 'tail1|tls=no|connect=yes|bytes=27' S9 || return 1
  need_result "$tmp/s9.res" 3 'tail2|tls=no|connect=no|bytes=0' S9 || return 1
  note "S9|ok|$tgt"
}

s10() {
  local port first firstrc second secondrc
  tls_start_peer versions "$tmp/s10.port" "$tmp/s10.res"
  wait_port "$tmp/s10.port" || setup_error "the versions fixture did not report its port"
  port="$(head -n 1 "$tmp/s10.port")"
  run_client exchange "$CA" "$port" hello
  first=$out; firstrc=$rc
  run_client exchange "$CA" "$port" hello
  second=$out; secondrc=$rc
  tls_wait_results "$tmp/s10.res" 2 || { note "S10 fixture produced fewer than two results"; return 1; }
  stop_peer
  [ "$firstrc" -ne 0 ] || { note "S10 expected TLS 1.1 to be refused, got [$first]"; return 1; }
  need_contains S10 "$first" 'tlsClient|error=connect|' || return 1
  need_contains S10 "$first" 'protocol version' || return 1
  [ "$secondrc" -eq 0 ] || { note "S10 TLS 1.2 control exit=$secondrc out=[$second]"; return 1; }
  need_line S10 "$second" 'tlsClient|exchange|received=hello|close2=ok' || return 1
  need_present "$tmp/s10.res" 'conn0|servermax=1.1|handshake=fail' S10 || return 1
  need_present "$tmp/s10.res" 'conn1|sni=|handshake=ok|echoed=5' S10 || return 1
  note "S10|ok|$first|$second"
}

s11() {
  local port target targetrc control controlrc
  tls_start_peer echo "$tmp/s11.port" "$tmp/s11.res" 2
  wait_port "$tmp/s11.port" || setup_error "the echo fixture did not report its port"
  port="$(head -n 1 "$tmp/s11.port")"
  target="$(SSL_CERT_FILE="$CA" timeout "$WATCHDOG" "$EXE" exchange - "$port" hi 2>/dev/null)"; targetrc=$?
  local ambient="${SSL_CERT_FILE-}"
  if [ -n "$ambient" ]; then
    control="$(SSL_CERT_FILE="$ambient" timeout "$WATCHDOG" "$EXE" exchange - "$port" hi 2>/dev/null)"; controlrc=$?
  else
    control="$(env -u SSL_CERT_FILE -u SSL_CERT_DIR timeout "$WATCHDOG" "$EXE" exchange - "$port" hi 2>/dev/null)"; controlrc=$?
  fi
  tls_wait_results "$tmp/s11.res" 2 || { note "S11 fixture produced fewer than two results"; return 1; }
  stop_peer
  [ "$targetrc" -eq 0 ] || { note "S11 SSL_CERT_FILE anchor exit=$targetrc out=[$target]"; return 1; }
  need_line S11 "$target" 'tlsClient|exchange|received=hi|close2=ok' || return 1
  [ "$controlrc" -ne 0 ] || { note "S11 expected a refusal without the CA, got [$control]"; return 1; }
  need_contains S11 "$control" 'tlsClient|error=connect|' || return 1
  need_present "$tmp/s11.res" 'conn0|sni=|handshake=ok|echoed=2' S11 || return 1
  need_present "$tmp/s11.res" 'conn1|sni=|handshake=fail' S11 || return 1
  note "S11|ok|$target|$control"
}

s_read_size() {
  local port
  tls_start_peer cleanclose "$tmp/readsize.port" "$tmp/readsize.res"
  wait_port "$tmp/readsize.port" || setup_error "the cleanclose fixture did not report its port"
  port="$(head -n 1 "$tmp/readsize.port")"
  run_client readsize "$CA" "$port"
  stop_peer
  [ "$rc" -eq 0 ] || { note "--read-size exit=$rc out=[$out]"; cat "$tmp/client.err" >&2; return 1; }
  need_line --read-size "$out" \
    'tlsClient|readsize|payload=pong|chunks=2|maxChunk=2|bound=true|eof=true' || return 1
  need_result "$tmp/readsize.res" 1 'cleanclose|notify=sent' --read-size || return 1
  note "--read-size|ok|$out"
}

s12() {
  local port dir empty target targetrc control controlrc
  dir="$tmp/certs/cadir"
  empty="$tmp/certs/emptydir"
  mkdir -p "$dir" "$empty"
  cp "$CA" "$dir/ca.crt"
  openssl rehash "$dir" >/dev/null 2>&1 || { note "S12 could not hash the CA directory"; return 1; }
  tls_start_peer echo "$tmp/s12.port" "$tmp/s12.res" 2
  wait_port "$tmp/s12.port" || setup_error "the echo fixture did not report its port"
  port="$(head -n 1 "$tmp/s12.port")"
  target="$(env -u SSL_CERT_FILE SSL_CERT_DIR="$dir" timeout "$WATCHDOG" "$EXE" exchange - "$port" hi 2>/dev/null)"; targetrc=$?
  control="$(env -u SSL_CERT_FILE SSL_CERT_DIR="$empty" timeout "$WATCHDOG" "$EXE" exchange - "$port" hi 2>/dev/null)"; controlrc=$?
  tls_wait_results "$tmp/s12.res" 2 || { note "S12 fixture produced fewer than two results"; return 1; }
  stop_peer
  [ "$targetrc" -eq 0 ] || { note "S12 SSL_CERT_DIR anchor exit=$targetrc out=[$target]"; return 1; }
  need_line S12 "$target" 'tlsClient|exchange|received=hi|close2=ok' || return 1
  [ "$controlrc" -ne 0 ] || { note "S12 expected a refusal with an empty CA directory, got [$control]"; return 1; }
  need_contains S12 "$control" 'tlsClient|error=connect|' || return 1
  need_present "$tmp/s12.res" 'conn0|sni=|handshake=ok|echoed=2' S12 || return 1
  need_present "$tmp/s12.res" 'conn1|sni=|handshake=fail' S12 || return 1
  note "S12|ok|$target|$control"
}

for id in "$@"; do
  case "$id" in
    --read-size) s_read_size || failures=$((failures + 1)) ;;
    S1) s1 || failures=$((failures + 1)) ;;
    S2) s2 || failures=$((failures + 1)) ;;
    S3) s3 || failures=$((failures + 1)) ;;
    S4) s4 || failures=$((failures + 1)) ;;
    S5) s5 || failures=$((failures + 1)) ;;
    S6) s6 || failures=$((failures + 1)) ;;
    S7) s7 || failures=$((failures + 1)) ;;
    S8) s8 || failures=$((failures + 1)) ;;
    S9) s9 || failures=$((failures + 1)) ;;
    S10) s10 || failures=$((failures + 1)) ;;
    S11) s11 || failures=$((failures + 1)) ;;
    S12) s12 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected S1..S12 or --read-size" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected S1..S12 or --read-size"
fi
exit "$failures"
