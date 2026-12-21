#!/usr/bin/env bash
#
# Wake-handshake measurement harness for the socket shim.
#
# Builds no files in the repository: all driver binaries, server logs and source archives live
# outside it. Subcommands:
#   header <base-commit> <head-commit>
#       Prints provenance, host, toolchain, build, wrap-flag and source hashes.
#   c-wake <base-bin> <head-bin> <iterations> <cycles>
#       Alternates fresh-process base/head arms, printing crun| lines with the observed samples and
#       per-cycle ccycle| lines with same-cycle head-over-base max ratios.
#   counts <base-bin> <head-bin>
#       Runs the deterministic observer driver once per side and prints countsrun| lines plus the
#       driver's whbench|counts|scenario=... records.
#   echo <workers> <conns> <rounds> <cycles> <port0> <base-server> <head-server> <client>
#       Runs alternating fresh-server echo arms, printing erun| lines with load before/after and
#       ecycle| lines with same-cycle head-over-base rps ratios.
#   help
#
set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
repo_root="$(cd "$script_dir/.." && pwd)" || exit 2

WRAP_FLAGS="-Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send -Wl,--wrap=uv_run -Wl,--wrap=uv_loop_init -Wl,--wrap=uv_timer_init -Wl,--wrap=uv_timer_start -Wl,--wrap=uv_timer_stop -Wl,--wrap=uv_close -Wl,--wrap=uv_listen -Wl,--wrap=uv_accept -Wl,--wrap=malloc -Wl,--wrap=realloc -Wl,--wrap=calloc -Wl,--wrap=memcpy -Wl,--wrap=__memcpy_chk -Wl,--wrap=uv_try_write -Wl,--wrap=uv_write"

fail() { printf 'wake-handshake: %s\n' "$*" >&2; exit 2; }
usage_error() { printf 'wake-handshake: %s\n' "$*" >&2; exit 2; }

usage() {
  cat <<'EOF'
usage: bash bench/wake-handshake.sh <subcommand> [arguments]
  header <base-commit> <head-commit>
  c-wake <base-bin> <head-bin> <iterations> <cycles>
  counts <base-bin> <head-bin>
  echo <workers> <conns> <rounds> <cycles> <port0> <base-server> <head-server> <client>
  help
EOF
}

sanitize() {
  tr '\n' ' ' | tr -d '\r' | sed 's/|/\//g; s/[[:space:]]\+/ /g; s/^ //; s/ $//'
}

loadavg() { awk '{print $1"/"$2"/"$3}' /proc/loadavg; }
host_name() { cat /proc/sys/kernel/hostname 2>/dev/null || hostname 2>/dev/null || printf 'unknown'; }
kernel_name() { uname -r; }
cpu_model() { awk -F': *' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null | sanitize; }
core_count() { nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf 'unknown'; }
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
pinning_value="none"

sha256_file() {
  if [ -f "$1" ]; then sha256sum "$1" | awk '{print $1}'; else printf 'unavailable'; fi
}

sha256_rev_path() {
  local out
  if out="$(git -C "$repo_root" show "$1:$2" 2>/dev/null | sha256sum | awk '{print $1}')" &&
    [ -n "$out" ]; then
    printf '%s' "$out"
  else
    printf 'unavailable'
  fi
}

version_cmd() {
  local cmd="$1"
  shift
  if command -v "$cmd" >/dev/null 2>&1; then
    "$cmd" "$@" 2>&1 | head -n 1 | sanitize
  else
    printf 'absent'
  fi
}

resolve_commits() {
  base_commit="${WAKE_BASE_COMMIT:-}"
  head_commit="${WAKE_HEAD_COMMIT:-}"
  if [ -z "$head_commit" ]; then
    head_commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
  fi
  if [ -z "$base_commit" ]; then
    base_commit="$(git -C "$repo_root" rev-parse 'HEAD~4' 2>/dev/null || true)"
  fi
  [ -n "$base_commit" ] || base_commit="unknown"
  [ -n "$head_commit" ] || head_commit="unknown"
}

check_positive_int() {
  local name="$1" val="$2"
  [[ "$val" =~ ^[1-9][0-9]*$ ]] || usage_error "$name must be a positive integer: [$val]"
}

wait_port() {
  local port="$1" tries=0
  while [ "$tries" -lt 300 ]; do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.05
  done
  return 1
}

