#!/usr/bin/env bash
# 64-connection and multi-worker profile harness.
#
# Parameterized runner used to produce the callgrind and perf records in
# bench/results/callgrind-c275-3bd6967.txt and bench/results/profile-c275-*.txt.
# All measured server/client binaries, ports, scratch paths and loop bounds are
# arguments; the harness writes only under the supplied scratch directory.
#
# Usage:
#   c275-profile-harness-3bd6967.sh cg <label> <port> <conns> <rounds> <workers> <mode> <server> <client> <outdir>
#   c275-profile-harness-3bd6967.sh perf <label> <port> <conns> <rounds> <workers> <mode> <server> <client> <perf> <outdir>
#   c275-profile-harness-3bd6967.sh perfclient <label> <port> <conns> <rounds> <workers> <mode> <server> <client> <perf> <outdir>
#   c275-profile-harness-3bd6967.sh --help
#
# cg runs the server under valgrind --tool=callgrind with instrumentation off
# until the client phase, dumps the profile, and prints a CG| record. perf runs
# `perf record -e cpu-clock -F 999` around the server process, runs the client,
# stops perf with SIGINT, writes the full symbol report to
# <outdir>/<label>.report.txt and prints a PERF| record. perfclient runs perf
# record around the compiled client while the server runs unprofiled. A server
# argument may contain spaces for the Rust echo ceiling peer (for example
# "bench/echo-client --serve"); when mode is `server`, the server is started
# with `--serve 127.0.0.1 <port>`.
#
# Every instrumentation, dump, data-file and report step is checked. A server
# perf run accepts perf record exit 0 or a signal-stop status (130 SIGINT or
# 143 SIGTERM) after client rc=0 and requires a non-empty data file and report.
# Any failure prints PROFILE-ERROR|label=<label>|stage=<stage>|... to stderr
# with the command and context and exits nonzero.
set -u

fail() {
  local label="$1" stage="$2" detail="$3"
  printf 'PROFILE-ERROR|label=%s|stage=%s|%s\n' "$label" "$stage" "$detail" >&2
  exit 1
}

