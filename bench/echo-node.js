#!/usr/bin/env node
//
// Node stdlib-only ping-pong echo server, line-for-line wire behavior with defuncEcho:
// every received chunk is written back identically; on the client's half-close ('end') the
// server ends its side; each connection is independent, so many connections are served at once.
//
// Usage: node bench/echo-node.js <port> [bind-host]    (bind-host default 127.0.0.1)

'use strict';

const net = require('node:net');

const port = Number(process.argv[2]);
if (!Number.isInteger(port) || port < 1 || port > 65535 || process.argv.length > 4) {
  console.error('usage: node bench/echo-node.js <port> [bind-host]');
  process.exit(2);
}
const bindHost = process.argv[3] ?? '127.0.0.1';

const server = net.createServer((socket) => {
  socket.on('data', (chunk) => {
    if (!socket.write(chunk)) {
      socket.pause();
      socket.once('drain', () => socket.resume());
    }
  });
  socket.on('end', () => {
    socket.end();
  });
  socket.on('error', (err) => {
    console.error(`echo-node: socket error: ${err.message}`);
    socket.destroy();
  });
});

server.on('error', (err) => {
  console.error(`echo-node: listen error: ${err.message}`);
  process.exit(1);
});

server.listen(port, bindHost);
