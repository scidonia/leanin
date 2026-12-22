#!/usr/bin/env bash
#
# Compiled echo allocation-arc contract. See tests/echo-allocation-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/echo-allocation-contract.sh EA1
#   nix develop -c bash tests/echo-allocation-contract.sh EA2
#   nix develop -c bash tests/echo-allocation-contract.sh EA3
#   nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async|awaitOp|paired --out <dir> [options]
#   nix develop -c bash tests/echo-allocation-contract.sh MEASURE --help
#
# EA2 drives the compiled public `defuncEcho async` server under Valgrind callgrind on an ephemeral
# local loopback port with workers 2, toggles instrumentation on only for the fixed 1 connection x
# 1000 rounds x 1024 byte loopback session, turns it off and lets the terminating dump be written,
# and parses `callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no` for the
# incoming call arcs of `lean_alloc_small_object_core` and `lean_alloc_object`. It asserts byte-exact
# echo for every round, zero selected `amEcho` state/continuation caller arcs into
# `lean_alloc_small_object_core`, and same-run controls: nonzero alloc_small total (parser reach),
# nonzero selected `amEcho` caller arcs into `lean_alloc_object` (positive selected caller), and a
# scratch mutated annotation where one injected `amEcho_step...lam` alloc_small caller is detected.
# No timing, throughput or rps threshold is asserted; the client's timing text is printed as
# non-asserting MEASURE output.
#
# EA3 builds a scratch compiled `async def` loop driver from the tree under test, prints a readiness
# line and blocks on a FIFO until callgrind instrumentation is toggled on, then runs the fixed 1000
# awaits of `Machine.awaitOp` over synchronous `Task.Async.ofIO (pure 1)` and exits, writing the dump.
# It parses the same annotation form for arcs from `LeanIn_Async_Machine_awaitOp` callers into any
# `Std_Mutex_atomically` block and asserts zero selected mutex arcs while asserting the driver printed
# `awaitop|value=1000` and exited 0. Same-run controls require nonzero selected await callers into
# `lean_alloc_closure`, nonzero total incoming arcs into `lean_alloc_object` and
# `lean_alloc_small_object_core`, and a scratch mutated annotation injecting one selected mutex arc
# (adding the block when absent) that the detector reports as selected/total original+1. No timing or
# clock threshold is asserted; atomic, allocator, closure and lock counts are printed as
# non-asserting MEASURE text only.
#
# EA1 is a pure file-text record-identity scenario over tracked `docs/PERFORMANCE.md`: it checks the
# A255 record heading/placement, §1-§22 structure (17 base numbered sections plus D254 §18, L256 §19
# and C275 §20 before A255, then A294 §21 and W291 §22 after A255), metadata block and source SHA-256 relations,
# required subsections, async/awaitOp/paired tables and values, decision/residual/limits/no-threshold
# passages, and exact MEASURE invocations/raw file names; it builds and executes nothing.
#
# MEASURE is a non-asserting raw-record mode (`--workload async|awaitOp|paired`) that writes
# `ea255|measure|...` provenance/symbol/caller records and `ea255|pair|...` per-cycle records to its
# outside-repository `--out` directory (`records.txt` or `paired.records.txt`) and stdout. It asserts
# no timing, throughput, instruction or allocation threshold, never writes tracked files, and never
# replaces EA1/EA2/EA3.
#
# Exit status: 0 every Then and control holds (or MEASURE completed its records); 1 the scenario's
# own Then failed (EA1 record-identity assertion, client echo/round failure, early server exit,
# nonzero selected alloc_small arcs, driver output/exit failure, or nonzero selected mutex arcs);
# 2 a setup condition before the
# assertion (build, missing tool or client, server listen watchdog, readiness/pipe/watchdog failure,
# callgrind control/dump/annotate failure, missing parsed block, an absent lean_alloc_closure block or
# zero selected alloc_closure callers, failed validity control, or a watchdog expiry, always a setup
# error; MEASURE build/client/server/annotation/detector/watchdog or option/setup failures are also
# setup errors).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'echo-allocation-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'echo-allocation-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_EA2_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_EA2_BUILD_WATCHDOG:-1800}"
readonly listen_watchdog="${LEANIN_EA2_LISTEN_WATCHDOG:-60}"
readonly ea3_watchdog="${LEANIN_EA3_WATCHDOG:-$watchdog}"
readonly ea3_build_watchdog="${LEANIN_EA3_BUILD_WATCHDOG:-$build_watchdog}"
readonly ea3_ready_watchdog="${LEANIN_EA3_READY_WATCHDOG:-60}"
readonly client_conns=1
readonly client_rounds=1000
readonly client_payload_bytes=1024
readonly client_expected_rounds=$((client_conns * client_rounds))

case "$scenario" in
  EA1 | EA2 | EA3 | MEASURE) ;;
  *)
    printf 'usage: %s EA1|EA2|EA3|MEASURE\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'echo-allocation-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'echo-allocation-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

bounded() {
  timeout "$watchdog" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a scratch directory"
server_pid=""
driver_pid=""
ea3_fd_open=0

cleanup() {
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill -TERM "$server_pid" 2>/dev/null || true
    for ((i = 0; i < 100; i++)); do
      kill -0 "$server_pid" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$server_pid" 2>/dev/null; then
      kill -KILL "$server_pid" 2>/dev/null || true
    fi
    wait "$server_pid" 2>/dev/null || true
  fi
  if [ -n "$driver_pid" ] && kill -0 "$driver_pid" 2>/dev/null; then
    kill -TERM "$driver_pid" 2>/dev/null || true
    for ((i = 0; i < 100; i++)); do
      kill -0 "$driver_pid" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$driver_pid" 2>/dev/null; then
      kill -KILL "$driver_pid" 2>/dev/null || true
    fi
    wait "$driver_pid" 2>/dev/null || true
  fi
  if [ "${ea3_fd_open:-0}" -eq 1 ]; then
    exec 3>&- 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

ea3_parse_detector() { # <annotation> <output-file>
  local ann="$1" out="$2" status
  timeout "$ea3_watchdog" python3 "$tmp/ea3-detector.py" detect "$ann" >"$out" 2>"$out.err"
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "the EA3 callgraph detector exceeded the bounded ${ea3_watchdog}s watchdog on $ann"
  elif [ "$status" -ne 0 ]; then
    setup_error "the EA3 callgraph detector rejected $ann (status $status)" \
      "$(cat "$out.err" "$out" 2>/dev/null | head -n 20)"
  fi
}

ea3_describe_callers() { # <detector-output> <prefix>
  local file="$1" prefix="$2" described
  described="$(grep "^$prefix=" "$file" 2>/dev/null | sed "s/^$prefix=//" \
    | awk -F'|' '{ printf "%s%s (%sx)", (NR > 1 ? ", " : ""), $1, $2 }')"
  if [ -n "$described" ]; then printf '%s' "$described"; else printf 'none'; fi
}

ea3_describe_blocks() { # <detector-output> <prefix>
  local file="$1" prefix="$2" described
  described="$(sed -n "s/^$prefix=//p" "$file" 2>/dev/null \
    | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 }')"
  if [ -n "$described" ]; then printf '%s' "$described"; else printf 'none'; fi
}

run_ea2() {
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Async.lean ]] || setup_error "LeanIn/Async.lean is absent"
[[ -f bench/echo-client.py ]] || setup_error "bench/echo-client.py is absent"

for tool in valgrind callgrind_control callgrind_annotate python3 lake; do
  command -v "$tool" >/dev/null 2>&1 || setup_error "required tool '$tool' is not on PATH"
done

# Build the public executable the scenario observes.
timeout "$build_watchdog" lake build defuncEcho >"$tmp/build.log" 2>&1
build_status=$?
if [ "$build_status" -eq 124 ] || [ "$build_status" -eq 137 ]; then
  setup_error "lake build defuncEcho exceeded the bounded build watchdog ${build_watchdog}s" \
    "$(tail -n 20 "$tmp/build.log")"
elif [ "$build_status" -ne 0 ]; then
  setup_error "lake build defuncEcho exited status $build_status" "$(tail -n 20 "$tmp/build.log")"
fi

readonly binary="$repo_root/.lake/build/bin/defuncEcho"
[[ -x "$binary" ]] || setup_error "the compiled defuncEcho executable is absent at $binary"

# Select an ephemeral free loopback port without opening a probe connection to the server.
port="$(python3 - <<'PY'
import socket

s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)" || setup_error "cannot select an ephemeral loopback port"
is_uint "$port" || setup_error "ephemeral port selector returned malformed value '$port'"
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
  setup_error "ephemeral port selector returned out-of-range value '$port'"
fi

# Start the instrumented public server. Instrumentation stays off until the listener is ready.
readonly callgrind_out="$tmp/ea2.cg"
valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file="$callgrind_out" \
  "$binary" "$port" async --workers 2 >"$tmp/server.log" 2>&1 &
server_pid=$!

port_hex="$(printf '%04X' "$port")"
listen_attempts=$((listen_watchdog * 20))
listening=0
for ((i = 0; i < listen_attempts; i++)); do
  if awk -v want="0100007F:$port_hex" '$2 == want && $4 == "0A" { found = 1 } END { exit !found }' \
    /proc/net/tcp 2>/dev/null; then
    listening=1
    break
  fi
  if ! kill -0 "$server_pid" 2>/dev/null; then
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
    setup_error "the instrumented defuncEcho server exited before it began listening on 127.0.0.1:$port" \
      "$(tail -n 20 "$tmp/server.log")"
  fi
  sleep 0.05
done
if [ "$listening" -ne 1 ]; then
  setup_error "the instrumented defuncEcho server did not begin listening on 127.0.0.1:$port within the bounded ${listen_watchdog}s watchdog"
fi

bounded callgrind_control -i on "$server_pid" >"$tmp/callgrind-on.log" 2>&1
control_status=$?
if [ "$control_status" -eq 124 ] || [ "$control_status" -eq 137 ]; then
  setup_error "callgrind_control -i on exceeded the bounded ${watchdog}s watchdog"
elif [ "$control_status" -ne 0 ]; then
  setup_error "callgrind_control -i on failed for pid $server_pid (status $control_status)" \
    "$(tail -n 20 "$tmp/callgrind-on.log")"
fi

# The fixed loopback session: 1 connection x 1000 rounds x 1024 bytes, byte-exact check in the client.
bounded python3 bench/echo-client.py 127.0.0.1 "$port" "$client_conns" "$client_rounds" \
  "$client_payload_bytes" >"$tmp/client.out" 2>"$tmp/client.err"
client_rc=$?
if [ "$client_rc" -eq 124 ] || [ "$client_rc" -eq 137 ]; then
  setup_error "the loopback client exceeded the bounded ${watchdog}s watchdog"
fi
if [ "$client_rc" -eq 2 ]; then
  setup_error "the loopback client rejected its invocation arguments (status 2)" \
    "$(cat "$tmp/client.err")"
fi

server_alive=1
if ! kill -0 "$server_pid" 2>/dev/null; then
  server_alive=0
fi

if [ "$server_alive" -eq 1 ]; then
  bounded callgrind_control -i off "$server_pid" >"$tmp/callgrind-off.log" 2>&1
  control_status=$?
  if [ "$control_status" -eq 124 ] || [ "$control_status" -eq 137 ]; then
    setup_error "callgrind_control -i off exceeded the bounded ${watchdog}s watchdog"
  elif [ "$control_status" -ne 0 ]; then
    setup_error "callgrind_control -i off failed for pid $server_pid (status $control_status)" \
      "$(tail -n 20 "$tmp/callgrind-off.log")"
  fi

  kill -TERM "$server_pid" 2>/dev/null || true
  exited=0
  for ((i = 0; i < 100; i++)); do
    if ! kill -0 "$server_pid" 2>/dev/null; then
      exited=1
      break
    fi
    sleep 0.05
  done
  if [ "$exited" -ne 1 ]; then
    kill -KILL "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
    setup_error "the instrumented server did not exit after SIGTERM within the bounded teardown; the callgrind dump may be incomplete"
  fi
  wait "$server_pid" 2>/dev/null || true
else
  wait "$server_pid" 2>/dev/null || true
fi
server_pid=""

# Find the produced dump robustly: the largest nonempty ea2.cg* file in the scratch directory.
dump="$(find "$tmp" -maxdepth 1 -type f -name 'ea2.cg*' -size +0c -printf '%s %p\n' 2>/dev/null \
  | sort -nr | head -n 1 | cut -d' ' -f2-)"
if [ -z "$dump" ] || [ ! -s "$dump" ]; then
  setup_error "callgrind produced no dump file under $tmp" \
    "$(tail -n 20 "$tmp/server.log")"
fi

bounded callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no "$dump" \
  >"$tmp/ea2.annotate.txt" 2>"$tmp/annotate.err"
annotate_status=$?
if [ "$annotate_status" -eq 124 ] || [ "$annotate_status" -eq 137 ]; then
  setup_error "callgrind_annotate exceeded the bounded ${watchdog}s watchdog"
elif [ "$annotate_status" -ne 0 ]; then
  setup_error "callgrind_annotate exited status $annotate_status" "$(tail -n 20 "$tmp/annotate.err")"
fi
[ -s "$tmp/ea2.annotate.txt" ] || setup_error "callgrind_annotate produced no annotation text"

# Inline detector: locate each allocator block header, sum caller arcs from the block's contiguous
# caller lines before the header, and classify the selected amEcho generated caller subset.
cat >"$tmp/ea2-detector.py" <<'PY'
import re
import sys


def block_header_name(line):
    m = re.match(r"^\s*[\d,]+(?:\s+\([^)]*\))?\s+\*\s+(.+?)\s*$", line)
    if not m:
        return None
    field = re.sub(r"\s+\[.*\]\s*$", "", m.group(1))
    if ":" in field:
        field = field.split(":", 1)[1]
    return field


caller_re = re.compile(
    r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+<\s+(.+?)\s+\(([\d,]+)x\)(?:\s+\[.*\])?\s*$"
)


def parse_callers(line):
    m = caller_re.match(line)
    if not m:
        return None
    raw_sym = m.group(2).strip()
    if raw_sym.startswith("???"):
        raw_sym = raw_sym[3:]
        if raw_sym.startswith(":"):
            raw_sym = raw_sym[1:]
    count = int(m.group(3).replace(",", ""))
    return raw_sym, count


def find_block(lines, target):
    for idx, line in enumerate(lines):
        if block_header_name(line) != target:
            continue
        callers = []
        j = idx - 1
        while j >= 0:
            previous = lines[j]
            if previous.strip() == "":
                break
            parsed = parse_callers(previous)
            if parsed is None:
                break
            callers.append(parsed)
            j -= 1
        callers.reverse()
        return callers
    return None


def selected_caller(symbol):
    if "amEcho" not in symbol:
        return False
    if "serveConnection" in symbol:
        return False
    return "amEcho_step" in symbol or "__stateStep_s" in symbol


def summarize(callers):
    total = 0
    selected = {}
    for symbol, count in callers:
        total += count
        if selected_caller(symbol):
            selected[symbol] = selected.get(symbol, 0) + count
    return total, selected


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.readlines()


if len(sys.argv) >= 3 and sys.argv[1] == "detect":
    lines = read_lines(sys.argv[2])
    small_callers = find_block(lines, "lean_alloc_small_object_core")
    if small_callers is None:
        print("error=missing_alloc_small_block")
        sys.exit(3)
    object_callers = find_block(lines, "lean_alloc_object")
    if object_callers is None:
        print("error=missing_alloc_object_block")
        sys.exit(3)
    small_total, small_selected = summarize(small_callers)
    object_total, object_selected = summarize(object_callers)
    print(f"alloc_small_total={small_total}")
    print(f"alloc_small_selected={sum(small_selected.values())}")
    print(f"alloc_object_total={object_total}")
    print(f"alloc_object_selected={sum(object_selected.values())}")
    for symbol, count in sorted(small_selected.items()):
        print(f"alloc_small_selected_caller={symbol}|{count}")
    for symbol, count in sorted(object_selected.items()):
        print(f"alloc_object_selected_caller={symbol}|{count}")
    sys.exit(0)

if len(sys.argv) >= 4 and sys.argv[1] == "mutate":
    lines = read_lines(sys.argv[2])
    for idx, line in enumerate(lines):
        if block_header_name(line) == "lean_alloc_small_object_core":
            synthetic = (
                "       17 ( 0.00%)  < ???:lp_leanin_amEcho_step_self_control___lam__9"
                " (1x) [ea2-self-control]\n"
            )
            with open(sys.argv[3], "w", encoding="utf-8") as handle:
                handle.writelines(lines[:idx])
                handle.write(synthetic)
                handle.writelines(lines[idx:])
            sys.exit(0)
    print("error=missing_alloc_small_block", file=sys.stderr)
    sys.exit(3)

print("error=usage", file=sys.stderr)
sys.exit(3)
PY

parse_detector() { # <annotation> <output-file>
  local ann="$1" out="$2" status
  bounded python3 "$tmp/ea2-detector.py" detect "$ann" >"$out" 2>"$out.err"
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "the callgraph detector exceeded the bounded ${watchdog}s watchdog on $ann"
  elif [ "$status" -ne 0 ]; then
    setup_error "the callgraph detector rejected $ann (status $status)" \
      "$(cat "$out.err" "$out" 2>/dev/null | head -n 20)"
  fi
}

parse_detector "$tmp/ea2.annotate.txt" "$tmp/detect.out"

det_small_total="$(sed -n 's/^alloc_small_total=//p' "$tmp/detect.out" | head -n 1)"
det_small_selected="$(sed -n 's/^alloc_small_selected=//p' "$tmp/detect.out" | head -n 1)"
det_object_total="$(sed -n 's/^alloc_object_total=//p' "$tmp/detect.out" | head -n 1)"
det_object_selected="$(sed -n 's/^alloc_object_selected=//p' "$tmp/detect.out" | head -n 1)"
for field in "$det_small_total" "$det_small_selected" "$det_object_total" "$det_object_selected"; do
  if ! is_uint "$field"; then
    setup_error "the callgraph detector emitted a malformed count field" "$(head -n 20 "$tmp/detect.out")"
  fi
done

describe_callers() { # <prefix>
  local prefix="$1" described
  described="$(grep "^$prefix=" "$tmp/detect.out" 2>/dev/null | sed "s/^$prefix=//" \
    | awk -F'|' '{ printf "%s%s (%sx)", (NR > 1 ? ", " : ""), $1, $2 }')"
  if [ -n "$described" ]; then printf '%s' "$described"; else printf 'none'; fi
}

# Same-run affirmative control (parser reach): the annotation saw the alloc_small block's callers.
if [ "$det_small_total" -le 0 ]; then
  setup_error "parser-reach control failed: lean_alloc_small_object_core reported no incoming caller arcs (alloc_small_total=$det_small_total)"
fi

# Same-run affirmative control (positive selected caller): selected amEcho callers appear in alloc_object.
if [ "$det_object_selected" -le 0 ]; then
  setup_error "positive selected-caller control failed: selected amEcho callers reported no arcs into lean_alloc_object (alloc_object_selected=$det_object_selected, alloc_object_total=$det_object_total)"
fi

# Detector self-control: inject one synthetic amEcho_step caller into a scratch copy of the annotation.
mutated_annotation="$tmp/ea2.mutated.annotate.txt"
bounded python3 "$tmp/ea2-detector.py" mutate "$tmp/ea2.annotate.txt" "$mutated_annotation" \
  >"$tmp/mutate.out" 2>"$tmp/mutate.err"
mutate_status=$?
if [ "$mutate_status" -eq 124 ] || [ "$mutate_status" -eq 137 ]; then
  setup_error "the detector self-control mutation exceeded the bounded ${watchdog}s watchdog"
elif [ "$mutate_status" -ne 0 ]; then
  setup_error "the detector self-control could not mutate the annotation (status $mutate_status)" \
    "$(cat "$tmp/mutate.err")"
fi
parse_detector "$mutated_annotation" "$tmp/detect-mutated.out"
mut_small_total="$(sed -n 's/^alloc_small_total=//p' "$tmp/detect-mutated.out" | head -n 1)"
mut_small_selected="$(sed -n 's/^alloc_small_selected=//p' "$tmp/detect-mutated.out" | head -n 1)"
is_uint "$mut_small_total" || setup_error "the mutated callgraph detector emitted a malformed total"
is_uint "$mut_small_selected" || setup_error "the mutated callgraph detector emitted a malformed selected count"
expected_mut_selected=$((det_small_selected + 1))
expected_mut_total=$((det_small_total + 1))
if [ "$mut_small_selected" -ne "$expected_mut_selected" ] || [ "$mut_small_total" -ne "$expected_mut_total" ]; then
  setup_error "detector self-control failed: injecting one amEcho_step caller into the alloc_small block gave selected=$mut_small_selected total=$mut_small_total, expected selected=$expected_mut_selected total=$expected_mut_total (original selected=$det_small_selected total=$det_small_total)"
fi

# Analyze the loopback session outcome.
summary_count="$(grep -c '^client|' "$tmp/client.out" 2>/dev/null || true)"
client_rounds_observed=""
client_summary=""
if [ "$client_rc" -eq 0 ]; then
  if [ "$summary_count" -ne 1 ]; then
    setup_error "the loopback client exited 0 but printed $summary_count client summary lines (expected 1)" \
      "$(head -n 20 "$tmp/client.out")"
  fi
  client_summary="$(grep -m1 '^client|' "$tmp/client.out")"
  case "$client_summary" in
    client\|rounds=*\|elapsedUs=*\|rps=*) ;;
    *) setup_error "the loopback client summary is malformed: [$client_summary]" ;;
  esac
  client_rounds_observed="$(printf '%s\n' "$client_summary" | tr '|' '\n' \
    | sed -n 's/^rounds=//p' | head -n 1)"
  is_uint "$client_rounds_observed" || setup_error "the loopback client rounds field is malformed: [$client_summary]"
fi

failures=()
if [ "$client_rc" -ne 0 ]; then
  client_err="$(tr '\n' ' ' <"$tmp/client.err" 2>/dev/null | sed 's/[[:space:]]*$//')"
  failures+=("the loopback client did not complete the fixed byte-exact session: exit status $client_rc${client_err:+; stderr: $client_err}")
elif [ "$client_rounds_observed" -ne "$client_expected_rounds" ]; then
  failures+=("the loopback client reported rounds=$client_rounds_observed, expected $client_expected_rounds")
elif [ -s "$tmp/client.err" ]; then
  failures+=("the loopback client wrote to stderr despite exit 0: $(tr '\n' ' ' <"$tmp/client.err" | sed 's/[[:space:]]*$//')")
fi
if [ "$server_alive" -ne 1 ]; then
  failures+=("the instrumented defuncEcho server exited before the fixture tore it down")
fi

printf 'ea2|MEASURE|rounds=%s|expectedRounds=%s|clientExit=%s|allocSmallTotal=%s|allocSmallSelected=%s|allocObjectTotal=%s|allocObjectSelected=%s|mutatedAllocSmallSelected=%s|client=%s\n' \
  "${client_rounds_observed:-unavailable}" "$client_expected_rounds" "$client_rc" \
  "$det_small_total" "$det_small_selected" "$det_object_total" "$det_object_selected" \
  "$mut_small_selected" "${client_summary:--}"
