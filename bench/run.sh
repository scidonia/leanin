#!/usr/bin/env bash
#
# Standing external performance benchmark: paired, interleaved LeanIn vs Node echo sessions.
#
# One invocation runs ROUNDS cycles of A (leanin, mode cycling async/cps/vm) followed by B (node),
# all on loopback, recording per-session round-trips per second and host load averages, and printing
# a ratio for each pair whose two sessions completed. It is a measurement instrument: records are
# printed, not asserted. Exit status is nonzero only on setup/contract failure, where the incomplete
# or unpaired session is named after all records have been printed.
#
# Usage, from the repository root:
#   nix develop -c bash bench/run.sh
#
# Environment knobs: ROUNDS (cycles, default 3), CONNS (8), REQS (10000), PAYLOAD (1024 bytes),
# BUILD=1 (rebuild defuncEcho), LEAN_PORT (8391), NODE_PORT (8392), CLIENT_TIMEOUT (120 s),
# NODE_KILL=1 (contract self-check: kills the first node server once it listens, forcing the
# unpaired-run failure path that the session contract must name and fail on).

set -uo pipefail

ROUNDS="${ROUNDS:-3}"
CONNS="${CONNS:-8}"
REQS="${REQS:-10000}"
PAYLOAD="${PAYLOAD:-1024}"
BUILD="${BUILD:-0}"
LEAN_PORT="${LEAN_PORT:-8391}"
NODE_PORT="${NODE_PORT:-8392}"
CLIENT_TIMEOUT="${CLIENT_TIMEOUT:-120}"
MODES=(async cps vm)

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root" || {
  printf 'setup-error|cannot-enter|path=%s\n' "$root" >&2
  exit 2
}

tmpdir="$(mktemp -d)"
active_pid=""
# shellcheck disable=SC2329 # invoked through the EXIT/INT/TERM traps below
cleanup() {
  if [ -n "${active_pid:-}" ]; then
    kill "$active_pid" 2>/dev/null || true
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
  fi
  if [ -n "${tmpdir:-}" ]; then
    rm -rf "$tmpdir"
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

port_open() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

sanitize() {
  tr '\n|' ' /'
}

float_lt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(b < a) }'
}

failures=()

run_session() { # <i> <arm> <kind: leanin|node> <leanin-mode>
  local i="$1" arm="$2" kind="$3" lean_mode="$4"
  local port mode_field server_log load_before load_after
  local ready=0 try client_status=125
  local expected=$((CONNS * REQS))
  local client_out="$tmpdir/client-${arm}-${i}.out"
  local client_err="$tmpdir/client-${arm}-${i}.err"
  local client_count=0 client_line="" c_rounds="" c_rps="" complete=0 detail

  if [ "$arm" = "A" ]; then
    port="$LEAN_PORT"
    mode_field="$lean_mode"
  else
    port="$NODE_PORT"
    mode_field="node"
  fi
  server_log="$tmpdir/server-${arm}-${i}.log"
  load_before="$(cut -d' ' -f1-3 /proc/loadavg)"

  if [ "$kind" = "leanin" ]; then
    "$root/bench/echo-lean" "$port" "$lean_mode" >"$server_log" 2>&1 &
  else
    node "$root/bench/echo-node.js" "$port" >"$server_log" 2>&1 &
  fi
  active_pid=$!

  for ((try = 0; try < 200; try++)); do
    if port_open "$port"; then
      ready=1
      break
    fi
    if ! kill -0 "$active_pid" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done

  if [ "$arm" = "B" ] && [ "${NODE_KILL:-0}" = "1" ] && [ "$i" = "1" ] && [ "$ready" = "1" ]; then
    printf 'forced-kill|i=%s|arm=%s|mode=%s\n' "$i" "$arm" "$mode_field" >&2
    kill "$active_pid" 2>/dev/null || true
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
  fi

  if [ "$ready" = "1" ]; then
    timeout -k 5 "$CLIENT_TIMEOUT" python3 "$root/bench/echo-client.py" \
      127.0.0.1 "$port" "$CONNS" "$REQS" "$PAYLOAD" \
      >"$client_out" 2>"$client_err"
    client_status=$?
  fi

  if [ -n "$active_pid" ]; then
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
    printf 'session|i=%s|arm=%s|mode=%s|rounds=%s|rps=%s|loadBefore=%s|loadAfter=%s\n' \
      "$i" "$arm" "$mode_field" "$c_rounds" "$c_rps" "$load_before" "$load_after"
    if [ "$arm" = "A" ]; then
      a_complete[i]=1
      a_mode[i]="$lean_mode"
      a_rps[i]="$c_rps"
    else
      b_complete[i]=1
      b_rps[i]="$c_rps"
    fi
  else
    detail="ready=$ready clientStatus=$client_status expectedRounds=$expected observedClientRounds=${c_rounds:-0} clientLine=[$client_line]"
    if [ -s "$client_err" ]; then
      detail="$detail clientErr=[$(head -n 1 "$client_err" | sanitize)]"
    fi
    if [ -s "$server_log" ]; then
      detail="$detail serverLog=[$(tail -n 1 "$server_log" | sanitize)]"
    fi
    printf 'session|i=%s|arm=%s|mode=%s|status=incomplete|rounds=%s|rps=0|loadBefore=%s|loadAfter=%s|detail=%s\n' \
      "$i" "$arm" "$mode_field" "${c_rounds:-0}" "$load_before" "$load_after" "$detail"
    failures+=("session|i=$i|arm=$arm|mode=$mode_field|status=incomplete|$detail")
  fi
}

