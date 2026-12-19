#!/usr/bin/env bash
# L256 lock/executor hot-path measurement harness.
#
# Parameterized copy of the external scratch runners used to produce the raw
# records in bench/results/lock-hotpath-14a0ea4.txt and
# bench/results/campaign-lock-hotpath-14a0ea4.md. All measured server/client
# binaries, ports, scratch paths and loop bounds are arguments; the script
# creates no files in the repository.
#
# Subcommands (run from anywhere with bash):
#   callgrind <label> <port> <conns> <rounds> <server-bin> <workers> <outfile> <client>
#       Runs callgrind with --instr-atstart=no, instruments only the client
#       phase, dumps <outfile>.1 with callgrind_control and prints the label,
#       load, client record and dumped files.
#   perf <label> <port> <server-bin> <workers> <conns> <rounds> <outdir> <perf-bin> <client>
#       Runs software cpu-clock perf record around the server, runs the client,
#       stops perf with SIGINT, writes <outdir>/<label>.report.txt and prints
#       the label, load and client record.
#   paired <workers> <conns> <rounds> <cycles> <port0> <base-bin> <head-bin> <client>
#       Runs alternating base/head arms with fresh servers, one cycle order
#       base-head then head-base, and prints pair|, paircycle|, pairrun| lines.
#   wake <workers> <reps> <port0> <base-bin> <head-bin> <client>
#       Runs alternating base/head 1-connection x 2000-round echo sanity arms
#       and prints wake| lines with load and the client record.
#   help
set -u

