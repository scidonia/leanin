#!/usr/bin/env bash
#
# Standing external performance benchmark: paired, interleaved LeanIn vs Node, Tokio and
# client-ceiling echo sessions, plus the matched-worker peer executor suite.
#
# One echo invocation runs ROUNDS cycles of A (leanin, mode cycling async/cps/vm), B (node), C
# (tokio) and D (client-ceiling control), recording per-session round-trips per second and host
# load averages, and printing a ratio for each session pair whose two sides completed. The
# executor suite (--suite executor) interleaves LeanIn perfBench, Tokio tokio-exec and Node bench
# rows for the six executor shapes at each selected carrier count. It is a measurement instrument:
# records are printed, not asserted. Exit status is nonzero only on setup/contract failure, where
# the incomplete or unpaired session is named after all records have been printed.
#
# Usage, from the repository root:
#   nix develop -c bash bench/run.sh [--client compiled|python]
#   nix develop -c bash bench/run.sh --server-host HOST [--client compiled|python]   (load generator)
#   nix develop -c bash bench/run.sh --serve [--bind-host HOST]                      (server-only)
#   nix develop -c bash bench/run.sh --suite executor [--peer-carriers 1,2,4,8] [--iterations N]
#   nix develop -c bash bench/run.sh --help
#
# Two-step remote load-generator invocation:
#   1. On the server host, start the persistent peers and wait for the serve record:
#        nix develop -c bash bench/run.sh --serve --bind-host 0.0.0.0
#      It prints one line and keeps running until SIGTERM or SIGINT:
#        serve|host=<bind>|ports=<async>,<cps>,<vm>,<node>,<tokio>,<ceiling>|commit=<rev>|leanWorkers=<N>|leanCarriers=<N>|tokioFlavor=<f>|tokioWorkers=<N>|nodeWorkers=1|bindHost=<bind>|topology=two-worker
#      All six peers listen on --bind-host: LeanIn's echo-lean passes --bind-host and --workers to
#      defuncEcho (which maps 0.0.0.0 to the IPv6 wildcard :: with dualStack=true), and node,
#      tokio and the ceiling peer listen on --bind-host directly.
#   2. On the load-generator host, connect to the already-listening peers:
#        nix develop -c bash bench/run.sh --server-host <host> [--client compiled|python]
#      This launches no servers, performs no local peer build or node check, and only needs the
#      selected load client (bench/echo-client or python3).
#
# Environment knobs: ROUNDS (cycles, default 3), CONNS (8), REQS (10000), PAYLOAD (1024 bytes),
# BUILD=1 (rebuild defuncEcho, compiled client, perfBench and Tokio peers), LEAN_PORT (8391),
# NODE_PORT (8392), TOKIO_PORT (8393), CEILING_PORT (8394), LEAN_CPS_PORT (8395), LEAN_VM_PORT
# (8396), CLIENT_TIMEOUT (120 s), CLIENT=compiled|python (flag --client overrides), SERVER_HOST
# (external host when set; same as --server-host), BIND_HOST (default 127.0.0.1 local or 0.0.0.0
# for --serve), NODE_KILL=1 (contract self-check: kills the first node server once it listens,
# forcing the unpaired-run failure path that the session contract must name and fail on; local
# mode only), SUITE=echo|executor, LEAN_WORKERS (1), TOKIO_FLAVOR (multi_thread), TOKIO_WORKERS
# (1), PEER_CARRIERS (1,2,4,8), ITERATIONS (1000).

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

SUITE="${SUITE:-echo}"
LEAN_WORKERS="${LEAN_WORKERS:-1}"
TOKIO_FLAVOR="${TOKIO_FLAVOR:-multi_thread}"
TOKIO_WORKERS="${TOKIO_WORKERS:-1}"
PEER_CARRIERS="${PEER_CARRIERS:-1,2,4,8}"
ITERATIONS="${ITERATIONS:-1000}"

client_choice="${CLIENT:-compiled}"
serve_mode=0
server_host="${SERVER_HOST:-}"
bind_host="${BIND_HOST:-}"

bad_arg() {
  printf 'setup-error|bad-argument|arg=%s\n' "$1" >&2
  exit 2
}

