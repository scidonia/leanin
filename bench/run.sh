#!/usr/bin/env bash
#
# Standing external performance benchmark: paired, interleaved LeanIn vs Node, Tokio and
# client-ceiling echo sessions.
#
# One invocation runs ROUNDS cycles of A (leanin, mode cycling async/cps/vm), B (node), C (tokio)
# and D (client-ceiling control), all on loopback by default, recording per-session round-trips
# per second and host load averages, and printing a ratio for each session pair whose two sides
# completed. It is a measurement instrument: records are printed, not asserted. Exit status is
# nonzero only on setup/contract failure, where the incomplete or unpaired session is named after
# all records have been printed.
#
# Usage, from the repository root:
#   nix develop -c bash bench/run.sh [--client compiled|python]
#   nix develop -c bash bench/run.sh --server-host HOST [--client compiled|python]   (load generator)
#   nix develop -c bash bench/run.sh --serve [--bind-host HOST]                      (server-only)
#   nix develop -c bash bench/run.sh --help
#
# Two-step remote load-generator invocation:
#   1. On the server host, start the persistent peers and wait for the serve record:
#        nix develop -c bash bench/run.sh --serve --bind-host 0.0.0.0
#      It prints one line and keeps running until SIGTERM or SIGINT:
#        serve|host=<bind>|ports=<async>,<cps>,<vm>,<node>,<tokio>,<ceiling>|commit=<rev>
#      LeanIn's defuncEcho binds loopback only, so a remote LeanIn peer needs forwarding on the
#      server host; node, tokio and the ceiling peer listen on --bind-host.
#   2. On the load-generator host, connect to the already-listening peers:
#        nix develop -c bash bench/run.sh --server-host <host> [--client compiled|python]
#      This launches no servers, performs no local peer build or node check, and only needs the
#      selected load client (bench/echo-client or python3).
#
# Environment knobs: ROUNDS (cycles, default 3), CONNS (8), REQS (10000), PAYLOAD (1024 bytes),
# BUILD=1 (rebuild defuncEcho, compiled client and Tokio peer), LEAN_PORT (8391), NODE_PORT (8392),
# TOKIO_PORT (8393), CEILING_PORT (8394), LEAN_CPS_PORT (8395), LEAN_VM_PORT (8396),
# CLIENT_TIMEOUT (120 s), CLIENT=compiled|python (flag --client overrides), SERVER_HOST (external
# host when set; same as --server-host), BIND_HOST=0.0.0.0 (for --serve), NODE_KILL=1 (contract
# self-check: kills the first node server once it listens, forcing the unpaired-run failure path
# that the session contract must name and fail on; local mode only).

set -uo pipefail

ROUNDS="${ROUNDS:-3}"
CONNS="${CONNS:-8}"
REQS="${REQS:-10000}"
PAYLOAD="${PAYLOAD:-1024}"
BUILD="${BUILD:-0}"
LEAN_PORT="${LEAN_PORT:-8391}"
NODE_PORT="${NODE_PORT:-8392}"
TOKIO_PORT="${TOKIO_PORT:-8393}"
CEILING_PORT="${CEILING_PORT:-8394}"
LEAN_CPS_PORT="${LEAN_CPS_PORT:-8395}"
LEAN_VM_PORT="${LEAN_VM_PORT:-8396}"
CLIENT_TIMEOUT="${CLIENT_TIMEOUT:-120}"
MODES=(async cps vm)

client_choice="${CLIENT:-compiled}"
serve_mode=0
server_host="${SERVER_HOST:-}"
bind_host="${BIND_HOST:-0.0.0.0}"

bad_arg() {
  printf 'setup-error|bad-argument|arg=%s\n' "$1" >&2
  exit 2
}

