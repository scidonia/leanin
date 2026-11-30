#!/usr/bin/env python3
"""Local TLS fixtures for tests/tls-client-contract.sh.

Every mode binds an ephemeral loopback port, writes the port to the port file as its first line, and appends one
result line per connection to the result file. Nothing here reaches a non-loopback address, and every server and
certificate exists only for the run.

  echo N          a verified TLS echo server, one result line per connection, with the received SNI name
  cleanclose      send `pong`, then a real close_notify
  cut             send `pong`, then close the TCP socket without a close_notify
  stall           a plain listener that reads the ClientHello and then withholds its own flight
  preface         a plain `INFO` line, then TLS on the same socket, echoing `OK` for one CONNECT line
  writes          drain 16 MiB, then echo the next three application bytes
  tailserver      three plain connections: a TLS control, a CONNECT control, then INFO + a plaintext suffix
"""

import socket
import ssl
import sys
import threading
import time

mode = sys.argv[1]
port_file = sys.argv[2]
result_file = sys.argv[3]
cert_file = sys.argv[4]
key_file = sys.argv[5]
extra = sys.argv[6:]

INFO_LINE = b'INFO {"max_payload":1048576,"tls_required":false}\r\n'


def note(line):
    with open(result_file, "a") as f:
        f.write(line + "\n")
    print(line, flush=True)


def listener():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(8)
    with open(port_file, "w") as f:
        f.write(str(s.getsockname()[1]) + "\n")
    return s


def server_context(sni_box):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert_file, key_file)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2

    def on_sni(sslsock, name, _ctx):
        sni_box["name"] = name or ""

    ctx.set_servername_callback(on_sni)
    return ctx


def is_tls_record(data):
    return len(data) >= 3 and data[0] == 0x16 and data[1] == 0x03 and 0x01 <= data[2] <= 0x04


def is_connect_line(data):
    # A CONNECT protocol line begins at a line boundary: the start of the stream or after CRLF. Searching the raw
    # bytes for that boundary catches a plaintext line appended after binary TLS records.
    return data.startswith(b"CONNECT ") or b"\r\nCONNECT " in data


def tls_records(data):
    """The content types of the complete TLS records in a raw stream, and the bytes they account for.

    `parsed == len(data)` means the captured stream is exactly those records and nothing else, so an appended
    plaintext line cannot hide after the last record.
    """
    types = []
    parsed = 0
    i = 0
    while i + 5 <= len(data):
        kind = data[i]
        length = int.from_bytes(data[i + 3:i + 5], "big")
        if i + 5 + length > len(data):
            break
        types.append(kind)
        parsed = i + 5 + length
        i = parsed
    return types, parsed


def hexof(data):
    return data.hex()


def drain_raw(conn):
    """Everything the peer sends until it closes, bounded by the socket's own timeout."""
    data = b""
    try:
        while True:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
    except (socket.timeout, OSError):
        pass
    return data


def serve_tls(conn, i, plain_last=False, listen_count=2):
    if plain_last and i == listen_count - 1:
        # A plain connection whose only purpose is to show the CONNECT detector firing in this same run.
        conn.settimeout(2.0)
        data = drain_raw(conn)
        note(f"conn{i}|plain=yes|connect={'yes' if is_connect_line(data) else 'no'}|bytes={len(data)}")
        try:
            conn.close()
        except OSError:
            pass
        return
    sni_box = {"name": ""}
    ctx = server_context(sni_box)
    try:
        ss = ctx.wrap_socket(conn, server_side=True)
        ss.settimeout(5.0)
        total = 0
        try:
            while True:
                data = ss.recv(4096)
                if not data:
                    break
                total += len(data)
                ss.sendall(data)
        except (socket.timeout, ssl.SSLError, OSError):
            pass
        note(f"conn{i}|sni={sni_box['name']}|handshake=ok|echoed={total}")
        try:
            ss.close()
        except OSError:
            pass
    except Exception:
        note(f"conn{i}|sni={sni_box['name']}|handshake=fail")
        try:
            conn.close()
        except OSError:
            pass


def versions_server():
    """Two connections: the first caps the server at TLS 1.1, the second is a normal 1.2+ echo."""
    s = listener()
    conn, _ = s.accept()
    ctx = server_context({"name": ""})
    ctx.minimum_version = ssl.TLSVersion.TLSv1_1
    ctx.maximum_version = ssl.TLSVersion.TLSv1_1
    ctx.set_ciphers("DEFAULT@SECLEVEL=0")
    try:
        ss = ctx.wrap_socket(conn, server_side=True)
        note("conn0|servermax=1.1|handshake=ok")
        try:
            ss.close()
        except OSError:
            pass
    except Exception:
        note("conn0|servermax=1.1|handshake=fail")
        try:
            conn.close()
        except OSError:
            pass
    conn, _ = s.accept()
    serve_tls(conn, 1, False, 2)


def echo_server(connections, plain_last=False):
    s = listener()
    for i in range(connections):
        conn, _ = s.accept()
        serve_tls(conn, i, plain_last, connections)