main() {
  local commit kernel node_raw node_major node_display node_ok=0
  local c r m port order_seq order_names order_literal
  local a_ok b_ok ratio
  local -a order_parts=() pair_names=()
  local -A pair_count=() min_leanin=() min_node=()

  commit="$(git rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  kernel="$(uname -r)"

  if ! [[ $ROUNDS =~ ^[0-9]+$ ]] || [ "$ROUNDS" -lt 1 ] ||
    ! [[ $CONNS =~ ^[0-9]+$ ]] || [ "$CONNS" -lt 1 ] ||
    ! [[ $REQS =~ ^[0-9]+$ ]] || [ "$REQS" -lt 1 ] ||
    ! [[ $PAYLOAD =~ ^[0-9]+$ ]] || [ "$PAYLOAD" -lt 1 ]; then
    printf 'setup-error|bad-parameters|rounds=%s|conns=%s|reqs=%s|payload=%s\n' \
      "$ROUNDS" "$CONNS" "$REQS" "$PAYLOAD" >&2
    exit 2
  fi

  node_display="absent"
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
  if [ "$node_ok" -ne 1 ]; then
    printf 'blocked|node-missing|need=node>=18|observed=%s\n' "$node_display"
  fi

  for port in "$LEAN_PORT" "$NODE_PORT"; do
    if port_open "$port"; then
      printf 'setup-error|port-in-use|port=%s\n' "$port" >&2
      exit 2
    fi
  done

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
    printf 'summary|commit=%s|node=%s|kernel=%s\n' "$commit" "$node_display" "$kernel"
    printf 'summary|order=%s\n' "$order_literal"
    for m in "${MODES[@]}"; do
      printf 'summary|mode=%s|pairs=0|leaninMinRps=na|nodeMinRps=na\n' "$m"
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

  for ((c = 1; c <= ROUNDS; c++)); do
    m="${MODES[$(((c - 1) % 3))]}"
    order_parts+=("A" "B")
    pair_names+=("a${c}=lean-${m}" "b${c}=node")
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
    a_ok="${a_complete[$c]:-0}"
    b_ok="${b_complete[$c]:-0}"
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
  done

  printf 'summary|commit=%s|node=%s|kernel=%s\n' "$commit" "$node_display" "$kernel"
  printf 'summary|order=%s\n' "$order_literal"
  for m in "${MODES[@]}"; do
    if [ "${pair_count[$m]:-0}" -gt 0 ]; then
      printf 'summary|mode=%s|pairs=%s|leaninMinRps=%s|nodeMinRps=%s\n' \
        "$m" "${pair_count[$m]}" "${min_leanin[$m]}" "${min_node[$m]}"
    else
      printf 'summary|mode=%s|pairs=0|leaninMinRps=na|nodeMinRps=na\n' "$m"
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

main "$@"
