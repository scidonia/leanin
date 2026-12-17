#!/usr/bin/env node
//
// Node stdlib-only ping-pong echo server, line-for-line wire behavior with defuncEcho:
// every received chunk is written back identically; on the client's half-close ('end') the
// server ends its side; each connection is independent, so many connections are served at once.
//
// Usage: node bench/echo-node.js <port> [bind-host]    (bind-host default 127.0.0.1)
//        node bench/echo-node.js --bench --shape <spawn-join|channel|timer> --iterations N

'use strict';

const net = require('node:net');

const BENCH_SHAPES = new Set(['spawn-join', 'channel', 'timer']);

function benchUsage() {
  console.error(
    'usage: node bench/echo-node.js --bench --shape <spawn-join|channel|timer> --iterations N',
  );
}

function makeChannel() {
  let slot = null;
  let hasSlot = false;
  let pendingSend = null;
  let recvWaiters = [];
  return {
    send(value) {
      if (!hasSlot) {
        slot = value;
        hasSlot = true;
        if (recvWaiters.length > 0) {
          const waiter = recvWaiters.shift();
          hasSlot = false;
          waiter(slot);
        }
        return Promise.resolve();
      }
      return new Promise((resolve) => {
        pendingSend = { value, resolve };
      });
    },
    recv() {
      if (hasSlot) {
        const value = slot;
        hasSlot = false;
        if (pendingSend) {
          slot = pendingSend.value;
          hasSlot = true;
          pendingSend.resolve();
          pendingSend = null;
        } else if (recvWaiters.length > 0) {
          // No buffered value remains; nothing to hand a waiter.
        }
        return Promise.resolve(value);
      }
      if (pendingSend) {
        const value = pendingSend.value;
        pendingSend.resolve();
        pendingSend = null;
        return Promise.resolve(value);
      }
      return new Promise((resolve) => {
        recvWaiters.push(resolve);
      });
    },
  };
}

async function runBench(shape, iterations) {
  const t0 = process.hrtime.bigint();
  if (shape === 'spawn-join') {
    for (let i = 0; i < iterations; i += 1) {
      const task = Promise.resolve().then(() => 1);
      const value = await task;
      if (value !== 1) {
        throw new Error('spawn-join: unexpected value');
      }
    }
  } else if (shape === 'channel') {
    const ch = makeChannel();
    for (let i = 0; i < iterations; i += 1) {
      await ch.send(i);
      const got = await ch.recv();
      if (got !== i) {
        throw new Error(`channel: received ${got}, expected ${i}`);
      }
    }
  } else if (shape === 'timer') {
    for (let i = 0; i < iterations; i += 1) {
      await new Promise((resolve) => setTimeout(resolve, 1));
    }
  } else {
    throw new Error(`unsupported shape ${shape}`);
  }
  const t1 = process.hrtime.bigint();
  const wallNs = Number(t1 - t0);
  const nsPerOp = Math.floor(wallNs / iterations);
  console.log(
    `peer|shape=${shape}|flavor=single_thread|workers=1|carriers=1|iterations=${iterations}|wallNs=${wallNs}|nsPerOp=${nsPerOp}`,
  );
}

async function runBenchCli(argv) {
  let shape = '';
  let iterations = 1000;
  let i = 0;
  while (i < argv.length) {
    const arg = argv[i];
    if (arg === '--bench') {
      i += 1;
    } else if (arg === '--shape') {
      if (i + 1 >= argv.length) {
        benchUsage();
        process.exit(2);
      }
      shape = argv[i + 1];
      i += 2;
    } else if (arg.startsWith('--shape=')) {
      shape = arg.slice('--shape='.length);
      i += 1;
    } else if (arg === '--iterations') {
      if (i + 1 >= argv.length) {
        benchUsage();
        process.exit(2);
      }
      iterations = Number(argv[i + 1]);
      i += 2;
    } else if (arg.startsWith('--iterations=')) {
      iterations = Number(arg.slice('--iterations='.length));
      i += 1;
    } else if (arg === '--help' || arg === '-h') {
      benchUsage();
      process.exit(0);
    } else {
      benchUsage();
      process.exit(2);
    }
  }
  if (!BENCH_SHAPES.has(shape)) {
    console.error(`echo-node: unknown or missing bench shape '${shape}' (expected spawn-join, channel or timer)`);
    process.exit(2);
  }
  if (!Number.isInteger(iterations) || iterations < 1) {
    console.error(`echo-node: --iterations must be a positive integer, got ${iterations}`);
    process.exit(2);
  }
  try {
    await runBench(shape, iterations);
  } catch (err) {
    console.error(`echo-node: bench failed: ${err.message}`);
    process.exit(1);
  }
}

if (process.argv.includes('--bench')) {
  runBenchCli(process.argv.slice(2));
} else {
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
}
