#!/usr/bin/env bash
# The TLS fixture shared by tests/tls-client-contract.sh (and, later, the wss contract).
#
#   tls_generate_certs <dir>          a CA and a server certificate for IP:127.0.0.1 with DNS:localhost,
#                                    plus a second, unrelated CA that signs nothing the server presents
#   tls_start_peer <mode> <portfile> <results> [extra...]
#
# The certificate material and every listener exist only for the run; nothing reaches a non-loopback address.
# `openssl` is the dev shell's, the same one the executable's bridge links.

tls_generate_certs() {
  local dir="$1"
  mkdir -p "$dir"
  openssl genrsa -out "$dir/ca.key" 2048 >/dev/null 2>&1
  openssl req -x509 -new -key "$dir/ca.key" -sha256 -days 2 -out "$dir/ca.crt" \
    -subj "/CN=LeanIn TLS fixture CA" >/dev/null 2>&1
  openssl genrsa -out "$dir/server.key" 2048 >/dev/null 2>&1
  openssl req -new -key "$dir/server.key" -out "$dir/server.csr" \
    -subj "/CN=127.0.0.1" >/dev/null 2>&1
  cat >"$dir/server.ext" <<'EOF'
subjectAltName=IP:127.0.0.1,DNS:localhost
extendedKeyUsage=serverAuth
EOF
  openssl x509 -req -in "$dir/server.csr" -CA "$dir/ca.crt" -CAkey "$dir/ca.key" \
    -CAcreateserial -out "$dir/server.crt" -days 2 -sha256 -extfile "$dir/server.ext" >/dev/null 2>&1
  # A second authority that signs nothing the fixture's listener presents: the wrong-CA scenario's anchor.
  openssl genrsa -out "$dir/other.key" 2048 >/dev/null 2>&1
  openssl req -x509 -new -key "$dir/other.key" -sha256 -days 2 -out "$dir/other.crt" \
    -subj "/CN=LeanIn unrelated CA" >/dev/null 2>&1
}

# Start one fixture mode. The caller owns the process: its pid lands in `peer_pid`.
tls_start_peer() {
  local mode="$1" port_file="$2" results="$3"
  shift 3
  rm -f "$port_file"
  python3 -u "$(dirname "${BASH_SOURCE[0]}")/tls-fixture.py" \
    "$mode" "$port_file" "$results" "$tmp/certs/server.crt" "$tmp/certs/server.key" "$@" \
    >/dev/null 2>"$tmp/peer.err" &
  peer_pid=$!
}

# Wait until the results file holds `want` lines, or fail after a bounded wait.
tls_wait_results() {
  local file="$1" want="$2"
  for _ in $(seq 1 200); do
    if [ -f "$file" ] && [ "$(wc -l <"$file")" -ge "$want" ]; then return 0; fi
    sleep 0.05
  done
  return 1
}