wait_port() {
  local port="$1" tries=0
  while [ "$tries" -lt 300 ]; do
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

loadavg() { cat /proc/loadavg; }

cmd="${1:-help}"
shift || true
case "$cmd" in
  callgrind)
    label="${1:-}"; port="${2:-}"; conns="${3:-}"; rounds="${4:-}"; server="${5:-}"
    workers="${6:-}"; outfile="${7:-}"; client="${8:-/tmp/echo-client}"
    if [ -z "$label" ] || [ -z "$port" ] || [ -z "$conns" ] || [ -z "$rounds" ] ||
       [ -z "$server" ] || [ -z "$workers" ] || [ -z "$outfile" ]; then
      echo "usage: $0 callgrind <label> <port> <conns> <rounds> <server-bin> <workers> <outfile> [client]" >&2
      exit 2
    fi
    rm -f "${outfile}"*
    load_before="$(loadavg)"
    valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes \
      --callgrind-out-file="$outfile" "$server" "$port" async --workers "$workers" \
      > "${outfile}.server.log" 2>&1 &
    pid=$!
    if ! wait_port "$port"; then
      echo "SETUP server not ready $label"
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      exit 2
    fi
    sleep 0.2
    callgrind_control -i on "$pid" >/dev/null
    client_out="$(timeout 240 "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 2>&1)"
    client_rc=$?
    callgrind_control -i off "$pid" >/dev/null
    sleep 0.1
    callgrind_control --dump="$label" "$pid" >/dev/null
    sleep 0.2
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    load_after="$(loadavg)"
    echo "label=$label port=$port conns=$conns rounds=$rounds workers=$workers bin=$server loadBefore=[$load_before] loadAfter=[$load_after] client_rc=$client_rc client=[$client_out]"
    ls -l "${outfile}"* 2>&1
    [ "$client_rc" -eq 0 ]
    ;;
  perf)
    label="${1:-}"; port="${2:-}"; server="${3:-}"; workers="${4:-}"
    conns="${5:-}"; rounds="${6:-}"; outdir="${7:-}"; perfbin="${8:-}"
    client="${9:-/tmp/echo-client}"
    if [ -z "$label" ] || [ -z "$port" ] || [ -z "$server" ] || [ -z "$workers" ] ||
       [ -z "$conns" ] || [ -z "$rounds" ] || [ -z "$outdir" ] || [ -z "$perfbin" ]; then
      echo "usage: $0 perf <label> <port> <server-bin> <workers> <conns> <rounds> <outdir> <perf-bin> [client]" >&2
      exit 2
    fi
    mkdir -p "$outdir"
    data="$outdir/$label.data"
    rm -f "$data"
    load_before="$(loadavg)"
    "$perfbin" record -e cpu-clock -F 999 -o "$data" -- "$server" "$port" async --workers "$workers" \
      > "$outdir/$label.server.log" 2>&1 &
    pid=$!
    if ! wait_port "$port"; then
      echo "SETUP not ready $label"
      kill "$pid" 2>/dev/null
      exit 2
    fi
    sleep 0.2
    client_out="$(timeout 240 "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 2>&1)"
    client_rc=$?
    kill -INT "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    perf_rc=$?
    sleep 0.2
    load_after="$(loadavg)"
    report="$outdir/$label.report.txt"
    "$perfbin" report --stdio --percent-limit 0.5 -i "$data" > "$report" 2>&1
    echo "label=$label bin=$server workers=$workers conns=$conns rounds=$rounds client_rc=$client_rc perf_rc=$perf_rc loadBefore=[$load_before] loadAfter=[$load_after] client=[$client_out]"
    ;;
  paired)
    workers="${1:-}"; conns="${2:-}"; rounds="${3:-}"; cycles="${4:-}"; p="${5:-}"
    basebin="${6:-}"; headbin="${7:-}"; client="${8:-/tmp/echo-client}"
    if [ -z "$workers" ] || [ -z "$conns" ] || [ -z "$rounds" ] || [ -z "$cycles" ] ||
       [ -z "$p" ] || [ -z "$basebin" ] || [ -z "$headbin" ]; then
      echo "usage: $0 paired <workers> <conns> <rounds> <cycles> <port0> <base-bin> <head-bin> [client]" >&2
      exit 2
    fi
    run_paired_arm() {
      local cycle="$1" order="$2" side="$3" port="$4" bin="$5"
      local lb la out rc pid
      lb="$(loadavg)"
      "$bin" "$port" async --workers "$workers" > "/tmp/lock-hotpath-paired-${side}-${port}.log" 2>&1 &
      pid=$!
      if ! wait_port "$port"; then
        echo "SETUP not ready $side port $port"
        kill "$pid" 2>/dev/null
        return 2
      fi
      sleep 0.1
      out="$(timeout 240 "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 2>&1)"
      rc=$?
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      la="$(loadavg)"
      echo "pair|mode=async|workers=$workers|conns=$conns|rounds=$rounds|i=$cycle|order=$order|side=$side|loadBefore=$lb|loadAfter=$la|rc=$rc|client=$out"
    }
    mode=async
    echo "pairrun|mode=$mode|workers=$workers|conns=$conns|rounds=$rounds|cycles=$cycles|start=$(date -u +%Y-%m-%dT%H:%M:%SZ)|load=$(loadavg)"
    for (( c=1; c<=cycles; c++ )); do
      if (( c % 2 == 1 )); then order="base-head"; sides="base head"; else order="head-base"; sides="head base"; fi
      base_rps=""; head_rps=""
      for side in $sides; do
        bin="$basebin"; [ "$side" = "head" ] && bin="$headbin"
        line="$(run_paired_arm "$c" "$order" "$side" "$p" "$bin")" || { echo "$line"; exit 2; }
        echo "$line"
        rps="$(sed -n 's/.*client=client|rounds=[0-9]*|elapsedUs=[0-9]*|rps=\([0-9.]*\).*/\1/p' <<< "$line")"
        if [ "$side" = "base" ]; then base_rps="$rps"; else head_rps="$rps"; fi
        p=$((p + 1))
      done
      ratio="$(awk -v h="$head_rps" -v b="$base_rps" 'BEGIN { if (b + 0 > 0) printf "%.4f", h / b; else printf "na" }')"
      echo "paircycle|mode=$mode|workers=$workers|conns=$conns|rounds=$rounds|i=$c|order=$order|baseRps=$base_rps|headRps=$head_rps|headOverBase=$ratio"
    done
    echo "pairrun|mode=$mode|workers=$workers|conns=$conns|rounds=$rounds|end=$(date -u +%Y-%m-%dT%H:%M:%SZ)|load=$(loadavg)"
    ;;
  wake)
    workers="${1:-}"; reps="${2:-}"; p="${3:-}"; basebin="${4:-}"; headbin="${5:-}"
    client="${6:-/tmp/echo-client}"
    if [ -z "$workers" ] || [ -z "$reps" ] || [ -z "$p" ] || [ -z "$basebin" ] || [ -z "$headbin" ]; then
      echo "usage: $0 wake <workers> <reps> <port0> <base-bin> <head-bin> [client]" >&2
      exit 2
    fi
    run_wake_arm() {
      local side="$1" rep="$2" port="$3" bin="$4"
      local lb la out rc pid
      lb="$(loadavg)"
      "$bin" "$port" async --workers "$workers" > "/tmp/lock-hotpath-wake-${side}-${port}.log" 2>&1 &
      pid=$!
      if ! wait_port "$port"; then
        echo "SETUP not ready $side $port"
        kill "$pid" 2>/dev/null
        return 2
      fi
      sleep 0.1
      out="$(timeout 60 "$client" 127.0.0.1 "$port" 1 2000 1024 2>&1)"
      rc=$?
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      la="$(loadavg)"
      echo "wake|workers=$workers|side=$side|rep=$rep|loadBefore=$lb|loadAfter=$la|rc=$rc|client=$out"
    }
    echo "wakerun|workers=$workers|reps=$reps|start=$(date -u +%Y-%m-%dT%H:%M:%SZ)|load=$(loadavg)"
    for (( rep=1; rep<=reps; rep++ )); do
      if (( rep % 2 == 1 )); then sides="base head"; else sides="head base"; fi
      for side in $sides; do
        bin="$basebin"; [ "$side" = "head" ] && bin="$headbin"
        run_wake_arm "$side" "$rep" "$p" "$bin" || exit 2
        p=$((p + 1))
      done
    done
    echo "wakerun|workers=$workers|reps=$reps|end=$(date -u +%Y-%m-%dT%H:%M:%SZ)|load=$(loadavg)"
    ;;
  help|-h|--help)
    sed -n '1,35p' "${BASH_SOURCE[0]}"
    ;;
  *)
    echo "usage: $0 callgrind|perf|paired|wake|help ..." >&2
    exit 2
    ;;
esac