usage() {
  cat <<'EOF'
Usage: bench/run.sh [options]

  --suite echo|executor      echo calibration suite (default) or matched peer executor suite
  --client compiled|python   select the load client (default: compiled; overrides CLIENT)
  --server-host HOST         external load-generator mode: peers already listen on HOST
  --serve                    server-only mode: start all six peers and wait for SIGTERM/SIGINT
  --bind-host HOST           bind host (local default 127.0.0.1, --serve default 0.0.0.0)
  --lean-workers N           LeanIn defuncEcho carrier count 1..64 (default: 1)
  --tokio-flavor current_thread|multi_thread   Tokio peer flavor (default: multi_thread)
  --tokio-workers N          Tokio peer worker/carrier count 1..64 (default: 1;
                             current_thread requires 1)
  --peer-carriers CSV        executor-suite carrier counts (default: 1,2,4,8)
  --iterations N             executor-suite iterations per shape/peer (default: 1000)
  --help                     print this usage

Echo mode (no --serve, no --server-host/SERVER_HOST) launches and kills each peer per session on
the selected bind host. In --server-host mode no local server is launched and the selected client
connects to HOST. In --serve mode the serve record is:
  serve|host=<bind>|ports=<async>,<cps>,<vm>,<node>,<tokio>,<ceiling>|commit=<rev>|leanWorkers=<N>|leanCarriers=<N>|tokioFlavor=<f>|tokioWorkers=<N>|nodeWorkers=1|bindHost=<bind>|topology=two-worker

Executor mode (--suite executor) prints exec|, execpair| and execsummary| rows for the LeanIn,
Tokio and Node executor shapes at each selected carrier count.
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
  --suite)
    [ "$#" -ge 2 ] || bad_arg "$1"
    SUITE="$2"
    shift 2
    ;;
  --suite=*)
    SUITE="${1#*=}"
    shift
    ;;
  --lean-workers)
    [ "$#" -ge 2 ] || bad_arg "$1"
    LEAN_WORKERS="$2"
    shift 2
    ;;
  --lean-workers=*)
    LEAN_WORKERS="${1#*=}"
    shift
    ;;
  --tokio-flavor)
    [ "$#" -ge 2 ] || bad_arg "$1"
    TOKIO_FLAVOR="$2"
    shift 2
    ;;
  --tokio-flavor=*)
    TOKIO_FLAVOR="${1#*=}"
    shift
    ;;
  --tokio-workers)
    [ "$#" -ge 2 ] || bad_arg "$1"
    TOKIO_WORKERS="$2"
    shift 2
    ;;
  --tokio-workers=*)
    TOKIO_WORKERS="${1#*=}"
    shift
    ;;
  --peer-carriers)
    [ "$#" -ge 2 ] || bad_arg "$1"
    PEER_CARRIERS="$2"
    shift 2
    ;;
  --peer-carriers=*)
    PEER_CARRIERS="${1#*=}"
    shift
    ;;
  --iterations)
    [ "$#" -ge 2 ] || bad_arg "$1"
    ITERATIONS="$2"
    shift 2
    ;;
  --iterations=*)
    ITERATIONS="${1#*=}"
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

case "$SUITE" in
echo | executor) ;;
*)
  printf 'setup-error|bad-argument|arg=--suite|value=%s\n' "$SUITE" >&2
  exit 2
  ;;
esac

if [ -z "$bind_host" ]; then
  if [ "$serve_mode" = "1" ]; then
    bind_host="0.0.0.0"
  else
    bind_host="127.0.0.1"
  fi
fi
bind_host_peer="$bind_host"
[ "$bind_host" = "[::]" ] && bind_host_peer="::"
if [ "$serve_mode" = "1" ] || [ -n "$server_host" ]; then
  topology="two-worker"
else
  topology="local"
fi

case "$TOKIO_FLAVOR" in
current_thread | multi_thread) ;;
*)
  printf 'setup-error|bad-argument|arg=--tokio-flavor|value=%s\n' "$TOKIO_FLAVOR" >&2
  exit 2
  ;;
esac

if ! [[ $LEAN_WORKERS =~ ^[0-9]+$ ]] || [ "$LEAN_WORKERS" -lt 1 ] || [ "$LEAN_WORKERS" -gt 64 ]; then
  printf 'setup-error|bad-parameters|param=LEAN_WORKERS|value=%s\n' "$LEAN_WORKERS" >&2
  exit 2
fi
if ! [[ $TOKIO_WORKERS =~ ^[0-9]+$ ]] || [ "$TOKIO_WORKERS" -lt 1 ] || [ "$TOKIO_WORKERS" -gt 64 ]; then
  printf 'setup-error|bad-parameters|param=TOKIO_WORKERS|value=%s\n' "$TOKIO_WORKERS" >&2
  exit 2
fi
if [ "$TOKIO_FLAVOR" = "current_thread" ] && [ "$TOKIO_WORKERS" -ne 1 ]; then
  printf 'setup-error|bad-parameters|param=TOKIO_WORKERS|value=%s|reason=current_thread-requires-1\n' "$TOKIO_WORKERS" >&2
  exit 2
fi
if ! [[ $ITERATIONS =~ ^[0-9]+$ ]] || [ "$ITERATIONS" -lt 1 ]; then
  printf 'setup-error|bad-parameters|param=ITERATIONS|value=%s\n' "$ITERATIONS" >&2
  exit 2
fi

IFS=, read -r -a peer_carriers <<<"$PEER_CARRIERS"
if [ "${#peer_carriers[@]}" -eq 0 ]; then
  printf 'setup-error|bad-parameters|param=PEER_CARRIERS|value=%s\n' "$PEER_CARRIERS" >&2
  exit 2
fi
for peer_carrier in "${peer_carriers[@]}"; do
  if ! [[ $peer_carrier =~ ^[0-9]+$ ]] || [ "$peer_carrier" -lt 1 ] || [ "$peer_carrier" -gt 64 ]; then
    printf 'setup-error|bad-parameters|param=PEER_CARRIERS|value=%s\n' "$PEER_CARRIERS" >&2
    exit 2
  fi
