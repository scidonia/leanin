#!/usr/bin/env node
//
// Node stdlib-only ping-pong echo server, line-for-line wire behavior with defuncEcho:
// every received chunk is written back identically; on the client's half-close ('end') the
// server ends its side; each connection is independent, so many connections are served at once.
//
// Usage: node bench/echo-node.js <port>

'use strict';

const net = require('node:net');

const port = Number(process.argv[2]);
if (!Number.isInteger(port) || port < 1 || port > 65535) {
  console.error('usage: node bench/echo-node.js <port>');
  process.exit(2);
}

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

server.listen(port, '127.0.0.1');