usage() {
  cat <<'EOF'
Usage: bench/run.sh [options]

  --client compiled|python   select the load client (default: compiled; overrides CLIENT)
  --server-host HOST         external load-generator mode: peers already listen on HOST
  --serve                    server-only mode: start all six peers and wait for SIGTERM/SIGINT
  --bind-host HOST           bind host for --serve (default: 0.0.0.0)
  --help                     print this usage

Local mode (no --serve, no --server-host/SERVER_HOST) launches and kills each peer per session on
loopback. In --server-host mode no local server is launched and the selected client connects to
HOST. In --serve mode the serve record is:
  serve|host=<bind>|ports=<async>,<cps>,<vm>,<node>,<tokio>,<ceiling>|commit=<rev>
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
  --server-host)
    [ "$#" -ge 2 ] || bad_arg "$1"
    [ -n "$2" ] || bad_arg "$1"
    server_host="$2"
    shift 2
    ;;
  --server-host=*)
    server_host="${1#*=}"
    [ -n "$server_host" ] || bad_arg "--server-host"
    shift
    ;;
  --client)
    [ "$#" -ge 2 ] || bad_arg "$1"
    client_choice="$2"
    shift 2
    ;;
  --client=*)
    client_choice="${1#*=}"
    shift
    ;;
  --serve)
    serve_mode=1
    shift
    ;;
  --bind-host)
    [ "$#" -ge 2 ] || bad_arg "$1"
    [ -n "$2" ] || bad_arg "$1"
    bind_host="$2"
    shift 2
    ;;
  --bind-host=*)
    bind_host="${1#*=}"
    [ -n "$bind_host" ] || bad_arg "--bind-host"
    shift
    ;;
  --help | -h)
    usage
    exit 0
    ;;
  *)
    bad_arg "$1"
    ;;
  esac
done

if [ "$serve_mode" = "1" ] && [ -n "$server_host" ]; then
  bad_arg "--serve"
fi

case "$client_choice" in
compiled | python) ;;
*)
  printf 'setup-error|bad-argument|arg=--client|value=%s\n' "$client_choice" >&2
  exit 2
  ;;
esac

if [ -z "$bind_host" ]; then
  bad_arg "--bind-host"
fi

if ! [[ $ROUNDS =~ ^[0-9]+$ ]] || [ "$ROUNDS" -lt 1 ] ||
  ! [[ $CONNS =~ ^[0-9]+$ ]] || [ "$CONNS" -lt 1 ] ||
  ! [[ $REQS =~ ^[0-9]+$ ]] || [ "$REQS" -lt 1 ] ||
  ! [[ $PAYLOAD =~ ^[0-9]+$ ]] || [ "$PAYLOAD" -lt 1 ]; then
  printf 'setup-error|bad-parameters|rounds=%s|conns=%s|reqs=%s|payload=%s\n' \
    "$ROUNDS" "$CONNS" "$REQS" "$PAYLOAD" >&2
  exit 2
fi

port_names=(LEAN_PORT LEAN_CPS_PORT LEAN_VM_PORT NODE_PORT TOKIO_PORT CEILING_PORT)
port_nums=()
for port_var in "${port_names[@]}"; do
  port_val="${!port_var}"
  if ! [[ $port_val =~ ^[0-9]+$ ]] || [ "$port_val" -lt 1 ] || [ "$port_val" -gt 65535 ]; then
    printf 'setup-error|bad-parameters|param=%s|value=%s\n' "$port_var" "$port_val" >&2
    exit 2
  fi
  port_nums+=("$((10#$port_val))")