done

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
tokio_exec_bin="$root/bench/echo-tokio/target/release/tokio-exec"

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
  if (exec 3<>"/dev/tcp/$1/$2") 2>/dev/null; then
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" "$2" <<'PY' 2>/dev/null
import socket
import sys
try:
    sock = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=0.2)
    sock.close()
except OSError:
    raise SystemExit(1)
PY
    return $?
  fi
  return 1
}

emit_line() {
  printf '%s\n' "$1" | cat
}

sanitize() {
  tr '\n|' ' /'
}

sanitize_str() {
  printf '%s' "$1" | tr '\n|' ' /'
}

derive_connect_host() { # <bind-host>
  case "$1" in
  0.0.0.0) printf '127.0.0.1' ;;
  :: | "[::]") printf '::1' ;;
  *) printf '%s' "$1" ;;
  esac
}

read_host_meta() {
  host_cores=""
  if [ -r /sys/devices/system/cpu/online ]; then
    host_cores="$(awk -F, '{n=0; for (i=1; i<=NF; i++) {split($i, a, "-"); if (length(a)==2) n += a[2]-a[1]+1; else if (a[1]!="") n++}} END{print n}' /sys/devices/system/cpu/online 2>/dev/null || true)"
  fi
  if ! [[ $host_cores =~ ^[0-9]+$ ]] || [ "$host_cores" -lt 1 ]; then
    host_cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)"
  fi
  if ! [[ $host_cores =~ ^[0-9]+$ ]] || [ "$host_cores" -lt 1 ]; then
    host_cores="unknown"
  fi
  host_pinning="$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status 2>/dev/null | head -n 1)"
  [ -n "$host_pinning" ] || host_pinning="unknown"
  host_pinning="$(sanitize_str "$host_pinning")"
  host_cpu_platform="$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [ -n "$host_cpu_platform" ] || host_cpu_platform="unknown"
  host_cpu_platform="$(sanitize_str "$host_cpu_platform")"
}

emit_summary() { # <commit> <node> <kernel> <tokio> <client> <serverHost>
  local bind_out server_out
  bind_out="$(sanitize_str "$bind_host")"
  server_out="$(sanitize_str "$6")"
  printf 'summary|commit=%s|node=%s|kernel=%s|tokio=%s|client=%s|serverHost=%s|leanWorkers=%s|leanCarriers=%s|tokioFlavor=%s|tokioWorkers=%s|nodeWorkers=1|bindHost=%s|topology=%s|cores=%s|pinning=%s|cpuPlatform=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$server_out" "$LEAN_WORKERS" "$LEAN_WORKERS" \
    "$TOKIO_FLAVOR" "$TOKIO_WORKERS" "$bind_out" "$topology" \
    "$host_cores" "$host_pinning" "$host_cpu_platform"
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

ensure_perf_bench() {
  if [ ! -x "$root/.lake/build/bin/perfBench" ] || [ "$BUILD" = "1" ]; then
    if ! nix develop -c lake build perfBench >&2; then
      printf 'setup-error|build-failed|target=perfBench\n' >&2
      exit 2
    fi
  fi
  if [ ! -x "$root/.lake/build/bin/perfBench" ]; then
    printf 'setup-error|missing-binary|path=.lake/build/bin/perfBench\n' >&2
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

ensure_tokio_exec() {
  if [ ! -x "$tokio_exec_bin" ] || [ "$BUILD" = "1" ]; then
    if ! command -v cargo >/dev/null 2>&1; then
      printf 'setup-error|missing-tool|tool=cargo\n' >&2
      exit 2
    fi
    if ! cargo build --release --manifest-path "$root/bench/echo-tokio/Cargo.toml" >&2; then
      printf 'setup-error|build-failed|target=tokio-exec\n' >&2
      exit 2
    fi
  fi
  if [ ! -x "$tokio_exec_bin" ]; then
    printf 'setup-error|missing-binary|path=bench/echo-tokio/target/release/tokio-exec\n' >&2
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
  local port check_host
  check_host="$(derive_connect_host "$bind_host_peer")"
  for port in "$LEAN_PORT" "$LEAN_CPS_PORT" "$LEAN_VM_PORT" "$NODE_PORT" "$TOKIO_PORT" "$CEILING_PORT"; do
    if port_open "$check_host" "$port"; then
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
  local peer_workers peer_carriers_out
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
  case "$kind" in
  leanin)
    peer_workers="$LEAN_WORKERS"
    peer_carriers_out="$LEAN_WORKERS"
    ;;
  tokio)
    peer_workers="$TOKIO_WORKERS"
    peer_carriers_out="$TOKIO_WORKERS"
    ;;
  *)
    peer_workers=1
    peer_carriers_out=1
    ;;
  esac
  server_log="$tmpdir/server-${arm}-${i}.log"
  load_before="$(cut -d' ' -f1-3 /proc/loadavg)"

  if [ -z "$server_host" ]; then
    case "$kind" in
    leanin)
      "$root/bench/echo-lean" "$port" "$lean_mode" \
        --bind-host "$bind_host_peer" --workers "$LEAN_WORKERS" >"$server_log" 2>&1 &
      ;;
    node)
      node "$root/bench/echo-node.js" "$port" "$bind_host_peer" >"$server_log" 2>&1 &
      ;;
    tokio)
      "$tokio_bin" --flavor "$TOKIO_FLAVOR" --workers "$TOKIO_WORKERS" \
        "$port" "$bind_host_peer" >"$server_log" 2>&1 &
      ;;
    ceiling)
      "$root/bench/echo-client" --serve "$bind_host_peer" "$port" >"$server_log" 2>&1 &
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
    printf 'session|i=%s|arm=%s|mode=%s|peer=%s|client=%s|workers=%s|carriers=%s|bindHost=%s|topology=%s|rounds=%s|rps=%s|loadBefore=%s|loadAfter=%s\n' \
      "$i" "$arm" "$mode_field" "$peer" "$client_choice" \
      "$peer_workers" "$peer_carriers_out" "$(sanitize_str "$bind_host")" "$topology" \
      "$c_rounds" "$c_rps" "$load_before" "$load_after"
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
    printf 'session|i=%s|arm=%s|mode=%s|peer=%s|client=%s|workers=%s|carriers=%s|bindHost=%s|topology=%s|status=incomplete|rounds=%s|rps=0|loadBefore=%s|loadAfter=%s|detail=%s\n' \
      "$i" "$arm" "$mode_field" "$peer" "$client_choice" \
      "$peer_workers" "$peer_carriers_out" "$(sanitize_str "$bind_host")" "$topology" \
      "${c_rounds:-0}" "$load_before" "$load_after" "$detail"
    failures+=("session|i=$i|arm=$arm|mode=$mode_field|peer=$peer|client=$client_choice|status=incomplete|$detail")
  fi
}