sample_stats() {
  local samples="$1" iters="$2" n
  n="$(printf '%s' "$samples" | awk -F',' '{print NF}')"
  [ "$n" -eq "$iters" ] || return 1
  printf '%s\n' "$samples" | tr ',' '\n' | sort -n | awk '
    { a[NR] = $1 }
    END {
      n = NR;
      r50 = int((50 * n + 99) / 100);
      if (r50 < 1) r50 = 1;
      if (r50 > n) r50 = n;
      r99 = int((99 * n + 99) / 100);
      if (r99 < 1) r99 = 1;
      if (r99 > n) r99 = n;
      over = 0;
      for (i = 1; i <= n; i++) if ((a[i] + 0) > 50000000) over++;
      printf "%s %s %s %s %d", a[r50], a[r99], a[n], a[1], over;
    }'
}

cmd_header() {
  [ "$#" -eq 2 ] || usage_error "usage: header <base-commit> <head-commit>"
  local base="$1" head="$2"
  local date host kernel cpu cores
  date="$(now_utc)"
  host="$(host_name | sanitize)"
  kernel="$(kernel_name | sanitize)"
  cpu="$(cpu_model)"
  cores="$(core_count)"

  local base_netuv head_netuv base_io head_io
  base_netuv="$(sha256_rev_path "$base" c/netuv.c)"
  head_netuv="$(sha256_rev_path "$head" c/netuv.c)"
  base_io="$(sha256_rev_path "$base" LeanIn/Runtime/Io.lean)"
  head_io="$(sha256_rev_path "$head" LeanIn/Runtime/Io.lean)"

  local lean_v lake_v cc_v rustc_v uv_v
  lean_v="$(version_cmd lean --version)"
  lake_v="$(version_cmd lake --version)"
  cc_v="$(version_cmd cc --version)"
  rustc_v="$(version_cmd rustc --version)"
  if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists libuv 2>/dev/null; then
    uv_v="$(pkg-config --modversion libuv 2>/dev/null | sanitize)"
  else
    uv_v="absent"
  fi

  local base_build_rc="${WAKE_BASE_BUILD_RC:-unset}"
  local head_build_rc="${WAKE_HEAD_BUILD_RC:-unset}"
  local prebuild_no_lake="${WAKE_PREBUILD_NO_LAKE:-unset}"

  printf 'header|baseCommit=%s|headCommit=%s|date=%s|host=%s|kernel=%s|cpu=%s|cores=%s|pinning=%s\n' \
    "$base" "$head" "$date" "$host" "$kernel" "$cpu" "$cores" "$pinning_value"
  printf 'header|toolchain|lean=%s|lake=%s|cc=%s|rustc=%s|libuv=%s\n' \
    "$lean_v" "$lake_v" "$cc_v" "$rustc_v" "$uv_v"
  printf 'header|build|baseSource=git-archive-outside-repository|headSource=git-archive-outside-repository|preBuildLakeAbsent=%s|baseBuildCmd=lake build netuv defuncEcho|baseBuildRc=%s|headBuildCmd=lake build netuv defuncEcho|headBuildRc=%s|clientBuildCmd=rustc -O bench/echo-client.rs|driverCompileCmd=cc -O2 -pthread -I<lean-prefix>/include -c bench/wake-handshake.c|driverLinkCmd=leanc -O2 -pthread <object> <arm>/.lake/build/lib/libnetuv.a -luv <wrap-flags>\n' \
    "$prebuild_no_lake" "$base_build_rc" "$head_build_rc"
  printf 'header|wrapFlags=%s\n' "$WRAP_FLAGS"
  printf 'header|hashes|baseNetuv=%s|headNetuv=%s|baseIoLean=%s|headIoLean=%s|wakeHandshakeC=%s|wakeHandshakeSh=%s|echoClientRs=%s\n' \
    "$base_netuv" "$head_netuv" "$base_io" "$head_io" \
    "$(sha256_file "$repo_root/bench/wake-handshake.c")" \
    "$(sha256_file "$repo_root/bench/wake-handshake.sh")" \
    "$(sha256_file "$repo_root/bench/echo-client.rs")"
  printf 'header|harness|subcommands=header c-wake counts echo help|rawRecord=bench/results/wake-handshake-02b4c9c.txt|sidecar=bench/results/campaign-wake-handshake-02b4c9c.md\n'
}