done
for ((i = 0; i < ${#port_names[@]}; i++)); do
  for ((j = i + 1; j < ${#port_names[@]}; j++)); do
    if [ "${port_nums[$i]}" -eq "${port_nums[$j]}" ]; then
      printf 'setup-error|duplicate-ports|port=%s|vars=%s,%s\n' \
        "${port_nums[$i]}" "${port_names[$i]}" "${port_names[$j]}" >&2
      exit 2
    fi
  done
done

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root" || {
  printf 'setup-error|cannot-enter|path=%s\n' "$root" >&2
  exit 2
}

tokio_bin="$root/bench/echo-tokio/target/release/echo-tokio"

tmpdir="$(mktemp -d)"
active_pid=""
serve_pids=()
# shellcheck disable=SC2329 # invoked through the EXIT/INT/TERM traps below
cleanup() {
  if [ -n "${active_pid:-}" ]; then
    kill "$active_pid" 2>/dev/null || true
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
  fi
  if [ "${#serve_pids[@]}" -gt 0 ]; then
    local pid
    for pid in "${serve_pids[@]}"; do
      kill "$pid" 2>/dev/null || true
    done
    for pid in "${serve_pids[@]}"; do
      wait "$pid" 2>/dev/null || true
    done
    serve_pids=()
  fi
  if [ -n "${tmpdir:-}" ]; then
    rm -rf "$tmpdir"
    tmpdir=""
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM HUP

port_open() { # <host> <port>
  (exec 3<>"/dev/tcp/$1/$2") 2>/dev/null
}

emit_line() {
  printf '%s\n' "$1" | cat
}

sanitize() {
  tr '\n|' ' /'
}

float_lt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(b < a) }'
}

detect_node() {
  local node_raw node_major
  node_display="absent"
  node_ok=0
  if command -v node >/dev/null 2>&1; then
    node_raw="$(node --version 2>/dev/null || true)"
    node_display="${node_raw:-unknown}"
    node_major="${node_raw#v}"
    node_major="${node_major%%.*}"
    case "$node_major" in
    '' | *[!0-9]*) node_ok=0 ;;
    *)
      if [ "$node_major" -ge 18 ]; then
        node_ok=1
      fi
      ;;
    esac
  fi
}

detect_tokio_version() {
  tokio_display="1.54.2"
  if [ -x "$tokio_bin" ]; then
    local raw parsed
    raw="$("$tokio_bin" --version 2>/dev/null || true)"
    parsed="$(printf '%s\n' "$raw" | sed -n 's/.*tokio \([^)]*\).*/\1/p')"
    if [ -n "$parsed" ]; then
      tokio_display="$parsed"
    fi
  fi
}

ensure_defunc_echo() {
  if [ ! -x "$root/.lake/build/bin/defuncEcho" ] || [ "$BUILD" = "1" ]; then
    if ! nix develop -c lake build defuncEcho >&2; then
      printf 'setup-error|build-failed|target=defuncEcho\n' >&2
      exit 2
    fi
  fi
  if [ ! -x "$root/.lake/build/bin/defuncEcho" ]; then
    printf 'setup-error|missing-binary|path=.lake/build/bin/defuncEcho\n' >&2
    exit 2
  fi
}

ensure_compiled_client() {
  if [ ! -x "$root/bench/echo-client" ] || [ "$BUILD" = "1" ]; then
    if ! command -v rustc >/dev/null 2>&1; then
      printf 'setup-error|missing-tool|tool=rustc\n' >&2
      exit 2
    fi
    if ! rustc -O "$root/bench/echo-client.rs" -o "$root/bench/echo-client" >&2; then
      printf 'setup-error|build-failed|target=echo-client\n' >&2
      exit 2
    fi
  fi
  if [ ! -x "$root/bench/echo-client" ]; then
    printf 'setup-error|missing-binary|path=bench/echo-client\n' >&2
    exit 2
  fi
}

ensure_tokio_peer() {
  if [ ! -x "$tokio_bin" ] || [ "$BUILD" = "1" ]; then
    if ! command -v cargo >/dev/null 2>&1; then
      printf 'setup-error|missing-tool|tool=cargo\n' >&2
      exit 2
    fi
    if ! cargo build --release --manifest-path "$root/bench/echo-tokio/Cargo.toml" >&2; then
      printf 'setup-error|build-failed|target=echo-tokio\n' >&2
      exit 2
    fi
  fi
  if [ ! -x "$tokio_bin" ]; then
    printf 'setup-error|missing-binary|path=bench/echo-tokio/target/release/echo-tokio\n' >&2
    exit 2
  fi
}

ensure_python_client() {
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'setup-error|missing-tool|tool=python3\n' >&2
    exit 2
  fi
}

check_ports_free() {
  local port
  for port in "$LEAN_PORT" "$LEAN_CPS_PORT" "$LEAN_VM_PORT" "$NODE_PORT" "$TOKIO_PORT" "$CEILING_PORT"; do
    if port_open 127.0.0.1 "$port"; then
      printf 'setup-error|port-in-use|port=%s\n' "$port" >&2
      exit 2
    fi
  done
}

start_serve_peer() { # <logname> <command...>
  local name="$1"
  shift
  "$@" >"$tmpdir/serve-${name}.log" 2>&1 &
  serve_pids+=("$!")
}

run_session() { # <i> <arm> <kind: leanin|node|tokio|ceiling> <leanin-mode>
  local i="$1" arm="$2" kind="$3" lean_mode="$4"
  local port peer mode_field server_log load_before load_after
  local ready=0 try client_status=125
  local expected=$((CONNS * REQS))
  local client_out="$tmpdir/client-${arm}-${i}.out"
  local client_err="$tmpdir/client-${arm}-${i}.err"
  local client_count=0 client_line="" c_rounds="" c_rps="" complete=0 detail

  case "$arm" in
  A)
    peer="leanin"
    mode_field="$lean_mode"
    case "$lean_mode" in
    async) port="$LEAN_PORT" ;;
    cps) port="$LEAN_CPS_PORT" ;;
    vm) port="$LEAN_VM_PORT" ;;
    *)
      printf 'setup-error|bad-mode|mode=%s\n' "$lean_mode" >&2
      exit 2
      ;;
    esac
    ;;
  B)
    peer="node"
    mode_field="node"
    port="$NODE_PORT"
    ;;
  C)
    peer="tokio"
    mode_field="tokio"
    port="$TOKIO_PORT"
    ;;
  D)
    peer="ceiling"
    mode_field="ceiling"
    port="$CEILING_PORT"
    ;;
  *)
    printf 'setup-error|bad-arm|arm=%s\n' "$arm" >&2
    exit 2
    ;;
  esac
  server_log="$tmpdir/server-${arm}-${i}.log"
  load_before="$(cut -d' ' -f1-3 /proc/loadavg)"

  if [ -z "$server_host" ]; then
    case "$kind" in
    leanin)
      "$root/bench/echo-lean" "$port" "$lean_mode" >"$server_log" 2>&1 &
      ;;
    node)
      node "$root/bench/echo-node.js" "$port" 127.0.0.1 >"$server_log" 2>&1 &
      ;;
    tokio)
      "$tokio_bin" "$port" 127.0.0.1 >"$server_log" 2>&1 &
      ;;
    ceiling)
      "$root/bench/echo-client" --serve 127.0.0.1 "$port" >"$server_log" 2>&1 &
      ;;
    esac
    active_pid=$!
  fi

  for ((try = 0; try < 200; try++)); do
    if port_open "$connect_host" "$port"; then
      ready=1
      break
    fi
    if [ -n "${active_pid:-}" ] && ! kill -0 "$active_pid" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done

  if [ -z "$server_host" ] && [ "$arm" = "B" ] && [ "${NODE_KILL:-0}" = "1" ] && [ "$i" = "1" ] && [ "$ready" = "1" ]; then
    printf 'forced-kill|i=%s|arm=%s|mode=%s\n' "$i" "$arm" "$mode_field" >&2
    kill "$active_pid" 2>/dev/null || true
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
  fi

  if [ "$ready" = "1" ]; then
    if [ "$client_choice" = "python" ]; then
      timeout -k 5 "$CLIENT_TIMEOUT" python3 "$root/bench/echo-client.py" \
        "$connect_host" "$port" "$CONNS" "$REQS" "$PAYLOAD" \
        >"$client_out" 2>"$client_err"
    else
      timeout -k 5 "$CLIENT_TIMEOUT" "$root/bench/echo-client" \
        "$connect_host" "$port" "$CONNS" "$REQS" "$PAYLOAD" \
        >"$client_out" 2>"$client_err"
    fi
    client_status=$?
  fi

  if [ -n "${active_pid:-}" ]; then
    kill "$active_pid" 2>/dev/null || true
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
  fi
  load_after="$(cut -d' ' -f1-3 /proc/loadavg)"

  if [ -f "$client_out" ]; then
    client_count="$(grep -c '^client|' "$client_out" || true)"
    client_line="$(grep -m1 '^client|' "$client_out" || true)"
  fi
  if [ "$ready" = "1" ] && [ "$client_status" -eq 0 ] && [ "$client_count" -eq 1 ] &&
    [[ $client_line =~ ^client\|rounds=([0-9]+)\|elapsedUs=([0-9]+)\|rps=([0-9]+(\.[0-9]+)?)$ ]]; then
    c_rounds="${BASH_REMATCH[1]}"
    c_rps="${BASH_REMATCH[3]}"
    if [ "$c_rounds" -eq "$expected" ]; then
      complete=1
    fi
  fi

  if [ "$complete" = "1" ]; then
    printf 'session|i=%s|arm=%s|mode=%s|peer=%s|client=%s|rounds=%s|rps=%s|loadBefore=%s|loadAfter=%s\n' \
      "$i" "$arm" "$mode_field" "$peer" "$client_choice" "$c_rounds" "$c_rps" "$load_before" "$load_after"
    if [ "$arm" = "A" ]; then
      a_complete[i]=1
      a_mode[i]="$lean_mode"
      a_rps[i]="$c_rps"
    elif [ "$arm" = "B" ]; then
      b_complete[i]=1
      b_rps[i]="$c_rps"
    elif [ "$arm" = "C" ]; then
      tokio_complete[i]=1
      tokio_rps_val[i]="$c_rps"
    else
      ceiling_complete[i]=1
      ceiling_rps_val[i]="$c_rps"
    fi
  else
    detail="ready=$ready clientStatus=$client_status expectedRounds=$expected observedClientRounds=${c_rounds:-0} clientLine=[$client_line]"
    if [ -s "$client_err" ]; then
      detail="$detail clientErr=[$(head -n 1 "$client_err" | sanitize)]"
    fi
    if [ -s "$server_log" ]; then
      detail="$detail serverLog=[$(tail -n 1 "$server_log" | sanitize)]"
    fi
    printf 'session|i=%s|arm=%s|mode=%s|peer=%s|client=%s|status=incomplete|rounds=%s|rps=0|loadBefore=%s|loadAfter=%s|detail=%s\n' \
      "$i" "$arm" "$mode_field" "$peer" "$client_choice" "${c_rounds:-0}" "$load_before" "$load_after" "$detail"
    failures+=("session|i=$i|arm=$arm|mode=$mode_field|peer=$peer|client=$client_choice|status=incomplete|$detail")
  fi
}