run_serve_mode() {
  local commit probe_host ports_list try ready=0 all_ready dead pid f bind_out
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

  start_serve_peer lean-async "$root/bench/echo-lean" "$LEAN_PORT" async \
    --bind-host "$bind_host_peer" --workers "$LEAN_WORKERS"
  start_serve_peer lean-cps "$root/bench/echo-lean" "$LEAN_CPS_PORT" cps \
    --bind-host "$bind_host_peer" --workers "$LEAN_WORKERS"
  start_serve_peer lean-vm "$root/bench/echo-lean" "$LEAN_VM_PORT" vm \
    --bind-host "$bind_host_peer" --workers "$LEAN_WORKERS"
  start_serve_peer node node "$root/bench/echo-node.js" "$NODE_PORT" "$bind_host_peer"
  start_serve_peer tokio "$tokio_bin" --flavor "$TOKIO_FLAVOR" --workers "$TOKIO_WORKERS" \
    "$TOKIO_PORT" "$bind_host_peer"
  start_serve_peer ceiling "$root/bench/echo-client" --serve "$bind_host_peer" "$CEILING_PORT"

  probe_host="$(derive_connect_host "$bind_host_peer")"

  for ((try = 0; try < 200; try++)); do
    all_ready=1
    if ! port_open "$probe_host" "$LEAN_PORT" ||
      ! port_open "$probe_host" "$LEAN_CPS_PORT" ||
      ! port_open "$probe_host" "$LEAN_VM_PORT" ||
      ! port_open "$probe_host" "$NODE_PORT" ||
      ! port_open "$probe_host" "$TOKIO_PORT" ||
      ! port_open "$probe_host" "$CEILING_PORT"; then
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
  bind_out="$(sanitize_str "$bind_host")"
  emit_line "serve|host=$bind_out|ports=$ports_list|commit=$commit|leanWorkers=$LEAN_WORKERS|leanCarriers=$LEAN_WORKERS|tokioFlavor=$TOKIO_FLAVOR|tokioWorkers=$TOKIO_WORKERS|nodeWorkers=1|bindHost=$bind_out|topology=two-worker"
  wait
  printf 'setup-error|serve-exited|host=%s\n' "$bind_out" >&2
  return 2
}