printf 'ea2|MEASURE|allocSmallSelectedCallers=%s\n' "$(describe_callers alloc_small_selected_caller)"
printf 'ea2|MEASURE|allocObjectSelectedCallers=%s\n' "$(describe_callers alloc_object_selected_caller)"

# Own Then assertions: byte-exact 1000-round echo and zero selected alloc_small arcs.
if [ "${#failures[@]}" -ne 0 ] || [ "$det_small_selected" -ne 0 ]; then
  primary=""
  if [ "$det_small_selected" -ne 0 ]; then
    primary="selected amEcho state/continuation callers into lean_alloc_small_object_core = $det_small_selected, expected 0"
  else
    primary="${failures[0]}"
  fi
  details=(
    "scenario=$scenario rounds=${client_rounds_observed:-unavailable} expectedRounds=$client_expected_rounds clientExit=$client_rc"
    "alloc_small_total=$det_small_total alloc_small_selected=$det_small_selected"
    "alloc_object_total=$det_object_total alloc_object_selected=$det_object_selected"
    "selected alloc_small callers: $(describe_callers alloc_small_selected_caller)"
    "selected alloc_object callers: $(describe_callers alloc_object_selected_caller)"
  )
  for failure in "${failures[@]}"; do
    details+=("$failure")
  done
  assertion_failed "$primary" "${details[@]}"
fi

printf 'echo-allocation-contract: EA2 ok: rounds=%s selectedAllocSmall=0 allocSmallTotal=%s selectedAllocObject=%s mutatedSelected=%s\n' \
  "$client_rounds_observed" "$det_small_total" "$det_object_selected" "$mut_small_selected"
exit 0
}

run_ea3() {
  [[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
  [[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
  [[ -f LeanIn/Async.lean ]] || setup_error "LeanIn/Async.lean is absent"

  for tool in valgrind callgrind_control callgrind_annotate python3 lake; do
    command -v "$tool" >/dev/null 2>&1 || setup_error "required tool '$tool' is not on PATH"
  done

  # Build the library target that provides the link response file for a scratch driver.
  timeout "$ea3_build_watchdog" lake build controls >"$tmp/ea3-controls-build.log" 2>&1
  build_status=$?
  if [ "$build_status" -eq 124 ] || [ "$build_status" -eq 137 ]; then
    setup_error "lake build controls exceeded the bounded build watchdog ${ea3_build_watchdog}s" \
      "$(tail -n 20 "$tmp/ea3-controls-build.log")"
  elif [ "$build_status" -ne 0 ]; then
    setup_error "lake build controls exited status $build_status" "$(tail -n 20 "$tmp/ea3-controls-build.log")"
  fi

  # Scratch driver built from the public API of the tree under test; never tracked.
  cat >"$tmp/AwaitOpDriver.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
public import LeanIn.Task.Basic

public section
open LeanIn

async def waitLoop (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (n : Nat) (acc : Nat) : Nat := do
  if n == 0 then return acc
  let x : Nat := await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.ofIO (pure 1)))
  let n := n - 1
  let acc := acc + x
  recurse

end

public def main (_args : List String) : IO UInt32 := do
  let stdout ← IO.getStdout
  let stdin ← IO.getStdin
  IO.println "awaitop|ready"
  stdout.flush
  let mut released := false
  while !released do
    let chunk ← stdin.read 1
    if chunk.isEmpty then
      released := true
    else if chunk[0]! == 10 then
      released := true
  let cell ← IO.mkRef (none : Option Nat)
  waitLoop.run () (fun _ => pure ()) 1000 0
    ({ done := fun v => cell.set (some v), fail := fun e => IO.eprintln s!"fail: {e}" } :
      LeanIn.Async.CompletionOf IO.Error Nat)
  match ← cell.get with
  | some v => IO.println s!"awaitop|value={v}"; pure 0
  | none => IO.eprintln "awaitop|no-value"; pure 2
LEAN

  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  [[ -s "$rsp" ]] || setup_error "controls.rsp is absent at $rsp"
  grep -v 'Controls' "$rsp" >"$tmp/ea3-link.rsp" || setup_error "cannot filter controls.rsp into a link response file"
  local name obj
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Task/Sync Sched/Basic Sched/Executor \
    Async Async/Machine Async/Op; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$tmp/ea3-link.rsp"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [[ -f "$obj" ]] || setup_error "required LeanIn object is absent at $obj"
      printf '"%s"\n' "$obj" >>"$tmp/ea3-link.rsp"
    fi
  done

  timeout "$ea3_build_watchdog" lake env lean --stdin -c "$tmp/AwaitOpDriver.c" \
    <"$tmp/AwaitOpDriver.lean" >"$tmp/ea3-lean.log" 2>&1
  compile_status=$?
  if [ "$compile_status" -eq 124 ] || [ "$compile_status" -eq 137 ]; then
    setup_error "the scratch awaitOp driver Lean compilation exceeded the bounded ${ea3_build_watchdog}s watchdog"
  elif [ "$compile_status" -ne 0 ]; then
    setup_error "the scratch awaitOp driver Lean compilation exited status $compile_status" \
      "$(tail -n 30 "$tmp/ea3-lean.log")"
  fi

  local driver="$tmp/awaitOp-driver"
  timeout "$ea3_build_watchdog" lake env leanc -o "$driver" "$tmp/AwaitOpDriver.c" \
    "@$tmp/ea3-link.rsp" >"$tmp/ea3-leanc.log" 2>&1
  link_status=$?
  if [ "$link_status" -eq 124 ] || [ "$link_status" -eq 137 ]; then
    setup_error "the scratch awaitOp driver link exceeded the bounded ${ea3_build_watchdog}s watchdog"
  elif [ "$link_status" -ne 0 ]; then
    setup_error "the scratch awaitOp driver link exited status $link_status" \
      "$(tail -n 30 "$tmp/ea3-leanc.log")"
  fi
  [[ -x "$driver" ]] || setup_error "the compiled awaitOp driver is absent at $driver"

  # Run under callgrind with instrumentation off until the driver's readiness handshake.
  local fifo="$tmp/ea3.in"
  mkfifo "$fifo" || setup_error "cannot create the awaitOp readiness FIFO"
  exec 3<>"$fifo"
  ea3_fd_open=1
  valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file="$tmp/ea3.cg" \
    "$driver" 1000 >"$tmp/ea3.out" 2>"$tmp/ea3.err" <"$fifo" &
  driver_pid=$!

  local ready=0 ready_attempts=$((ea3_ready_watchdog * 20))
  for ((i = 0; i < ready_attempts; i++)); do
    if grep -qxF 'awaitop|ready' "$tmp/ea3.out" 2>/dev/null; then
      ready=1
      break
    fi
    if ! kill -0 "$driver_pid" 2>/dev/null; then
      wait "$driver_pid" 2>/dev/null || true
      driver_pid=""
      setup_error "the awaitOp driver exited before printing awaitop|ready" \
        "$(tail -n 20 "$tmp/ea3.out")" "$(tail -n 20 "$tmp/ea3.err")"
    fi
    sleep 0.05
  done
  if [ "$ready" -ne 1 ]; then
    setup_error "the awaitOp driver did not print awaitop|ready within the bounded ${ea3_ready_watchdog}s watchdog"
  fi

  timeout "$ea3_watchdog" callgrind_control -i on "$driver_pid" >"$tmp/ea3-on.log" 2>&1
  control_status=$?
  if [ "$control_status" -eq 124 ] || [ "$control_status" -eq 137 ]; then
    setup_error "callgrind_control -i on exceeded the bounded ${ea3_watchdog}s watchdog"
  elif [ "$control_status" -ne 0 ]; then
    setup_error "callgrind_control -i on failed for pid $driver_pid (status $control_status)" \
      "$(tail -n 20 "$tmp/ea3-on.log")"
  fi

  printf '\n' >&3

  local exited=0 wait_attempts=$((ea3_watchdog * 20))
  for ((i = 0; i < wait_attempts; i++)); do
    if ! kill -0 "$driver_pid" 2>/dev/null; then
      exited=1
      break
    fi
    sleep 0.05
  done
  if [ "$exited" -ne 1 ]; then
    setup_error "the awaitOp driver did not exit within the bounded ${ea3_watchdog}s watchdog"
  fi
  wait "$driver_pid"
  driver_rc=$?
  driver_pid=""
  exec 3>&-
  ea3_fd_open=0

  local dump
  dump="$(find "$tmp" -maxdepth 1 -type f -name 'ea3.cg*' -size +0c -printf '%s %p\n' 2>/dev/null \
    | sort -nr | head -n 1 | cut -d' ' -f2-)"
  if [ -z "$dump" ] || [ ! -s "$dump" ]; then
    setup_error "callgrind produced no dump file under $tmp" \
      "$(tail -n 20 "$tmp/ea3.err")"
  fi

  timeout "$ea3_watchdog" callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no "$dump" \
    >"$tmp/ea3.annotate.txt" 2>"$tmp/ea3-annotate.err"
  annotate_status=$?
  if [ "$annotate_status" -eq 124 ] || [ "$annotate_status" -eq 137 ]; then
    setup_error "callgrind_annotate exceeded the bounded ${ea3_watchdog}s watchdog"
  elif [ "$annotate_status" -ne 0 ]; then
    setup_error "callgrind_annotate exited status $annotate_status" "$(tail -n 20 "$tmp/ea3-annotate.err")"
  fi
  [ -s "$tmp/ea3.annotate.txt" ] || setup_error "callgrind_annotate produced no annotation text"

  # Inline detector: parse caller blocks for Std_Mutex_atomically, allocator and closure arcs, and
  # measure non-asserting atomic/allocator/closure/lock counts. Block absence for
  # Std_Mutex_atomically is zero; an absent lean_alloc_closure block is a setup error.
  cat >"$tmp/ea3-detector.py" <<'PY'
import re
import sys


def block_header_name(line):
    m = re.match(r"^\s*[\d,]+(?:\s+\([^)]*\))?\s+\*\s+(.+?)\s*$", line)
    if not m:
        return None
    field = re.sub(r"\s+\[.*\]\s*$", "", m.group(1))
    if ":" in field:
        field = field.split(":", 1)[1]
    return field


caller_re = re.compile(
    r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+<\s+(.+?)\s+\(([\d,]+)x\)(?:\s+\[.*\])?\s*$"
)


def parse_callers(line):
    m = caller_re.match(line)
    if not m:
        return None
    raw_sym = m.group(2).strip()
    if raw_sym.startswith("???"):
        raw_sym = raw_sym[3:]
        if raw_sym.startswith(":"):
            raw_sym = raw_sym[1:]
    count = int(m.group(3).replace(",", ""))
    return raw_sym, count


def collect_blocks(lines, predicate):
    blocks = []
    for idx, line in enumerate(lines):
        name = block_header_name(line)
        if name is None or not predicate(name):
            continue
        callers = []
        j = idx - 1
        while j >= 0:
            previous = lines[j]
            if previous.strip() == "":
                break
            parsed = parse_callers(previous)
            if parsed is None:
                break
            callers.append(parsed)
            j -= 1
        callers.reverse()
        blocks.append((name, callers))
    return blocks


def summarize(blocks, selected):
    total = 0
    chosen = 0
    selected_callers = {}
    for _, callers in blocks:
        for symbol, count in callers:
            total += count
            if selected(symbol):
                chosen += count
                selected_callers[symbol] = selected_callers.get(symbol, 0) + count
    return total, chosen, selected_callers


def await_op_caller(symbol):
    return "LeanIn_Async_Machine_awaitOp" in symbol


def total_calls(blocks):
    return sum(sum(count for _, count in callers) for _, callers in blocks)


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.readlines()


if len(sys.argv) >= 3 and sys.argv[1] == "detect":
    lines = read_lines(sys.argv[2])
    mutex_blocks = collect_blocks(lines, lambda n: "Std_Mutex_atomically" in n)
    closure_blocks = collect_blocks(lines, lambda n: n == "lean_alloc_closure")
    if not closure_blocks:
        print("error=missing_alloc_closure_block")
        sys.exit(3)
    object_blocks = collect_blocks(lines, lambda n: n == "lean_alloc_object")
    small_blocks = collect_blocks(lines, lambda n: n == "lean_alloc_small_object_core")
    mutex_total, mutex_selected, mutex_callers = summarize(mutex_blocks, await_op_caller)
    closure_total, closure_selected, closure_callers = summarize(closure_blocks, await_op_caller)
    object_total, object_selected, object_callers = summarize(object_blocks, await_op_caller)
    small_total = total_calls(small_blocks)
    print(f"mutex_total={mutex_total}")
    print(f"mutex_selected={mutex_selected}")
    print(f"alloc_object_total={object_total}")
    print(f"alloc_object_selected={object_selected}")
    print(f"alloc_small_total={small_total}")
    print(f"alloc_closure_total={closure_total}")
    print(f"alloc_closure_selected={closure_selected}")
    for name, _ in mutex_blocks:
        print(f"mutex_block={name}")
    for symbol, count in sorted(mutex_callers.items()):
        print(f"mutex_selected_caller={symbol}|{count}")
    for symbol, count in sorted(closure_callers.items()):
        print(f"alloc_closure_selected_caller={symbol}|{count}")
    for symbol, count in sorted(object_callers.items()):
        print(f"alloc_object_selected_caller={symbol}|{count}")
    for target in [
        "np_atomic_u64_fetch_add_relaxed",
        "np_atomic_u64_new",
        "lean_alloc_object",
        "lean_alloc_small_object_core",
        "mi_malloc",
        "mi_free",
        "pthread_mutex_lock",
        "lean_io_basemutex_new",
    ]:
        blocks = collect_blocks(
            lines,
            lambda n, target=target: n == target or n.startswith(target + "@"),
        )
        print(f"measure_{target}={total_calls(blocks)}")
    sys.exit(0)

if len(sys.argv) >= 4 and sys.argv[1] == "mutate":
    lines = read_lines(sys.argv[2])
    synthetic_caller = (
        "       17 ( 0.00%)  < ???:lp_leanin_LeanIn_Async_Machine_awaitOp_self_control___lam__9"
        " (1x) [ea3-self-control]\n"
    )
    for idx, line in enumerate(lines):
        name = block_header_name(line)
        if name is not None and "Std_Mutex_atomically" in name:
            with open(sys.argv[3], "w", encoding="utf-8") as handle:
                handle.writelines(lines[:idx])
                handle.write(synthetic_caller)
                handle.writelines(lines[idx:])
            sys.exit(0)
    synthetic_header = (
        "       34 ( 0.00%)  *  ???:l_Std_Mutex_atomically_self_control [ea3-self-control]\n"
    )
    with open(sys.argv[3], "w", encoding="utf-8") as handle:
        handle.writelines(lines)
        if lines and not lines[-1].endswith("\n"):
            handle.write("\n")
        handle.write("\n")
        handle.write(synthetic_caller)
        handle.write(synthetic_header)
    sys.exit(0)

print("error=usage", file=sys.stderr)
sys.exit(3)
PY

  ea3_parse_detector "$tmp/ea3.annotate.txt" "$tmp/ea3-detect.out"

  det_mutex_total="$(sed -n 's/^mutex_total=//p' "$tmp/ea3-detect.out" | head -n 1)"
  det_mutex_selected="$(sed -n 's/^mutex_selected=//p' "$tmp/ea3-detect.out" | head -n 1)"
  det_object_total="$(sed -n 's/^alloc_object_total=//p' "$tmp/ea3-detect.out" | head -n 1)"
  det_object_selected="$(sed -n 's/^alloc_object_selected=//p' "$tmp/ea3-detect.out" | head -n 1)"
  det_small_total="$(sed -n 's/^alloc_small_total=//p' "$tmp/ea3-detect.out" | head -n 1)"
  det_closure_total="$(sed -n 's/^alloc_closure_total=//p' "$tmp/ea3-detect.out" | head -n 1)"
  det_closure_selected="$(sed -n 's/^alloc_closure_selected=//p' "$tmp/ea3-detect.out" | head -n 1)"
  for field in "$det_mutex_total" "$det_mutex_selected" "$det_object_total" "$det_object_selected" "$det_small_total" "$det_closure_total" "$det_closure_selected"; do
    if ! is_uint "$field"; then
      setup_error "the EA3 callgraph detector emitted a malformed count field" "$(head -n 20 "$tmp/ea3-detect.out")"
    fi
  done

  measure_fetch_add="$(sed -n 's/^measure_np_atomic_u64_fetch_add_relaxed=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_atomic_new="$(sed -n 's/^measure_np_atomic_u64_new=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_alloc_object="$(sed -n 's/^measure_lean_alloc_object=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_alloc_small="$(sed -n 's/^measure_lean_alloc_small_object_core=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_mi_malloc="$(sed -n 's/^measure_mi_malloc=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_mi_free="$(sed -n 's/^measure_mi_free=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_mutex_lock="$(sed -n 's/^measure_pthread_mutex_lock=//p' "$tmp/ea3-detect.out" | head -n 1)"
  measure_basemutex_new="$(sed -n 's/^measure_lean_io_basemutex_new=//p' "$tmp/ea3-detect.out" | head -n 1)"

  local driver_value stdout_lines ready_count value_count driver_stderr_failure
  driver_value="$(sed -n 's/^awaitop|value=//p' "$tmp/ea3.out" | head -n 1)"
  stdout_lines="$(wc -l <"$tmp/ea3.out" 2>/dev/null | tr -d ' ')"
  ready_count="$(grep -cxF 'awaitop|ready' "$tmp/ea3.out" 2>/dev/null || true)"
  value_count="$(grep -cxF 'awaitop|value=1000' "$tmp/ea3.out" 2>/dev/null || true)"
  driver_stderr_failure="$(grep -v '^==[0-9]*==' "$tmp/ea3.err" 2>/dev/null | sed '/^[[:space:]]*$/d')"

  # Detector self-control: inject one selected awaitOp caller into a Std_Mutex_atomically block,
  # adding the block when the annotation lacks it.
  local mutated_annotation="$tmp/ea3.mutated.annotate.txt"
  timeout "$ea3_watchdog" python3 "$tmp/ea3-detector.py" mutate "$tmp/ea3.annotate.txt" "$mutated_annotation" \
    >"$tmp/ea3-mutate.out" 2>"$tmp/ea3-mutate.err"
  mutate_status=$?
  if [ "$mutate_status" -eq 124 ] || [ "$mutate_status" -eq 137 ]; then
    setup_error "the EA3 detector self-control mutation exceeded the bounded ${ea3_watchdog}s watchdog"
  elif [ "$mutate_status" -ne 0 ]; then
    setup_error "the EA3 detector self-control could not mutate the annotation (status $mutate_status)" \
      "$(cat "$tmp/ea3-mutate.err")"
  fi
  ea3_parse_detector "$mutated_annotation" "$tmp/ea3-detect-mutated.out"
  mut_mutex_total="$(sed -n 's/^mutex_total=//p' "$tmp/ea3-detect-mutated.out" | head -n 1)"
  mut_mutex_selected="$(sed -n 's/^mutex_selected=//p' "$tmp/ea3-detect-mutated.out" | head -n 1)"
  for field in "$mut_mutex_total" "$mut_mutex_selected"; do
    if ! is_uint "$field"; then
      setup_error "the mutated EA3 callgraph detector emitted a malformed count field" \
        "$(head -n 20 "$tmp/ea3-detect-mutated.out")"
    fi
  done

  local failures=()
  if [ "$driver_rc" -ne 0 ]; then
    failures+=("the awaitOp driver exited status $driver_rc")
  fi
  if [ "$stdout_lines" -ne 2 ] || [ "$ready_count" -ne 1 ] || [ "$value_count" -ne 1 ]; then
    failures+=("the awaitOp driver stdout did not carry exactly 'awaitop|ready' and one 'awaitop|value=1000' line (status=$driver_rc, lines=$stdout_lines, ready=$ready_count, value1000=$value_count, stdout=[$(tr '\n' '|' <"$tmp/ea3.out" 2>/dev/null)])")
  fi
  if [ -n "$driver_stderr_failure" ]; then
    failures+=("the awaitOp driver wrote a non-valgrind stderr failure: $(printf '%s' "$driver_stderr_failure" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")
  fi

  printf 'ea3|MEASURE|driverExit=%s|value=%s|mutexTotal=%s|mutexSelected=%s|allocObjectTotal=%s|allocObjectSelected=%s|allocClosureTotal=%s|allocClosureSelected=%s|allocSmallTotal=%s|mutatedMutexTotal=%s|mutatedMutexSelected=%s|fetchAddRelaxed=%s|atomicNew=%s|miMalloc=%s|miFree=%s|pthreadMutexLock=%s|baseMutexNew=%s\n' \
    "$driver_rc" "${driver_value:-unavailable}" "$det_mutex_total" "$det_mutex_selected" \
    "$det_object_total" "$det_object_selected" "$det_closure_total" "$det_closure_selected" \
    "$det_small_total" "$mut_mutex_total" "$mut_mutex_selected" \
    "${measure_fetch_add:-0}" "${measure_atomic_new:-0}" "${measure_mi_malloc:-0}" "${measure_mi_free:-0}" \
    "${measure_mutex_lock:-0}" "${measure_basemutex_new:-0}"
  printf 'ea3|MEASURE|mutexBlocks=%s|mutexSelectedCallers=%s\n' \
    "$(ea3_describe_blocks "$tmp/ea3-detect.out" mutex_block)" \
    "$(ea3_describe_callers "$tmp/ea3-detect.out" mutex_selected_caller)"
  printf 'ea3|MEASURE|allocClosureSelectedCallers=%s\n' \
    "$(ea3_describe_callers "$tmp/ea3-detect.out" alloc_closure_selected_caller)"
  printf 'ea3|MEASURE|allocObjectSelectedCallers=%s\n' \
    "$(ea3_describe_callers "$tmp/ea3-detect.out" alloc_object_selected_caller)"

  # Same-run affirmative control (positive selected caller): selected awaitOp symbols call
  # lean_alloc_closure.
  if [ "$det_closure_selected" -le 0 ]; then
    setup_error "positive selected-caller control failed: selected LeanIn_Async_Machine_awaitOp callers reported no arcs into lean_alloc_closure (alloc_closure_selected=$det_closure_selected, alloc_closure_total=$det_closure_total, selected callers: $(ea3_describe_callers "$tmp/ea3-detect.out" alloc_closure_selected_caller))"
  fi

  # Same-run affirmative control (parser reach): allocator blocks were seen by the parser.
  if [ "$det_object_total" -le 0 ] || [ "$det_small_total" -le 0 ]; then
    setup_error "parser-reach control failed: allocator blocks reported no incoming caller arcs (alloc_object_total=$det_object_total, alloc_small_total=$det_small_total)"
  fi

  # Detector self-control: the mutated annotation must move selected and total by exactly one.
  expected_mut_selected=$((det_mutex_selected + 1))
  expected_mut_total=$((det_mutex_total + 1))
  if [ "$mut_mutex_selected" -ne "$expected_mut_selected" ] || [ "$mut_mutex_total" -ne "$expected_mut_total" ]; then
    setup_error "detector self-control failed: injecting one selected caller into Std_Mutex_atomically gave selected=$mut_mutex_selected total=$mut_mutex_total, expected selected=$expected_mut_selected total=$expected_mut_total (original selected=$det_mutex_selected total=$det_mutex_total)"
  fi

  # Own Then assertions: driver output value and zero selected mutex arcs.
  if [ "${#failures[@]}" -ne 0 ] || [ "$det_mutex_selected" -ne 0 ]; then
    primary=""
    if [ "$det_mutex_selected" -ne 0 ]; then
      primary="selected LeanIn_Async_Machine_awaitOp callers into Std_Mutex_atomically = $det_mutex_selected, expected 0"
    else
      primary="${failures[0]}"
    fi
    details=(
      "scenario=$scenario driverExit=$driver_rc value=${driver_value:-unavailable} expectedValue=1000"
      "mutex_total=$det_mutex_total mutex_selected=$det_mutex_selected"
      "Std_Mutex_atomically blocks: $(ea3_describe_blocks "$tmp/ea3-detect.out" mutex_block)"
      "selected mutex callers: $(ea3_describe_callers "$tmp/ea3-detect.out" mutex_selected_caller)"
      "alloc_object_total=$det_object_total alloc_object_selected=$det_object_selected alloc_closure_total=$det_closure_total alloc_closure_selected=$det_closure_selected alloc_small_total=$det_small_total"
      "selected alloc_closure callers: $(ea3_describe_callers "$tmp/ea3-detect.out" alloc_closure_selected_caller)"
      "selected alloc_object callers: $(ea3_describe_callers "$tmp/ea3-detect.out" alloc_object_selected_caller)"
    )
    for failure in "${failures[@]}"; do
      details+=("$failure")
    done
    assertion_failed "$primary" "${details[@]}"
  fi

  printf 'echo-allocation-contract: EA3 ok: value=%s mutexSelected=0 mutexTotal=%s allocObjectTotal=%s allocObjectSelected=%s allocClosureTotal=%s allocClosureSelected=%s allocSmallTotal=%s mutatedMutexSelected=%s fetchAddRelaxed=%s\n' \
    "$driver_value" "$det_mutex_total" "$det_object_total" "$det_object_selected" \
    "$det_closure_total" "$det_closure_selected" "$det_small_total" \
    "$mut_mutex_selected" "${measure_fetch_add:-0}"
  exit 0
}

measure_usage() {
  cat <<'USAGE'
Usage: bash tests/echo-allocation-contract.sh MEASURE --workload async|awaitOp|paired --out <dir> [options]

Non-asserting measurement mode. Prints raw ea255|measure|... and ea255|pair|... records only.

Options:
  --workload async|awaitOp|paired   measurement workload (required)
  --side base|head                  side for single-side workloads (async, awaitOp)
  --tree <repo-root>                tree under test (default: this repository)
  --base-tree <repo-root>           base tree for paired workload (paired only)
  --out <dir>                       output directory outside the repository (required)
  --commit <sha>                    commit identity for a base/isolated tree lacking .git
  --conns <n>                       client connections (default 1)
  --rounds <n>                      client rounds per connection (default 1000)
  --payload <bytes>                 payload size per round (default 1024)
  --workers <n>                     server workers for async/paired (default 2)
  --iterations <n>                  awaited loop count for awaitOp (default 1000)
  --cycles <n>                      paired cycles (default 6)
  --help                            print this usage and exit 0

No timing, throughput, instruction or allocation threshold is asserted. A completed record exits 0;
a build, client, server, annotation, detector, option or watchdog/setup failure exits 2.
USAGE
}

measure_realpath() { # <path>
  local p="$1"
  if command -v realpath >/dev/null 2>&1; then
    realpath -m -- "$p" 2>/dev/null
  else
    python3 -c 'import os,sys; print(os.path.realpath(os.path.abspath(sys.argv[1])))' "$p" 2>/dev/null
  fi
}

measure_resolve_existing_dir() { # <path>
  local p="$1"
  [ -n "$p" ] && [ -d "$p" ] || return 1
  (cd "$p" 2>/dev/null && pwd -P) || return 1
}

measure_path_within() { # <path> <dir>
  local p="$1" d="$2"
  if [ "$p" = "$d" ]; then return 0; fi
  case "$p/" in
    "$d/"*) return 0 ;;
    *) return 1 ;;
  esac
}

measure_utc() {
  date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'n/a'
}

measure_host() {
  local v
  v="$(hostname 2>/dev/null || true)"
  [ -n "$v" ] || v="$(uname -n 2>/dev/null || true)"
  [ -n "$v" ] || v="n/a"
  printf '%s' "$v"
}

measure_kernel() {
  local v
  v="$(uname -r 2>/dev/null || true)"
  [ -n "$v" ] || v="n/a"
  printf '%s' "$v"
}

measure_cpu() {
  local v
  v="$(awk -F': ' '/^model name/ { print $2; exit }' /proc/cpuinfo 2>/dev/null || true)"
  v="${v%%|*}"
  [ -n "$v" ] || v="n/a"
  printf '%s' "$v"
}

measure_cpus() {
  local v
  v="$(nproc 2>/dev/null || true)"
  [ -n "$v" ] || v="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
  is_uint "$v" || v="n/a"
  printf '%s' "$v"
}

measure_loadavg() {
  local v
  v="$(awk 'NR == 1 { if (NF >= 3) printf "%s,%s,%s", $1, $2, $3; else printf "n/a" }' /proc/loadavg 2>/dev/null || true)"
  [ -n "$v" ] || v="n/a"
  printf '%s' "$v"
}

measure_tree_commit() { # <tree> <explicit-commit>
  local tree="$1" explicit="$2" sha
  if [ -n "$explicit" ]; then
    printf '%s' "$explicit"
    return 0
  fi
  if sha="$(git -C "$tree" rev-parse HEAD 2>/dev/null)" && [ -n "$sha" ]; then
    printf '%s' "$sha"
    return 0
  fi
  return 1
}

measure_tree_dirty() { # <tree>
  local tree="$1"
  if git -C "$tree" rev-parse --git-dir >/dev/null 2>&1; then
    if [ -n "$(git -C "$tree" status --porcelain 2>/dev/null)" ]; then
      printf '1'
    else
      printf '0'
    fi
  else
    printf 'n/a'
  fi
}

measure_source_hash_fields() { # <tree>
  local tree="$1" out="" path hash
  for path in LeanIn/Async.lean LeanIn/Async/Machine.lean LeanIn/Task/Basic.lean LeanIn/Exe/DefuncEcho.lean; do
    if [ -f "$tree/$path" ]; then
      hash="$(sha256sum "$tree/$path" 2>/dev/null | awk '{print $1}')"
      [ "${#hash}" -eq 64 ] || hash="n/a"
    else
      hash="n/a"
    fi
    out="${out:+$out|}sourceSha256=$path:$hash"
  done
  printf '%s' "$out"
}

measure_build() { # <tree> <target> <label> <log-file> <watchdog>
  local tree="$1" target="$2" label="$3" log="$4" wd="$5" status
  (cd "$tree" && timeout "$wd" lake build "$target") >"$log" 2>&1
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "MEASURE: lake build $target for $label exceeded the bounded ${wd}s build watchdog" \
      "$(tail -n 20 "$log")"
  elif [ "$status" -ne 0 ]; then
    setup_error "MEASURE: lake build $target for $label exited status $status" \
      "$(tail -n 20 "$log")"
  fi
}

measure_client_path() { # <tree>
  if [ -f "$1/bench/echo-client.py" ]; then
    printf '%s' "$1/bench/echo-client.py"
  else
    printf '%s' "$repo_root/bench/echo-client.py"
  fi
}

measure_select_port() {
  timeout "$watchdog" python3 - <<'PY'
import socket

s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

measure_wait_listen() { # <pid> <port> <log>
  local pid="$1" port="$2" log="$3" port_hex attempts i listening=0
  port_hex="$(printf '%04X' "$port")"
  attempts=$((listen_watchdog * 20))
  for ((i = 0; i < attempts; i++)); do
    if awk -v want="0100007F:$port_hex" '$2 == want && $4 == "0A" { found = 1 } END { exit !found }' \
      /proc/net/tcp 2>/dev/null; then
      listening=1
      break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      server_pid=""
      setup_error "MEASURE: the server exited before it began listening on 127.0.0.1:$port" \
        "$(tail -n 20 "$log")"
    fi
    sleep 0.05
  done
  if [ "$listening" -ne 1 ]; then
    setup_error "MEASURE: the server did not begin listening on 127.0.0.1:$port within the bounded ${listen_watchdog}s watchdog"
  fi
}

measure_terminate_server() { # <pid> <label>
  local pid="$1" label="$2" exited=0 i
  kill -TERM "$pid" 2>/dev/null || true
  for ((i = 0; i < 100; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      exited=1
      break
    fi
    sleep 0.05
  done
  if [ "$exited" -ne 1 ]; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    setup_error "MEASURE: $label did not exit after SIGTERM within the bounded teardown"
  fi
  wait "$pid" 2>/dev/null || true
}

measure_callgrind_control() { # <on|off> <pid> <log> <label>
  local action="$1" pid="$2" log="$3" label="$4" status
  timeout "$watchdog" callgrind_control -i "$action" "$pid" >"$log" 2>&1
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "MEASURE: callgrind_control -i $action for $label exceeded the bounded ${watchdog}s watchdog"
  elif [ "$status" -ne 0 ]; then
    setup_error "MEASURE: callgrind_control -i $action failed for $label (status $status)" \
      "$(tail -n 20 "$log")"
  fi
}

measure_annotate() { # <dump> <inclusive-out> <self-out> <err-prefix> <label>
  local dump="$1" inclusive_out="$2" self_out="$3" err_prefix="$4" label="$5" status
  timeout "$watchdog" callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no \
    "$dump" >"$inclusive_out" 2>"${err_prefix}.inclusive.err"
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "MEASURE: callgrind_annotate (inclusive) for $label exceeded the bounded ${watchdog}s watchdog"
  elif [ "$status" -ne 0 ]; then
    setup_error "MEASURE: callgrind_annotate (inclusive) for $label exited status $status" \
      "$(tail -n 20 "${err_prefix}.inclusive.err")"
  fi
  [ -s "$inclusive_out" ] || setup_error "MEASURE: callgrind_annotate (inclusive) produced no annotation text for $label"
  timeout "$watchdog" callgrind_annotate --tree=both --threshold=100 --auto=no \
    "$dump" >"$self_out" 2>"${err_prefix}.self.err"
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "MEASURE: callgrind_annotate (self) for $label exceeded the bounded ${watchdog}s watchdog"
  elif [ "$status" -ne 0 ]; then
    setup_error "MEASURE: callgrind_annotate (self) for $label exited status $status" \
      "$(tail -n 20 "${err_prefix}.self.err")"
  fi
  [ -s "$self_out" ] || setup_error "MEASURE: callgrind_annotate (self) produced no annotation text for $label"
}

measure_run_client() { # <client> <port> <conns> <rounds> <payload> <label> <tag>
  local client="$1" port="$2" c="$3" r="$4" p="$5" label="$6" tag="$7"
  local rc summary_count summary rounds_obs elapsed rps expected
  measure_client_summary=""
  measure_client_rounds=""
  measure_client_elapsed=""
  measure_client_rps=""
  timeout "$watchdog" python3 "$client" 127.0.0.1 "$port" "$c" "$r" "$p" \
    >"$tmp/${tag}.client.out" 2>"$tmp/${tag}.client.err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "MEASURE: the loopback client for $label exceeded the bounded ${watchdog}s watchdog"
  elif [ "$rc" -ne 0 ]; then
    setup_error "MEASURE: the loopback client for $label exited status $rc" \
      "$(tail -n 20 "$tmp/${tag}.client.err")"
  fi
  summary_count="$(grep -c '^client|' "$tmp/${tag}.client.out" 2>/dev/null || true)"
  if [ "$summary_count" -ne 1 ]; then
    setup_error "MEASURE: the loopback client for $label printed $summary_count client summary lines (expected 1)" \
      "$(head -n 20 "$tmp/${tag}.client.out")"
  fi
  summary="$(grep -m1 '^client|' "$tmp/${tag}.client.out")"
  rounds_obs="$(printf '%s\n' "$summary" | tr '|' '\n' | sed -n 's/^rounds=//p' | head -n 1)"
  elapsed="$(printf '%s\n' "$summary" | tr '|' '\n' | sed -n 's/^elapsedUs=//p' | head -n 1)"
  rps="$(printf '%s\n' "$summary" | tr '|' '\n' | sed -n 's/^rps=//p' | head -n 1)"
  expected=$((c * r))
  is_uint "$rounds_obs" || setup_error "MEASURE: the loopback client for $label reported a malformed rounds field: [$summary]"
  if [ "$rounds_obs" -ne "$expected" ]; then
    setup_error "MEASURE: the loopback client for $label reported rounds=$rounds_obs, expected $expected"
  fi
  is_uint "$elapsed" || setup_error "MEASURE: the loopback client for $label reported a malformed elapsedUs field: [$summary]"
  if ! printf '%s\n' "$rps" | grep -Eq '^[0-9]+(\.[0-9]+)?$' \
    || ! awk -v value="$rps" 'BEGIN { exit !(value > 0) }'; then
    setup_error "MEASURE: the loopback client for $label reported a non-positive or malformed rps field: [$summary]"
  fi
  measure_client_summary="$summary"
  measure_client_rounds="$rounds_obs"
  measure_client_elapsed="$elapsed"
  measure_client_rps="$rps"
}

measure_emit() { # <record-file> <line>
  local rec="$1" line="$2"
  printf '%s\n' "$line" >>"$rec" || setup_error "MEASURE: cannot append to $rec"
  printf '%s\n' "$line"
}

run_measure() {
  local -a measure_args=("$@")
  local measure_cmd="bash tests/echo-allocation-contract.sh"
  local arg
  for arg in "${measure_args[@]}"; do measure_cmd="$measure_cmd $arg"; done
  shift || true

  for arg in "$@"; do
    if [ "$arg" = "--help" ] || [ "$arg" = "-h" ]; then
      measure_usage
      exit 0
    fi
  done

  local workload="" side="" tree="$repo_root" base_tree="" out="" explicit_commit=""
  local conns=1 rounds=1000 payload=1024 workers=2 iterations=1000 cycles=6

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --workload)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --workload requires a value"
        workload="$2"
        shift 2
        ;;
      --side)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --side requires a value"
        side="$2"
        shift 2
        ;;
      --tree)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --tree requires a value"
        tree="$2"
        shift 2
        ;;
      --base-tree)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --base-tree requires a value"
        base_tree="$2"
        shift 2
        ;;
      --out)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --out requires a value"
        out="$2"
        shift 2
        ;;
      --commit)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --commit requires a value"
        explicit_commit="$2"
        shift 2
        ;;
      --conns)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --conns requires a value"
        conns="$2"
        shift 2
        ;;
      --rounds)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --rounds requires a value"
        rounds="$2"
        shift 2
        ;;
      --payload)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --payload requires a value"
        payload="$2"
        shift 2
        ;;
      --workers)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --workers requires a value"
        workers="$2"
        shift 2
        ;;
      --iterations)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --iterations requires a value"
        iterations="$2"
        shift 2
        ;;
      --cycles)
        [ "$#" -ge 2 ] || setup_error "MEASURE: --cycles requires a value"
        cycles="$2"
        shift 2
        ;;
      *)
        setup_error "MEASURE: unknown option or argument '$1'"
        ;;
    esac
  done

  case "$workload" in
    async | awaitOp | paired) ;;
    '') setup_error "MEASURE: --workload is required" ;;
    *) setup_error "MEASURE: invalid --workload '$workload' (expected async|awaitOp|paired)" ;;
  esac

  if [ "$workload" = "paired" ]; then
    [ -z "$side" ] || setup_error "MEASURE: --side is only valid for single-side workloads"
    [ -n "$base_tree" ] || setup_error "MEASURE: paired workload requires --base-tree"
  else
    case "$side" in
      base | head) ;;
      '') setup_error "MEASURE: --side base|head is required for workload $workload" ;;
      *) setup_error "MEASURE: invalid --side '$side' (expected base|head)" ;;
    esac
    [ -z "$base_tree" ] || setup_error "MEASURE: --base-tree is only valid for the paired workload"
  fi

  [ -n "$out" ] || setup_error "MEASURE: --out is required"

  local name
  for name in conns rounds payload workers iterations cycles; do
    local value="${!name}"
    if ! is_uint "$value" || [ "$value" -lt 1 ]; then
      setup_error "MEASURE: --$name requires a positive integer, got '$value'"
    fi
  done

  local tool
  for tool in python3 lake; do
    command -v "$tool" >/dev/null 2>&1 || setup_error "MEASURE: required tool '$tool' is not on PATH"
  done
  if [ "$workload" != "paired" ]; then
    for tool in valgrind callgrind_control callgrind_annotate; do
      command -v "$tool" >/dev/null 2>&1 || setup_error "MEASURE: required tool '$tool' is not on PATH"
    done
  fi

  local repo_root_real tree_real base_tree_real out_real forbidden
  repo_root_real="$(cd "$repo_root" && pwd -P)" || setup_error "MEASURE: cannot resolve the repository root"
  tree_real="$(measure_resolve_existing_dir "$tree")" || setup_error "MEASURE: --tree directory is absent or inaccessible: $tree"
  if [ "$workload" = "paired" ]; then
    base_tree_real="$(measure_resolve_existing_dir "$base_tree")" || setup_error "MEASURE: --base-tree directory is absent or inaccessible: $base_tree"
  fi
  out_real="$(measure_realpath "$out")" || setup_error "MEASURE: cannot resolve --out path: $out"
  [ -n "$out_real" ] || setup_error "MEASURE: cannot resolve --out path: $out"
  for forbidden in "$repo_root_real" "$tree_real" ${base_tree_real:+"$base_tree_real"}; do
    if measure_path_within "$out_real" "$forbidden"; then
      setup_error "MEASURE: --out must be outside the repository and trees; $out_real is inside $forbidden"
    fi
  done
  mkdir -p "$out_real" 2>/dev/null || setup_error "MEASURE: cannot create --out directory: $out_real"

  cat >"$tmp/measure-detector.py" <<'PY'