run_serve_mode() {
  local commit probe_other probe_lean ports_list try ready=0 all_ready dead pid f
  commit="$(git rev-parse --short HEAD 2>/dev/null || printf 'unknown')"

  detect_node
  if [ "$node_ok" -ne 1 ]; then
    printf 'setup-error|node-missing|need=node>=18|observed=%s\n' "$node_display" >&2
    exit 2
  fi
  check_ports_free
  ensure_defunc_echo
  ensure_compiled_client
  ensure_tokio_peer

  start_serve_peer lean-async "$root/bench/echo-lean" "$LEAN_PORT" async
  start_serve_peer lean-cps "$root/bench/echo-lean" "$LEAN_CPS_PORT" cps
  start_serve_peer lean-vm "$root/bench/echo-lean" "$LEAN_VM_PORT" vm
  start_serve_peer node node "$root/bench/echo-node.js" "$NODE_PORT" "$bind_host"
  start_serve_peer tokio "$tokio_bin" "$TOKIO_PORT" "$bind_host"
  start_serve_peer ceiling "$root/bench/echo-client" --serve "$bind_host" "$CEILING_PORT"

  probe_lean="127.0.0.1"
  probe_other="$bind_host"
  case "$bind_host" in
  0.0.0.0) probe_other="127.0.0.1" ;;
  :: | "[::]") probe_other="::1" ;;
  esac

  for ((try = 0; try < 200; try++)); do
    all_ready=1
    if ! port_open "$probe_lean" "$LEAN_PORT" ||
      ! port_open "$probe_lean" "$LEAN_CPS_PORT" ||
      ! port_open "$probe_lean" "$LEAN_VM_PORT" ||
      ! port_open "$probe_other" "$NODE_PORT" ||
      ! port_open "$probe_other" "$TOKIO_PORT" ||
      ! port_open "$probe_other" "$CEILING_PORT"; then
      all_ready=0
    fi
    if [ "$all_ready" = "1" ]; then
      ready=1
      break
    fi
    dead=0
    for pid in "${serve_pids[@]}"; do
      if ! kill -0 "$pid" 2>/dev/null; then
        dead=1
        break
      fi
    done
    if [ "$dead" = "1" ]; then
      break
    fi
    sleep 0.05
  done

  if [ "$ready" -ne 1 ]; then
    for f in "$tmpdir"/serve-*.log; do
      if [ -s "$f" ]; then
        printf 'serve-log|file=%s|line=%s\n' "${f##*/}" "$(tail -n 1 "$f" | sanitize)" >&2
      fi
    done
    printf 'setup-error|serve-start-failed|host=%s|ready=0\n' "$bind_host" >&2
    exit 2
  fi

  ports_list="$LEAN_PORT,$LEAN_CPS_PORT,$LEAN_VM_PORT,$NODE_PORT,$TOKIO_PORT,$CEILING_PORT"
  emit_line "serve|host=$bind_host|ports=$ports_list|commit=$commit"
  wait
  printf 'setup-error|serve-exited|host=%s\n' "$bind_host" >&2
  return 2
}