cmd_cwake() {
  [ "$#" -eq 4 ] || usage_error "usage: c-wake <base-bin> <head-bin> <iterations> <cycles>"
  local base_bin="$1" head_bin="$2" iters="$3" cycles="$4"
  check_positive_int iterations "$iters"
  check_positive_int cycles "$cycles"
  [ -x "$base_bin" ] || fail "missing executable base driver: $base_bin"
  [ -x "$head_bin" ] || fail "missing executable head driver: $head_bin"
  resolve_commits

  local date host kernel cpu cores
  date="$(now_utc)"
  host="$(host_name | sanitize)"
  kernel="$(kernel_name | sanitize)"
  cpu="$(cpu_model)"
  cores="$(core_count)"
  printf 'cheader|baseCommit=%s|headCommit=%s|date=%s|host=%s|kernel=%s|cpu=%s|cores=%s|pinning=%s|baseDriverHash=%s|headDriverHash=%s|echoClientRsHash=%s|harnessHash=%s\n' \
    "$base_commit" "$head_commit" "$date" "$host" "$kernel" "$cpu" "$cores" "$pinning_value" \
    "$(sha256_file "$base_bin")" "$(sha256_file "$head_bin")" \
    "$(sha256_file "$repo_root/bench/echo-client.rs")" \
    "$(sha256_file "$repo_root/bench/wake-handshake.sh")"

  local c side bin order sides out rc line got_iters samples stats
  local p50 p99 max min over
  local base_p50 base_p99 base_max head_p50 head_p99 head_max
  for ((c = 1; c <= cycles; c++)); do
    if ((c % 2 == 1)); then
      order="base-head"
      sides="base head"
    else
      order="head-base"
      sides="head base"
    fi
    base_p50=""
    base_p99=""
    base_max=""
    head_p50=""
    head_p99=""
    head_max=""
    for side in $sides; do
      if [ "$side" = base ]; then bin="$base_bin"; else bin="$head_bin"; fi
      local lb la
      lb="$(loadavg)"
      out="$(timeout 240 "$bin" wake "$iters" 2>&1)"
      rc=$?
      la="$(loadavg)"
      if [ "$rc" -ne 0 ]; then
        printf '%s\n' "$out" >&2
        printf 'crun|phase=error|side=%s|i=%s|order=%s|reason=driver-failed|rc=%s\n' \
          "$side" "$c" "$order" "$rc"
        exit 2
      fi
      line="$(printf '%s\n' "$out" | grep -m1 '^whbench|c-wake|' || true)"
      if [ -z "$line" ]; then
        printf '%s\n' "$out" >&2
        printf 'crun|phase=error|side=%s|i=%s|order=%s|reason=missing-record\n' \
          "$side" "$c" "$order"
        exit 2
      fi
      got_iters="$(printf '%s' "$line" | sed -n 's/.*|iterations=\([0-9][0-9]*\)|samplesNs=.*/\1/p')"
      samples="$(printf '%s' "$line" | sed -n 's/.*|samplesNs=\(.*\)$/\1/p')"
      if [ "$got_iters" != "$iters" ] || ! [[ "$samples" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
        printf '%s\n' "$line" >&2
        printf 'crun|phase=error|side=%s|i=%s|order=%s|reason=malformed-record\n' \
          "$side" "$c" "$order"
        exit 2
      fi
      if ! stats="$(sample_stats "$samples" "$iters")"; then
        printf 'crun|phase=error|side=%s|i=%s|order=%s|reason=sample-count-mismatch\n' \
          "$side" "$c" "$order"
        exit 2
      fi
      read -r p50 p99 max min over <<<"$stats"
      printf 'crun|side=%s|i=%s|order=%s|iterations=%s|p50Ns=%s|p99Ns=%s|maxNs=%s|minNs=%s|over50ms=%s|loadBefore=%s|loadAfter=%s|samplesNs=%s\n' \
        "$side" "$c" "$order" "$iters" "$p50" "$p99" "$max" "$min" "$over" \
        "$lb" "$la" "$samples"
      if [ "$side" = base ]; then
        base_p50="$p50"
        base_p99="$p99"
        base_max="$max"
      else
        head_p50="$p50"
        head_p99="$p99"
        head_max="$max"
      fi
    done
    local ratio
    ratio="$(awk -v b="$base_max" -v h="$head_max" 'BEGIN { if ((b + 0) > 0) printf "%.4f", (h + 0) / (b + 0); else printf "na" }')"
    printf 'ccycle|i=%s|baseP50Ns=%s|headP50Ns=%s|baseP99Ns=%s|headP99Ns=%s|baseMaxNs=%s|headMaxNs=%s|headOverBaseMax=%s\n' \
      "$c" "$base_p50" "$head_p50" "$base_p99" "$head_p99" "$base_max" "$head_max" "$ratio"
  done
}

cmd_counts() {
  [ "$#" -eq 2 ] || usage_error "usage: counts <base-bin> <head-bin>"
  local base_bin="$1" head_bin="$2"
  [ -x "$base_bin" ] || fail "missing executable base driver: $base_bin"
  [ -x "$head_bin" ] || fail "missing executable head driver: $head_bin"
  local side bin lb la out rc n scen
  for side in base head; do
    if [ "$side" = base ]; then bin="$base_bin"; else bin="$head_bin"; fi
    lb="$(loadavg)"
    out="$(timeout 60 "$bin" counts 2>&1)"
    rc=$?
    la="$(loadavg)"
    if [ "$rc" -ne 0 ] || printf '%s\n' "$out" | grep -q '^whbench|setup-error|'; then
      printf 'countsrun|side=%s|loadBefore=%s|loadAfter=%s|rc=%s\n' "$side" "$lb" "$la" "$rc"
      printf '%s\n' "$out"
      printf '%s\n' "$out" >&2
      exit 2
    fi
    n="$(printf '%s\n' "$out" | grep -c '^whbench|counts|scenario=' || true)"
    if [ "$n" -ne 4 ]; then
      printf 'countsrun|side=%s|loadBefore=%s|loadAfter=%s|rc=%s\n' "$side" "$lb" "$la" "$rc"
      printf '%s\n' "$out"
      exit 2
    fi
    for scen in owner-unparked-writev parked-foreign-writev owner-unparked-wheel-wake writev-full-trywrite-alloc; do
      if ! printf '%s\n' "$out" | grep -q "^whbench|counts|scenario=$scen|"; then
        printf '%s\n' "$out" >&2
        fail "missing counts scenario $scen on side $side"
      fi
    done
    printf 'countsrun|side=%s|loadBefore=%s|loadAfter=%s\n' "$side" "$lb" "$la"
    printf '%s\n' "$out"
  done
}

cmd_echo() {
  [ "$#" -eq 8 ] ||
    usage_error "usage: echo <workers> <conns> <rounds> <cycles> <port0> <base-server> <head-server> <client>"
  local workers="$1" conns="$2" rounds="$3" cycles="$4" port0="$5"
  local base_server="$6" head_server="$7" client="$8"
  check_positive_int workers "$workers"
  check_positive_int conns "$conns"
  check_positive_int rounds "$rounds"
  check_positive_int cycles "$cycles"
  [[ "$port0" =~ ^[1-9][0-9]*$ ]] || usage_error "port0 must be a positive integer: [$port0]"
  [ "$port0" -le 65535 ] || usage_error "port0 out of range: [$port0]"
  [ -x "$base_server" ] || fail "missing executable base server: $base_server"
  [ -x "$head_server" ] || fail "missing executable head server: $head_server"
  [ -x "$client" ] || fail "missing executable client: $client"
  local base_lib head_lib
  base_lib="$(cd "$(dirname "$base_server")/../lib" 2>/dev/null && pwd)" ||
    fail "missing library directory for base server"
  head_lib="$(cd "$(dirname "$head_server")/../lib" 2>/dev/null && pwd)" ||
    fail "missing library directory for head server"
  resolve_commits

  local shape="w${workers}-c${conns}"
  local date host kernel cpu cores
  date="$(now_utc)"
  host="$(host_name | sanitize)"
  kernel="$(kernel_name | sanitize)"
  cpu="$(cpu_model)"
  cores="$(core_count)"
  printf 'erun|phase=start|shape=%s|workers=%s|conns=%s|rounds=%s|payload=1024|mode=async|baseCommit=%s|headCommit=%s|date=%s|host=%s|kernel=%s|cpu=%s|cores=%s|pinning=%s|load=%s\n' \
    "$shape" "$workers" "$conns" "$rounds" "$base_commit" "$head_commit" "$date" "$host" \
    "$kernel" "$cpu" "$cores" "$pinning_value" "$(loadavg)"

  local port="$port0" c side server arm_lib order sides lb la log pid out rc rps
  local base_rps head_rps ratio
  for ((c = 1; c <= cycles; c++)); do
    if ((c % 2 == 1)); then
      order="base-head"
      sides="base head"
    else
      order="head-base"
      sides="head base"
    fi
    base_rps=""
    head_rps=""
    for side in $sides; do
      if [ "$side" = base ]; then
        server="$base_server"
        arm_lib="$base_lib"
      else
        server="$head_server"
        arm_lib="$head_lib"
      fi
      [ "$port" -le 65535 ] || fail "port range exhausted at $port"
      lb="$(loadavg)"
      log="$(mktemp "${TMPDIR:-/tmp}/wake-handshake-echo.XXXXXX")" ||
        fail "cannot create temporary server log"
      LD_LIBRARY_PATH="$arm_lib" "$server" "$port" async --bind-host 127.0.0.1 \
        --workers "$workers" >"$log" 2>&1 &
      pid=$!
      if ! wait_port "$port"; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        cat "$log" >&2 || true
        rm -f "$log"
        printf 'erun|phase=error|shape=%s|i=%s|order=%s|side=%s|reason=server-not-ready|port=%s\n' \
          "$shape" "$c" "$order" "$side" "$port"
        exit 2
      fi
      sleep 0.1
      out="$(timeout 240 "$client" 127.0.0.1 "$port" "$conns" "$rounds" 1024 2>&1)"
      rc=$?
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      la="$(loadavg)"
      printf 'erun|shape=%s|i=%s|order=%s|side=%s|workers=%s|conns=%s|rounds=%s|payload=1024|mode=async|loadBefore=%s|loadAfter=%s|rc=%s|client=%s\n' \
        "$shape" "$c" "$order" "$side" "$workers" "$conns" "$rounds" "$lb" "$la" "$rc" "$out"
      if [ "$rc" -ne 0 ]; then
        cat "$log" >&2 || true
        rm -f "$log"
        printf 'erun|phase=error|shape=%s|i=%s|order=%s|side=%s|reason=client-failed|rc=%s\n' \
          "$shape" "$c" "$order" "$side" "$rc"
        exit 2
      fi
      rps="$(printf '%s' "$out" | sed -n 's/.*|rps=\([0-9][0-9.]*\).*/\1/p' | tail -n 1)"
      if [ -z "$rps" ]; then
        rm -f "$log"
        printf 'erun|phase=error|shape=%s|i=%s|order=%s|side=%s|reason=client-record-missing\n' \
          "$shape" "$c" "$order" "$side"
        exit 2
      fi
      if [ "$side" = base ]; then base_rps="$rps"; else head_rps="$rps"; fi
      rm -f "$log"
      port=$((port + 1))
    done
    ratio="$(awk -v b="$base_rps" -v h="$head_rps" 'BEGIN { if ((b + 0) > 0) printf "%.4f", (h + 0) / (b + 0); else printf "na" }')"
    printf 'ecycle|shape=%s|i=%s|baseRps=%s|headRps=%s|headOverBase=%s\n' \
      "$shape" "$c" "$base_rps" "$head_rps" "$ratio"
  done
  printf 'erun|phase=end|shape=%s|workers=%s|conns=%s|rounds=%s|payload=1024|mode=async|baseCommit=%s|headCommit=%s|date=%s|host=%s|kernel=%s|cpu=%s|cores=%s|pinning=%s|load=%s\n' \
    "$shape" "$workers" "$conns" "$rounds" "$base_commit" "$head_commit" "$(now_utc)" \
    "$host" "$kernel" "$cpu" "$cores" "$pinning_value" "$(loadavg)"
}

cmd="${1:-help}"
if [ "$#" -gt 0 ]; then shift; fi
case "$cmd" in
  header) cmd_header "$@" ;;
  c-wake) cmd_cwake "$@" ;;
  counts) cmd_counts "$@" ;;
  echo) cmd_echo "$@" ;;
  help | -h | --help) usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac
