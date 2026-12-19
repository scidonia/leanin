#!/usr/bin/env python3
"""Classify callgrind or perf self-time output into the four cost buckets.

Usage:
  c275-buckets.py cg <self.annotate.txt> [tree.annotate.txt]
  c275-buckets.py perf <perf-report.txt>
  c275-buckets.py --help

The callgrind form parses callgrind_annotate self output (and optional tree
output for call counts and caller arcs) and prints TOTAL_IR, per-bucket self
Ir/share/calls/symbols, the top self symbols, per-bucket top symbols and the
caller extracts for the selected targets. The perf form parses
`perf report --stdio --no-children --sort symbol` output and prints the bucket
shares and top symbols. Both bucket sets are:

  heap/refcount/GC   - Lean allocation, refcount, mark, ST-ref and allocator symbols
  locks/syscalls     - pthread/libc mutex, atomic and syscall symbols
  scheduler/executor - LeanIn carrier/executor/task symbols
  loop/libuv/FFI     - libuv, native-context, route and LeanIn runtime I/O symbols
  other              - residual (application, lean_apply, memcpy, etc.)
"""
import re
import sys
from collections import defaultdict

HEADER_RE = re.compile(r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+\*\s+(.+?)\s*$")
CALLER_RE = re.compile(r"^\s*([\d,]+)(?:\s+\([^)]*\))?\s+<\s+(.+?)\s+\(([\d,]+)x\)(?:\s+\[.*\])?\s*$")
TOTAL_RE = re.compile(r"^\s*([\d,]+)\s+\(100\.0%\)\s+PROGRAM TOTALS")
SELF_RE = re.compile(r"^\s*([\d,]+)\s+\([^)]*\)\s+(.+?)\s+\[[^\]]*\]\s*$")
PERF_LINE_RE = re.compile(r"^\s*([0-9]+(?:\.[0-9]+)?)%\s+\[\.\]\s+(.+?)\s*$")


def symbol_name(raw):
    name = re.sub(r"\s+\[[^\]]*\]\s*$", "", raw).strip()
    if ":" in name:
        name = name.split(":", 1)[1]
    return name


def base_name(name):
    return re.sub(r"'\d+$", "", name)


def parse_self(path):
    total = None
    rows = []
    for line in open(path, encoding="utf-8", errors="replace"):
        m = TOTAL_RE.match(line)
        if m:
            total = int(m.group(1).replace(",", ""))
            continue
        m = SELF_RE.match(line)
        if m:
            ir = int(m.group(1).replace(",", ""))
            name = symbol_name(m.group(2))
            rows.append((name, ir))
    return total, rows


def parse_tree(path):
    total = None
    blocks = defaultdict(lambda: {"self_ir": 0, "callers": defaultdict(int), "inclusive": 0})
    lines = open(path, encoding="utf-8", errors="replace").read().splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        m = TOTAL_RE.match(line)
        if m:
            total = int(m.group(1).replace(",", ""))
            i += 1
            continue
        h = HEADER_RE.match(line)
        if h and not CALLER_RE.match(line):
            callers = []
            j = i - 1
            while j >= 0 and lines[j].strip():
                cm = CALLER_RE.match(lines[j])
                if not cm:
                    break
                callers.append((symbol_name(cm.group(2)), int(cm.group(3).replace(",", ""))))
                j -= 1
            self_ir = int(h.group(1).replace(",", ""))
            raw = h.group(2)
            name = symbol_name(raw)
            key = base_name(name)
            b = blocks[key]
            b["self_ir"] += self_ir
            for sym, cnt in callers:
                b["callers"][sym] += cnt
            i += 1
            continue
        i += 1
    for b in blocks.values():
        b["calls"] = sum(b["callers"].values())
    return total, blocks


def classify_cg(name):
    n = name
    low = n.lower()
    if ("pthread_mutex" in n or "pthread_cond" in n or "lll_lock" in n or "futex" in n or
            n in ("syscall", "read", "write", "epoll_pwait", "epoll_ctl", "accept4", "close",
                  "recvfrom", "sendto", "writev", "readv", "clock_gettime", "__clock_gettime",
                  "gettimeofday") or n.startswith("__syscall_cancel_arch") or
            n.startswith("__libc_write") or n.startswith("__libc_read") or
            n.startswith("__GI___libc_write") or n.startswith("__GI___libc_read") or
            "mutex" in low or "np_atomic_" in n):
        return "locks/syscalls"
    if (n.startswith("uv_") or n.startswith("uv__") or n.startswith("np_uv_") or
            n.startswith("np_ctx_") or "LeanIn_Runtime_Io" in n or "LeanIn_Runtime_Net" in n or
            n.startswith("netuv") or n.startswith("np_") or
            n.startswith("ctx_") or n.startswith("apply_submits") or n.startswith("push_submit") or
            n.startswith("drain_events") or n.startswith("ensure_loop") or
            n.startswith("peer_snapshot") or n.startswith("run_once")):
        return "loop/libuv/FFI"
    if (n.startswith("lean_dec_ref") or n.startswith("lean_mark") or n.startswith("lean_alloc") or
            n.startswith("lean_free") or n.startswith("lean_st_ref") or
            n.startswith("mi_") or n.startswith("_mi_") or
            n.startswith("lean::lean_del_core") or n in ("malloc", "free", "cfree", "calloc", "realloc") or
            n.startswith("_int_malloc") or n.startswith("_int_free") or n.startswith("__libc_malloc") or
            n.startswith("__libc_free") or n.startswith("tcache_") or n.startswith("unlink_chunk") or
            "malloc" in low and ("mi_" in low or "lean" in low) or "free" in low and ("mi_" in low or "lean" in low)):
        return "heap/refcount/GC"
    if ("LeanIn_Sched" in n or "LeanIn_Task" in n or "LeanIn_Async" in n or
            "LeanIn_Runtime_Driver" in n or "LeanIn_Runtime_Basic" in n or
            "OwnerCell" in n or "Wake" in n or "wake" in n and "LeanIn" in n):
        return "scheduler/executor"
    return "other"


CG_ORDER = ["heap/refcount/GC", "locks/syscalls", "scheduler/executor", "loop/libuv/FFI", "other"]


def run_cg(self_path, tree_path=None):
    total, self_rows = parse_self(self_path)
    if tree_path:
        ttotal, blocks = parse_tree(tree_path)
        if total is None:
            total = ttotal
    else:
        blocks = {}
    self_by_name = defaultdict(int)
    for name, ir in self_rows:
        self_by_name[base_name(name)] += ir
    if not self_by_name and blocks:
        for name, b in blocks.items():
            self_by_name[name] += b["self_ir"]
    self_sum = sum(self_by_name.values())
    unaccounted = (total - self_sum) if total is not None else 0
    print(f"TOTAL_IR={total}")
    print(f"SELF_IR={self_sum}")
    print(f"UNACCOUNTED_IR={unaccounted}")
    print(f"COMPLETENESS={'ok' if unaccounted == 0 else 'FAIL'}")
    if unaccounted != 0:
        print(f"COMPLETENESS FAIL: TOTAL_IR={total} SELF_IR={self_sum} UNACCOUNTED_IR={unaccounted}", file=sys.stderr)
    buckets = defaultdict(lambda: {"self_ir": 0, "calls": 0, "symbols": set()})
    for name, ir in self_by_name.items():
        b = classify_cg(name)
        buckets[b]["self_ir"] += ir
        buckets[b]["symbols"].add(name)
        if name in blocks:
            buckets[b]["calls"] += blocks[name]["calls"]
    for b in CG_ORDER:
        d = buckets[b]
        share = d["self_ir"] / total * 100 if total else 0
        print(f"BUCKET|{b}|self_ir={d['self_ir']}|share={share:.2f}%|calls={d['calls']}|symbols={len(d['symbols'])}")
    print("--- TOP_SELF ---")
    for name, ir in sorted(self_by_name.items(), key=lambda kv: (-kv[1], kv[0]))[:80]:
        b = classify_cg(name)
        calls = blocks.get(name, {}).get("calls", "")
        print(f"SYMBOL|{name}|bucket={b}|self_ir={ir}|share={ir/total*100:.2f}%|calls={calls}")
    print("--- TOP_BY_BUCKET ---")
    for b in CG_ORDER:
        print(f"=== {b}")
        names = [n for n in self_by_name if classify_cg(n) == b]
        for name in sorted(names, key=lambda n: (-self_by_name[n], n))[:20]:
            ir = self_by_name[name]
            calls = blocks.get(name, {}).get("calls", "")
            print(f"SYMBOL|{name}|self_ir={ir}|share={ir/total*100:.2f}%|calls={calls}")
    if blocks:
        targets = ["lean_alloc_small_object_core", "lean_alloc_object", "lean_alloc_closure",
                   "lean_dec_ref_cold", "lean_mark_mt", "mi_free", "mi_malloc",
                   "lean_free_object", "lean_st_ref_get", "lean_st_ref_swap",
                   "pthread_mutex_lock@@GLIBC_2.2.5", "pthread_mutex_unlock@@GLIBC_2.2.5",
                   "__pthread_mutex_unlock_usercnt", "np_ctx_raw_take_t", "np_ctx_raw_register_t",
                   "syscall", "read", "write", "uv__epoll_ctl_flush", "uv__try_write"]
        print("--- CALLERS ---")
        for t in targets:
            matches = [(n, d) for n, d in blocks.items() if n == t or n.startswith(t) or t in n]
            if not matches:
                continue
            agg = defaultdict(int)
            for n, d in matches:
                for sym, cnt in d["callers"].items():
                    agg[base_name(sym)] += cnt
            if not agg:
                continue
            print(f"TARGET|{t}")
            for sym, cnt in sorted(agg.items(), key=lambda kv: (-kv[1], kv[0]))[:15]:
                print(f"  CALLER|{sym}|calls={cnt}")
    return 1 if unaccounted != 0 else 0


def classify_perf(n):
    low = n.lower()
    if ("pthread_mutex" in n or "pthread_cond" in n or "lll_lock" in n or "futex" in n or
            n in ("syscall", "read", "write", "epoll_pwait", "epoll_ctl", "accept4", "close",
                  "recv", "send", "recvfrom", "sendto", "writev", "readv", "clock_gettime",
                  "clock_nanosleep", "gettimeofday", "sendmsg", "recvmsg") or
            n.startswith("__syscall_cancel_arch") or n.startswith("__libc_write") or
            n.startswith("__libc_read") or n.startswith("__GI___libc_write") or
            n.startswith("__GI___libc_read") or "mutex" in low or "np_atomic_" in n):
        return "locks/syscalls"
    if (n.startswith("uv_") or n.startswith("uv__") or n.startswith("np_uv_") or
            n.startswith("np_ctx_") or "LeanIn_Runtime_Io" in n or "LeanIn_Runtime_Net" in n or
            n.startswith("netuv") or n.startswith("np_") or
            n.startswith("ctx_") or n.startswith("apply_submits") or n.startswith("push_submit") or
            n.startswith("push_ev") or n.startswith("drain_events") or n.startswith("on_read") or
            n.startswith("on_write") or n.startswith("deliver_read") or n.startswith("alloc_cb") or
            n.startswith("ensure_loop") or n.startswith("peer_snapshot") or n.startswith("run_once")):
        return "loop/libuv/FFI"
    if (n.startswith("lean_dec_ref") or n.startswith("lean_mark") or n.startswith("lean_alloc") or
            n.startswith("lean_free") or n.startswith("lean_st_ref") or
            n.startswith("mi_") or n.startswith("_mi_") or
            n.startswith("lean::lean_del_core") or n in ("malloc", "free", "cfree", "calloc", "realloc") or
            n.startswith("_int_malloc") or n.startswith("_int_free") or n.startswith("__libc_malloc") or
            n.startswith("__libc_free") or n.startswith("tcache_") or n.startswith("unlink_chunk") or
            ("malloc" in low and ("mi_" in low or "lean" in low)) or
            ("free" in low and ("mi_" in low or "lean" in low))):
        return "heap/refcount/GC"
    if ("LeanIn_Sched" in n or "LeanIn_Task" in n or "LeanIn_Async" in n or
            "LeanIn_Runtime_Driver" in n or "LeanIn_Runtime_Basic" in n or
            "OwnerCell" in n or "carrierShift" in n or ("Wake" in n and "LeanIn" in n)):
        return "scheduler/executor"
    return "other"


PERF_ORDER = ["heap/refcount/GC", "locks/syscalls", "scheduler/executor", "loop/libuv/FFI", "other"]


def run_perf(path):
    rows = []
    samples = None
    event = None
    for line in open(path, encoding="utf-8", errors="replace"):
        if samples is None and line.startswith("# Samples:"):
            samples = line.strip()
        if event is None and line.startswith("# Event count"):
            event = line.strip()
        m = PERF_LINE_RE.match(line)
        if m:
            pct = float(m.group(1))
            sym = re.sub(r"\s+-\s+-\s*$", "", m.group(2)).strip()
            rows.append((sym, pct))
    total = sum(p for _, p in rows)
    buckets = defaultdict(lambda: [0.0, 0])
    for sym, pct in rows:
        b = classify_perf(sym)
        buckets[b][0] += pct
        buckets[b][1] += 1
    print(f"FILE={path}")
    print(f"SAMPLES={samples}")
    print(f"EVENT={event}")
    print(f"LISTED_PCT={total:.2f}")
    for b in PERF_ORDER:
        p, n = buckets[b]
        print(f"BUCKET|{b}|pct={p:.2f}%|listed_share={p/total*100 if total else 0:.2f}%|symbols={n}")
    print("--- TOP ---")
    for sym, pct in rows[:60]:
        print(f"SYMBOL|{classify_perf(sym)}|{pct:.2f}%|{sym}")


def usage():
    print(__doc__.strip())
    print()
    print("Arguments:")
    print("  cg <self.annotate.txt> [tree.annotate.txt]")
    print("  perf <perf-report.txt>")


def main():
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help", "help"):
        usage()
        return 0
    mode = sys.argv[1]
    if mode == "cg":
        if len(sys.argv) < 3 or len(sys.argv) > 4:
            usage()
            return 2
        return run_cg(sys.argv[2], sys.argv[3] if len(sys.argv) == 4 else None)
    elif mode == "perf":
        if len(sys.argv) != 3:
            usage()
            return 2
        run_perf(sys.argv[2])
    else:
        usage()
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