line_field() { # <line> <key>
  local line="$1" key="$2"
  local IFS='|'
  local -a parts
  read -r -a parts <<<"$line"
  local i
  for ((i = 1; i < ${#parts[@]}; i++)); do
    case "${parts[$i]}" in
    "$key="*)
      printf '%s' "${parts[$i]#*=}"
      return 0
      ;;
    esac
  done
  return 1
}

run_leanin_exec() { # <shape> <carriers> <iterations>; sets exec_out_*
  local shape="$1" carriers="$2" iterations="$3"
  exec_out_ns=""
  exec_out_p50="na"
  exec_out_p99="na"
  exec_out_p999="na"
  exec_out_load_before="$(cut -d' ' -f1-3 /proc/loadavg)"
  local out_file="$tmpdir/exec-leanin-${shape}-${carriers}.out"
  local err_file="$tmpdir/exec-leanin-${shape}-${carriers}.err"
  local status=0 line=""
  "$root/.lake/build/bin/perfBench" --scenario "$shape" --mode cps \
    --iterations "$iterations" --carriers "$carriers" --latency \
    >"$out_file" 2>"$err_file" || status=$?
  exec_out_load_after="$(cut -d' ' -f1-3 /proc/loadavg)"
  if [ "$status" -ne 0 ]; then
    printf 'exec-failure|peer=leanin|shape=%s|carriers=%s|status=%s|err=%s\n' \
      "$shape" "$carriers" "$status" "$(head -n 1 "$err_file" 2>/dev/null | sanitize)" >&2
    return 1
  fi
  if [ "$(grep -c '^bench|' "$out_file" || true)" -ne 1 ]; then
    printf 'exec-failure|peer=leanin|shape=%s|carriers=%s|reason=record-count\n' "$shape" "$carriers" >&2
    return 1
  fi
  line="$(grep -m1 '^bench|' "$out_file" || true)"
  local rec_scenario rec_mode rec_iterations ns
  rec_scenario="$(line_field "$line" scenario || true)"
  rec_mode="$(line_field "$line" mode || true)"
  rec_iterations="$(line_field "$line" iterations || true)"
  ns="$(line_field "$line" nsPerOp || true)"
  if [ "$rec_scenario" != "$shape" ] || [ "$rec_mode" != "cps" ] ||
    [ "$rec_iterations" != "$iterations" ] || ! [[ $ns =~ ^[0-9]+$ ]]; then
    printf 'exec-failure|peer=leanin|shape=%s|carriers=%s|reason=malformed-record\n' "$shape" "$carriers" >&2
    return 1
  fi
  exec_out_ns="$ns"
  exec_out_p50="$(line_field "$line" p50Ns || printf 'na')"
  exec_out_p99="$(line_field "$line" p99Ns || printf 'na')"
  exec_out_p999="$(line_field "$line" p999Ns || printf 'na')"
  for field in "$exec_out_p50" "$exec_out_p99" "$exec_out_p999"; do
    if ! [[ $field == "na" || $field =~ ^[0-9]+$ ]]; then
      exec_out_p50="na" exec_out_p99="na" exec_out_p999="na"
      break
    fi
  done
  return 0
}

run_peer_exec() { # <peer> <flavor> <workers> <carriers> <shape> <iterations>; sets exec_out_*
  local peer="$1" flavor="$2" workers="$3" carriers="$4" shape="$5" iterations="$6"
  exec_out_ns=""
  exec_out_load_before="$(cut -d' ' -f1-3 /proc/loadavg)"
  local out_file="$tmpdir/exec-${peer}-${flavor}-${workers}-${carriers}-${shape}.out"
  local err_file="$tmpdir/exec-${peer}-${flavor}-${workers}-${carriers}-${shape}.err"
  local status=0 line=""
  if [ "$peer" = "tokio" ]; then
    "$tokio_exec_bin" --shape "$shape" --flavor "$flavor" --workers "$workers" \
      --iterations "$iterations" >"$out_file" 2>"$err_file" || status=$?
  else
    node "$root/bench/echo-node.js" --bench --shape "$shape" --iterations "$iterations" \
      >"$out_file" 2>"$err_file" || status=$?
  fi
  exec_out_load_after="$(cut -d' ' -f1-3 /proc/loadavg)"
  if [ "$status" -ne 0 ]; then
    printf 'exec-failure|peer=%s|flavor=%s|shape=%s|carriers=%s|status=%s|err=%s\n' \
      "$peer" "$flavor" "$shape" "$carriers" "$status" \
      "$(head -n 1 "$err_file" 2>/dev/null | sanitize)" >&2
    return 1
  fi
  if [ "$(grep -c '^peer|' "$out_file" || true)" -ne 1 ]; then
    printf 'exec-failure|peer=%s|flavor=%s|shape=%s|carriers=%s|reason=peer-line-count\n' \
      "$peer" "$flavor" "$shape" "$carriers" >&2
    return 1
  fi
  line="$(grep -m1 '^peer|' "$out_file" || true)"
  local rec_shape rec_flavor rec_workers rec_carriers rec_iterations ns
  rec_shape="$(line_field "$line" shape || true)"
  rec_flavor="$(line_field "$line" flavor || true)"
  rec_workers="$(line_field "$line" workers || true)"
  rec_carriers="$(line_field "$line" carriers || true)"
  rec_iterations="$(line_field "$line" iterations || true)"
  ns="$(line_field "$line" nsPerOp || true)"
  if [ "$rec_shape" != "$shape" ] || [ "$rec_flavor" != "$flavor" ] ||
    [ "$rec_workers" != "$workers" ] || [ "$rec_carriers" != "$carriers" ] ||
    [ "$rec_iterations" != "$iterations" ] || ! [[ $ns =~ ^[0-9]+$ ]]; then
    printf 'exec-failure|peer=%s|flavor=%s|shape=%s|carriers=%s|reason=malformed-peer-line\n' \
      "$peer" "$flavor" "$shape" "$carriers" >&2
    return 1
  fi
  exec_out_ns="$ns"
  return 0
}

run_executor_suite() { # <commit> <kernel>
  local commit="$1" kernel="$2"
  local cycle=0 carrier shape peer flavor workers
  local leanin_ns="" leanin_p50="na" leanin_p99="na" leanin_p999="na"
  local leanin_load_before="" leanin_load_after=""
  local peer_ns="" ratio summary_key timer_note_key
  local node_display node_ok tokio_display
  local -a failures=()
  local -a shapes=(spawn-join cross-worker-wake channel mutex semaphore timer)
  local -a summary_keys=()
  local -A summary_seen=()
  local -A exec_min_leanin=() exec_min_peer=()
  local -A timer_note_seen=()

  detect_node
  ensure_perf_bench
  ensure_tokio_exec
  detect_tokio_version

  for carrier in "${peer_carriers[@]}"; do
    if [ "$carrier" -eq 1 ]; then
      summary_key="tokio|current_thread|1|1"
      if [ -z "${summary_seen[$summary_key]:-}" ]; then
        summary_seen[$summary_key]=1
        summary_keys+=("$summary_key")
      fi
    fi
    summary_key="tokio|multi_thread|${carrier}|${carrier}"
    if [ -z "${summary_seen[$summary_key]:-}" ]; then
      summary_seen[$summary_key]=1
      summary_keys+=("$summary_key")
    fi
    if [ "$node_ok" -eq 1 ] && [ "$carrier" -eq 1 ]; then
      summary_key="node|single_thread|1|1"
      if [ -z "${summary_seen[$summary_key]:-}" ]; then
        summary_seen[$summary_key]=1
        summary_keys+=("$summary_key")
      fi
    fi
  done

  for carrier in "${peer_carriers[@]}"; do
    for shape in "${shapes[@]}"; do
      if [ "$shape" = "cross-worker-wake" ] && [ "$carrier" -lt 2 ]; then
        printf 'skipped|peer=leanin|flavor=cps|shape=%s|carriers=%s|reason=carrier-count-unsupported\n' \
          "$shape" "$carrier" >&2
        printf 'skipped|peer=tokio|flavor=current_thread|shape=%s|carriers=%s|reason=carrier-count-unsupported\n' \
          "$shape" "$carrier" >&2
        printf 'skipped|peer=tokio|flavor=multi_thread|shape=%s|carriers=%s|reason=carrier-count-unsupported\n' \
          "$shape" "$carrier" >&2
        printf 'skipped|peer=node|flavor=single_thread|shape=%s|carriers=%s|reason=carrier-count-unsupported\n' \
          "$shape" "$carrier" >&2
        continue
      fi
      cycle=$((cycle + 1))
      leanin_ns=""
      leanin_p50="na"
      leanin_p99="na"
      leanin_p999="na"
      leanin_load_before=""
      leanin_load_after=""

      if run_leanin_exec "$shape" "$carrier" "$ITERATIONS"; then
        leanin_ns="$exec_out_ns"
        leanin_p50="$exec_out_p50"
        leanin_p99="$exec_out_p99"
        leanin_p999="$exec_out_p999"
        leanin_load_before="$exec_out_load_before"
        leanin_load_after="$exec_out_load_after"
        printf 'exec|i=%s|shape=%s|peer=leanin|flavor=cps|workers=%s|carriers=%s|iterations=%s|nsPerOp=%s|p50Ns=%s|p99Ns=%s|p999Ns=%s|loadBefore=%s|loadAfter=%s\n' \
          "$cycle" "$shape" "$carrier" "$carrier" "$ITERATIONS" "$leanin_ns" \
          "$leanin_p50" "$leanin_p99" "$leanin_p999" "$leanin_load_before" "$leanin_load_after"
      else
        failures+=("exec|i=$cycle|shape=$shape|peer=leanin|flavor=cps|carriers=$carrier|status=failed")
      fi

      # Tokio current_thread: only at carrier count 1, never cross-worker-wake.
      if [ "$carrier" -gt 1 ]; then
        printf 'skipped|peer=tokio|flavor=current_thread|shape=%s|carriers=%s|reason=carrier-count-unsupported\n' \
          "$shape" "$carrier" >&2
      elif run_peer_exec tokio current_thread 1 1 "$shape" "$ITERATIONS"; then
        peer_ns="$exec_out_ns"
        printf 'exec|i=%s|shape=%s|peer=tokio|flavor=current_thread|workers=1|carriers=1|iterations=%s|nsPerOp=%s|p50Ns=na|p99Ns=na|p999Ns=na|loadBefore=%s|loadAfter=%s\n' \
          "$cycle" "$shape" "$ITERATIONS" "$peer_ns" "$exec_out_load_before" "$exec_out_load_after"
        if [ "$shape" = "timer" ]; then
          timer_note_key="tokio|current_thread"
          if [ -z "${timer_note_seen[$timer_note_key]:-}" ]; then
            timer_note_seen[$timer_note_key]=1
            printf 'skipped|shape=timer|peer=tokio|flavor=current_thread|reason=timer-clock-mismatch\n' >&2
          fi
        fi
        if [ "$shape" != "timer" ] && [ -n "$leanin_ns" ]; then
          ratio="$(awk -v p="$peer_ns" -v l="$leanin_ns" 'BEGIN { if (l > 0) printf "%.3f", p / l; else printf "nan" }')"
          printf 'execpair|i=%s|shape=%s|peer=tokio|flavor=current_thread|leaninWorkers=%s|leaninCarriers=%s|peerWorkers=1|peerCarriers=1|leaninNsPerOp=%s|peerNsPerOp=%s|ratio=%s|topology=local\n' \
            "$cycle" "$shape" "$carrier" "$carrier" "$leanin_ns" "$peer_ns" "$ratio"
          summary_key="tokio|current_thread|1|1"
          if [ -z "${exec_min_leanin[$summary_key]:-}" ] || float_lt "${exec_min_leanin[$summary_key]}" "$leanin_ns"; then
            exec_min_leanin[$summary_key]="$leanin_ns"
          fi
          if [ -z "${exec_min_peer[$summary_key]:-}" ] || float_lt "${exec_min_peer[$summary_key]}" "$peer_ns"; then
            exec_min_peer[$summary_key]="$peer_ns"
          fi
        fi
      else
        failures+=("exec|i=$cycle|shape=$shape|peer=tokio|flavor=current_thread|carriers=1|status=failed")
      fi

      # Tokio multi_thread: all shapes at carrier count >= 2; cross-worker-wake requires >= 2.
      if run_peer_exec tokio multi_thread "$carrier" "$carrier" "$shape" "$ITERATIONS"; then
        peer_ns="$exec_out_ns"
        printf 'exec|i=%s|shape=%s|peer=tokio|flavor=multi_thread|workers=%s|carriers=%s|iterations=%s|nsPerOp=%s|p50Ns=na|p99Ns=na|p999Ns=na|loadBefore=%s|loadAfter=%s\n' \
          "$cycle" "$shape" "$carrier" "$carrier" "$ITERATIONS" "$peer_ns" \
          "$exec_out_load_before" "$exec_out_load_after"
        if [ "$shape" = "timer" ]; then
          timer_note_key="tokio|multi_thread"
          if [ -z "${timer_note_seen[$timer_note_key]:-}" ]; then
            timer_note_seen[$timer_note_key]=1
            printf 'skipped|shape=timer|peer=tokio|flavor=multi_thread|reason=timer-clock-mismatch\n' >&2
          fi
        fi
        if [ "$shape" != "timer" ] && [ -n "$leanin_ns" ]; then
          ratio="$(awk -v p="$peer_ns" -v l="$leanin_ns" 'BEGIN { if (l > 0) printf "%.3f", p / l; else printf "nan" }')"
          printf 'execpair|i=%s|shape=%s|peer=tokio|flavor=multi_thread|leaninWorkers=%s|leaninCarriers=%s|peerWorkers=%s|peerCarriers=%s|leaninNsPerOp=%s|peerNsPerOp=%s|ratio=%s|topology=local\n' \
            "$cycle" "$shape" "$carrier" "$carrier" "$carrier" "$carrier" "$leanin_ns" "$peer_ns" "$ratio"
          summary_key="tokio|multi_thread|${carrier}|${carrier}"
          if [ -z "${exec_min_leanin[$summary_key]:-}" ] || float_lt "${exec_min_leanin[$summary_key]}" "$leanin_ns"; then
            exec_min_leanin[$summary_key]="$leanin_ns"
          fi
          if [ -z "${exec_min_peer[$summary_key]:-}" ] || float_lt "${exec_min_peer[$summary_key]}" "$peer_ns"; then
            exec_min_peer[$summary_key]="$peer_ns"
          fi
        fi
      else
        failures+=("exec|i=$cycle|shape=$shape|peer=tokio|flavor=multi_thread|carriers=$carrier|status=failed")
      fi

      # Node: single_thread; meaningful shapes spawn-join, channel, timer at carrier count 1.
      if [ "$carrier" -gt 1 ]; then
        printf 'skipped|peer=node|flavor=single_thread|shape=%s|carriers=%s|reason=carrier-count-unsupported\n' \
          "$shape" "$carrier" >&2
      elif [ "$node_ok" -ne 1 ]; then
        printf 'skipped|peer=node|flavor=single_thread|shape=%s|carriers=%s|reason=node-missing\n' \
          "$shape" "$carrier" >&2
      elif [ "$shape" = "spawn-join" ] || [ "$shape" = "channel" ] || [ "$shape" = "timer" ]; then
        if run_peer_exec node single_thread 1 1 "$shape" "$ITERATIONS"; then
          peer_ns="$exec_out_ns"
          printf 'exec|i=%s|shape=%s|peer=node|flavor=single_thread|workers=1|carriers=1|iterations=%s|nsPerOp=%s|p50Ns=na|p99Ns=na|p999Ns=na|loadBefore=%s|loadAfter=%s\n' \
            "$cycle" "$shape" "$ITERATIONS" "$peer_ns" "$exec_out_load_before" "$exec_out_load_after"
          if [ "$shape" = "timer" ]; then
            timer_note_key="node|single_thread"
            if [ -z "${timer_note_seen[$timer_note_key]:-}" ]; then
              timer_note_seen[$timer_note_key]=1
              printf 'skipped|shape=timer|peer=node|flavor=single_thread|reason=timer-clock-mismatch\n' >&2
            fi
          fi
          if [ "$shape" != "timer" ] && [ -n "$leanin_ns" ]; then
            ratio="$(awk -v p="$peer_ns" -v l="$leanin_ns" 'BEGIN { if (l > 0) printf "%.3f", p / l; else printf "nan" }')"
            printf 'execpair|i=%s|shape=%s|peer=node|flavor=single_thread|leaninWorkers=%s|leaninCarriers=%s|peerWorkers=1|peerCarriers=1|leaninNsPerOp=%s|peerNsPerOp=%s|ratio=%s|topology=local\n' \
              "$cycle" "$shape" "$carrier" "$carrier" "$leanin_ns" "$peer_ns" "$ratio"
            summary_key="node|single_thread|1|1"
            if [ -z "${exec_min_leanin[$summary_key]:-}" ] || float_lt "${exec_min_leanin[$summary_key]}" "$leanin_ns"; then
              exec_min_leanin[$summary_key]="$leanin_ns"
            fi
            if [ -z "${exec_min_peer[$summary_key]:-}" ] || float_lt "${exec_min_peer[$summary_key]}" "$peer_ns"; then
              exec_min_peer[$summary_key]="$peer_ns"
            fi
          fi
        else
          failures+=("exec|i=$cycle|shape=$shape|peer=node|flavor=single_thread|carriers=1|status=failed")
        fi
      else
        printf 'skipped|peer=node|flavor=single_thread|shape=%s|carriers=%s|reason=shape-unsupported\n' \
          "$shape" "$carrier" >&2
      fi
    done
  done

  local summary_peer summary_flavor summary_workers summary_carriers
  local min_leanin min_peer
  for summary_key in "${summary_keys[@]}"; do
    IFS='|' read -r summary_peer summary_flavor summary_workers summary_carriers <<<"$summary_key"
    min_leanin="${exec_min_leanin[$summary_key]:-na}"
    min_peer="${exec_min_peer[$summary_key]:-na}"
    printf 'execsummary|commit=%s|kernel=%s|cpuPlatform=%s|cores=%s|pinning=%s|node=%s|tokio=%s|clientTopology=local|peer=%s|flavor=%s|workers=%s|carriers=%s|minLeaninNsPerOp=%s|minPeerNsPerOp=%s\n' \
      "$commit" "$(sanitize_str "$kernel")" "$host_cpu_platform" "$host_cores" "$host_pinning" \
      "$node_display" "$tokio_display" "$summary_peer" "$summary_flavor" \
      "$summary_workers" "$summary_carriers" "$min_leanin" "$min_peer"
  done

  if [ "${#failures[@]}" -ne 0 ]; then
    local f
    for f in "${failures[@]}"; do
      printf 'contract-failure|%s\n' "$f" >&2
    done
    return 1
  fi
  return 0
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
  read_host_meta

  if [ "$SUITE" = "executor" ]; then
    if [ "$serve_mode" = "1" ] || [ -n "$server_host" ]; then
      printf 'setup-error|bad-argument|arg=--suite|value=executor|reason=requires-local-mode\n' >&2
      exit 2
    fi
    run_executor_suite "$commit" "$kernel"
    exit $?
  fi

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
    connect_host="$(derive_connect_host "$bind_host_peer")"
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
      emit_summary "$commit" "$node_display" "$kernel" "$tokio_display" "$client_choice" "$server_host_display"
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
      printf 'pair|i=%s|mode=%s|leaninRps=%s|nodeRps=%s|ratio=%s|leanWorkers=%s|leanCarriers=%s|peerWorkers=1|peerCarriers=1|bindHost=%s|topology=%s\n' \
        "$c" "$m" "${a_rps[$c]}" "${b_rps[$c]}" "$ratio" \
        "$LEAN_WORKERS" "$LEAN_WORKERS" "$(sanitize_str "$bind_host")" "$topology"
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
      printf 'pair|i=%s|mode=%s|leaninRps=%s|tokioRps=%s|ratio=%s|leanWorkers=%s|leanCarriers=%s|peerWorkers=%s|peerCarriers=%s|bindHost=%s|topology=%s\n' \
        "$c" "$m" "${a_rps[$c]}" "${tokio_rps_val[$c]}" "$ratio" \
        "$LEAN_WORKERS" "$LEAN_WORKERS" "$TOKIO_WORKERS" "$TOKIO_WORKERS" \
        "$(sanitize_str "$bind_host")" "$topology"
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
      printf 'pair|i=%s|mode=%s|control=client-ceiling|leaninRps=%s|ceilingRps=%s|ratio=%s|leanWorkers=%s|leanCarriers=%s|peerWorkers=1|peerCarriers=1|bindHost=%s|topology=%s\n' \
        "$c" "$m" "${a_rps[$c]}" "${ceiling_rps_val[$c]}" "$ratio" \
        "$LEAN_WORKERS" "$LEAN_WORKERS" "$(sanitize_str "$bind_host")" "$topology"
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

  emit_summary "$commit" "$node_display" "$kernel" "$tokio_display" "$client_choice" "$server_host_display"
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
