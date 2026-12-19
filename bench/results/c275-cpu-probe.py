#!/usr/bin/env python3
"""Measure server and client process CPU time and wall for paired echo shapes.

Usage:
  c275-cpu-probe.py <label> <port> <conns> <rounds> <payload> <workers> <mode> <server> <client>
  c275-cpu-probe.py --help

Starts the server, runs the compiled echo client, samples server CPU from
/proc/<pid>/task/*/stat and client CPU from resource.getrusage(RUSAGE_CHILDREN)
before/after the client, and prints one CPU| line with wall, server CPU,
client CPU, client record, load before/after and rc. When the server basename is
echo-client it is started as `echo-client --serve 127.0.0.1 <port>`. The
ceiling server's per-connection threads exit before sampling, so its sampled
server CPU is reported as 0.000 (not measured); the client CPU and wall remain
measured.

Sampling is strict: the server must be alive before each sample, /proc/<pid>/task
must enumerate at least one task, and every task stat must be readable and
parsable (including a task that vanishes between enumeration and read). Any
sampling failure prints
PROBE-ERROR|label=<label>|stage=<stage>|pid=<pid>|context=<context> to stderr,
prints no CPU| row, and exits nonzero.
"""
import os
import sys
import subprocess
import time
import resource
import socket


class ProbeError(Exception):
    def __init__(self, stage, pid, context):
        super().__init__(f"stage={stage}|pid={pid}|context={context}")
        self.stage = stage
        self.pid = pid
        self.context = context


def wait_port(port, tries=400):
    for _ in range(tries):
        try:
            s = socket.create_connection(("127.0.0.1", port), 0.2)
            s.close()
            return True
        except OSError:
            time.sleep(0.05)
    return False


def check_server_alive(sp, stage):
    rc = sp.poll()
    if rc is not None:
        raise ProbeError(stage, sp.pid, f"server-exited-before-sampling|rc={rc}")


def proc_cpu_seconds(pid):
    tick = os.sysconf("SC_CLK_TCK")
    total = 0
    task_dir = f"/proc/{pid}/task"
    try:
        tids = os.listdir(task_dir)
    except OSError as exc:
        raise ProbeError("task-list", pid, f"cannot-enumerate-tasks|dir={task_dir}|error={exc.strerror or exc}") from exc
    if not tids:
        raise ProbeError("task-list", pid, f"no-tasks-visible|dir={task_dir}")
    for tid in sorted(tids):
        stat_path = f"{task_dir}/{tid}/stat"
        try:
            with open(stat_path, encoding="utf-8") as fh:
                data = fh.read()
        except OSError as exc:
            raise ProbeError(
                "task-stat-read",
                pid,
                f"tid={tid}|path={stat_path}|error={exc.strerror or exc}",
            ) from exc
        try:
            rest = data.rsplit(")", 1)[1].split()
            if len(rest) < 13:
                raise IndexError(f"fewer-than-13-fields|fields={len(rest)}")
            total += int(rest[11]) + int(rest[12])
        except (IndexError, ValueError) as exc:
            raise ProbeError(
                "task-stat-parse",
                pid,
                f"tid={tid}|path={stat_path}|error={exc}",
            ) from exc
    return total / tick


def usage():
    print(__doc__.strip())


def stop_server(sp):
    if sp.poll() is None:
        sp.terminate()
    try:
        sp.wait(timeout=5)
    except subprocess.TimeoutExpired:
        sp.kill()
        sp.wait()


def main():
    if len(sys.argv) == 2 and sys.argv[1] in ("-h", "--help"):
        usage()
        return 0
    if len(sys.argv) != 10:
        usage()
        return 2
    label, port, conns, rounds, payload, workers, mode, server, client = sys.argv[1:10]
    port = int(port)
    conns = int(conns)
    rounds = int(rounds)
    payload = int(payload)
    server_args = [server, str(port)]
    if mode != "server":
        server_args.append(mode)
    if workers != "0":
        server_args += ["--workers", workers]
    lb = open("/proc/loadavg").read().split()[:3]
    if os.path.basename(server) == "echo-client":
        server_args = [server, "--serve", "127.0.0.1", str(port)]
    sp = subprocess.Popen(server_args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if not wait_port(port):
        stop_server(sp)
        print(f"SETUP not ready {label}", file=sys.stderr)
        sys.exit(2)
    time.sleep(0.2)
    try:
        check_server_alive(sp, "server-alive-before")
        s_cpu_before = proc_cpu_seconds(sp.pid)
        r_before = resource.getrusage(resource.RUSAGE_CHILDREN)
        t0 = time.time()
        cp = subprocess.run(
            [client, "127.0.0.1", str(port), str(conns), str(rounds), str(payload)],
            capture_output=True,
            text=True,
        )
        wall = time.time() - t0
        r_after = resource.getrusage(resource.RUSAGE_CHILDREN)
        check_server_alive(sp, "server-alive-after")
        s_cpu_after = proc_cpu_seconds(sp.pid)
        if s_cpu_after < s_cpu_before:
            raise ProbeError(
                "sample-monotonic",
                sp.pid,
                f"server-cpu-decreased|before={s_cpu_before:.3f}|after={s_cpu_after:.3f}",
            )
        stop_server(sp)
    except ProbeError as exc:
        stop_server(sp)
        print(
            f"PROBE-ERROR|label={label}|stage={exc.stage}|pid={exc.pid}|context={exc.context}",
            file=sys.stderr,
        )
        return 1
    la = open("/proc/loadavg").read().split()[:3]
    client_cpu_s = (r_after.ru_utime - r_before.ru_utime) + (r_after.ru_stime - r_before.ru_stime)
    client_line = ""
    for line in cp.stdout.splitlines():
        if line.startswith("client|"):
            client_line = line
    print(
        f"CPU|label={label}|port={port}|conns={conns}|rounds={rounds}|payload={payload}|workers={workers}|mode={mode}|server={server}|client={client}|loadBefore={' '.join(lb)}|loadAfter={' '.join(la)}|wall_s={wall:.3f}|server_cpu_s={s_cpu_after - s_cpu_before:.3f}|client_cpu_s={client_cpu_s:.3f}|client_rc={cp.returncode}|client={client_line}"
    )
    if cp.returncode != 0:
        print(cp.stderr, file=sys.stderr)
        sys.exit(cp.returncode)
    return 0


if __name__ == "__main__":
    sys.exit(main())