require_tool() {
  local label="$1" stage="$2" tool="$3"
  if [[ "$tool" == */* ]]; then
    [ -x "$tool" ] || fail "$label" "$stage" "command=$tool|context=tool-not-executable"
  else
    command -v "$tool" >/dev/null 2>&1 || fail "$label" "$stage" "command=$tool|context=tool-not-found"
  fi
}

validate_label() {
  local label="$1" mode="$2"
  if [ -z "$label" ] || [[ ! "$label" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ "$label" == *..* ]]; then
    fail "$label" "args" "command=c275-profile-harness-3bd6967.sh $mode <label> ...|context=invalid-label"
  fi
}

wait_port() {
  local port="$1" tries=0
  while [ "$tries" -lt 400 ]; do
    if python3 - "$port" <<'PY' 2>/dev/null
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.2)
s.close()
PY
    then return 0; fi
    tries=$((tries + 1))
    sleep 0.05
  done
  return 1
}

loadavg() { cut -d' ' -f1-3 /proc/loadavg; }

usage() {
  cat <<'EOF'
64-connection and multi-worker profile harness.

Usage:
  c275-profile-harness-3bd6967.sh cg <label> <port> <conns> <rounds> <workers> <mode> <server> <client> <outdir>
  c275-profile-harness-3bd6967.sh perf <label> <port> <conns> <rounds> <workers> <mode> <server> <client> <perf> <outdir>
  c275-profile-harness-3bd6967.sh perfclient <label> <port> <conns> <rounds> <workers> <mode> <server> <client> <perf> <outdir>
  c275-profile-harness-3bd6967.sh --help

cg writes <outdir>/<label>.cg and prints a CG| record.
perf writes <outdir>/<label>.data and the full symbol report
<outdir>/<label>.report.txt, and prints a PERF| record.
perfclient profiles the client and writes the same data and report files,
printing a PERFCLIENT| record.
EOF
}

server_args_for() {
  local port="$1" mode="$2" workers="$3" server="$4"
  local -a srv=()
  read -r -a srv <<< "$server"
  if [ "$mode" = "server" ] || printf '%s\n' "${srv[@]}" | grep -qx -- '--serve'; then
    if ! printf '%s\n' "${srv[@]}" | grep -qx -- '--serve'; then
      srv+=(--serve)
    fi
    srv+=("127.0.0.1" "$port")
  else
    srv+=("$port" "$mode")
    if [ "$workers" != "0" ]; then
      srv+=(--workers "$workers")
    fi
  fi
  printf '%s\n' "${srv[@]}"
}

write_report() {
  local label="$1" perf="$2" data="$3" outdir="$4"
  local report="$outdir/$label.report.txt"
  local rerr="$outdir/$label.report.err"
  local report_cmd="$perf report --stdio --no-children --percent-limit 0 --sort symbol -i $data"
  "$perf" report --stdio --no-children --percent-limit 0 --sort symbol -i "$data" \
    > "$report" 2> "$rerr"
  local rrc=$?
  if [ "$rrc" -ne 0 ]; then
    fail "$label" "perf-report" "command=$report_cmd|context=report-rc=$rrc|stderr=$(tr '\n' ' ' < "$rerr")"
  fi
  if [ ! -s "$report" ]; then
    fail "$label" "perf-report" "command=$report_cmd|context=missing-or-empty-report=$report"
  fi
  rm -f "$rerr"
}

cmd="${1:-help}"
[ "$cmd" = "--help" ] || [ "$cmd" = "-h" ] || [ "$cmd" = "help" ] && { usage; exit 0; }
shift || true
case "$cmd" in
  cg)
    label="${1:-}"; port="${2:-}"; conns="${3:-}"; rounds="${4:-}"; workers="${5:-}"
    mode="${6:-}"; server="${7:-}"; client="${8:-}"; outdir="${9:-}"
    validate_label "$label" "$cmd"
    [ -n "$label" ] && [ -n "$port" ] && [ -n "$conns" ] && [ -n "$rounds" ] &&
      [ -n "$workers" ] && [ -n "$mode" ] && [ -n "$server" ] && [ -n "$client" ] &&
      [ -n "$outdir" ] || { echo "usage: $0 cg label port conns rounds workers mode server client outdir" >&2; exit 2; }
    mkdir -p "$outdir" || fail "$label" "mkdir" "command=mkdir -p $outdir|context=outdir-create-failed"
    require_tool "$label" "valgrind" valgrind
    require_tool "$label" "callgrind_control" callgrind_control
    out="$outdir/$label.cg"
    rm -f "$out"*
    mapfile -t srv < <(server_args_for "$port" "$mode" "$workers" "$server")
    server_cmd="valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=$out ${srv[*]}"
    lb="$(loadavg)"
    start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes \
      --callgrind-out-file="$out" "${srv[@]}" \
      > "$outdir/$label.server.log" 2>&1 &
    pid=$!
    if ! wait_port "$port"; then
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "wait-port" "command=$server_cmd|context=server-not-ready|log=$outdir/$label.server.log"
    fi
    sleep 0.2
    if ! callgrind_control -i on "$pid" >/dev/null 2>&1; then
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "callgrind-control-on" "command=callgrind_control -i on $pid|context=instrumentation-on-failed|server=$server_cmd"
    fi
    cout="$(timeout 900 "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 2>&1)"
    crc=$?
    if [ "$crc" -ne 0 ]; then
      callgrind_control -i off "$pid" >/dev/null 2>&1 || true
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "client" "command=$client 127.0.0.1 $port $conns $rounds 1024|context=client-rc=$crc|output=$cout"
    fi
    if ! callgrind_control -i off "$pid" >/dev/null 2>&1; then
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "callgrind-control-off" "command=callgrind_control -i off $pid|context=instrumentation-off-failed|server=$server_cmd"
    fi
    sleep 0.1
    if ! callgrind_control --dump="$label" "$pid" >/dev/null 2>&1; then
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "callgrind-dump" "command=callgrind_control --dump=$label $pid|context=dump-failed|server=$server_cmd"
    fi
    sleep 0.2
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    dump_ok=0
    for f in "$out" "$out".*; do
      if [ -s "$f" ]; then dump_ok=1; fi
    done
    if [ "$dump_ok" -ne 1 ]; then
      fail "$label" "dump-file" "command=$server_cmd|context=no-nonempty-dump-under=$outdir"
    fi
    la="$(loadavg)"
    end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "CG|label=$label|port=$port|conns=$conns|rounds=$rounds|workers=$workers|mode=$mode|server=$server|client=$client|start=$start|end=$end|loadBefore=$lb|loadAfter=$la|client_rc=$crc|client=$cout"
    ls -l "$out"* 2>&1
    exit 0
    ;;
  perf)
    label="${1:-}"; port="${2:-}"; conns="${3:-}"; rounds="${4:-}"; workers="${5:-}"
    mode="${6:-}"; server="${7:-}"; client="${8:-}"; perf="${9:-}"; outdir="${10:-}"
    validate_label "$label" "$cmd"
    [ -n "$label" ] && [ -n "$port" ] && [ -n "$conns" ] && [ -n "$rounds" ] &&
      [ -n "$workers" ] && [ -n "$mode" ] && [ -n "$server" ] && [ -n "$client" ] &&
      [ -n "$perf" ] && [ -n "$outdir" ] || { echo "usage: $0 perf label port conns rounds workers mode server client perf outdir" >&2; exit 2; }
    mkdir -p "$outdir" || fail "$label" "mkdir" "command=mkdir -p $outdir|context=outdir-create-failed"
    require_tool "$label" "perf" "$perf"
    data="$outdir/$label.data"
    report="$outdir/$label.report.txt"
    rm -f "$data" "$report" "$outdir/$label.report.err"
    mapfile -t srv < <(server_args_for "$port" "$mode" "$workers" "$server")
    server_cmd="${srv[*]}"
    lb="$(loadavg)"
    start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    "$perf" record -e cpu-clock -F 999 -o "$data" -- "${srv[@]}" \
      > "$outdir/$label.server.log" 2>&1 &
    pid=$!
    if ! wait_port "$port"; then
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "wait-port" "command=$perf record -e cpu-clock -F 999 -o $data -- $server_cmd|context=server-not-ready|log=$outdir/$label.server.log"
    fi
    sleep 0.2
    cout="$(timeout 300 "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 2>&1)"
    crc=$?
    if [ "$crc" -ne 0 ]; then
      kill -INT "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
      fail "$label" "client" "command=$client 127.0.0.1 $port $conns $rounds 1024|context=client-rc=$crc|output=$cout"
    fi
    kill -INT "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    prc=$?
    case "$prc" in
      0 | 130 | 143) ;;
      *)
        fail "$label" "perf-record" "command=$perf record -e cpu-clock -F 999 -o $data -- $server_cmd|context=perf-record-rc=$prc|log=$outdir/$label.server.log"
        ;;
    esac
    sleep 0.2
    if [ ! -s "$data" ]; then
      fail "$label" "perf-data" "command=$perf record -e cpu-clock -F 999 -o $data -- $server_cmd|context=missing-or-empty-data"
    fi
    write_report "$label" "$perf" "$data" "$outdir"
    la="$(loadavg)"
    end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "PERF|label=$label|port=$port|conns=$conns|rounds=$rounds|workers=$workers|mode=$mode|server=$server|client=$client|perf=$perf|start=$start|end=$end|loadBefore=$lb|loadAfter=$la|client_rc=$crc|perf_rc=$prc|client=$cout"
    head -20 "$report"
    exit 0
    ;;
  perfclient)
    label="${1:-}"; port="${2:-}"; conns="${3:-}"; rounds="${4:-}"; workers="${5:-}"
    mode="${6:-}"; server="${7:-}"; client="${8:-}"; perf="${9:-}"; outdir="${10:-}"
    validate_label "$label" "$cmd"
    [ -n "$label" ] && [ -n "$port" ] && [ -n "$conns" ] && [ -n "$rounds" ] &&
      [ -n "$workers" ] && [ -n "$mode" ] && [ -n "$server" ] && [ -n "$client" ] &&
      [ -n "$perf" ] && [ -n "$outdir" ] || { echo "usage: $0 perfclient label port conns rounds workers mode server client perf outdir" >&2; exit 2; }
    mkdir -p "$outdir" || fail "$label" "mkdir" "command=mkdir -p $outdir|context=outdir-create-failed"
    require_tool "$label" "perf" "$perf"
    data="$outdir/$label.data"
    report="$outdir/$label.report.txt"
    rm -f "$data" "$report" "$outdir/$label.report.err"
    mapfile -t srv < <(server_args_for "$port" "$mode" "$workers" "$server")
    server_cmd="${srv[*]}"
    lb="$(loadavg)"
    start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    "${srv[@]}" > "$outdir/$label.server.log" 2>&1 &
    spid=$!
    if ! wait_port "$port"; then
      kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
      fail "$label" "wait-port" "command=$server_cmd|context=server-not-ready|log=$outdir/$label.server.log"
    fi
    sleep 0.2
    "$perf" record -e cpu-clock -F 999 -o "$data" -- "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 \
      > "$outdir/$label.client.log" 2>&1
    crc=$?
    if [ "$crc" -ne 0 ]; then
      kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
      fail "$label" "perf-client" "command=$perf record -e cpu-clock -F 999 -o $data -- $client 127.0.0.1 $port $conns $rounds 1024|context=perf-client-rc=$crc|log=$outdir/$label.client.log"
    fi
    kill "$spid" 2>/dev/null
    wait "$spid" 2>/dev/null
    if [ ! -s "$data" ]; then
      fail "$label" "perf-data" "command=$perf record -e cpu-clock -F 999 -o $data -- $client 127.0.0.1 $port $conns $rounds 1024|context=missing-or-empty-data"
    fi
    write_report "$label" "$perf" "$data" "$outdir"
    la="$(loadavg)"
    end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cout="$(grep -m1 '^client|' "$outdir/$label.client.log" || true)"
    echo "PERFCLIENT|label=$label|port=$port|conns=$conns|rounds=$rounds|workers=$workers|mode=$mode|server=$server|client=$client|perf=$perf|start=$start|end=$end|loadBefore=$lb|loadAfter=$la|client_rc=$crc|client=$cout"
    head -20 "$report"
    exit 0
    ;;
  *) usage >&2; exit 2 ;;
esac