def relay_echo(connections):
    """The TLS echo server behind a byte relay.

    The relay records every byte each client sends, so a scenario can inspect the refused target's own wire
    instead of inferring it from a server whose session never established. Nothing is parsed: the bytes are
    copied in both directions and the same TLS/CONNECT detectors are applied to what the client sent.
    """
    tls_sock = socket.socket()
    tls_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    tls_sock.bind(("127.0.0.1", 0))
    tls_sock.listen(8)
    tls_port = tls_sock.getsockname()[1]
    relay = listener()

    def serve_upstream():
        for i in range(connections):
            conn, _ = tls_sock.accept()
            threading.Thread(target=serve_tls, args=(conn, i, False, connections), daemon=True).start()

    threading.Thread(target=serve_upstream, daemon=True).start()

    for i in range(connections):
        client, _ = relay.accept()
        upstream = socket.create_connection(("127.0.0.1", tls_port))
        captured = bytearray()

        def client_to_server():
            try:
                while True:
                    chunk = client.recv(65536)
                    if not chunk:
                        break
                    captured.extend(chunk)
                    upstream.sendall(chunk)
            except OSError:
                pass
            try:
                upstream.shutdown(socket.SHUT_WR)
            except OSError:
                pass

        pump = threading.Thread(target=client_to_server)
        pump.start()
        try:
            while True:
                chunk = upstream.recv(65536)
                if not chunk:
                    break
                client.sendall(chunk)
        except OSError:
            pass
        pump.join()
        data = bytes(captured)
        kinds, parsed = tls_records(data)
        note(f"relay{i}|tls={'yes' if is_tls_record(data) else 'no'}|"
             f"connect={'yes' if is_connect_line(data) else 'no'}|"
             f"app={'yes' if 23 in kinds else 'no'}|"
             f"records={','.join(str(k) for k in kinds)}|parsed={parsed}|bytes={len(data)}")
        try:
            client.close()
            upstream.close()
        except OSError:
            pass


def clean_close():
    s = listener()
    conn, _ = s.accept()
    ctx = server_context({"name": ""})
    ss = ctx.wrap_socket(conn, server_side=True)
    ss.sendall(b"pong")
    try:
        ss.settimeout(5.0)
        ss.unwrap()          # sends the close_notify and waits for the peer's own
    except Exception:
        pass
    try:
        ss.close()
    except OSError:
        pass
    note("cleanclose|notify=sent")


def cut():
    s = listener()
    conn, _ = s.accept()
    ctx = server_context({"name": ""})
    ss = ctx.wrap_socket(conn, server_side=True)
    ss.sendall(b"pong")
    time.sleep(0.1)
    conn.close()             # FIN with no close_notify: the stream ends mid-record
    note("cut|notify=none")


def stall():
    s = listener()
    conn, _ = s.accept()
    conn.settimeout(5.0)
    data = b""
    try:
        while len(data) < 8:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
    except (socket.timeout, OSError):
        pass
    note(f"stall|tls={'yes' if is_tls_record(data) else 'no'}|bytes={len(data)}")
    time.sleep(10)


def preface():
    s = listener()
    conn, _ = s.accept()
    conn.sendall(INFO_LINE)
    ctx = server_context({"name": ""})
    ss = ctx.wrap_socket(conn, server_side=True)
    ss.settimeout(5.0)
    line = b""
    try:
        while b"\n" not in line:
            chunk = ss.recv(64)
            if not chunk:
                break
            line += chunk
    except (socket.timeout, ssl.SSLError, OSError):
        pass
    ss.sendall(b"OK")
    # Read to the end so the record binds everything the client sent after the upgrade, not just the first line.
    ss.settimeout(2.0)
    rest = b""
    try:
        while True:
            chunk = ss.recv(4096)
            if not chunk:
                break
            rest += chunk
    except (socket.timeout, ssl.SSLError, OSError):
        pass
    note(f"preface|upgraded|connectHex={hexof(line)}")
    note(f"preface|after={hexof(rest)}")


def writes():
    s = listener()
    conn, _ = s.accept()
    ctx = server_context({"name": ""})
    ss = ctx.wrap_socket(conn, server_side=True)
    ss.settimeout(30.0)

    def recv_exact(n):
        got = 0
        while got < n:
            chunk = ss.recv(min(65536, n - got))
            if not chunk:
                raise EOFError("the client stopped before the expected bytes")
            got += len(chunk)
        return got

    try:
        drained = recv_exact(16 * 1024 * 1024)
        tail = b""
        while len(tail) < 3:
            chunk = ss.recv(3 - len(tail))
            if not chunk:
                break
            tail += chunk
        ss.sendall(tail)
        note(f"writes|drained={drained}|echoed={tail.decode(errors='replace')}")
    except Exception as exc:
        note(f"writes|error={exc}")
    time.sleep(1)


def tail_server():
    s = listener()
    for i in range(3):
        conn, _ = s.accept()
        if i == 2:
            # The plaintext greeting and a stale protocol suffix, in one write.
            conn.sendall(INFO_LINE + b"PUB tls.tail 4\r\nbody")
        conn.settimeout(1.0)
        data = b""
        try:
            while True:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
        except (socket.timeout, OSError):
            pass
        note(f"tail{i}|tls={'yes' if is_tls_record(data) else 'no'}|"
             f"connect={'yes' if is_connect_line(data) else 'no'}|bytes={len(data)}")
        try:
            conn.close()
        except OSError:
            pass


if mode == "echo":
    echo_server(int(extra[0]), plain_last=len(extra) > 1 and extra[1] == "plain")
elif mode == "relayecho":
    relay_echo(int(extra[0]))
elif mode == "versions":
    versions_server()
elif mode == "cleanclose":
    clean_close()
elif mode == "cut":
    cut()
elif mode == "stall":
    stall()
elif mode == "preface":
    preface()
elif mode == "writes":
    writes()
elif mode == "tailserver":
    tail_server()
else:
    print(f"unknown fixture mode {mode}", file=sys.stderr, flush=True)
    sys.exit(2)
