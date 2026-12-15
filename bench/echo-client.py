#!/usr/bin/env python3
"""Asyncio ping-pong echo client for the benchmark instrument.

Usage: python3 bench/echo-client.py <host> <port> <connections> <rounds-per-connection> <payload-bytes>

Runs <connections> independent worker processes (fork), one connection per worker. Each worker
performs <rounds> sequential rounds over its connection: write the patterned payload, read the
echo, require byte-exact equality. After the final round the worker half-closes its write side and
reads to EOF. The parent aggregates the workers' round counts and wall time from just before
forking to after the last join, and prints one summary line on success:

    client|rounds=<C*R>|elapsedUs=<...>|rps=<...>

Any worker that fails a round, sees a truncated or mismatched echo, or ends short prints its detail
to stderr and the parent exits nonzero without printing the summary line.
"""

import asyncio
import multiprocessing
import sys
import time
from typing import NoReturn


class ClientError(Exception):
    pass


def fail(message: str) -> NoReturn:
    raise ClientError(message)


async def run_connection(
    host: str, port: int, rounds: int, payload: bytes, conn_index: int
) -> int:
    try:
        reader, writer = await asyncio.open_connection(host, port)
    except OSError as exc:
        fail(f"connection={conn_index} connection failed: {exc}")
    try:
        size = len(payload)
        for round_index in range(rounds):
            writer.write(payload)
            await writer.drain()
            try:
                echoed = await reader.readexactly(size)
            except asyncio.IncompleteReadError as exc:
                fail(
                    f"connection={conn_index} round={round_index} truncated echo: "
                    f"got={len(exc.partial)} expected={size}"
                )
            if echoed != payload:
                fail(
                    f"connection={conn_index} round={round_index} mismatched echo: "
                    f"got={echoed[:32]!r} expected={payload[:32]!r}"
                )
        writer.write_eof()
        while True:
            extra = await reader.read(65536)
            if not extra:
                break
            fail(
                f"connection={conn_index} unexpected trailing bytes after {rounds} rounds: "
                f"got={len(extra)}"
            )
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except (ConnectionError, OSError):
            pass
    return rounds


def worker_entry(
    host: str,
    port: int,
    rounds: int,
    payload: bytes,
    conn_index: int,
    result_sender,
) -> None:
    try:
        completed = asyncio.run(run_connection(host, port, rounds, payload, conn_index))
    except ClientError as exc:
        sys.stderr.write(f"client-error|{exc}\n")
        sys.stderr.flush()
        raise SystemExit(1)
    except Exception as exc:  # noqa: BLE001 - a worker must report any failure, never exit zero
        sys.stderr.write(f"client-error|connection={conn_index} worker failed: {exc!r}\n")
        sys.stderr.flush()
        raise SystemExit(1)
    result_sender.send(completed)
    result_sender.close()


def main() -> None:
    if len(sys.argv) != 6:
        sys.stderr.write(
            "usage: echo-client.py <host> <port> <connections> <rounds> <payload-bytes>\n"
        )
        raise SystemExit(2)
    host = sys.argv[1]
    try:
        port = int(sys.argv[2])
        conns = int(sys.argv[3])
        rounds = int(sys.argv[4])
        payload_bytes = int(sys.argv[5])
    except ValueError as exc:
        sys.stderr.write(f"client-error|invalid numeric argument: {exc}\n")
        raise SystemExit(1)
    if not (1 <= port <= 65535) or conns < 1 or rounds < 1 or payload_bytes < 1:
        sys.stderr.write(
            f"client-error|arguments out of range: port={port} conns={conns} "
            f"rounds={rounds} payloadBytes={payload_bytes}\n"
        )
        raise SystemExit(1)

    payload = bytes((i * 31 + 7) & 0xFF for i in range(payload_bytes))
    expected_rounds = conns * rounds

    ctx = multiprocessing.get_context("fork")
    workers = []
    start = time.perf_counter()
    for conn_index in range(conns):
        recv_conn, send_conn = ctx.Pipe(duplex=False)
        proc = ctx.Process(
            target=worker_entry,
            args=(host, port, rounds, payload, conn_index, send_conn),
        )
        proc.start()
        send_conn.close()
        workers.append((conn_index, proc, recv_conn))

    total_rounds = 0
    failed = False
    for conn_index, proc, recv_conn in workers:
        proc.join()
        if proc.exitcode != 0:
            failed = True
            sys.stderr.write(
                f"client-error|connection={conn_index} worker exited status={proc.exitcode}\n"
            )
            recv_conn.close()
            continue
        try:
            completed = recv_conn.recv()
        except EOFError:
            failed = True
            sys.stderr.write(
                f"client-error|connection={conn_index} worker returned no round count\n"
            )
            continue
        finally:
            recv_conn.close()
        total_rounds += int(completed)
    elapsed = time.perf_counter() - start

    if failed or total_rounds != expected_rounds:
        sys.stderr.write(
            f"client-error|incomplete session: rounds={total_rounds} expected={expected_rounds}\n"
        )
        sys.stderr.flush()
        raise SystemExit(1)
    if elapsed <= 0:
        sys.stderr.write(f"client-error|impossible elapsed time {elapsed}\n")
        raise SystemExit(1)

    elapsed_us = max(1, int(round(elapsed * 1_000_000)))
    rps = total_rounds / elapsed
    print(
        f"client|rounds={total_rounds}|elapsedUs={elapsed_us}|rps={rps:.1f}", flush=True
    )


if __name__ == "__main__":
    main()
