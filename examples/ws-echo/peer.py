#!/usr/bin/env python3
"""Local WebSocket binary-echo peer for examples/ws-echo.

  peer.py --mode ws  --port-file FILE
  peer.py --mode ws  --port-file FILE --expect-close-first
  peer.py --mode wss --port-file FILE --cert FILE --key FILE

The peer binds one ephemeral loopback port, writes its number to the port file, answers the RFC 6455 upgrade,
requires the client's single binary message to be exactly the 262 bytes `00 01 .. ff` followed by `leanin`,
echoes it as one binary frame, and answers the client's close frame. It prints one `peer|` result line to stdout
and exits 0 only for that exchange.

`--expect-close-first` is the injected-send-failure fixture: the client's binary write is made to fail before any
frame reaches the peer, so the peer expects the close frame instead of a message, answers it, and reports
`received=close-first`. It exists only for `run.sh failSend`; a reader's run never passes it.

`wss` wraps the accepted socket in TLS with the certificate named on the command line; run.sh generates it
through tests/tls-fixture.sh. Nothing here reaches a non-loopback address, and the codec is the standard
library's — there is no third-party dependency.
"""

import argparse
import base64
import hashlib
import socket
import ssl
import sys

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
EXPECTED = bytes(range(256)) + b"leanin"


class Reader:
    """Exact reads over a socket, keeping bytes that arrived past the previous request."""

    def __init__(self, conn):
        self.conn = conn
        self.buf = b""

    def _fill(self):
        chunk = self.conn.recv(4096)
        if not chunk:
            raise EOFError("the client closed the connection")
        self.buf += chunk

    def exact(self, n):
        while len(self.buf) < n:
            self._fill()
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def until(self, marker):
        while marker not in self.buf:
            self._fill()
        end = self.buf.index(marker) + len(marker)
        out, self.buf = self.buf[:end], self.buf[end:]
        return out


def send_frame(conn, opcode, payload):
    """Send one final, unmasked server frame."""
    head = bytes([0x80 | opcode])
    length = len(payload)
    if length < 126:
        head += bytes([length])
    elif length < 65536:
        head += bytes([126]) + length.to_bytes(2, "big")
    else:
        head += bytes([127]) + length.to_bytes(8, "big")
    conn.sendall(head + payload)


def read_frame(reader):
    """Read one client frame and return (fin, opcode, masked, unmasked payload)."""
    head = reader.exact(2)
    fin = bool(head[0] & 0x80)
    opcode = head[0] & 0x0F
    masked = bool(head[1] & 0x80)
    length = head[1] & 0x7F
    if length == 126:
        length = int.from_bytes(reader.exact(2), "big")
    elif length == 127:
        length = int.from_bytes(reader.exact(8), "big")
    mask = reader.exact(4) if masked else b""
    payload = reader.exact(length)
    if masked:
        payload = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
    return fin, opcode, masked, payload


def parse_head(head):
    lines = head.split(b"\r\n")
    fields = {}
    for line in lines[1:]:
        if line:
            name, _, value = line.partition(b":")
            fields[name.strip().lower()] = value.strip()
    request = lines[0].decode("ascii", "replace")
    return request, fields


def serve(conn, mode, expect_close_first=False):
    reader = Reader(conn)
    head = reader.until(b"\r\n\r\n")
    request, fields = parse_head(head)
    if b"websocket" not in fields.get(b"upgrade", b"").lower():
        print(f"peer|mode={mode}|error=the upgrade header is missing", flush=True)
        return 1
    key = fields.get(b"sec-websocket-key")
    if key is None:
        print(f"peer|mode={mode}|error=the key header is missing", flush=True)
        return 1
    accept = base64.b64encode(hashlib.sha1(key + GUID).digest())
    conn.sendall(
        b"HTTP/1.1 101 Switching Protocols\r\n"
        b"Upgrade: websocket\r\n"
        b"Connection: Upgrade\r\n"
        b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n"
    )

    if expect_close_first:
        # The injected-send-failure case: no binary message can arrive, so the client's teardown is the first frame.
        fin, opcode, masked, payload = read_frame(reader)
        if not fin or opcode != 8 or not masked:
            print(f"peer|mode={mode}|received=no-close|opcode={opcode}", flush=True)
            return 1
        send_frame(conn, 8, payload)
        print(f"peer|mode={mode}|received=close-first|close=ack", flush=True)
        return 0

    fin, opcode, masked, payload = read_frame(reader)
    if not fin or opcode != 2 or not masked:
        print(
            f"peer|mode={mode}|received=protocol|opcode={opcode}|fin={fin}|masked={masked}|request={request}",
            flush=True,
        )
        return 1
    if payload != EXPECTED:
        print(f"peer|mode={mode}|received=mismatch|bytes={len(payload)}", flush=True)
        return 1
    send_frame(conn, 2, payload)

    fin, opcode, masked, payload = read_frame(reader)
    if not fin or opcode != 8:
        print(f"peer|mode={mode}|received=no-close|opcode={opcode}", flush=True)
        return 1
    send_frame(conn, 8, payload)
    if isinstance(conn, ssl.SSLSocket):
        # Answer the client's close_notify with one of our own; a client that has already closed its TCP
        # socket after sending the alert leaves nothing to answer, and that is not this exchange's failure.
        try:
            conn.settimeout(5)
            conn.unwrap()
        except (OSError, ValueError):
            pass
    print(f"peer|mode={mode}|received=exact|bytes={len(EXPECTED)}|close=ack", flush=True)
    return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", choices=["ws", "wss"], required=True)
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--cert")
    parser.add_argument("--key")
    parser.add_argument("--expect-close-first", action="store_true")
    args = parser.parse_args()

    context = None
    if args.mode == "wss":
        if not args.cert or not args.key:
            print("peer|mode=wss|error=missing certificate material", flush=True)
            return 2
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(args.cert, args.key)

    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(30)
    with open(args.port_file, "w") as port_file:
        port_file.write(str(listener.getsockname()[1]) + "\n")

    try:
        conn, _ = listener.accept()
        conn.settimeout(30)
        if context is not None:
            conn = context.wrap_socket(conn, server_side=True)
        try:
            return serve(conn, args.mode, args.expect_close_first)
        finally:
            try:
                conn.close()
            except (OSError, ValueError):
                pass
    except Exception as err:  # noqa: BLE001 - one line naming the peer's own failure
        print(f"peer|mode={args.mode}|error={type(err).__name__}: {err}", flush=True)
        return 1
    finally:
        listener.close()


if __name__ == "__main__":
    sys.exit(main())