import re
import sys

HEADER_RE = re.compile(r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+\*\s+(.+?)\s*$")
CALLER_RE = re.compile(
    r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+<\s+(.+?)\s+\(([\d,]+)x\)(?:\s+\[.*\])?\s*$"
)
PROGRAM_RE = re.compile(r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+PROGRAM TOTALS\s*$")


def parse_int(value):
    return int(value.replace(",", ""))


def header_parts(line):
    m = HEADER_RE.match(line)
    if not m:
        return None, None
    field = re.sub(r"\s+\[.*\]\s*$", "", m.group(2))
    if ":" in field:
        field = field.split(":", 1)[1]
    return field.strip(), parse_int(m.group(1))


def parse_callers(line):
    m = CALLER_RE.match(line)
    if not m:
        return None
    symbol = m.group(2).strip()
    if symbol.startswith("???"):
        symbol = symbol[3:]
        if symbol.startswith(":"):
            symbol = symbol[1:]
    return symbol, parse_int(m.group(3))


def collect_blocks(lines, predicate):
    blocks = []
    for idx, line in enumerate(lines):
        name, cost = header_parts(line)
        if name is None or not predicate(name):
            continue
        callers = []
        j = idx - 1
        while j >= 0:
            previous = lines[j]
            if previous.strip() == "":
                break
            parsed = parse_callers(previous)
            if parsed is None:
                break
            callers.append(parsed)
            j -= 1
        callers.reverse()
        blocks.append((name, cost, callers))
    return blocks


def sum_cost(blocks):
    return sum(cost for _, cost, _ in blocks if cost is not None)


def caller_map(blocks):
    totals = {}
    for _, _, callers in blocks:
        for symbol, count in callers:
            totals[symbol] = totals.get(symbol, 0) + count
    return totals


def sum_calls(blocks):
    return sum(caller_map(blocks).values())


def program_totals(lines):
    for line in lines:
        m = PROGRAM_RE.match(line)
        if m:
            return parse_int(m.group(1))
    return None


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.readlines()


def target_predicate(name):
    return lambda symbol: symbol == name or symbol.startswith(name + "@")


def emit_symbols(out, prefix, included, included_self, names):
    for name in names:
        inc_blocks = collect_blocks(included, target_predicate(name))
        self_blocks = collect_blocks(included_self, target_predicate(name))
        out.append(
            f"{prefix}|symbol={name}|selfIr={sum_cost(self_blocks)}"
            f"|inclusiveIr={sum_cost(inc_blocks)}|calls={sum_calls(inc_blocks)}"
        )


def selected_am_echo(symbol):
    if "amEcho" not in symbol:
        return False
    if "serveConnection" in symbol:
        return False
    return "amEcho_step" in symbol or "__stateStep_s" in symbol


def await_op_caller(symbol):
    return "LeanIn_Async_Machine_awaitOp" in symbol


def fmt_rate(value, divisor):
    return f"{value / divisor:.4f}"


def median(values):
    ordered = sorted(values)
    m = len(ordered)
    if m % 2:
        return ordered[m // 2]
    return (ordered[m // 2 - 1] + ordered[m // 2]) / 2.0


def rng(values):
    return f"{min(values):.4f}-{max(values):.4f}"


def main():
    if len(sys.argv) < 2:
        print("error=usage", file=sys.stderr)
        return 3
    mode = sys.argv[1]
    if mode == "summary":
        try:
            count = int(sys.argv[2])
        except (IndexError, ValueError):
            print("error=bad_summary_args", file=sys.stderr)
            return 3
        values = sys.argv[3:]
        if count < 1 or len(values) != 3 * count:
            print("error=bad_summary_args", file=sys.stderr)
            return 3
        try:
            base = [float(x) for x in values[0:count]]
            head = [float(x) for x in values[count:2 * count]]
            ratios = [float(x) for x in values[2 * count:3 * count]]
        except ValueError:
            print("error=bad_summary_value", file=sys.stderr)
            return 3
        print(
            f"baseRpsMedian={median(base):.4f}|baseRpsRange={rng(base)}"
            f"|headRpsMedian={median(head):.4f}|headRpsRange={rng(head)}"
            f"|ratioMedian={median(ratios):.4f}|ratioRange={rng(ratios)}"
        )
        return 0
    if mode in ("async", "awaitop"):
        if len(sys.argv) != 6:
            print("error=usage", file=sys.stderr)
            return 3
        inclusive_path = sys.argv[2]
        self_path = sys.argv[3]
        prefix = sys.argv[4]
        divider_raw = sys.argv[5]
        if not divider_raw.isdigit() or int(divider_raw) < 1:
            print("error=bad_divisor", file=sys.stderr)
            return 3
        divider = int(divider_raw)
        included = read_lines(inclusive_path)
        included_self = read_lines(self_path)
        total_ir = program_totals(included)
        if total_ir is None:
            total_ir = program_totals(included_self)
        if total_ir is None:
            print("error=missing_program_totals", file=sys.stderr)
            return 3
        out = [f"{prefix}|programTotalsIr={total_ir}"]
        if mode == "async":
            names = [
                "lean_dec_ref_cold",
                "lean_mark_mt",
                "mi_free",
                "lean_alloc_small_object_core",
                "lean_free_object",
                "lean_dec_ref_known",
                "mi_malloc",
                "lean_alloc_object",
                "lean_st_ref_swap",
                "lean_st_ref_get",
            ]
            emit_symbols(out, prefix, included, included_self, names)
            small_blocks = collect_blocks(included, lambda n: n == "lean_alloc_small_object_core")
            object_blocks = collect_blocks(included, lambda n: n == "lean_alloc_object")
            small_callers = caller_map(small_blocks)
            object_callers = caller_map(object_blocks)
            small_total = sum(small_callers.values())
            object_total = sum(object_callers.values())
            small_selected = sum(c for s, c in small_callers.items() if selected_am_echo(s))
            object_selected = sum(c for s, c in object_callers.items() if selected_am_echo(s))
            out.append(
                f"{prefix}|allocSmallTotal={small_total}|allocSmallSelected={small_selected}"
                f"|allocObjectTotal={object_total}|allocObjectSelected={object_selected}"
                f"|allocSmallCallerCount={len(small_callers)}"
                f"|allocObjectCallerCount={len(object_callers)}"
            )
            out.append(
                f"{prefix}|roundsTotal={divider}"
                f"|allocSmallTotalPerRound={fmt_rate(small_total, divider)}"
                f"|allocSmallSelectedPerRound={fmt_rate(small_selected, divider)}"
                f"|allocObjectTotalPerRound={fmt_rate(object_total, divider)}"
                f"|allocObjectSelectedPerRound={fmt_rate(object_selected, divider)}"
            )
            for target, callers in (
                ("lean_alloc_small_object_core", small_callers),
                ("lean_alloc_object", object_callers),
            ):
                for symbol, count in sorted(callers.items()):
                    if selected_am_echo(symbol):
                        out.append(f"{prefix}|target={target}|selectedCaller={symbol}|{count}")
                    if "serveConnection" in symbol:
                        out.append(f"{prefix}|target={target}|wrapperCaller={symbol}|{count}")
                    out.append(f"{prefix}|target={target}|callerArc={symbol}|{count}")
        else:
            names = [
                "np_atomic_u64_fetch_add_relaxed",
                "np_atomic_u64_new",
                "lean_alloc_closure",
                "lean_alloc_object",
                "lean_alloc_small_object_core",
                "mi_malloc",
                "mi_free",
                "lean_dec_ref_cold",
                "pthread_mutex_lock",
                "lean_io_basemutex_new",
            ]
            emit_symbols(out, prefix, included, included_self, names)
            mutex_blocks = collect_blocks(included, lambda n: "Std_Mutex_atomically" in n)
            mutex_self_blocks = collect_blocks(included_self, lambda n: "Std_Mutex_atomically" in n)
            mutex_callers = caller_map(mutex_blocks)
            mutex_total = sum(mutex_callers.values())
            mutex_selected = sum(c for s, c in mutex_callers.items() if await_op_caller(s))
            out.append(
                f"{prefix}|mutexTotalCalls={mutex_total}|mutexSelectedCalls={mutex_selected}"
                f"|mutexSelfIr={sum_cost(mutex_self_blocks)}"
                f"|mutexInclusiveIr={sum_cost(mutex_blocks)}"
                f"|mutexBlockCount={len(mutex_blocks)}"
            )
            for name, _, _ in mutex_blocks:
                out.append(f"{prefix}|target=Std_Mutex_atomically|mutexBlock={name}")
            for symbol, count in sorted(mutex_callers.items()):
                if await_op_caller(symbol):
                    out.append(f"{prefix}|target=Std_Mutex_atomically|selectedCaller={symbol}|{count}")
            for target, predicate in (
                ("lean_alloc_closure", lambda n: n == "lean_alloc_closure"),
                ("lean_alloc_object", lambda n: n == "lean_alloc_object"),
                ("lean_alloc_small_object_core", lambda n: n == "lean_alloc_small_object_core"),
            ):
                blocks = collect_blocks(included, predicate)
                callers = caller_map(blocks)
                total = sum(callers.values())
                selected = sum(c for s, c in callers.items() if await_op_caller(s))
                out.append(f"{prefix}|target={target}|totalCalls={total}|selectedCalls={selected}")
                for symbol, count in sorted(callers.items()):
                    if await_op_caller(symbol):
                        out.append(f"{prefix}|target={target}|selectedCaller={symbol}|{count}")
            calls_by_name = {}
            for name in names:
                calls_by_name[name] = sum_calls(collect_blocks(included, target_predicate(name)))
            out.append(
                f"{prefix}|fetchAddRelaxedPerAwait={fmt_rate(calls_by_name['np_atomic_u64_fetch_add_relaxed'], divider)}"
                f"|atomicNewPerAwait={fmt_rate(calls_by_name['np_atomic_u64_new'], divider)}"
                f"|allocClosureCallsPerAwait={fmt_rate(calls_by_name['lean_alloc_closure'], divider)}"
                f"|allocObjectCallsPerAwait={fmt_rate(calls_by_name['lean_alloc_object'], divider)}"
                f"|allocSmallCallsPerAwait={fmt_rate(calls_by_name['lean_alloc_small_object_core'], divider)}"
                f"|miMallocCallsPerAwait={fmt_rate(calls_by_name['mi_malloc'], divider)}"
                f"|miFreeCallsPerAwait={fmt_rate(calls_by_name['mi_free'], divider)}"
                f"|decRefColdCallsPerAwait={fmt_rate(calls_by_name['lean_dec_ref_cold'], divider)}"
                f"|mutexTotalPerAwait={fmt_rate(mutex_total, divider)}"
                f"|mutexSelectedPerAwait={fmt_rate(mutex_selected, divider)}"
                f"|pthreadMutexLockPerAwait={fmt_rate(calls_by_name['pthread_mutex_lock'], divider)}"
                f"|baseMutexNewPerAwait={fmt_rate(calls_by_name['lean_io_basemutex_new'], divider)}"
            )
        for line in out:
            print(line)
        return 0
    print("error=usage", file=sys.stderr)
    return 3


if __name__ == "__main__":
    sys.exit(main())
PY

  local record_file
  if [ "$workload" = "paired" ]; then
    record_file="$out_real/paired.records.txt"
  else
    record_file="$out_real/records.txt"
  fi

  case "$workload" in
    async)
      local tree_commit tree_dirty client_path binary load_before load_after
      local port cg_file server_log dump error_prefix prefix summary_line
      local date_value host_value kernel_value cpu_value cpus_value source_fields
      local detect_status line
      tree_commit="$(measure_tree_commit "$tree_real" "$explicit_commit")" \
        || setup_error "MEASURE: cannot determine commit for --tree $tree_real; pass --commit for a tree without .git"
      tree_dirty="$(measure_tree_dirty "$tree_real")"
      client_path="$(measure_client_path "$tree_real")"
      [ -f "$client_path" ] || setup_error "MEASURE: bench/echo-client.py is absent from $tree_real and $repo_root"
      measure_build "$tree_real" defuncEcho "async-$side" "$tmp/async-${side}-build.log" "$build_watchdog"
      binary="$tree_real/.lake/build/bin/defuncEcho"
      [ -x "$binary" ] || setup_error "MEASURE: the compiled defuncEcho executable is absent at $binary"
      rm -f "$out_real"/async-"${side}".cg* "$out_real/async-${side}.annotate.txt" "$out_real/async-${side}.self.annotate.txt"

      load_before="$(measure_loadavg)"
      port="$(measure_select_port)" || setup_error "MEASURE: cannot select an ephemeral loopback port"
      is_uint "$port" || setup_error "MEASURE: ephemeral port selector returned malformed value '$port'"
      if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        setup_error "MEASURE: ephemeral port selector returned out-of-range value '$port'"
      fi
      cg_file="$out_real/async-${side}.cg"
      server_log="$tmp/async-${side}.server.log"
      valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file="$cg_file" \
        "$binary" "$port" async --workers "$workers" >"$server_log" 2>&1 &
      server_pid=$!
      measure_wait_listen "$server_pid" "$port" "$server_log"
      measure_callgrind_control on "$server_pid" "$tmp/async-${side}-on.log" "async-$side"
      measure_run_client "$client_path" "$port" "$conns" "$rounds" "$payload" "async-$side" "async-${side}"
      load_after="$(measure_loadavg)"
      if ! kill -0 "$server_pid" 2>/dev/null; then
        wait "$server_pid" 2>/dev/null || true
        server_pid=""
        setup_error "MEASURE: the instrumented defuncEcho server for async-$side exited before measurement teardown" \
          "$(tail -n 20 "$server_log")"
      fi
      measure_callgrind_control off "$server_pid" "$tmp/async-${side}-off.log" "async-$side"
      measure_terminate_server "$server_pid" "MEASURE async-$side server"
      server_pid=""
      dump="$(find "$out_real" -maxdepth 1 -type f -name "async-${side}.cg*" -size +0c -printf '%s %p\n' 2>/dev/null \
        | sort -nr | head -n 1 | cut -d' ' -f2-)"
      if [ -z "$dump" ] || [ ! -s "$dump" ]; then
        setup_error "MEASURE: callgrind produced no dump file under $out_real for async-$side" \
          "$(tail -n 20 "$server_log")"
      fi
      error_prefix="$tmp/async-${side}-annotate"
      measure_annotate "$dump" "$out_real/async-${side}.annotate.txt" \
        "$out_real/async-${side}.self.annotate.txt" "$error_prefix" "async-$side"

      prefix="ea255|measure|workload=async|side=${side}|tree=${tree_real}|commit=${tree_commit}|dirty=${tree_dirty}"
      timeout "$watchdog" python3 "$tmp/measure-detector.py" async \
        "$out_real/async-${side}.annotate.txt" "$out_real/async-${side}.self.annotate.txt" \
        "$prefix" "$((conns * rounds))" >"$tmp/async-${side}-detect.out" 2>"$tmp/async-${side}-detect.err"
      detect_status=$?
      if [ "$detect_status" -eq 124 ] || [ "$detect_status" -eq 137 ]; then
        setup_error "MEASURE: async callgraph detector exceeded the bounded ${watchdog}s watchdog"
      elif [ "$detect_status" -ne 0 ]; then
        setup_error "MEASURE: async callgraph detector rejected the annotation (status $detect_status)" \
          "$(head -n 20 "$tmp/async-${side}-detect.err" "$tmp/async-${side}-detect.out" 2>/dev/null)"
      fi

      date_value="$(measure_utc)"
      host_value="$(measure_host)"
      kernel_value="$(measure_kernel)"
      cpu_value="$(measure_cpu)"
      cpus_value="$(measure_cpus)"
      source_fields="$(measure_source_hash_fields "$tree_real")"
      summary_line="${prefix}|${source_fields}|date=${date_value}|host=${host_value}|kernel=${kernel_value}|cpu=${cpu_value}|cpus=${cpus_value}|loadBefore=${load_before}|loadAfter=${load_after}|command=${measure_cmd}|conns=${conns}|rounds=${rounds}|payload=${payload}|workers=${workers}|roundsTotal=$((conns * rounds))|clientExit=0|clientRounds=${measure_client_rounds}|clientElapsedUs=${measure_client_elapsed}|clientRps=${measure_client_rps}"
      measure_emit "$record_file" "$summary_line"
      while IFS= read -r line; do
        measure_emit "$record_file" "$line"
      done <"$tmp/async-${side}-detect.out"
      exit 0
      ;;

    awaitOp)
      local tree_commit tree_dirty build_log rsp obj_name
      local fifo cg_file driver driver_rc driver_value stdout_lines ready_count value_count stderr_failure
      local load_before load_after dump error_prefix prefix summary_line detect_status line
      local date_value host_value kernel_value cpu_value cpus_value source_fields
      tree_commit="$(measure_tree_commit "$tree_real" "$explicit_commit")" \
        || setup_error "MEASURE: cannot determine commit for --tree $tree_real; pass --commit for a tree without .git"
      tree_dirty="$(measure_tree_dirty "$tree_real")"
      measure_build "$tree_real" controls "awaitop-$side controls" \
        "$tmp/awaitop-${side}-controls-build.log" "$ea3_build_watchdog"
      rsp="$tree_real/.lake/build/bin/controls.rsp"
      [ -s "$rsp" ] || setup_error "MEASURE: controls.rsp is absent at $rsp"
      grep -v 'Controls' "$rsp" >"$tmp/awaitop-${side}-link.rsp" \
        || setup_error "MEASURE: cannot filter controls.rsp into a link response file"
      for obj_name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
        Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Task/Sync Sched/Basic Sched/Executor \
        Async Async/Machine Async/Op; do
        if ! grep -q "LeanIn/$obj_name\.c\.o\.export" "$tmp/awaitop-${side}-link.rsp"; then
          local obj_path="$tree_real/.lake/build/ir/LeanIn/$obj_name.c.o.export"
          [ -f "$obj_path" ] || setup_error "MEASURE: required LeanIn object is absent at $obj_path"
          printf '"%s"\n' "$obj_path" >>"$tmp/awaitop-${side}-link.rsp"
        fi
      done

      sed "s/__ITERATIONS__/${iterations}/g" >"$tmp/AwaitOpMeasureDriver.lean" <<'LEAN'
module

public import LeanIn
public import LeanIn.Async
public import LeanIn.Task.Basic

public section
open LeanIn

async def waitLoop (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (n : Nat) (acc : Nat) : Nat := do
  if n == 0 then return acc
  let x : Nat := await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.ofIO (pure 1)))
  let n := n - 1
  let acc := acc + x
  recurse

end

public def main (_args : List String) : IO UInt32 := do
  let stdout ← IO.getStdout
  let stdin ← IO.getStdin
  IO.println "awaitop|ready"
  stdout.flush
  let mut released := false
  while !released do
    let chunk ← stdin.read 1
    if chunk.isEmpty then
      released := true
    else if chunk[0]! == 10 then
      released := true
  let cell ← IO.mkRef (none : Option Nat)
  waitLoop.run () (fun _ => pure ()) __ITERATIONS__ 0
    ({ done := fun v => cell.set (some v), fail := fun e => IO.eprintln s!"fail: {e}" } :
      LeanIn.Async.CompletionOf IO.Error Nat)
  match ← cell.get with
  | some v => IO.println s!"awaitop|value={v}"; pure 0
  | none => IO.eprintln "awaitop|no-value"; pure 2
LEAN

      local compile_status link_status
      (cd "$tree_real" && timeout "$ea3_build_watchdog" lake env lean --stdin -c "$tmp/AwaitOpMeasureDriver.c" \
        <"$tmp/AwaitOpMeasureDriver.lean") >"$tmp/awaitop-${side}-lean.log" 2>&1
      compile_status=$?
      if [ "$compile_status" -eq 124 ] || [ "$compile_status" -eq 137 ]; then
        setup_error "MEASURE: the scratch awaitOp driver Lean compilation exceeded the bounded ${ea3_build_watchdog}s watchdog"
      elif [ "$compile_status" -ne 0 ]; then
        setup_error "MEASURE: the scratch awaitOp driver Lean compilation exited status $compile_status" \
          "$(tail -n 30 "$tmp/awaitop-${side}-lean.log")"
      fi
      driver="$tmp/awaitop-${side}-driver"
      (cd "$tree_real" && timeout "$ea3_build_watchdog" lake env leanc -o "$driver" "$tmp/AwaitOpMeasureDriver.c" \
        "@$tmp/awaitop-${side}-link.rsp") >"$tmp/awaitop-${side}-leanc.log" 2>&1
      link_status=$?
      if [ "$link_status" -eq 124 ] || [ "$link_status" -eq 137 ]; then
        setup_error "MEASURE: the scratch awaitOp driver link exceeded the bounded ${ea3_build_watchdog}s watchdog"
      elif [ "$link_status" -ne 0 ]; then
        setup_error "MEASURE: the scratch awaitOp driver link exited status $link_status" \
          "$(tail -n 30 "$tmp/awaitop-${side}-leanc.log")"
      fi
      [ -x "$driver" ] || setup_error "MEASURE: the compiled awaitOp driver is absent at $driver"

      rm -f "$out_real"/awaitop-"${side}".cg* "$out_real/awaitop-${side}.annotate.txt" "$out_real/awaitop-${side}.self.annotate.txt"
      fifo="$tmp/awaitop-${side}.in"
      mkfifo "$fifo" || setup_error "MEASURE: cannot create the awaitOp readiness FIFO"
      exec 3<>"$fifo"
      ea3_fd_open=1
      load_before="$(measure_loadavg)"
      cg_file="$out_real/awaitop-${side}.cg"
      valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file="$cg_file" \
        "$driver" "$iterations" >"$tmp/awaitop-${side}.out" 2>"$tmp/awaitop-${side}.err" <"$fifo" &
      driver_pid=$!
      local ready=0 ready_attempts=$((ea3_ready_watchdog * 20)) i
      for ((i = 0; i < ready_attempts; i++)); do
        if grep -qxF 'awaitop|ready' "$tmp/awaitop-${side}.out" 2>/dev/null; then
          ready=1
          break
        fi
        if ! kill -0 "$driver_pid" 2>/dev/null; then
          wait "$driver_pid" 2>/dev/null || true
          driver_pid=""
          setup_error "MEASURE: the awaitOp driver exited before printing awaitop|ready" \
            "$(tail -n 20 "$tmp/awaitop-${side}.out")" "$(tail -n 20 "$tmp/awaitop-${side}.err")"
        fi
        sleep 0.05
      done
      if [ "$ready" -ne 1 ]; then
        setup_error "MEASURE: the awaitOp driver did not print awaitop|ready within the bounded ${ea3_ready_watchdog}s watchdog"
      fi
      measure_callgrind_control on "$driver_pid" "$tmp/awaitop-${side}-on.log" "awaitop-$side"
      printf '\n' >&3
      local exited=0 wait_attempts=$((ea3_watchdog * 20))
      for ((i = 0; i < wait_attempts; i++)); do
        if ! kill -0 "$driver_pid" 2>/dev/null; then
          exited=1
          break
        fi
        sleep 0.05
      done
      if [ "$exited" -ne 1 ]; then
        setup_error "MEASURE: the awaitOp driver did not exit within the bounded ${ea3_watchdog}s watchdog"
      fi
      wait "$driver_pid"
      driver_rc=$?
      driver_pid=""
      exec 3>&-
      ea3_fd_open=0
      load_after="$(measure_loadavg)"

      driver_value="$(sed -n 's/^awaitop|value=//p' "$tmp/awaitop-${side}.out" | head -n 1)"
      stdout_lines="$(wc -l <"$tmp/awaitop-${side}.out" 2>/dev/null | tr -d ' ')"
      ready_count="$(grep -cxF 'awaitop|ready' "$tmp/awaitop-${side}.out" 2>/dev/null || true)"
      value_count="$(grep -cxF "awaitop|value=${iterations}" "$tmp/awaitop-${side}.out" 2>/dev/null || true)"
      stderr_failure="$(grep -v '^==[0-9]*==' "$tmp/awaitop-${side}.err" 2>/dev/null | sed '/^[[:space:]]*$/d')"
      if [ "$driver_rc" -ne 0 ]; then
        setup_error "MEASURE: the awaitOp driver for awaitop-$side exited status $driver_rc" \
          "$(tail -n 20 "$tmp/awaitop-${side}.err")"
      fi
      if [ "$stdout_lines" -ne 2 ] || [ "$ready_count" -ne 1 ] || [ "$value_count" -ne 1 ]; then
        setup_error "MEASURE: the awaitOp driver stdout did not carry exactly 'awaitop|ready' and 'awaitop|value=$iterations' (lines=$stdout_lines, ready=$ready_count, value=$value_count, stdout=[$(tr '\n' '|' <"$tmp/awaitop-${side}.out" 2>/dev/null)])"
      fi
      if [ -n "$stderr_failure" ]; then
        setup_error "MEASURE: the awaitOp driver for awaitop-$side wrote a non-valgrind stderr failure" \
          "$(printf '%s' "$stderr_failure" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
      fi

      dump="$(find "$out_real" -maxdepth 1 -type f -name "awaitop-${side}.cg*" -size +0c -printf '%s %p\n' 2>/dev/null \
        | sort -nr | head -n 1 | cut -d' ' -f2-)"
      if [ -z "$dump" ] || [ ! -s "$dump" ]; then
        setup_error "MEASURE: callgrind produced no dump file under $out_real for awaitop-$side" \
          "$(tail -n 20 "$tmp/awaitop-${side}.err")"
      fi
      error_prefix="$tmp/awaitop-${side}-annotate"
      measure_annotate "$dump" "$out_real/awaitop-${side}.annotate.txt" \
        "$out_real/awaitop-${side}.self.annotate.txt" "$error_prefix" "awaitop-$side"
      prefix="ea255|measure|workload=awaitOp|side=${side}|tree=${tree_real}|commit=${tree_commit}|dirty=${tree_dirty}"
      timeout "$watchdog" python3 "$tmp/measure-detector.py" awaitop \
        "$out_real/awaitop-${side}.annotate.txt" "$out_real/awaitop-${side}.self.annotate.txt" \
        "$prefix" "$iterations" >"$tmp/awaitop-${side}-detect.out" 2>"$tmp/awaitop-${side}-detect.err"
      detect_status=$?
      if [ "$detect_status" -eq 124 ] || [ "$detect_status" -eq 137 ]; then
        setup_error "MEASURE: awaitOp callgraph detector exceeded the bounded ${watchdog}s watchdog"
      elif [ "$detect_status" -ne 0 ]; then
        setup_error "MEASURE: awaitOp callgraph detector rejected the annotation (status $detect_status)" \
          "$(head -n 20 "$tmp/awaitop-${side}-detect.err" "$tmp/awaitop-${side}-detect.out" 2>/dev/null)"
      fi

      date_value="$(measure_utc)"
      host_value="$(measure_host)"
      kernel_value="$(measure_kernel)"
      cpu_value="$(measure_cpu)"
      cpus_value="$(measure_cpus)"
      source_fields="$(measure_source_hash_fields "$tree_real")"
      summary_line="${prefix}|${source_fields}|date=${date_value}|host=${host_value}|kernel=${kernel_value}|cpu=${cpu_value}|cpus=${cpus_value}|loadBefore=${load_before}|loadAfter=${load_after}|command=${measure_cmd}|iterations=${iterations}|driverExit=${driver_rc}|driverValue=${driver_value}|expectedValue=${iterations}"
      measure_emit "$record_file" "$summary_line"
      while IFS= read -r line; do
        measure_emit "$record_file" "$line"
      done <"$tmp/awaitop-${side}-detect.out"
      exit 0
      ;;

    paired)
      local head_tree_real="$tree_real"
      local base_commit head_commit base_dirty head_dirty base_client head_client
      local base_hashes head_hashes base_prefix head_prefix base_prov head_prov
      local base_rps head_rps base_load_before base_load_after head_load_before head_load_after
      local overall_load_before overall_load_after
      local cycle order_label first_side second_side side_run run_tree run_client run_tag
      local lb la port server_log rps_value ratio summary_stats date_value host_value kernel_value cpu_value cpus_value
      local -a base_rpss=() head_rpss=() ratios=()
      base_tree_real="$(measure_resolve_existing_dir "$base_tree")" \
        || setup_error "MEASURE: --base-tree directory is absent or inaccessible: $base_tree"
      base_commit="$(measure_tree_commit "$base_tree_real" "$explicit_commit")" \
        || setup_error "MEASURE: cannot determine commit for --base-tree $base_tree_real; pass --commit for a tree without .git"
      head_commit="$(measure_tree_commit "$head_tree_real" "")" \
        || setup_error "MEASURE: cannot determine head commit for --tree $head_tree_real"
      base_dirty="$(measure_tree_dirty "$base_tree_real")"
      head_dirty="$(measure_tree_dirty "$head_tree_real")"
      base_client="$(measure_client_path "$base_tree_real")"
      head_client="$(measure_client_path "$head_tree_real")"
      [ -f "$base_client" ] || setup_error "MEASURE: bench/echo-client.py is absent for base tree $base_tree_real"
      [ -f "$head_client" ] || setup_error "MEASURE: bench/echo-client.py is absent for head tree $head_tree_real"
      measure_build "$base_tree_real" defuncEcho "paired-base" "$tmp/paired-base-build.log" "$build_watchdog"
      measure_build "$head_tree_real" defuncEcho "paired-head" "$tmp/paired-head-build.log" "$build_watchdog"
      [ -x "$base_tree_real/.lake/build/bin/defuncEcho" ] \
        || setup_error "MEASURE: the compiled base defuncEcho executable is absent"
      [ -x "$head_tree_real/.lake/build/bin/defuncEcho" ] \
        || setup_error "MEASURE: the compiled head defuncEcho executable is absent"

      overall_load_before="$(measure_loadavg)"
      for ((cycle = 1; cycle <= cycles; cycle++)); do
        base_rps=""
        head_rps=""
        base_load_before=""
        base_load_after=""
        head_load_before=""
        head_load_after=""
        if [ $((cycle % 2)) -eq 1 ]; then
          order_label="base head"
          first_side="base"
          second_side="head"
        else
          order_label="head base"
          first_side="head"
          second_side="base"
        fi
        for side_run in $first_side $second_side; do
          if [ "$side_run" = "base" ]; then
            run_tree="$base_tree_real"
            run_client="$base_client"
            run_tag="base-c${cycle}"
          else
            run_tree="$head_tree_real"
            run_client="$head_client"
            run_tag="head-c${cycle}"
          fi
          lb="$(measure_loadavg)"
          port="$(measure_select_port)" || setup_error "MEASURE: cannot select an ephemeral loopback port"
          is_uint "$port" || setup_error "MEASURE: ephemeral port selector returned malformed value '$port'"
          if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
            setup_error "MEASURE: ephemeral port selector returned out-of-range value '$port'"
          fi
          server_log="$tmp/paired-${run_tag}.server.log"
          "$run_tree/.lake/build/bin/defuncEcho" "$port" async --workers "$workers" \
            >"$server_log" 2>&1 &
          server_pid=$!
          measure_wait_listen "$server_pid" "$port" "$server_log"
          measure_run_client "$run_client" "$port" "$conns" "$rounds" "$payload" \
            "paired-$run_tag" "paired-${run_tag}"
          rps_value="$measure_client_rps"
          la="$(measure_loadavg)"
          if ! kill -0 "$server_pid" 2>/dev/null; then
            wait "$server_pid" 2>/dev/null || true
            server_pid=""
            setup_error "MEASURE: the paired defuncEcho server ($run_tag) exited before measurement teardown" \
              "$(tail -n 20 "$server_log")"
          fi
          measure_terminate_server "$server_pid" "MEASURE paired-$run_tag server"
          server_pid=""
          if [ "$side_run" = "base" ]; then
            base_rps="$rps_value"
            base_load_before="$lb"
            base_load_after="$la"
          else
            head_rps="$rps_value"
            head_load_before="$lb"
            head_load_after="$la"
          fi
        done
        if [ -z "$base_rps" ] || [ -z "$head_rps" ]; then
          setup_error "MEASURE: paired cycle $cycle did not record both base and head rps"
        fi
        ratio="$(awk -v h="$head_rps" -v b="$base_rps" 'BEGIN { printf "%.4f", h / b }')"
        if ! printf '%s' "$ratio" | grep -Eq '^[0-9]+\.[0-9]{4}$'; then
          setup_error "MEASURE: paired cycle $cycle produced a malformed ratio '$ratio'"
        fi
        base_rpss+=("$base_rps")
        head_rpss+=("$head_rps")
        ratios+=("$ratio")
        measure_emit "$record_file" "ea255|pair|cycle=${cycle}|order=${order_label}|baseRps=${base_rps}|headRps=${head_rps}|ratio=${ratio}|baseLoadBefore=${base_load_before}|baseLoadAfter=${base_load_after}|headLoadBefore=${head_load_before}|headLoadAfter=${head_load_after}"
      done

      overall_load_after="$(measure_loadavg)"
      summary_stats="$(timeout "$watchdog" python3 "$tmp/measure-detector.py" summary "$cycles" \
        "${base_rpss[@]}" "${head_rpss[@]}" "${ratios[@]}")" \
        || setup_error "MEASURE: cannot summarize paired cycles"
      [ -n "$summary_stats" ] || setup_error "MEASURE: paired summary is empty"
      date_value="$(measure_utc)"
      host_value="$(measure_host)"
      kernel_value="$(measure_kernel)"
      cpu_value="$(measure_cpu)"
      cpus_value="$(measure_cpus)"
      base_hashes="$(measure_source_hash_fields "$base_tree_real")"
      head_hashes="$(measure_source_hash_fields "$head_tree_real")"
      base_prefix="ea255|measure|workload=paired|side=base|tree=${base_tree_real}|commit=${base_commit}|dirty=${base_dirty}"
      head_prefix="ea255|measure|workload=paired|side=head|tree=${head_tree_real}|commit=${head_commit}|dirty=${head_dirty}"
      base_prov="${base_prefix}|${base_hashes}|date=${date_value}|host=${host_value}|kernel=${kernel_value}|cpu=${cpu_value}|cpus=${cpus_value}|loadBefore=${overall_load_before}|loadAfter=${overall_load_after}|command=${measure_cmd}|conns=${conns}|rounds=${rounds}|payload=${payload}|workers=${workers}|cycles=${cycles}"
      head_prov="${head_prefix}|${head_hashes}|date=${date_value}|host=${host_value}|kernel=${kernel_value}|cpu=${cpu_value}|cpus=${cpus_value}|loadBefore=${overall_load_before}|loadAfter=${overall_load_after}|command=${measure_cmd}|conns=${conns}|rounds=${rounds}|payload=${payload}|workers=${workers}|cycles=${cycles}"
      measure_emit "$record_file" "$base_prov"
      measure_emit "$record_file" "$head_prov"
      measure_emit "$record_file" "ea255|pair|summary|cycles=${cycles}|${summary_stats}|host=${host_value}|kernel=${kernel_value}|cpu=${cpu_value}|cpus=${cpus_value}|date=${date_value}|baseTree=${base_tree_real}|baseCommit=${base_commit}|headTree=${head_tree_real}|headCommit=${head_commit}|command=${measure_cmd}"
      exit 0
      ;;
  esac
}