main() {
  local commit kernel node_display node_ok
  local node_raw node_major
  local c r m order_seq order_names order_literal connect_host server_host_display
  local a_ok b_ok tokio_ok ceiling_ok ratio
  local -a order_parts=() pair_names=()
  local -a a_complete=() a_mode=() a_rps=() b_complete=() b_rps=()
  local -a tokio_complete=() tokio_rps_val=() ceiling_complete=() ceiling_rps_val=()
  local -a failures=()
  local -A pair_count=() min_leanin=() min_node=()
  local -A tokio_pair_count=() tokio_min_leanin=() min_tokio=()
  local -A ceiling_pair_count=() ceiling_min_leanin=() min_ceiling=()
  local tokio_display="1.54.2"

  if [ "$serve_mode" = "1" ]; then
    run_serve_mode
    exit $?
  fi

  commit="$(git rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  kernel="$(uname -r)"

  if [ -n "$server_host" ]; then
    node_display="unobserved"
    server_host_display="$server_host"
    connect_host="$server_host"
    if [ "$client_choice" = "python" ]; then
      ensure_python_client
    else
      ensure_compiled_client
    fi
    detect_tokio_version
  else
    node_display="absent"
    node_ok=0
    detect_node
    if [ "$node_ok" -ne 1 ]; then
      printf 'blocked|node-missing|need=node>=18|observed=%s\n' "$node_display"
    fi
    server_host_display="127.0.0.1"
    connect_host="127.0.0.1"
    check_ports_free
    ensure_defunc_echo
    if [ "$client_choice" = "python" ]; then
      ensure_python_client
    else
      ensure_compiled_client
    fi
    if [ "$node_ok" -ne 1 ]; then
      local session_seq=0
      local -a leanin_names=()
      for m in "${MODES[@]}"; do
        for ((r = 1; r <= ROUNDS; r++)); do
          session_seq=$((session_seq + 1))
          leanin_names+=("m${session_seq}=lean-${m}")
        done
      done
      order_names="$(
        IFS=,
        printf '%s' "${leanin_names[*]}"
      )"
      order_literal="leanin-only|${order_names}"
      printf 'order|%s\n' "$order_literal"
      session_seq=0
      for m in "${MODES[@]}"; do
        for ((r = 1; r <= ROUNDS; r++)); do
          session_seq=$((session_seq + 1))
          run_session "$session_seq" A leanin "$m"
        done
      done
      printf 'summary|commit=%s|node=%s|kernel=%s|tokio=%s|client=%s|serverHost=%s\n' \
        "$commit" "$node_display" "$kernel" "$tokio_display" "$client_choice" "$server_host_display"
      printf 'summary|order=%s\n' "$order_literal"
      for m in "${MODES[@]}"; do
        printf 'summary|mode=%s|pairs=0|leaninMinRps=na|nodeMinRps=na\n' "$m"
        printf 'summary|mode=%s|peer=tokio|pairs=0|leaninMinRps=na|tokioMinRps=na\n' "$m"
        printf 'summary|mode=%s|peer=ceiling|pairs=0|leaninMinRps=na|ceilingMinRps=na\n' "$m"
      done
      if [ "${#failures[@]}" -ne 0 ]; then
        for f in "${failures[@]}"; do
          printf 'contract-failure|%s\n' "$f" >&2
        done
        exit 1
      fi
      printf 'record|status=single-sided|reason=node-missing\n'
      exit 0
    fi
    ensure_compiled_client
    ensure_tokio_peer
    detect_tokio_version
  fi

  for ((c = 1; c <= ROUNDS; c++)); do
    m="${MODES[$(((c - 1) % 3))]}"
    order_parts+=("A" "B" "C" "D")
    pair_names+=("a${c}=lean-${m}" "b${c}=node" "c${c}=tokio" "d${c}=ceiling")
  done
  order_seq="$(
    IFS=/
    printf '%s' "${order_parts[*]}"
  )"
  order_names="$(
    IFS=,
    printf '%s' "${pair_names[*]}"
  )"
  order_literal="${order_seq}|${order_names}"
  printf 'order|%s\n' "$order_literal"

  for ((c = 1; c <= ROUNDS; c++)); do
    m="${MODES[$(((c - 1) % 3))]}"
    run_session "$c" A leanin "$m"
    run_session "$c" B node ""
    run_session "$c" C tokio ""
    run_session "$c" D ceiling ""
    a_ok="${a_complete[$c]:-0}"
    b_ok="${b_complete[$c]:-0}"
    tokio_ok="${tokio_complete[$c]:-0}"
    ceiling_ok="${ceiling_complete[$c]:-0}"

    if [ "$a_ok" = "1" ] && [ "$b_ok" = "1" ] && [ "${a_mode[$c]:-}" = "$m" ]; then
      ratio="$(awk -v n="${b_rps[$c]}" -v l="${a_rps[$c]}" 'BEGIN { if (l > 0) printf "%.3f", n / l; else print "nan" }')"
      printf 'pair|i=%s|mode=%s|leaninRps=%s|nodeRps=%s|ratio=%s\n' \
        "$c" "$m" "${a_rps[$c]}" "${b_rps[$c]}" "$ratio"
      pair_count[$m]=$((${pair_count[$m]:-0} + 1))
      if [ -z "${min_leanin[$m]:-}" ] || float_lt "${min_leanin[$m]}" "${a_rps[$c]}"; then
        min_leanin[$m]="${a_rps[$c]}"
      fi
      if [ -z "${min_node[$m]:-}" ] || float_lt "${min_node[$m]}" "${b_rps[$c]}"; then
        min_node[$m]="${b_rps[$c]}"
      fi
    else
      failures+=("pair|i=$c|mode=$m|status=unpaired|leaninComplete=${a_ok}|nodeComplete=${b_ok}")
    fi

    if [ "$a_ok" = "1" ] && [ "$tokio_ok" = "1" ] && [ "${a_mode[$c]:-}" = "$m" ]; then
      ratio="$(awk -v n="${tokio_rps_val[$c]}" -v l="${a_rps[$c]}" 'BEGIN { if (l > 0) printf "%.3f", n / l; else print "nan" }')"
      printf 'pair|i=%s|mode=%s|leaninRps=%s|tokioRps=%s|ratio=%s\n' \
        "$c" "$m" "${a_rps[$c]}" "${tokio_rps_val[$c]}" "$ratio"
      tokio_pair_count[$m]=$((${tokio_pair_count[$m]:-0} + 1))
      if [ -z "${tokio_min_leanin[$m]:-}" ] || float_lt "${tokio_min_leanin[$m]}" "${a_rps[$c]}"; then
        tokio_min_leanin[$m]="${a_rps[$c]}"
      fi
      if [ -z "${min_tokio[$m]:-}" ] || float_lt "${min_tokio[$m]}" "${tokio_rps_val[$c]}"; then
        min_tokio[$m]="${tokio_rps_val[$c]}"
      fi
    else
      failures+=("pair|i=$c|mode=$m|peer=tokio|status=unpaired|leaninComplete=${a_ok}|tokioComplete=${tokio_ok}")
    fi

    if [ "$a_ok" = "1" ] && [ "$ceiling_ok" = "1" ] && [ "${a_mode[$c]:-}" = "$m" ]; then
      ratio="$(awk -v n="${ceiling_rps_val[$c]}" -v l="${a_rps[$c]}" 'BEGIN { if (l > 0) printf "%.3f", n / l; else print "nan" }')"
      printf 'pair|i=%s|mode=%s|control=client-ceiling|leaninRps=%s|ceilingRps=%s|ratio=%s\n' \
        "$c" "$m" "${a_rps[$c]}" "${ceiling_rps_val[$c]}" "$ratio"
      ceiling_pair_count[$m]=$((${ceiling_pair_count[$m]:-0} + 1))
      if [ -z "${ceiling_min_leanin[$m]:-}" ] || float_lt "${ceiling_min_leanin[$m]}" "${a_rps[$c]}"; then
        ceiling_min_leanin[$m]="${a_rps[$c]}"
      fi
      if [ -z "${min_ceiling[$m]:-}" ] || float_lt "${min_ceiling[$m]}" "${ceiling_rps_val[$c]}"; then
        min_ceiling[$m]="${ceiling_rps_val[$c]}"
      fi
    else
      failures+=("pair|i=$c|mode=$m|peer=ceiling|control=client-ceiling|status=unpaired|leaninComplete=${a_ok}|ceilingComplete=${ceiling_ok}")
    fi
  done

  printf 'summary|commit=%s|node=%s|kernel=%s|tokio=%s|client=%s|serverHost=%s\n' \
    "$commit" "$node_display" "$kernel" "$tokio_display" "$client_choice" "$server_host_display"
  printf 'summary|order=%s\n' "$order_literal"
  for m in "${MODES[@]}"; do
    if [ "${pair_count[$m]:-0}" -gt 0 ]; then
      printf 'summary|mode=%s|pairs=%s|leaninMinRps=%s|nodeMinRps=%s\n' \
        "$m" "${pair_count[$m]}" "${min_leanin[$m]}" "${min_node[$m]}"
    else
      printf 'summary|mode=%s|pairs=0|leaninMinRps=na|nodeMinRps=na\n' "$m"
    fi
    if [ "${tokio_pair_count[$m]:-0}" -gt 0 ]; then
      printf 'summary|mode=%s|peer=tokio|pairs=%s|leaninMinRps=%s|tokioMinRps=%s\n' \
        "$m" "${tokio_pair_count[$m]}" "${tokio_min_leanin[$m]}" "${min_tokio[$m]}"
    else
      printf 'summary|mode=%s|peer=tokio|pairs=0|leaninMinRps=na|tokioMinRps=na\n' "$m"
    fi
    if [ "${ceiling_pair_count[$m]:-0}" -gt 0 ]; then
      printf 'summary|mode=%s|peer=ceiling|pairs=%s|leaninMinRps=%s|ceilingMinRps=%s\n' \
        "$m" "${ceiling_pair_count[$m]}" "${ceiling_min_leanin[$m]}" "${min_ceiling[$m]}"
    else
      printf 'summary|mode=%s|peer=ceiling|pairs=0|leaninMinRps=na|ceilingMinRps=na\n' "$m"
    fi
  done

  if [ "${#failures[@]}" -ne 0 ]; then
    for f in "${failures[@]}"; do
      printf 'contract-failure|%s\n' "$f" >&2
    done
    exit 1
  fi
  exit 0
}

main