run_ea1() {
  shift || true
  local observe_doc=""
  if [ "$#" -eq 0 ]; then
    :
  elif [ "$#" -eq 2 ] && [ "$1" = "--observe" ]; then
    observe_doc="$2"
  else
    setup_error "usage: $0 EA1 [--observe <docs/PERFORMANCE.md>]"
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    setup_error "EA1: required tool 'python3' is not on PATH"
  fi

  cat >"$tmp/ea1-detector.py" <<'PY'
import hashlib
import re
import sys
from datetime import datetime
from pathlib import Path

BASE_COMMIT = "c4373a601aeeeda8db413209c01520cfdc202e79"
A255_ASYNC_SHA256 = "83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660"
A255_HEADING = "## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)"
SEC15 = "## 15. Echo and await allocation, refcount and GC reductions (measured on `bfe8522`)"
SEC16 = "## 16. Echo-path mutex and waiter-registration reductions (measured on `07e170e`)"
SEC17 = "## 17. Single-owner machine-direct connections and VM no-scope/`runAsync` cost (measured on `ec36dfc`)"
SEC17_SUBS = [
    "### 17.1 Provenance, workloads and method",
    "### 17.2 Callgrind: echo and H1-shaped fixture",
    "### 17.3 Callgrind: VM `runK`, `runAsync`, `pure-attempt` and scoped control (whole-process)",
    "### 17.4 Paired same-host throughput, decision, residual and limits",
    "### 17.5 Exact invocations and raw records",
]
SEC18 = "## 18. Ordinary serveShared single-owner direct delivery and pinned-body-await S2 profile (measured on 8b87d04)"
SEC18_SUBS = [
    "### 18.1 Provenance, workloads and method",
    "### 18.2 Callgrind: ordinary serveShared echo and H1-shaped fixture",
    "### 18.3 Paired same-host throughput, decision, residual and limits",
    "### 18.4 Post-v0.25 CPU-time profile (perf cpu-clock)",
    "### 18.5 Pinned-body-await S2 profile, disposition and commands",
]
SEC19 = "## 19. Lock/executor hot-path owner-direct and fallback fast paths (measured on 14a0ea4)"
SEC19_SUBS = [
    "### 19.1 Provenance, workload and method",
    "### 19.2 Callgrind: instruction and lock-call totals",
    "### 19.3 Callgrind: inclusive hot-symbol callchains",
    "### 19.4 CPU-time profile delta",
    "### 19.5 Paired throughput, wake-elision reversal and final sanity",
    "### 19.6 Decision, residuals and limits",
    "### 19.7 Exact invocations and raw records",
]
SEC20 = "## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)"
SEC21 = "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)"
SEC22 = "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)"
A255_SUBS = [
    "### A255.1 Provenance and method",
    "### A255.2 Callgrind: compiled defuncEcho async allocation and callgraph",
    "### A255.3 Callgrind: guarded awaitOp driver",
    "### A255.4 Paired same-host throughput",
    "### A255.5 Decision, residual and limits",
    "### A255.6 Exact invocations and raw records",
]
SYMBOLS8 = [
    "lean_dec_ref_cold",
    "lean_mark_mt",
    "mi_free",
    "lean_alloc_small_object_core",
    "lean_free_object",
    "lean_dec_ref_known",
    "mi_malloc",
    "lean_alloc_object",
]
DATE_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
LOAD_RE = re.compile(
    r"^[0-9]+(?:\.[0-9]+)?,[0-9]+(?:\.[0-9]+)?,[0-9]+(?:\.[0-9]+)?$"
)
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
DECIMAL_RE = re.compile(r"^[0-9]+(?:\.[0-9]+)?$")
RATIO_RE = re.compile(r"^[0-9]+\.[0-9]{4}$")

ASYNC_COLUMNS = [
    "run",
    "shape",
    "workers",
    "side",
    "commit",
    "date (UTC)",
    "load before (1/5/15)",
    "load after (1/5/15)",
    "total Ir",
    "memory/refcount/GC self Ir",
    "memory/refcount/GC inclusive Ir",
    "alloc_small total",
    "alloc_small selected",
    "alloc_object total",
    "alloc_object selected",
]

EXPECTED_ASYNC_ROWS = {
    ("main", "1x1000", "2", "base"): {
        "date": "2026-12-18T22:30:58Z",
        "loadBefore": "11.23,15.88,18.48",
        "loadAfter": "11.37,15.69,18.38",
        "total Ir": 60324881,
        "memory/refcount/GC self Ir": 19558042,
        "memory/refcount/GC inclusive Ir": 27304108,
        "alloc_small total": 168139,
        "alloc_small selected": 2000,
        "alloc_object total": 48022,
        "alloc_object selected": 3001,
    },
    ("main", "1x1000", "2", "head"): {
        "date": "2026-12-18T22:31:43Z",
        "loadBefore": "19.51,17.33,18.84",
        "loadAfter": "24.50,18.54,19.21",
        "total Ir": 60875657,
        "memory/refcount/GC self Ir": 19671074,
        "memory/refcount/GC inclusive Ir": 27545375,
        "alloc_small total": 168338,
        "alloc_small selected": 0,
        "alloc_object total": 48850,
        "alloc_object selected": 3001,
    },
    ("main", "8x125", "2", "base"): {
        "date": "2026-12-18T22:33:25Z",
        "loadBefore": "37.63,25.16,21.54",
        "loadAfter": "35.26,24.87,21.46",
        "total Ir": 31108540,
        "memory/refcount/GC self Ir": 10801871,
        "memory/refcount/GC inclusive Ir": 14685832,
        "alloc_small total": 83940,
        "alloc_small selected": 2000,
        "alloc_object total": 24359,
        "alloc_object selected": 3008,
    },
    ("main", "8x125", "2", "head"): {
        "date": "2026-12-18T22:33:29Z",
        "loadBefore": "35.26,24.87,21.46",
        "loadAfter": "33.39,24.66,21.41",
        "total Ir": 30540074,
        "memory/refcount/GC self Ir": 10573537,
        "memory/refcount/GC inclusive Ir": 14334320,
        "alloc_small total": 80938,
        "alloc_small selected": 0,
        "alloc_object total": 24147,
        "alloc_object selected": 3008,
    },
    ("main", "1x1000", "1", "base"): {
        "date": "2026-12-18T22:33:34Z",
        "loadBefore": "33.39,24.66,21.41",
        "loadAfter": "34.64,25.06,21.56",
        "total Ir": 34406149,
        "memory/refcount/GC self Ir": 9513524,
        "memory/refcount/GC inclusive Ir": 14115091,
        "alloc_small total": 98340,
        "alloc_small selected": 2000,
        "alloc_object total": 34108,
        "alloc_object selected": 3001,
    },
    ("main", "1x1000", "1", "head"): {
        "date": "2026-12-18T22:33:38Z",
        "loadBefore": "34.64,25.06,21.56",
        "loadAfter": "35.31,25.36,21.68",
        "total Ir": 34190286,
        "memory/refcount/GC self Ir": 9420970,
        "memory/refcount/GC inclusive Ir": 13984118,
        "alloc_small total": 96280,
        "alloc_small selected": 0,
        "alloc_object total": 34087,
        "alloc_object selected": 3001,
    },
    ("repeat", "1x1000", "2", "base"): {
        "date": "2026-12-18T22:37:19Z",
        "loadBefore": "24.92,29.16,24.23",
        "loadAfter": "21.05,28.09,23.96",
        "total Ir": 58818013,
        "memory/refcount/GC self Ir": 19018914,
        "memory/refcount/GC inclusive Ir": 26724137,
        "alloc_small total": 163766,
        "alloc_small selected": 2000,
        "alloc_object total": 45875,
        "alloc_object selected": 3001,
    },
    ("repeat", "1x1000", "2", "head"): {
        "date": "2026-12-18T22:37:34Z",
        "loadBefore": "21.05,28.09,23.96",
        "loadAfter": "17.91,27.05,23.69",
        "total Ir": 60384039,
        "memory/refcount/GC self Ir": 19594752,
        "memory/refcount/GC inclusive Ir": 27354814,
        "alloc_small total": 167927,
        "alloc_small selected": 0,
        "alloc_object total": 47133,
        "alloc_object selected": 3001,
    },
    ("repeat", "8x125", "2", "base"): {
        "date": "2026-12-18T22:37:41Z",
        "loadBefore": "17.91,27.05,23.69",
        "loadAfter": "17.68,26.85,23.64",
        "total Ir": 30964605,
        "memory/refcount/GC self Ir": 10732749,
        "memory/refcount/GC inclusive Ir": 14643302,
        "alloc_small total": 83343,
        "alloc_small selected": 2000,
        "alloc_object total": 24238,
        "alloc_object selected": 3008,
    },
    ("repeat", "8x125", "2", "head"): {
        "date": "2026-12-18T22:37:45Z",
        "loadBefore": "17.68,26.85,23.64",
        "loadAfter": "17.30,26.62,23.59",
        "total Ir": 30990239,
        "memory/refcount/GC self Ir": 10719520,
        "memory/refcount/GC inclusive Ir": 14594037,
        "alloc_small total": 82190,
        "alloc_small selected": 0,
        "alloc_object total": 24387,
        "alloc_object selected": 3008,
    },
    ("repeat", "1x1000", "1", "base"): {
        "date": "2026-12-18T22:37:51Z",
        "loadBefore": "17.30,26.62,23.59",
        "loadAfter": "16.80,26.36,23.52",
        "total Ir": 34627838,
        "memory/refcount/GC self Ir": 9583576,
        "memory/refcount/GC inclusive Ir": 14215495,
        "alloc_small total": 99023,
        "alloc_small selected": 2000,
        "alloc_object total": 34308,
        "alloc_object selected": 3001,
    },
    ("repeat", "1x1000", "1", "head"): {
        "date": "2026-12-18T22:37:55Z",
        "loadBefore": "16.80,26.36,23.52",
        "loadAfter": "15.93,26.03,23.42",
        "total Ir": 34189811,
        "memory/refcount/GC self Ir": 9420472,
        "memory/refcount/GC inclusive Ir": 13989845,
        "alloc_small total": 96280,
        "alloc_small selected": 0,
        "alloc_object total": 34087,
        "alloc_object selected": 3001,
    },
}


def merge_symbol_expected(base, head):
    return {symbol: base[symbol] + head[symbol] for symbol in base}


EXPECTED_SYMBOLS_MAIN = merge_symbol_expected(
    {
        "lean_dec_ref_cold": (330576, 5921855, 8717234),
        "lean_mark_mt": (22178, 3593925, 3594962),
        "mi_free": (216169, 4321266, 4380083),
        "lean_alloc_small_object_core": (168139, 2869047, 3101069),
        "lean_free_object": (126533, 977927, 3547660),
        "lean_dec_ref_known": (37841, 731680, 1729154),
        "mi_malloc": (48030, 710144, 900934),
        "lean_alloc_object": (48022, 432198, 1333012),
    },
    {
        "lean_dec_ref_cold": (327501, 5937718, 8773966),
        "lean_mark_mt": (22570, 3629725, 3630762),
        "mi_free": (217196, 4342151, 4415557),
        "lean_alloc_small_object_core": (168338, 2873934, 3134354),
        "lean_free_object": (126552, 983018, 3554128),
        "lean_dec_ref_known": (38460, 742464, 1755944),
        "mi_malloc": (48858, 722414, 920567),
        "lean_alloc_object": (48850, 439650, 1360097),
    },
)

EXPECTED_SYMBOLS_REPEAT = merge_symbol_expected(
    {
        "lean_dec_ref_cold": (321219, 5764879, 8507954),
        "lean_mark_mt": (21377, 3519948, 3520985),
        "mi_free": (209649, 4191339, 4248991),
        "lean_alloc_small_object_core": (163766, 2802974, 3193638),
        "lean_free_object": (122038, 937524, 3414502),
        "lean_dec_ref_known": (36665, 711634, 1678820),
        "mi_malloc": (45883, 677741, 873246),
        "lean_alloc_object": (45875, 412875, 1286001),
    },
    {
        "lean_dec_ref_cold": (331715, 5968454, 8795098),
        "lean_mark_mt": (22517, 3640376, 3641413),
        "mi_free": (215068, 4299247, 4361747),
        "lean_alloc_small_object_core": (167927, 2866523, 3124398),
        "lean_free_object": (124565, 958867, 3487788),
        "lean_dec_ref_known": (38360, 740215, 1751311),
        "mi_malloc": (47141, 696873, 884491),
        "lean_alloc_object": (47133, 424197, 1308568),
    },
)

OTHER_CALL_COLUMNS = [
    "main 8x125 w2 base",
    "main 8x125 w2 head",
    "repeat 8x125 w2 base",
    "repeat 8x125 w2 head",
    "main 1x1000 w1 base",
    "main 1x1000 w1 head",
    "repeat 1x1000 w1 base",
    "repeat 1x1000 w1 head",
]

EXPECTED_OTHER_CALLS = {
    "lean_dec_ref_cold": (150331, 145059, 148953, 147488, 115553, 115473, 116535, 115473),
    "lean_mark_mt": (9545, 9345, 9423, 9587, 18076, 18062, 18242, 18062),
    "mi_free": (108363, 105149, 107645, 106641, 132451, 130373, 133335, 130373),
    "lean_alloc_small_object_core": (83940, 80938, 83343, 82190, 98340, 96280, 99023, 96280),
    "lean_free_object": (53291, 50555, 52853, 51434, 90279, 88226, 90868, 88226),
    "lean_dec_ref_known": (5096, 4821, 4932, 5156, 19066, 19049, 19232, 19049),
    "mi_malloc": (24423, 24211, 24302, 24451, 34111, 34090, 34311, 34090),
    "lean_alloc_object": (24359, 24147, 24238, 24387, 34108, 34087, 34308, 34087),
}

EXPECTED_RESIDUAL = {
    ("main 1x1000 w2", "base"): ("20474 / 427274 / 3980946", "42985 / 696245 / 696245", "22178 / 3593925 / 3594962"),
    ("main 1x1000 w2", "head"): ("20878 / 435598 / 4024594", "43630 / 706743 / 706743", "22570 / 3629725 / 3630762"),
    ("main 8x125 w2", "base"): ("9307 / 195159 / 3030091", "17337 / 283077 / 283077", "9545 / 2840447 / 2847658"),
    ("main 8x125 w2", "head"): ("9057 / 190109 / 3001588", "17014 / 277875 / 277875", "9345 / 2816919 / 2824205"),
    ("main 1x1000 w1", "base"): ("14059 / 295239 / 1304953", "38144 / 570166 / 570166", "18076 / 1078043 / 1078405"),
    ("main 1x1000 w1", "head"): ("14048 / 295008 / 1304046", "38112 / 569692 / 569692", "18062 / 1077316 / 1077678"),
    ("repeat 1x1000 w2", "base"): ("19640 / 410096 / 3890658", "41718 / 675547 / 675547", "21377 / 3519948 / 3520985"),
    ("repeat 1x1000 w2", "head"): ("20918 / 436190 / 4036364", "43603 / 705944 / 705944", "22517 / 3640376 / 3641413"),
    ("repeat 8x125 w2", "base"): ("9152 / 192032 / 3013722", "17140 / 279918 / 279918", "9423 / 2826747 / 2834437"),
    ("repeat 8x125 w2", "head"): ("9359 / 196211 / 3039155", "17410 / 284256 / 284256", "9587 / 2847984 / 2855674"),
    ("repeat 1x1000 w1", "base"): ("14188 / 297948 / 1317006", "38472 / 575052 / 575052", "18242 / 1088016 / 1088378"),
    ("repeat 1x1000 w1", "head"): ("14048 / 295008 / 1304046", "38112 / 569692 / 569692", "18062 / 1077316 / 1077678"),
}

AWAIT_METRICS = {
    "total Ir": (20415528, 17419715),
    "Std_Mutex_atomically total calls": (1000, 0),
    "Std_Mutex_atomically selected calls": (1000, 0),
    "Std_Mutex_atomically self Ir": (74000, 0),
    "Std_Mutex_atomically inclusive Ir": (2073611, 0),
    "Std_Mutex_atomically matching blocks": (1, 0),
}


def merge_await_expected(base, head):
    return {
        symbol: (
            base[symbol][0],
            head[symbol][0],
            base[symbol][1],
            head[symbol][1],
            base[symbol][2],
            head[symbol][2],
        )
        for symbol in base
    }


EXPECTED_AWAIT_SYMBOLS = merge_await_expected(
    {
        "np_atomic_u64_fetch_add_relaxed": (0, 0, 0),
        "np_atomic_u64_new": (1000, 42000, 461394),
        "lean_alloc_closure": (8001, 416052, 1211616),
        "lean_alloc_object": (9001, 81009, 273709),
        "lean_alloc_small_object_core": (21009, 358837, 531609),
        "mi_malloc": (10003, 149503, 218124),
        "mi_free": (31012, 620289, 629966),
        "lean_dec_ref_cold": (6005, 878190, 2761955),
        "pthread_mutex_lock": (1008, 35286, 35286),
        "lean_io_basemutex_new": (3000, 63000, 741428),
    },
    {
        "np_atomic_u64_fetch_add_relaxed": (1000, 15000, 15000),
        "np_atomic_u64_new": (2000, 84000, 909981),
        "lean_alloc_closure": (6001, 312052, 928328),
        "lean_alloc_object": (6001, 54009, 196206),
        "lean_alloc_small_object_core": (18009, 307573, 438833),
        "mi_malloc": (8003, 119599, 193240),
        "mi_free": (26012, 520287, 529208),
        "lean_dec_ref_cold": (8005, 796190, 2511741),
        "pthread_mutex_lock": (8, 286, 286),
        "lean_io_basemutex_new": (2000, 42000, 488602),
    },
)

EXPECTED_PER_AWAIT = {
    "fetchAddRelaxedPerAwait": ("0.0000", "1.0000"),
    "atomicNewPerAwait": ("1.0000", "2.0000"),
    "mutexTotalPerAwait": ("1.0000", "0.0000"),
    "mutexSelectedPerAwait": ("1.0000", "0.0000"),
    "allocClosureCallsPerAwait": ("8.0010", "6.0010"),
    "allocObjectCallsPerAwait": ("9.0010", "6.0010"),
    "allocSmallCallsPerAwait": ("21.0090", "18.0090"),
    "miMallocCallsPerAwait": ("10.0030", "8.0030"),
    "miFreeCallsPerAwait": ("31.0120", "26.0120"),
    "decRefColdCallsPerAwait": ("6.0050", "8.0050"),
    "baseMutexNewPerAwait": ("3.0000", "2.0000"),
    "pthreadMutexLockPerAwait": ("1.0080", "0.0080"),
}

EXPECTED_AWAIT_LOADS = {
    ("main", "base"): ("2026-12-18T22:33:44Z", "35.31,25.36,21.68", "35.93,25.65,21.79"),
    ("main", "head"): ("2026-12-18T22:36:55Z", "28.37,29.95,24.43", "28.37,29.95,24.43"),
    ("repeat", "base"): ("2026-12-18T22:38:01Z", "15.22,25.71,23.33", "15.22,25.71,23.33"),
    ("repeat", "head"): ("2026-12-18T22:38:07Z", "14.48,25.38,23.24", "13.64,25.03,23.14"),
}

EXPECTED_PAIRED_HEADER = [
    "cycle",
    "order",
    "base rps",
    "head rps",
    "head/base ratio (head rps / base rps, dimensionless)",
]

EXPECTED_PAIRED_ROWS = {
    1: ("base head", "70183.9", "64322.9", "0.9165"),
    2: ("head base", "72715.6", "70831.7", "0.9741"),
    3: ("base head", "71956.2", "79075.2", "1.0989"),
    4: ("head base", "97014.4", "83196.7", "0.8576"),
    5: ("base head", "98226.7", "73364.8", "0.7469"),
    6: ("head base", "89622.4", "89147.0", "0.9947"),
}

EXPECTED_PAIRED_LOADS = {
    1: (
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
    ),
    2: (
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
    ),
    3: (
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
        "26.74,29.58,24.34",
    ),
    4: (
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
        "26.74,29.58,24.34",
        "24.92,29.16,24.23",
    ),
    5: (
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
    ),
    6: (
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
        "24.92,29.16,24.23",
    ),
}

EXPECTED_COMMANDS = [
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure --conns 1 --rounds 1000 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 8 --rounds 125 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure --conns 8 --rounds 125 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 1",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure --conns 1 --rounds 1000 --payload 1024 --workers 1",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --iterations 1000",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side head --tree . --out /tmp/a255-measure --iterations 1000",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload paired --tree . --base-tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 8 --rounds 5000 --payload 1024 --cycles 6",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure-rep --conns 1 --rounds 1000 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 8 --rounds 125 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure-rep --conns 8 --rounds 125 --payload 1024 --workers 2",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 1",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure-rep --conns 1 --rounds 1000 --payload 1024 --workers 1",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --iterations 1000",
    "nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side head --tree . --out /tmp/a255-measure-rep --iterations 1000",
]

EXPECTED_RAW_FILES = [
    "/tmp/a255-clean-build-record.log",
    "/tmp/a255-base-clean-build.log",
    "/tmp/a255-head-clean-build.log",
    "/tmp/a255-measure-clean-run.log",
    "/tmp/a255-measure/records.txt",
    "/tmp/a255-measure/paired.records.txt",
    "/tmp/a255-measure-rep/records.txt",
]
for _dir in ("/tmp/a255-measure", "/tmp/a255-measure-rep"):
    for _stem in ("async", "awaitop"):
        for _side in ("base", "head"):
            for _ext in (".cg", ".annotate.txt", ".self.annotate.txt"):
                EXPECTED_RAW_FILES.append(f"{_dir}/{_stem}-{_side}{_ext}")


def setup_error(message):
    print(f"echo-allocation-contract: SETUP ERROR: {message}", file=sys.stderr)
    return 2


def clean(cell):
    return cell.strip().strip("`").strip()


def parse_date(value):
    value = value.strip()
    if not DATE_RE.match(value):
        return False
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return False
    return True


def valid_load(value, allow_na=False):
    value = value.strip()
    if value in ("n/a", "na"):
        return allow_na
    if not LOAD_RE.match(value):
        return False
    return all(float(part) > 0 for part in value.split(","))


def parse_int_cell(value):
    value = value.strip().replace(",", "")
    if not re.fullmatch(r"[0-9]+", value):
        return None
    return int(value)


def parse_tables(lines):
    tables = []
    i = 0
    while i < len(lines):
        if lines[i].strip().startswith("|"):
            block = []
            while i < len(lines) and lines[i].strip().startswith("|"):
                block.append(lines[i].strip())
                i += 1
            if len(block) >= 2:
                def cells(line):
                    return [c.strip() for c in line.strip().strip("|").split("|")]

                header = cells(block[0])
                sep = cells(block[1])
                sep_ok = len(sep) == len(header) and all(
                    re.fullmatch(r":?-{1,}:?", s.replace(" ", "")) for s in sep
                )
                if sep_ok:
                    rows = []
                    for raw in block[2:]:
                        row_cells = cells(raw)
                        if len(row_cells) == len(header):
                            rows.append(dict(zip(header, row_cells)))
                    tables.append({"header": header, "rows": rows})
        else:
            i += 1
    return tables


def find_table(tables, required_headers):
    required = set(required_headers)
    return [table for table in tables if required <= set(table["header"])]


def flatten(lines):
    return re.sub(r"\s+", " ", " ".join(lines)).strip()


def structure_report(lines):
    numbered = []
    for idx, line in enumerate(lines):
        m = re.match(r"^## ([0-9]+)\. ", line)
        if m:
            numbered.append((idx, int(m.group(1)), line))
    numbers = [num for _, num, _ in numbered]
    sec15 = [i for i, line in enumerate(lines) if line == SEC15]
    sec16 = [i for i, line in enumerate(lines) if line == SEC16]
    sec17 = [i for i, line in enumerate(lines) if line == SEC17]
    sec18 = [i for i, line in enumerate(lines) if line == SEC18]
    sec19 = [i for i, line in enumerate(lines) if line == SEC19]
    sec20 = [i for i, line in enumerate(lines) if line == SEC20]
    sec21 = [i for i, line in enumerate(lines) if line == SEC21]
    sec22 = [i for i, line in enumerate(lines) if line == SEC22]
    sec17_actual = [line for line in lines if re.match(r"^### 17\.[0-9]+ ", line)]
    sec17_expected_idx = []
    for heading in SEC17_SUBS:
        for idx, line in enumerate(lines):
            if line == heading:
                sec17_expected_idx.append(idx)
                break
    sec17_subsections_ok = (
        sec17_actual == SEC17_SUBS
        and len(sec17_expected_idx) == len(SEC17_SUBS)
        and sec17_expected_idx == sorted(sec17_expected_idx)
    )
    sec17_after_heading_ok = (
        len(sec17) >= 1
        and len(sec17_expected_idx) == len(SEC17_SUBS)
        and all(idx > sec17[0] for idx in sec17_expected_idx)
    )
    sec18_actual = [line for line in lines if re.match(r"^### 18\.[0-9]+ ", line)]
    sec18_expected_idx = []
    for heading in SEC18_SUBS:
        for idx, line in enumerate(lines):
            if line == heading:
                sec18_expected_idx.append(idx)
                break
    sec18_subsections_ok = (
        sec18_actual == SEC18_SUBS
        and len(sec18_expected_idx) == len(SEC18_SUBS)
        and sec18_expected_idx == sorted(sec18_expected_idx)
    )
    sec18_after_heading_ok = (
        len(sec18) == 1
        and len(sec18_expected_idx) == len(SEC18_SUBS)
        and all(idx > sec18[0] for idx in sec18_expected_idx)
    )
    sec19_actual = [line for line in lines if re.match(r"^### 19\.[0-9]+ ", line)]
    sec19_expected_idx = []
    for heading in SEC19_SUBS:
        for idx, line in enumerate(lines):
            if line == heading:
                sec19_expected_idx.append(idx)
                break
    sec19_subsections_ok = (
        sec19_actual == SEC19_SUBS
        and len(sec19_expected_idx) == len(SEC19_SUBS)
        and sec19_expected_idx == sorted(sec19_expected_idx)
    )
    sec19_after_heading_ok = (
        len(sec19) == 1
        and len(sec19_expected_idx) == len(SEC19_SUBS)
        and all(idx > sec19[0] for idx in sec19_expected_idx)
    )
    sec17_before_sec18_ok = (
        len(sec17) >= 1
        and len(sec18) == 1
        and len(sec17_expected_idx) == len(SEC17_SUBS)
        and all(idx < sec18[0] for idx in sec17_expected_idx)
    )
    sec18_before_sec19_ok = (
        len(sec18) == 1
        and len(sec19) == 1
        and len(sec18_expected_idx) == len(SEC18_SUBS)
        and all(idx < sec19[0] for idx in sec18_expected_idx)
    )
    section_order_ok = (
        len(sec15) >= 1
        and len(sec16) >= 1
        and len(sec17) >= 1
        and sec15[0] < sec16[0] < sec17[0]
    )
    section_order_18_ok = (
        section_order_ok and len(sec18) == 1 and sec17[0] < sec18[0]
    )
    section_order_19_ok = (
        section_order_18_ok and len(sec19) == 1 and sec18[0] < sec19[0]
    )
    section_order_20_ok = (
        section_order_19_ok and len(sec20) == 1 and sec19[0] < sec20[0]
    )
    section_order_21_ok = (
        section_order_20_ok and len(sec21) == 1 and sec20[0] < sec21[0]
    )
    section_order_22_ok = (
        section_order_21_ok and len(sec22) == 1 and sec21[0] < sec22[0]
    )
    numbered_order_ok = bool(numbered) and numbers == list(range(1, len(numbers) + 1))
    return {
        "numbered_count": len(numbered),
        "numbered_order_ok": numbered_order_ok,
        "numbered_positions": numbered,
        "sec15_idx": sec15[0] if sec15 else None,
        "sec16_idx": sec16[0] if sec16 else None,
        "sec17_idx": sec17[0] if sec17 else None,
        "sec18_idx": sec18[0] if sec18 else None,
        "sec19_idx": sec19[0] if sec19 else None,
        "sec20_idx": sec20[0] if sec20 else None,
        "sec21_idx": sec21[0] if sec21 else None,
        "sec22_idx": sec22[0] if sec22 else None,
        "sec15_present": bool(sec15),
        "sec16_present": bool(sec16),
        "sec17_present": bool(sec17),
        "sec18_present": bool(sec18),
        "sec18_count": len(sec18),
        "sec19_present": bool(sec19),
        "sec19_count": len(sec19),
        "sec20_present": bool(sec20),
        "sec20_count": len(sec20),
        "sec21_present": bool(sec21),
        "sec21_count": len(sec21),
        "sec22_present": bool(sec22),
        "sec22_count": len(sec22),
        "section_order_ok": section_order_ok,
        "section_order_18_ok": section_order_18_ok,
        "section_order_19_ok": section_order_19_ok,
        "section_order_20_ok": section_order_20_ok,
        "section_order_21_ok": section_order_21_ok,
        "section_order_22_ok": section_order_22_ok,
        "sec17_actual": sec17_actual,
        "sec17_expected_idx": sec17_expected_idx,
        "sec17_subsection_count": len(sec17_actual),
        "sec17_subsections_ok": sec17_subsections_ok,
        "sec17_after_heading_ok": sec17_after_heading_ok,
        "sec17_before_sec18_ok": sec17_before_sec18_ok,
        "sec18_before_sec19_ok": sec18_before_sec19_ok,
        "sec18_actual": sec18_actual,
        "sec18_expected_idx": sec18_expected_idx,
        "sec18_subsection_count": len(sec18_actual),
        "sec18_subsections_ok": sec18_subsections_ok,
        "sec18_after_heading_ok": sec18_after_heading_ok,
        "sec19_actual": sec19_actual,
        "sec19_expected_idx": sec19_expected_idx,
        "sec19_subsection_count": len(sec19_actual),
        "sec19_subsections_ok": sec19_subsections_ok,
        "sec19_after_heading_ok": sec19_after_heading_ok,
    }


def observe(lines, doc_path):
    report = structure_report(lines)
    a255_exact = sum(1 for line in lines if line.strip() == A255_HEADING)
    a255_subs = sum(1 for line in lines if line.startswith("### A255."))
    a255_tokens = sum(1 for line in lines if "a255" in line.lower())
    base_mentions = sum(
        1
        for line in lines
        if BASE_COMMIT in line or re.search(r"(?<![0-9a-f])c4373a6(?![0-9a-f])", line)
    )
    title_lines = sum(
        1
        for line in lines
        if "compiled async echo allocation, refcount and GC reductions" in line
    )
    contract_lines = sum(
        1 for line in lines if "echo-allocation-contract" in line.lower()
    )
    metadata_lines = sum(1 for line in lines if line.strip() == "Record metadata")
    marker_tokens = (
        "/tmp/a255-",
        "asyncsha256=",
        "baseshort=",
        "measuredhead=",
        "basecommit=",
    )
    marker_lines = sum(
        1
        for line in lines
        if any(token in line.lower() for token in marker_tokens)
        or "wi/a255" in line.lower()
    )
    sec17_idx = report["sec17_idx"]
    after17 = 0
    if sec17_idx is not None:
        after17 = sum(
            1 for idx, line in enumerate(lines) if idx > sec17_idx and line.startswith("## ")
        )
    equivalent = sum(
        1
        for line in lines
        if "a255" in line.lower()
        or BASE_COMMIT in line
        or re.search(r"(?<![0-9a-f])c4373a6(?![0-9a-f])", line)
        or "compiled async echo allocation, refcount and GC reductions" in line
        or "echo-allocation-contract" in line.lower()
        or line.strip() == "Record metadata"
        or any(token in line.lower() for token in marker_tokens)
        or "wi/a255" in line.lower()
    )
    validity_ok = (
        report["numbered_count"] == 17
        and report["numbered_order_ok"]
        and report["sec15_present"]
        and report["sec16_present"]
        and report["sec17_present"]
        and report["section_order_ok"]
        and report["sec17_subsections_ok"]
        and report["sec17_after_heading_ok"]
        and report["sec18_count"] == 0
        and report["sec19_count"] == 0
        and report["sec20_count"] == 0
        and report["sec21_count"] == 0
        and report["sec22_count"] == 0
    )
    print(f"ea1|observe|doc={doc_path}")
    print(
        f"ea1|observe|absence|a255ExactHeadingCount={a255_exact}"
        f"|a255SubsectionCount={a255_subs}"
        f"|a255TokenLineCount={a255_tokens}"
        f"|baseCommitMentionLineCount={base_mentions}"
        f"|a255TitleLineCount={title_lines}"
        f"|echoAllocationContractLineCount={contract_lines}"
        f"|recordMetadataLineCount={metadata_lines}"
        f"|a255MeasurementMarkerLineCount={marker_lines}"
        f"|topLevelHeadingsAfter17Count={after17}"
        f"|equivalentExposureLineCount={equivalent}"
    )
    print(
        f"ea1|observe|validityControl|numberedHeadingCount={report['numbered_count']}"
        f"|numberedOrderOk={int(report['numbered_order_ok'])}"
        f"|section15Present={int(report['sec15_present'])}"
        f"|section16Present={int(report['sec16_present'])}"
        f"|section17Present={int(report['sec17_present'])}"
        f"|sectionOrderOk={int(report['section_order_ok'])}"
        f"|section17SubsectionCount={report['sec17_subsection_count']}"
        f"|section17SubsectionsOk={int(report['sec17_subsections_ok'])}"
        f"|section18HeadingCount={report['sec18_count']}"
        f"|section18SubsectionCount={report['sec18_subsection_count']}"
        f"|section19HeadingCount={report['sec19_count']}"
        f"|section19SubsectionCount={report['sec19_subsection_count']}"
        f"|section20HeadingCount={report['sec20_count']}"
        f"|section21HeadingCount={report['sec21_count']}"
        f"|section22HeadingCount={report['sec22_count']}"
    )
    if not validity_ok:
        return setup_error(
            f"EA1 detector-validity control failed on {doc_path}: "
            f"numbered={report['numbered_count']}/order={report['numbered_order_ok']}/"
            f"sec15={report['sec15_present']}/sec16={report['sec16_present']}/"
            f"sec17={report['sec17_present']}/order={report['section_order_ok']}/"
            f"sec17Subs={report['sec17_subsection_count']}/{report['sec17_subsections_ok']}"
            f"/sec18H={report['sec18_count']}/sec19H={report['sec19_count']}"
            f"/sec20H={report['sec20_count']}/sec21H={report['sec21_count']}"
            f"/sec22H={report['sec22_count']}"
        )
    return 0


def read_source_hash(root, relative):
    path = Path(root) / relative
    if not path.is_file():
        return None
    return hashlib.sha256(path.read_bytes()).hexdigest()


def record_detector(doc_path, repo_root):
    path = Path(doc_path)
    if not path.is_file():
        return setup_error(f"EA1: {doc_path} is absent")
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        return setup_error(f"EA1: cannot read {doc_path}: {exc}")

    failures = []

    def fail(message, detail=None):
        failures.append((message, detail))

    report = structure_report(lines)
    if report["numbered_count"] != 22 or not report["numbered_order_ok"]:
        fail(
            "A255.0 top-level numbered headings must be exactly 22 in numeric order 1..22 on the merged tree (including D254 §18, L256 §19 and C275 §20 before A255, then A294 §21 and W291 §22 after A255)",
            f"count={report['numbered_count']} order_ok={report['numbered_order_ok']}",
        )
    if not (
        report["sec15_present"]
        and report["sec16_present"]
        and report["sec17_present"]
        and report["section_order_ok"]
    ):
        fail(
            "A255.0 exact §15/§16/§17 top-level headings are absent or out of order",
            f"line15={report['sec15_idx']} line16={report['sec16_idx']} line17={report['sec17_idx']}",
        )
    if not report["sec17_subsections_ok"]:
        fail(
            "A255.0 exact §17.1-§17.5 subsection headings are absent or out of order",
            f"actual={report['sec17_actual']}",
        )
    if not report["sec17_after_heading_ok"]:
        fail(
            "A255.0 exact §17.1-§17.5 subsections must appear after the exact §17 heading",
            f"sec17_line={report['sec17_idx'] + 1 if report['sec17_idx'] is not None else 'none'} subsection_lines={[i + 1 for i in report['sec17_expected_idx']]}",
        )
    if not report["sec17_before_sec18_ok"]:
        fail(
            "A255.0 exact §17.1-§17.5 subsections must appear before the exact §18 heading",
            f"subsection_lines={[i + 1 for i in report['sec17_expected_idx']]} sec18_line={report['sec18_idx'] + 1 if report['sec18_idx'] is not None else 'none'}",
        )
    if report["sec18_count"] != 1:
        fail(
            "A255.0 exact D254 §18 top-level heading must appear exactly once",
            f"count={report['sec18_count']} expected=[{SEC18}]",
        )
    if not report["section_order_19_ok"]:
        fail(
            "A255.0 exact §15/§16/§17/§18/§19 headings must be present in that order",
            f"line15={report['sec15_idx']} line16={report['sec16_idx']} line17={report['sec17_idx']} line18={report['sec18_idx']} line19={report['sec19_idx']} sec18_count={report['sec18_count']} sec19_count={report['sec19_count']}",
        )
    if not report["sec18_subsections_ok"]:
        fail(
            "A255.0 exact §18.1-§18.5 subsection headings are absent or out of order",
            f"actual={report['sec18_actual']}",
        )
    if not report["sec18_after_heading_ok"]:
        fail(
            "A255.0 exact §18.1-§18.5 subsections must appear after the exact §18 heading",
            f"sec18_line={report['sec18_idx'] + 1 if report['sec18_idx'] is not None else 'none'} subsection_lines={[i + 1 for i in report['sec18_expected_idx']]}",
        )
    if report["sec19_count"] != 1:
        fail(
            "A255.0 exact L256 §19 top-level heading must appear exactly once",
            f"count={report['sec19_count']} expected=[{SEC19}]",
        )
    if not report["sec18_before_sec19_ok"]:
        fail(
            "A255.0 exact §18.1-§18.5 subsections must appear before the exact §19 heading",
            f"subsection_lines={[i + 1 for i in report['sec18_expected_idx']]} sec19_line={report['sec19_idx'] + 1 if report['sec19_idx'] is not None else 'none'}",
        )
    if not report["sec19_subsections_ok"]:
        fail(
            "A255.0 exact §19.1-§19.7 subsection headings are absent or out of order",
            f"actual={report['sec19_actual']}",
        )
    if not report["sec19_after_heading_ok"]:
        fail(
            "A255.0 exact §19.1-§19.7 subsections must appear after the exact §19 heading",
            f"sec19_line={report['sec19_idx'] + 1 if report['sec19_idx'] is not None else 'none'} subsection_lines={[i + 1 for i in report['sec19_expected_idx']]}",
        )
    if report["sec20_count"] != 1:
        fail(
            "A255.0 exact C275 §20 top-level heading must appear exactly once",
            f"count={report['sec20_count']} expected=[{SEC20}]",
        )
    if report["sec21_count"] != 1:
        fail(
            "A255.0 exact A294 §21 top-level heading must appear exactly once",
            f"count={report['sec21_count']} expected=[{SEC21}]",
        )
    if not report["section_order_21_ok"]:
        fail(
            "A255.0 exact §15/§16/§17/§18/§19/§20/§21 headings must be present in that order",
            f"line15={report['sec15_idx']} line16={report['sec16_idx']} line17={report['sec17_idx']} line18={report['sec18_idx']} line19={report['sec19_idx']} line20={report['sec20_idx']} line21={report['sec21_idx']} sec21_count={report['sec21_count']}",
        )
    if report["sec22_count"] != 1:
        fail(
            "A255.0 exact W291 §22 top-level heading must appear exactly once",
            f"count={report['sec22_count']} expected=[{SEC22}]",
        )
    if not report["section_order_22_ok"]:
        fail(
            "A255.0 exact §15/§16/§17/§18/§19/§20/§21/§22 headings must be present in that order",
            f"line15={report['sec15_idx']} line16={report['sec16_idx']} line17={report['sec17_idx']} line18={report['sec18_idx']} line19={report['sec19_idx']} line20={report['sec20_idx']} line21={report['sec21_idx']} line22={report['sec22_idx']} sec21_count={report['sec21_count']} sec22_count={report['sec22_count']}",
        )
    for idx, num, line in report["numbered_positions"]:
        if report["sec22_idx"] is not None and idx > report["sec22_idx"]:
            fail(
                "A255.0 no numbered top-level heading may appear after §22",
                f"line={idx + 1} heading={line}",
            )
    if (
        not report["numbered_positions"]
        or report["numbered_positions"][-1][1] != 22
        or report["numbered_positions"][-1][2] != SEC22
    ):
        fail(
            "A255.0 §22 must be the last numbered top-level heading 22",
            f"last_numbered={report['numbered_positions'][-1] if report['numbered_positions'] else None}",
        )

    a255_indices = [i for i, line in enumerate(lines) if line == A255_HEADING]
    if len(a255_indices) != 1:
        fail(
            "A255.0 exactly one exact A255 top-level heading is required",
            f"exact_heading_count={len(a255_indices)} expected=[{A255_HEADING}]",
        )
    if not a255_indices:
        return report_failures(failures)
    a255_idx = a255_indices[0]
    top_headings = [(i, line) for i, line in enumerate(lines) if line.startswith("## ")]
    last_top = top_headings[-1] if top_headings else (None, None)
    sec21_idx = report["sec21_idx"]
    sec22_idx = report["sec22_idx"]
    if sec21_idx is None or sec21_idx <= a255_idx:
        fail(
            "A255.0 the exact A294 §21 heading must appear after the A255 heading",
            f"a255_line={a255_idx + 1} sec21_line={sec21_idx + 1 if sec21_idx is not None else 'none'}",
        )
    if sec22_idx is None or sec21_idx is None or sec22_idx <= sec21_idx:
        fail(
            "A255.0 the exact W291 §22 heading must appear after the exact A294 §21 heading",
            f"sec21_line={sec21_idx + 1 if sec21_idx is not None else 'none'} sec22_line={sec22_idx + 1 if sec22_idx is not None else 'none'}",
        )
    if last_top[0] != sec22_idx or last_top[1] != SEC22:
        fail(
            "A255.0 the exact W291 §22 heading must be the last top-level `## ` heading",
            f"a255_line={a255_idx + 1} sec21_line={sec21_idx + 1 if sec21_idx is not None else 'none'} sec22_line={sec22_idx + 1 if sec22_idx is not None else 'none'} last_top_line={last_top[0] + 1 if last_top[0] is not None else 'none'} last_top={last_top[1]}",
        )
    if (
        report["sec17_idx"] is None
        or report["sec18_idx"] is None
        or report["sec19_idx"] is None
        or report["sec20_idx"] is None
        or a255_idx <= report["sec17_idx"]
        or a255_idx <= report["sec18_idx"]
        or a255_idx <= report["sec19_idx"]
        or a255_idx <= report["sec20_idx"]
    ):
        fail(
            "A255.0 the A255 heading must appear after the complete §17, §18, §19 and §20 sections",
            f"a255_line={a255_idx + 1} sec17_line={report['sec17_idx'] + 1 if report['sec17_idx'] is not None else 'none'} sec18_line={report['sec18_idx'] + 1 if report['sec18_idx'] is not None else 'none'} sec19_line={report['sec19_idx'] + 1 if report['sec19_idx'] is not None else 'none'} sec20_line={report['sec20_idx'] + 1 if report['sec20_idx'] is not None else 'none'}",
        )
    if report["sec17_expected_idx"] and any(idx >= a255_idx for idx in report["sec17_expected_idx"]):
        fail(
            "A255.0 exact §17.1-§17.5 subsections must appear before the A255 heading",
            f"subsection_lines={[i + 1 for i in report['sec17_expected_idx']]} a255_line={a255_idx + 1}",
        )
    if report["sec18_expected_idx"] and any(idx >= a255_idx for idx in report["sec18_expected_idx"]):
        fail(
            "A255.0 exact §18.1-§18.5 subsections must appear before the A255 heading",
            f"subsection_lines={[i + 1 for i in report['sec18_expected_idx']]} a255_line={a255_idx + 1}",
        )
    if report["sec19_expected_idx"] and any(idx >= a255_idx for idx in report["sec19_expected_idx"]):
        fail(
            "A255.0 exact §19.1-§19.7 subsections must appear before the A255 heading",
            f"subsection_lines={[i + 1 for i in report['sec19_expected_idx']]} a255_line={a255_idx + 1}",
        )

    sub_indices = {}
    for heading in A255_SUBS:
        found = [i for i, line in enumerate(lines) if line == heading]
        if len(found) != 1:
            fail(
                f"A255.0 required subsection heading missing or duplicated: {heading}",
                f"count={len(found)}",
            )
        elif found[0] <= a255_idx:
            fail(
                f"A255.0 required subsection heading occurs before the A255 heading: {heading}",
                f"line={found[0] + 1}",
            )
        else:
            sub_indices[heading] = found[0]
    actual_subs = [line for line in lines if line.startswith("### A255.")]
    if actual_subs != A255_SUBS:
        fail(
            "A255.0 the six A255 subsection headings must appear exactly and in order",
            f"actual={actual_subs}",
        )

    ordered_sub_idxs = [sub_indices[h] for h in A255_SUBS if h in sub_indices]
    if ordered_sub_idxs != sorted(ordered_sub_idxs):
        fail(
            "A255.0 the six A255 subsection headings are not in the required order",
            f"lines={[i + 1 for i in ordered_sub_idxs]}",
        )

    def section_lines(index):
        heading = A255_SUBS[index]
        if heading not in sub_indices:
            return None
        start = sub_indices[heading] + 1
        later = [sub_indices[h] for h in A255_SUBS if h in sub_indices and sub_indices[h] > start]
        end = min(later) if later else len(lines)
        return lines[start:end]

    body_lines = lines[a255_idx + 1 :]
    body_flat = flatten(body_lines)
    allow_load_na = "loadavg" in body_flat.lower() and "unavailable" in body_flat.lower()
    s1 = section_lines(0)
    if s1 is not None:
        plain1 = flatten(s1).replace("`", "")
        for shape_token in (
            "1,000",
            "1,024",
            "--workers 2",
            "--workers 1",
            "8 connections",
            "5,000",
            "N=1000",
        ):
            if shape_token not in plain1:
                fail(
                    "A255.1 provenance/method prose lacks a recorded measurement level or load shape",
                    f"token={shape_token!r}",
                )
        lower1 = plain1.lower()
        for phrase in (
            "clean",
            "clean-built",
            "warm",
            "not warmed",
            "warm scratch",
            "no .lake",
            "149 jobs",
            "70 jobs",
        ):
            if phrase not in lower1:
                fail(
                    "A255.1 provenance/method prose lacks a clean-versus-warmed build provenance term",
                    f"phrase={phrase!r}",
                )

    # Metadata block under the A255 heading.
    labels = [i for i, line in enumerate(body_lines) if line.strip() == "Record metadata"]
    metadata = {}
    if len(labels) != 1:
        fail(
            "A255.1 a fenced text block headed 'Record metadata' is required under the A255 heading",
            f"record_metadata_label_count={len(labels)}",
        )
    else:
        next_nonblank = labels[0] + 1
        while next_nonblank < len(body_lines) and body_lines[next_nonblank].strip() == "":
            next_nonblank += 1
        if (
            next_nonblank >= len(body_lines)
            or body_lines[next_nonblank].strip() != "```text"
        ):
            fail(
                "A255.1 the 'Record metadata' label must head a fenced `text` block",
                f"line={next_nonblank + 1} found={body_lines[next_nonblank] if next_nonblank < len(body_lines) else 'EOF'}",
            )
        else:
            block_lines = []
            j = next_nonblank + 1
            closed = False
            while j < len(body_lines):
                if body_lines[j].strip().startswith("```"):
                    closed = True
                    break
                block_lines.append(body_lines[j].rstrip())
                j += 1
            if not closed:
                fail("A255.1 the Record metadata fenced text block is not closed")
            key_counts = {}
            for raw in block_lines:
                if raw.strip() == "":
                    continue
                m = re.match(r"^([A-Za-z0-9]+)=(.*)$", raw)
                if not m:
                    fail(
                        "A255.1 Record metadata line is not exact key=value syntax",
                        f"line={raw!r}",
                    )
                    continue
                key, value = m.group(1), m.group(2).strip()
                key_counts[key] = key_counts.get(key, 0) + 1
                metadata[key] = value
            required_keys = [
                "baseCommit",
                "baseShort",
                "measuredHead",
                "measuredDate",
                "host",
                "kernel",
                "cpu",
                "cpus",
                "asyncSha256",
                "machineSha256",
                "taskBasicSha256",
                "defuncEchoSha256",
            ]
            for key in required_keys:
                count = key_counts.get(key, 0)
                if count != 1:
                    fail(
                        "A255.1 Record metadata key must appear exactly once",
                        f"key={key} count={count}",
                    )
            for key, count in key_counts.items():
                if count > 1:
                    fail(
                        "A255.1 Record metadata key appears more than once",
                        f"key={key} count={count}",
                    )

    if metadata:
        base_commit = metadata.get("baseCommit", "")
        base_short = metadata.get("baseShort", "")
        if not re.fullmatch(r"[0-9a-f]{40}", base_commit) or base_commit != BASE_COMMIT:
            fail(
                "A255.1 baseCommit must be the exact 40-hex base commit",
                f"got={base_commit!r} expected={BASE_COMMIT}",
            )
        if base_short != base_commit[:7] or base_short != "c4373a6":
            fail(
                "A255.1 baseShort must equal the first 7 characters of baseCommit",
                f"baseShort={base_short!r} baseCommit[:7]={base_commit[:7]!r}",
            )
        measured_head = metadata.get("measuredHead", "")
        if measured_head == "wi/a255 worktree":
            lower_body = body_flat.lower()
            if (
                "wi/a255" not in lower_body
                or "c4373a6" not in lower_body
                or ("uncommitted" not in lower_body and "dirty" not in lower_body)
            ):
                fail(
                    "A255.1 measuredHead=wi/a255 worktree requires prose naming branch wi/a255, base c4373a6 and the uncommitted/dirty worktree"
                )
        elif re.fullmatch(r"[0-9a-f]{40}", measured_head) and (
            "dirty=1" in body_flat or "dirty worktree" in body_flat.lower()
        ):
            pass
        else:
            fail(
                "A255.1 measuredHead must be `wi/a255 worktree` or a 40-hex head with dirty=1",
                f"got={measured_head!r}",
            )
        measured_date = metadata.get("measuredDate", "")
        if not parse_date(measured_date):
            fail(
                "A255.1 measuredDate must be UTC YYYY-MM-DDTHH:MM:SSZ",
                f"got={measured_date!r}",
            )
        for key in ("host", "kernel", "cpu"):
            if not metadata.get(key, "").strip():
                fail(f"A255.1 Record metadata {key} must be non-empty")
        if not re.fullmatch(r"[0-9]+", metadata.get("cpus", "")) or int(
            metadata.get("cpus", "0")
        ) < 1:
            fail(
                "A255.1 Record metadata cpus must be a positive integer",
                f"got={metadata.get('cpus', '')!r}",
            )
        expected_hashes = {
            "machineSha256": "LeanIn/Async/Machine.lean",
            "taskBasicSha256": "LeanIn/Task/Basic.lean",
            "defuncEchoSha256": "LeanIn/Exe/DefuncEcho.lean",
        }
        for key, relative in expected_hashes.items():
            value = metadata.get(key, "")
            computed = read_source_hash(repo_root, relative)
            if computed is None:
                return setup_error(f"EA1: owned source file is absent: {relative}")
            if not HEX64_RE.match(value):
                fail(f"A255.1 {key} must be a 64-hex SHA-256", f"got={value!r}")
            elif value != computed:
                fail(
                    f"A255.1 {key} does not match the current {relative} content hash",
                    f"recorded={value} computed={computed}",
                )
        async_value = metadata.get("asyncSha256", "")
        if not HEX64_RE.match(async_value):
            fail("A255.1 asyncSha256 must be a 64-hex SHA-256", f"got={async_value!r}")
        elif async_value != A255_ASYNC_SHA256:
            fail(
                "A255.1 asyncSha256 does not match the recorded A255 historical LeanIn/Async.lean hash",
                f"recorded={async_value} expected={A255_ASYNC_SHA256}",
            )
        if metadata.get("host") and metadata.get("host") not in body_flat:
            fail("A255.1 provenance prose/tables must name the recorded host")
        if metadata.get("kernel") and metadata.get("kernel") not in body_flat:
            fail("A255.1 provenance prose/tables must name the recorded kernel")
        if metadata.get("cpu") and metadata.get("cpu") not in body_flat:
            fail("A255.1 provenance prose/tables must name the recorded CPU")
        if measured_date and measured_date[:10] not in body_flat:
            fail("A255.1 provenance prose/tables must carry the measured date")

    # A255.2 async record.
    s2 = section_lines(1)
    if s2 is not None:
        plain2 = flatten(s2).replace("`", "")
        tables2 = parse_tables(s2)
        async_tables = find_table(tables2, ASYNC_COLUMNS)
        if not async_tables:
            fail(
                "A255.2 async row table with side/commit/total Ir columns is absent",
                f"required_headers={ASYNC_COLUMNS}",
            )
        else:
            table = async_tables[0]
            missing_headers = [h for h in ASYNC_COLUMNS if h not in table["header"]]
            if missing_headers:
                fail(
                    "A255.2 async row table lacks required columns",
                    f"missing={missing_headers} header={table['header']}",
                )
            rows_by_key = {}
            for row in table["rows"]:
                key = (
                    clean(row.get("run", "")),
                    clean(row.get("shape", "")),
                    clean(row.get("workers", "")),
                    clean(row.get("side", "")),
                )
                rows_by_key.setdefault(key, []).append(row)
                if clean(row.get("side", "")) not in ("base", "head"):
                    fail(
                        "A255.2 async row has an invalid side",
                        f"row={row}",
                    )
                commit = clean(row.get("commit", ""))
                side = clean(row.get("side", ""))
                if side == "base" and "c4373a6" not in commit:
                    fail(
                        "A255.2 base async row commit label must name c4373a6",
                        f"row_key={key} commit={commit!r}",
                    )
                if side == "head" and not (
                    "wi/a255" in commit and "c4373a6" in commit and "dirty" in commit
                ):
                    fail(
                        "A255.2 head async row commit label must name wi/a255, c4373a6 and dirty",
                        f"row_key={key} commit={commit!r}",
                    )
                for col in (
                    "total Ir",
                    "memory/refcount/GC self Ir",
                    "memory/refcount/GC inclusive Ir",
                    "alloc_small total",
                    "alloc_small selected",
                    "alloc_object total",
                    "alloc_object selected",
                ):
                    if parse_int_cell(row.get(col, "")) is None:
                        fail(
                            "A255.2 async row numeric column must be an integer",
                            f"row_key={key} column={col} value={row.get(col, '')!r}",
                        )
                if not parse_date(row.get("date (UTC)", "")):
                    fail(
                        "A255.2 async row date must be UTC YYYY-MM-DDTHH:MM:SSZ",
                        f"row_key={key} date={row.get('date (UTC)', '')!r}",
                    )
                for col in ("load before (1/5/15)", "load after (1/5/15)"):
                    if not valid_load(row.get(col, ""), allow_load_na):
                        fail(
                            "A255.2 async row load snapshot must be three positive comma-separated decimals",
                            f"row_key={key} column={col} value={row.get(col, '')!r}",
                        )
            if len(table["rows"]) != len(EXPECTED_ASYNC_ROWS):
                fail(
                    "A255.2 async row table must contain all 12 recorded rows",
                    f"rows={len(table['rows'])} expected={len(EXPECTED_ASYNC_ROWS)}",
                )
            extra_rows = sorted(set(rows_by_key) - set(EXPECTED_ASYNC_ROWS))
            if extra_rows:
                fail(
                    "A255.2 async row table has unrecorded rows",
                    f"extra_rows={extra_rows}",
                )
            column_map = {
                "date": "date (UTC)",
                "loadBefore": "load before (1/5/15)",
                "loadAfter": "load after (1/5/15)",
            }
            for key, expected in EXPECTED_ASYNC_ROWS.items():
                found = rows_by_key.get(key, [])
                if len(found) != 1:
                    fail(
                        "A255.2 async row missing or duplicated for recorded shape",
                        f"row_key={key} count={len(found)}",
                    )
                    continue
                row = found[0]
                for expected_key, expected_value in expected.items():
                    col = column_map.get(expected_key, expected_key)
                    if expected_key in ("date", "loadBefore", "loadAfter"):
                        actual = clean(row.get(col, ""))
                        if actual != expected_value:
                            fail(
                                "A255.2 async row value does not match the recorded MEASURE value",
                                f"row_key={key} column={col} recorded={actual!r} expected={expected_value!r}",
                            )
                    else:
                        actual = parse_int_cell(row.get(col, ""))
                        if actual != expected_value:
                            fail(
                                "A255.2 async row value does not match the recorded MEASURE value",
                                f"row_key={key} column={col} recorded={actual} expected={expected_value}",
                            )

        primary_sym_headers = {
            "symbol",
            "base calls",
            "base self Ir",
            "base incl Ir",
            "head calls",
            "head self Ir",
            "head incl Ir",
        }
        primary_symbol_tables = find_table(tables2, primary_sym_headers)
        parsed_primary_tables = []
        for table in primary_symbol_tables:
            values = {}
            for row in table["rows"]:
                symbol = clean(row.get("symbol", ""))
                if symbol not in SYMBOLS8:
                    continue
                nums = tuple(
                    parse_int_cell(row.get(col, ""))
                    for col in (
                        "base calls",
                        "base self Ir",
                        "base incl Ir",
                        "head calls",
                        "head self Ir",
                        "head incl Ir",
                    )
                )
                if any(v is None for v in nums):
                    fail(
                        "A255.2 async per-symbol table has a non-integer cell",
                        f"symbol={symbol} row={row}",
                    )
                    continue
                values[symbol] = nums
            parsed_primary_tables.append(values)
        for label, expected in (
            ("primary shape", EXPECTED_SYMBOLS_MAIN),
            ("repeat primary shape", EXPECTED_SYMBOLS_REPEAT),
        ):
            if not any(values == expected for values in parsed_primary_tables):
                fail(
                    f"A255.2 per-symbol call/instruction table for the {label} does not cover all eight symbols with the recorded values",
                    f"expected_symbols={SYMBOLS8}",
                )
        other_headers = {"symbol", *OTHER_CALL_COLUMNS}
        other_tables = find_table(tables2, other_headers)
        if not other_tables:
            fail("A255.2 other-shapes per-symbol call-count table is absent")
        else:
            values = {}
            for row in other_tables[0]["rows"]:
                symbol = clean(row.get("symbol", ""))
                if symbol not in SYMBOLS8:
                    continue
                nums = tuple(
                    parse_int_cell(row.get(col, "")) for col in OTHER_CALL_COLUMNS
                )
                if any(v is None for v in nums):
                    fail(
                        "A255.2 other-shapes per-symbol table has a non-integer cell",
                        f"symbol={symbol} row={row}",
                    )
                    continue
                values[symbol] = nums
            for symbol, expected in EXPECTED_OTHER_CALLS.items():
                if values.get(symbol) != expected:
                    fail(
                        "A255.2 other-shapes per-symbol call counts do not match recorded MEASURE values",
                        f"symbol={symbol} recorded={values.get(symbol)} expected={expected}",
                    )

        residual_tables = [
            table
            for table in tables2
            if {"workload", "side"} <= set(table["header"])
            and any("lean_st_ref_swap" in h for h in table["header"])
        ]
        if len(residual_tables) != 1:
            fail(
                "A255.2 residual unowned refcount/marking table is absent or ambiguous",
                f"candidates={len(residual_tables)}",
            )
        else:
            table = residual_tables[0]
            header = table["header"]
            residual_cols = {}
            for key, token in (
                ("swap", "lean_st_ref_swap"),
                ("get", "lean_st_ref_get"),
                ("mark", "lean_mark_mt"),
            ):
                matches = [h for h in header if token in h]
                if len(matches) != 1:
                    fail(
                        "A255.2 residual table lacks a unique metric column",
                        f"token={token} matches={matches}",
                    )
                else:
                    residual_cols[key] = matches[0]
            if len(residual_cols) == 3:
                residual_rows = {}
                for row in table["rows"]:
                    key = (clean(row.get("workload", "")), clean(row.get("side", "")))
                    if key in residual_rows:
                        fail(
                            "A255.2 residual table has a duplicate workload/side row",
                            f"row={key}",
                        )
                    residual_rows[key] = (
                        clean(row.get(residual_cols["swap"], "")),
                        clean(row.get(residual_cols["get"], "")),
                        clean(row.get(residual_cols["mark"], "")),
                    )
                if len(table["rows"]) != len(EXPECTED_RESIDUAL):
                    fail(
                        "A255.2 residual table must contain all 12 recorded rows",
                        f"rows={len(table['rows'])} expected={len(EXPECTED_RESIDUAL)}",
                    )
                for key, expected in EXPECTED_RESIDUAL.items():
                    if residual_rows.get(key) != expected:
                        fail(
                            "A255.2 residual table values do not match recorded MEASURE values",
                            f"row={key} recorded={residual_rows.get(key)} expected={expected}",
                        )
                extra = sorted(set(residual_rows) - set(EXPECTED_RESIDUAL))
                if extra:
                    fail(
                        "A255.2 residual table has unrecorded rows",
                        f"extra={extra}",
                    )

        lower2 = plain2.lower()
        for token in ("amEcho_step", "__stateStep_s", "stateStep", "lean_alloc_small_object_core", "lean_alloc_object"):
            if token not in plain2:
                fail(
                    "A255.2 inclusive callgraph/allocation-site evidence lacks required caller/block name",
                    f"token={token}",
                )
        if not ("2000 to 0" in plain2 or "2000 → 0" in plain2):
            fail(
                "A255.2 must record the state-constructor selected-arc reduction 2000 to 0 for the 1000-round primary shape"
            )
        if "remain nonzero" not in lower2:
            fail("A255.2 must record that continuation/request-object arcs remain nonzero")
        if "3001" not in plain2 or "3008" not in plain2:
            fail("A255.2 must record the remaining selected lean_alloc_object arcs 3001 and 3008")
        for phrase in (
            "object-count reduction",
            "allocator effects",
            "no allocator tuning",
            "fewer objects",
        ):
            if phrase not in lower2:
                fail(
                    "A255.2 must explicitly separate object-count reduction from allocator effects",
                    f"missing_phrase={phrase!r}",
                )
        for token in ("mi_malloc", "mi_free", "lean_mark_mt", "lean_st_ref_swap", "lean_st_ref_get"):
            if token not in plain2:
                fail(
                    "A255.2 lacks required allocator/residual symbol",
                    f"token={token}",
                )

    # A255.3 awaitOp record.
    s3 = section_lines(2)
    if s3 is not None:
        plain3 = flatten(s3).replace("`", "")
        s3_lines = {line.strip() for line in s3}
        for token in (
            "waitLoop",
            "awaitOp",
            "Task.Async.ofIO (pure 1)",
            "1000",
            "awaitop|ready",
            "awaitop|value=1000",
            "stdin",
        ):
            if token not in plain3:
                fail(
                    "A255.3 driver description lacks required token",
                    f"token={token}",
                )
        for command in (EXPECTED_COMMANDS[6], EXPECTED_COMMANDS[7]):
            if command not in s3_lines:
                fail(
                    "A255.3 must carry the exact awaitOp MEASURE command line",
                    f"missing={command}",
                )
        tables3 = parse_tables(s3)
        metrics_tables = find_table(tables3, {"metric", "base", "head"})
        if not metrics_tables:
            fail("A255.3 awaitOp metric table with metric/base/head columns is absent")
        else:
            metric_rows = {}
            for row in metrics_tables[0]["rows"]:
                key = row.get("metric", "").replace("`", "").strip()
                metric_rows[key] = (
                    parse_int_cell(row.get("base", "")),
                    parse_int_cell(row.get("head", "")),
                )
            for key, expected in AWAIT_METRICS.items():
                if metric_rows.get(key) != expected:
                    fail(
                        "A255.3 awaitOp metric row does not match recorded MEASURE values",
                        f"metric={key} recorded={metric_rows.get(key)} expected={expected}",
                    )
        await_symbol_headers = {
            "symbol",
            "base calls",
            "head calls",
            "base self Ir",
            "head self Ir",
            "base incl Ir",
            "head incl Ir",
        }
        await_symbol_tables = find_table(tables3, await_symbol_headers)
        if not await_symbol_tables:
            fail("A255.3 awaitOp per-symbol table is absent")
        else:
            values = {}
            for row in await_symbol_tables[0]["rows"]:
                symbol = clean(row.get("symbol", ""))
                nums = tuple(
                    parse_int_cell(row.get(col, ""))
                    for col in (
                        "base calls",
                        "head calls",
                        "base self Ir",
                        "head self Ir",
                        "base incl Ir",
                        "head incl Ir",
                    )
                )
                if any(v is None for v in nums):
                    fail(
                        "A255.3 awaitOp per-symbol table has a non-integer cell",
                        f"symbol={symbol} row={row}",
                    )
                    continue
                values[symbol] = nums
            for symbol, expected in EXPECTED_AWAIT_SYMBOLS.items():
                if values.get(symbol) != expected:
                    fail(
                        "A255.3 awaitOp per-symbol values do not match recorded MEASURE values",
                        f"symbol={symbol} recorded={values.get(symbol)} expected={expected}",
                    )
        per_await_tables = find_table(tables3, {"per-await field", "base", "head"})
        if not per_await_tables:
            fail("A255.3 per-await field table is absent")
        else:
            per_rows = {}
            for row in per_await_tables[0]["rows"]:
                key = clean(row.get("per-await field", ""))
                per_rows[key] = (clean(row.get("base", "")), clean(row.get("head", "")))
            for key, expected in EXPECTED_PER_AWAIT.items():
                if per_rows.get(key) != expected:
                    fail(
                        "A255.3 per-await field value does not match recorded MEASURE values",
                        f"field={key} recorded={per_rows.get(key)} expected={expected}",
                    )
            if "perAwait" not in plain3:
                fail("A255.3 must record the raw perAwait summary field")
        flat_arrows = plain3.replace("→", "->")
        m_mutex = re.search(
            r"Std_Mutex_atomically selected calls base ([0-9]+).*?head ([0-9]+)",
            flat_arrows,
        )
        if not m_mutex or (int(m_mutex.group(1)), int(m_mutex.group(2))) != (1000, 0):
            fail(
                "A255.3 must record Std_Mutex_atomically selected calls base 1000 and head 0",
                f"match={m_mutex.group(0) if m_mutex else None}",
            )
        m_closure = re.search(
            r"lean_alloc_closure selected calls base ([0-9]+).*?head ([0-9]+)",
            flat_arrows,
        )
        if not m_closure or (int(m_closure.group(1)), int(m_closure.group(2))) != (6000, 4000):
            fail(
                "A255.3 must record lean_alloc_closure selected calls base 6000 and head 4000",
                f"match={m_closure.group(0) if m_closure else None}",
            )
        for target in ("lean_alloc_object", "lean_alloc_small_object_core"):
            m_target = re.search(
                rf"{target} selected ([0-9]+) (?:->|to) ([0-9]+)",
                flat_arrows,
            )
            if not m_target or (int(m_target.group(1)), int(m_target.group(2))) != (0, 0):
                fail(
                    f"A255.3 must record {target} selected 0 to 0",
                    f"match={m_target.group(0) if m_target else None}",
                )
        if "4995" not in plain3 or "3996" not in plain3:
            fail("A255.3 must record selected closure caller breakdown 4995 base and 3996 head")
        if not re.search(
            r"repeat run produced the same call counts, per-await fields and head values.*?base total Ir 20413583\s*\(vs 20415528 main\).*?base lean_alloc_small_object_core inclusive Ir 529664\s*\(vs 531609 main\)",
            plain3,
        ):
            fail(
                "A255.3 must record the repeat awaitOp base total Ir 20413583 and lean_alloc_small_object_core inclusive Ir 529664 (main 20415528/531609)"
            )
        load3_tables = find_table(
            tables3,
            {
                "run",
                "side",
                "date (UTC)",
                "load before (1/5/15)",
                "load after (1/5/15)",
            },
        )
        if not load3_tables:
            fail("A255.3 awaitOp provenance/load table is absent")
        else:
            seen = set()
            for row in load3_tables[0]["rows"]:
                key = (clean(row.get("run", "")), clean(row.get("side", "")))
                seen.add(key)
                if not parse_date(row.get("date (UTC)", "")):
                    fail(
                        "A255.3 awaitOp provenance date must be UTC YYYY-MM-DDTHH:MM:SSZ",
                        f"row={key} date={row.get('date (UTC)', '')!r}",
                    )
                for col in ("load before (1/5/15)", "load after (1/5/15)"):
                    if not valid_load(row.get(col, ""), allow_load_na):
                        fail(
                            "A255.3 awaitOp load snapshot must be three positive comma-separated decimals",
                            f"row={key} column={col} value={row.get(col, '')!r}",
                        )
                expected_load = EXPECTED_AWAIT_LOADS.get(key)
                if expected_load is not None:
                    actual_load = (
                        clean(row.get("date (UTC)", "")),
                        clean(row.get("load before (1/5/15)", "")),
                        clean(row.get("load after (1/5/15)", "")),
                    )
                    if actual_load != expected_load:
                        fail(
                            "A255.3 awaitOp load/date row does not match recorded MEASURE values",
                            f"row={key} recorded={actual_load} expected={expected_load}",
                        )
            for key in (
                ("main", "base"),
                ("main", "head"),
                ("repeat", "base"),
                ("repeat", "head"),
            ):
                if key not in seen:
                    fail(
                        "A255.3 awaitOp provenance/load table misses a recorded row",
                        f"row={key}",
                    )
            if len(load3_tables[0]["rows"]) != len(EXPECTED_AWAIT_LOADS):
                fail(
                    "A255.3 awaitOp provenance/load table must contain all 4 recorded rows",
                    f"rows={len(load3_tables[0]['rows'])} expected={len(EXPECTED_AWAIT_LOADS)}",
                )
            extra_load_rows = seen - set(EXPECTED_AWAIT_LOADS)
            if extra_load_rows:
                fail(
                    "A255.3 awaitOp provenance/load table has unrecorded rows",
                    f"extra={sorted(extra_load_rows)}",
                )

    # A255.4 paired record.
    s4 = section_lines(3)
    if s4 is not None:
        plain4 = flatten(s4).replace("`", "")
        tables4 = parse_tables(s4)
        paired_header = EXPECTED_PAIRED_HEADER
        paired_tables = [
            table
            for table in tables4
            if table["header"][: len(paired_header)] == paired_header
        ]
        if not paired_tables:
            fail(
                "A255.4 paired table with header cycle|order|base rps|head rps|head/base ratio (head rps / base rps, dimensionless) is absent"
            )
        else:
            table = paired_tables[0]
            rows = table["rows"]
            if len(rows) < 6:
                fail(
                    "A255.4 paired table must contain at least 6 cycles",
                    f"rows={len(rows)}",
                )
            cycles = []
            computed_base = []
            computed_head = []
            computed_ratios = []
            ratio_key = table["header"][4]
            for idx, row in enumerate(rows, start=1):
                cycle = parse_int_cell(row.get("cycle", ""))
                order = clean(row.get("order", ""))
                base_rps_raw = clean(row.get("base rps", ""))
                head_rps_raw = clean(row.get("head rps", ""))
                ratio_raw = clean(row.get(ratio_key, ""))
                if cycle is None:
                    fail("A255.4 paired row has a non-integer cycle", f"row={row}")
                    continue
                cycles.append(cycle)
                if cycles[-1] != idx:
                    fail(
                        "A255.4 paired cycle numbers must be contiguous starting at 1",
                        f"index={idx} cycle={cycle}",
                    )
                expected_order = "base head" if cycle % 2 == 1 else "head base"
                if order != expected_order:
                    fail(
                        "A255.4 paired orders must alternate base head/head base starting with base head",
                        f"cycle={cycle} order={order!r} expected={expected_order!r}",
                    )
                if order not in ("base head", "head base"):
                    fail("A255.4 paired order must be 'base head' or 'head base'", f"cycle={cycle} order={order!r}")
                if not DECIMAL_RE.match(base_rps_raw) or float(base_rps_raw) <= 0:
                    fail("A255.4 base rps must be a positive decimal", f"cycle={cycle} got={base_rps_raw!r}")
                    continue
                if not DECIMAL_RE.match(head_rps_raw) or float(head_rps_raw) <= 0:
                    fail("A255.4 head rps must be a positive decimal", f"cycle={cycle} got={head_rps_raw!r}")
                    continue
                if not RATIO_RE.match(ratio_raw):
                    fail("A255.4 head/base must be a 4-decimal number", f"cycle={cycle} got={ratio_raw!r}")
                    continue
                b = float(base_rps_raw)
                h = float(head_rps_raw)
                recorded_ratio = float(ratio_raw)
                recomputed = h / b
                if abs(recorded_ratio - recomputed) > 0.0001 or abs(recorded_ratio - round(recomputed, 4)) > 0.0001:
                    fail(
                        "A255.4 recorded head/base does not equal this cycle's head rps/base rps",
                        f"cycle={cycle} recorded={ratio_raw} base={base_rps_raw} head={head_rps_raw} recomputed={recomputed:.6f}",
                    )
                computed_base.append(b)
                computed_head.append(h)
                computed_ratios.append(recorded_ratio)
                if cycle in EXPECTED_PAIRED_ROWS:
                    exp_order, exp_base, exp_head, exp_ratio = EXPECTED_PAIRED_ROWS[cycle]
                    if (order, base_rps_raw, head_rps_raw, ratio_raw) != (
                        exp_order,
                        exp_base,
                        exp_head,
                        exp_ratio,
                    ):
                        fail(
                            "A255.4 paired row does not match the recorded MEASURE values",
                            f"cycle={cycle} recorded={(order, base_rps_raw, head_rps_raw, ratio_raw)} expected={(exp_order, exp_base, exp_head, exp_ratio)}",
                        )
            if len(set(cycles)) != len(cycles):
                fail("A255.4 paired cycle numbers must be unique", f"cycles={cycles}")
            if "base head" not in [clean(r.get("order", "")) for r in rows] or "head base" not in [
                clean(r.get("order", "")) for r in rows
            ]:
                fail("A255.4 paired table must contain both base head and head base orders")

            load_cols = [
                "base load before",
                "base load after",
                "head load before",
                "head load after",
            ]
            load_table = None
            load_tables = find_table(tables4, {"cycle", *load_cols})
            if load_tables:
                load_table = load_tables[0]
                load_rows = {parse_int_cell(r.get("cycle", "")): r for r in load_table["rows"]}
            elif all(col in table["header"] for col in load_cols):
                load_rows = {parse_int_cell(r.get("cycle", "")): r for r in rows}
            else:
                load_rows = {}
            if not load_rows:
                fail(
                    "A255.4 per-cycle load snapshots table for base/head before/after is absent"
                )
            else:
                for cycle in cycles:
                    row = load_rows.get(cycle)
                    if row is None:
                        fail(
                            "A255.4 per-cycle load snapshot missing for paired cycle",
                            f"cycle={cycle}",
                        )
                        continue
                    for col in load_cols:
                        if not valid_load(row.get(col, ""), allow_load_na):
                            fail(
                                "A255.4 per-cycle load snapshot must be three positive comma-separated decimals",
                                f"cycle={cycle} column={col} value={row.get(col, '')!r}",
                            )
                    expected_load = EXPECTED_PAIRED_LOADS.get(cycle)
                    if expected_load is not None:
                        actual_load = tuple(clean(row.get(col, "")) for col in load_cols)
                        if actual_load != expected_load:
                            fail(
                                "A255.4 paired load snapshots do not match recorded MEASURE values",
                                f"cycle={cycle} recorded={actual_load} expected={expected_load}",
                            )

            if computed_base:
                def median(values):
                    ordered = sorted(values)
                    m = len(ordered)
                    if m % 2:
                        return ordered[m // 2]
                    return (ordered[m // 2 - 1] + ordered[m // 2]) / 2.0

                label_patterns = {
                    "base rps": (computed_base, 0.01),
                    "head rps": (computed_head, 0.01),
                    "head/base ratio": (computed_ratios, 0.0001),
                }
                for label, (values, tolerance) in label_patterns.items():
                    m = re.search(
                        re.escape(label)
                        + r"\s+median\s+([0-9.]+)\s*\(range\s+([0-9.]+)\s*[–-]\s*([0-9.]+)\)",
                        plain4,
                        re.IGNORECASE,
                    )
                    if not m:
                        fail(
                            "A255.4 prose must record median and range for each paired metric",
                            f"label={label}",
                        )
                        continue
                    recorded = [float(m.group(1)), float(m.group(2)), float(m.group(3))]
                    expected = [median(values), min(values), max(values)]
                    if any(abs(a - b) > tolerance for a, b in zip(recorded, expected)):
                        fail(
                            "A255.4 recorded median/range does not match the paired table",
                            f"label={label} recorded={recorded} expected={expected}",
                        )
            if "inconclusive; no throughput claim" not in plain4:
                fail(
                    "A255.4 must record the explicit decision 'inconclusive; no throughput claim'"
                )
            lower4 = plain4.lower()
            if (
                "dimensionless multiplier" not in lower4
                or "head rps / base rps" not in plain4
                or "same cycle's two recorded rps rows" not in plain4
            ):
                fail(
                    "A255.4 must state head/base is a dimensionless multiplier from the same cycle's head rps / base rps"
                )
            if "noisy" not in lower4 or "load" not in lower4:
                fail("A255.4 must record the load/noise context for the paired decision")
            if "no timing threshold" not in lower4:
                fail("A255.4 must state that no timing threshold is asserted")

    # A255.5 decision, residual, limits, no-threshold.
    s5 = section_lines(4)
    if s5 is not None:
        plain5 = flatten(s5)
        stripped5 = plain5.replace("`", "")
        lower5 = stripped5.lower()
        decision = re.search(
            r"\*\*Decision:\*\*\s+(keep|reject|inconclusive)\b", plain5, re.IGNORECASE
        )
        if not decision:
            fail("A255.5 must contain an explicit **Decision:** paragraph (keep/reject/inconclusive)")
        elif decision.group(1).lower() != "keep":
            fail(
                "A255.5 Decision paragraph must record keep for this A255 record",
                f"got={decision.group(1)}",
            )
        if "state-specialized" not in lower5 or "lock-free" not in lower5:
            fail("A255.5 Decision paragraph lacks the recorded keep rationale")
        for token in (
            "lean_mark_mt",
            "lean_st_ref_swap",
            "lean_st_ref_get",
            "Item.ofAction",
            "Conn.deliverOn",
        ):
            if token not in stripped5:
                fail("A255.5 residual passage lacks required unowned token", f"token={token}")
        if not re.search(r"\bItem\b", stripped5):
            fail("A255.5 residual passage must name the Item record")
        for phrase in (
            "shared host",
            "loopback",
            "client-phase",
            "whole-process",
            "clean",
            "clean-built",
            "warm",
            "not warmed",
            "external scratch",
            "not committed",
            "bench/results",
            "no throughput claim",
            "noisy",
            "no timing threshold",
            "guaranteed speedup",
        ):
            if phrase not in lower5:
                fail("A255.5 limits/no-threshold passage lacks required term", f"phrase={phrase!r}")
        if "asserted" not in lower5:
            fail("A255.5 must state that no timing threshold or guaranteed speedup ratio is asserted")
        if "load" not in lower5:
            fail("A255.5 limits must record the shared host load context")

    # A255.6 exact invocations and raw records.
    s6 = section_lines(5)
    if s6 is not None:
        s6_lines = {line.strip() for line in s6}
        plain6 = flatten(s6)
        command_lines = [
            line.strip()
            for line in s6
            if line.strip().startswith(
                "nix develop -c bash tests/echo-allocation-contract.sh MEASURE"
            )
        ]
        if len(command_lines) != len(EXPECTED_COMMANDS):
            fail(
                "A255.6 must list the 17 exact MEASURE invocation lines actually run",
                f"count={len(command_lines)} expected={len(EXPECTED_COMMANDS)}",
            )
        for command in EXPECTED_COMMANDS:
            if command not in s6_lines:
                fail(
                    "A255.6 is missing an exact recorded MEASURE invocation line",
                    f"missing={command}",
                )
        for raw_file in EXPECTED_RAW_FILES:
            if raw_file not in s6_lines:
                fail(
                    "A255.6 is missing a raw external scratch file name",
                    f"missing={raw_file}",
                )
        if "/tmp/a255-measure" not in plain6 or "/tmp/a255-measure-rep" not in plain6:
            fail("A255.6 must name both scratch --out directories")
        if "bench/results" not in plain6.lower() or "not committed" not in plain6.lower():
            fail("A255.6 must state the raw scratch files were not committed under bench/results/")
        plain6_clean = plain6.replace("`", "")
        lower6 = plain6_clean.lower()
        for required_line in (
            "rm -rf /tmp/a255-base",
            "mkdir -p /tmp/a255-base",
            "git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C /tmp/a255-base",
            "sha256sum /tmp/a255-base/LeanIn/Async.lean",
            "nix develop -c lake build defuncEcho controls",
            "rm -rf .lake",
            "nix develop -c lake build",
        ):
            if required_line not in s6_lines:
                fail(
                    "A255.6 is missing a required base-archive/preflight or clean-build command line",
                    f"missing={required_line}",
                )
        for token in (
            "b56ea2721ee7215dc75a3172b833f585b54b35708e068d6641c0cd62f70798ca",
            "base_extract_rc=0",
            "base_has_lake_before=no",
            "base_build_rc=0",
            "head_build_rc=0",
            "149 jobs",
            "70 jobs",
            "no .lake",
            "clean-built",
            "clean builds",
            "warm scratch",
        ):
            if token not in plain6_clean:
                fail(
                    "A255.6 base-archive/preflight or clean-build provenance lacks required token",
                    f"token={token!r}",
                )
        if "not used" not in lower6:
            fail("A255.6 must state earlier warm scratch outputs were not used")
        if "base" not in lower6 or "head" not in lower6:
            fail("A255.6 clean-build provenance must name both base and head trees")

    if failures:
        return report_failures(failures)

    print(
        "echo-allocation-contract: EA1 ok: numberedSections=22/22 heading=A255 metadata=12/12 "
        "subsections=6/6 asyncRows=12/12 asyncSymbolTables=3/3 "
        "awaitMetrics=6/6 awaitSymbols=10/10 perAwait=12/12 "
        "pairedCycles=6/6 pairedLoads=6/6 residualRows=12/12 "
        "commands=17/17 rawFiles=31/31"
    )
    return 0


def report_failures(failures):
    primary, primary_detail = failures[0]
    print(
        f"echo-allocation-contract: EA1 assertion failed: {primary}",
        file=sys.stderr,
    )
    if primary_detail:
        print(f"  {primary_detail}", file=sys.stderr)
    for message, detail in failures[1:]:
        line = f"  {message}"
        if detail:
            line += f" [{detail}]"
        print(line, file=sys.stderr)
    return 1


def main():
    if len(sys.argv) < 3:
        return setup_error("EA1 detector usage: observe <doc> | record <doc> <repo-root>")
    mode = sys.argv[1]
    if mode == "observe":
        doc_path = sys.argv[2]
        path = Path(doc_path)
        if not path.is_file():
            return setup_error(f"EA1: {doc_path} is absent")
        try:
            lines = path.read_text(encoding="utf-8").splitlines()
        except OSError as exc:
            return setup_error(f"EA1: cannot read {doc_path}: {exc}")
        return observe(lines, doc_path)
    if mode == "record":
        if len(sys.argv) != 4:
            return setup_error("EA1 detector usage: record <doc> <repo-root>")
        return record_detector(sys.argv[2], sys.argv[3])
    return setup_error(f"EA1 detector unknown mode {mode!r}")


if __name__ == "__main__":
    sys.exit(main())
PY

  local status
  if [ -n "$observe_doc" ]; then
    timeout "$watchdog" python3 "$tmp/ea1-detector.py" observe "$observe_doc"
    status=$?
  else
    [[ -f "$repo_root/docs/PERFORMANCE.md" ]] || setup_error "EA1: docs/PERFORMANCE.md is absent"
    local src="$repo_root/docs/PERFORMANCE.md"
    local malformed="$tmp/ea1-malformed.md" wrong="$tmp/ea1-wrong.md"
    awk '/^asyncSha256=/{print "asyncSha256=nothex"; next} {print}' "$src" >"$malformed"
    awk '/^asyncSha256=/{print "asyncSha256=0000000000000000000000000000000000000000000000000000000000000000"; next} {print}' "$src" >"$wrong"
    timeout "$watchdog" python3 "$tmp/ea1-detector.py" record "$malformed" "$repo_root" \
      >"$tmp/ea1-malformed.out" 2>"$tmp/ea1-malformed.err"
    status=$?
    if [ "$status" -ne 1 ] || ! grep -Fq "A255.1 asyncSha256 must be a 64-hex SHA-256" "$tmp/ea1-malformed.err"; then
      setup_error "EA1 malformed asyncSha256 control failed (status $status)" \
        "$(cat "$tmp/ea1-malformed.err" 2>/dev/null)"
    fi
    timeout "$watchdog" python3 "$tmp/ea1-detector.py" record "$wrong" "$repo_root" \
      >"$tmp/ea1-wrong.out" 2>"$tmp/ea1-wrong.err"
    status=$?
    if [ "$status" -ne 1 ] || ! grep -Fq "A255.1 asyncSha256 does not match the recorded A255 historical LeanIn/Async.lean hash" "$tmp/ea1-wrong.err"; then
      setup_error "EA1 wrong asyncSha256 control failed (status $status)" \
        "$(cat "$tmp/ea1-wrong.err" 2>/dev/null)"
    fi
    timeout "$watchdog" python3 "$tmp/ea1-detector.py" record "$src" "$repo_root"
    status=$?
  fi
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "EA1: the record-identity detector exceeded the bounded ${watchdog}s watchdog"
  fi
  exit "$status"
}

if [ "$scenario" = "EA1" ]; then
  run_ea1 "$@"
elif [ "$scenario" = "EA2" ]; then
  run_ea2
elif [ "$scenario" = "EA3" ]; then
  run_ea3
else
  run_measure "$@"
fi
