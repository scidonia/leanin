//! Ping-pong echo load client and minimal echo server for the benchmark instrument.
//!
//! Client mode (same arguments and record format as `bench/echo-client.py`):
//!
//!     bench/echo-client <host> <port> <connections> <rounds> <payload-bytes>
//!
//! Runs one blocking thread per connection. Each thread performs `<rounds>` sequential rounds:
//! write the patterned payload, read the echo, require byte-exact equality. After the final round
//! it shuts down its write side and reads to EOF. The parent measures wall time from just before
//! spawning workers to after joining all and prints one summary line on success:
//!
//!     client|rounds=<C*R>|elapsedUs=<...>|rps=<...>
//!
//! Any failure prints `client-error|...` details on stderr and exits nonzero without a summary.
//!
//! Server mode (the client-ceiling control peer):
//!
//!     bench/echo-client --serve <bind-host> <port>
//!
//! One thread per accepted connection; each read chunk is written back identically; on clean EOF
//! the write side is shut down.

use std::convert::TryFrom;
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::thread;
use std::time::Instant;

fn parse_python_int(raw: &str) -> Result<i128, String> {
    let trimmed = raw.trim();
    let (negative, digits) = match trimmed.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, trimmed.strip_prefix('+').unwrap_or(trimmed)),
    };
    if digits.is_empty() {
        return Err(format!("invalid literal for int() with base 10: '{}'", raw));
    }
    let chars: Vec<char> = digits.chars().collect();
    let mut cleaned = String::with_capacity(digits.len());
    let mut prev_underscore = false;
    for (index, ch) in chars.iter().copied().enumerate() {
        if ch == '_' {
            if index == 0 || index + 1 == chars.len() || prev_underscore {
                return Err(format!("invalid literal for int() with base 10: '{}'", raw));
            }
            prev_underscore = true;
            continue;
        }
        if !ch.is_ascii_digit() {
            return Err(format!("invalid literal for int() with base 10: '{}'", raw));
        }
        prev_underscore = false;
        cleaned.push(ch);
    }
    if prev_underscore || cleaned.is_empty() {
        return Err(format!("invalid literal for int() with base 10: '{}'", raw));
    }
    let magnitude: i128 = cleaned
        .parse()
        .map_err(|_| format!("invalid literal for int() with base 10: '{}'", raw))?;
    Ok(if negative { -magnitude } else { magnitude })
}

fn out_of_range(port: i128, conns: i128, rounds: i128, payload_bytes: i128) -> i32 {
    eprintln!(
        "client-error|arguments out of range: port={} conns={} rounds={} payloadBytes={}",
        port, conns, rounds, payload_bytes
    );
    1
}

fn run_connection(
    host: &str,
    port: u16,
    rounds: usize,
    payload: &[u8],
    conn_index: usize,
) -> Result<usize, String> {
    let mut stream = TcpStream::connect((host, port)).map_err(|err| {
        format!(
            "connection={} connection failed: {}",
            conn_index, err
        )
    })?;
    let size = payload.len();
    let mut echoed = vec![0u8; size];
    for round in 0..rounds {
        stream.write_all(payload).map_err(|err| {
            format!(
                "connection={} round={} write failed: {}",
                conn_index, round, err
            )
        })?;
        let mut got = 0usize;
        while got < size {
            match stream.read(&mut echoed[got..]) {
                Ok(0) => {
                    return Err(format!(
                        "connection={} round={} truncated echo: got={} expected={}",
                        conn_index, round, got, size
                    ));
                }
                Ok(count) => got += count,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) => {
                    return Err(format!(
                        "connection={} round={} read failed: {}",
                        conn_index, round, err
                    ));
                }
            }
        }
        if &echoed[..] != payload {
            let prefix = size.min(32);
            return Err(format!(
                "connection={} round={} mismatched echo: got={:?} expected={:?}",
                conn_index,
                round,
                &echoed[..prefix],
                &payload[..prefix]
            ));
        }
    }
    stream.shutdown(Shutdown::Write).map_err(|err| {
        format!(
            "connection={} shutdown failed: {}",
            conn_index, err
        )
    })?;
    loop {
        match stream.read(&mut echoed) {
            Ok(0) => break,
            Ok(count) => {
                return Err(format!(
                    "connection={} unexpected trailing bytes after {} rounds: got={}",
                    conn_index, rounds, count
                ));
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => {
                return Err(format!(
                    "connection={} trailing read failed: {}",
                    conn_index, err
                ));
            }
        }
    }
    Ok(rounds)
}

fn run_client(args: &[String]) -> i32 {
    if args.len() != 6 {
        eprintln!("usage: echo-client <host> <port> <connections> <rounds> <payload-bytes>");
        return 2;
    }
    let host = &args[1];
    let mut values = [0i128; 4];
    for (slot, raw) in args[2..].iter().enumerate() {
        match parse_python_int(raw) {
            Ok(value) => values[slot] = value,
            Err(message) => {
                eprintln!("client-error|invalid numeric argument: {}", message);
                return 1;
            }
        }
    }
    let port_i = values[0];
    let conns_i = values[1];
    let rounds_i = values[2];
    let payload_i = values[3];
    if !(1..=65535).contains(&port_i)
        || conns_i < 1
        || rounds_i < 1
        || payload_i < 1
    {
        return out_of_range(port_i, conns_i, rounds_i, payload_i);
    }
    let port = port_i as u16;
    let conns = match usize::try_from(conns_i) {
        Ok(value) => value,
        Err(_) => return out_of_range(port_i, conns_i, rounds_i, payload_i),
    };
    let rounds = match usize::try_from(rounds_i) {
        Ok(value) => value,
        Err(_) => return out_of_range(port_i, conns_i, rounds_i, payload_i),
    };
    let payload_bytes = match usize::try_from(payload_i) {
        Ok(value) => value,
        Err(_) => return out_of_range(port_i, conns_i, rounds_i, payload_i),
    };
    let expected_rounds = match conns.checked_mul(rounds) {
        Some(value) => value,
        None => return out_of_range(port_i, conns_i, rounds_i, payload_i),
    };
    let payload: Vec<u8> = (0..payload_bytes)
        .map(|index| (index.wrapping_mul(31).wrapping_add(7) & 0xFF) as u8)
        .collect();

    let start = Instant::now();
    let mut results: Vec<(usize, Result<usize, String>)> = Vec::with_capacity(conns);
    {
        let host_ref: &str = host;
        let payload_slice: &[u8] = &payload;
        thread::scope(|scope| {
            let mut handles = Vec::with_capacity(conns);
            for conn_index in 0..conns {
                let spawned = thread::Builder::new().spawn_scoped(scope, move || {
                    run_connection(host_ref, port, rounds, payload_slice, conn_index)
                });
                match spawned {
                    Ok(handle) => handles.push((conn_index, handle)),
                    Err(err) => {
                        results.push((
                            conn_index,
                            Err(format!(
                                "connection={} worker spawn failed: {}",
                                conn_index, err
                            )),
                        ));
                    }
                }
            }
            for (conn_index, handle) in handles {
                match handle.join() {
                    Ok(result) => results.push((conn_index, result)),
                    Err(_) => results.push((
                        conn_index,
                        Err(format!("connection={} worker panicked", conn_index)),
                    )),
                }
            }
        });
    }
    let elapsed = start.elapsed();
    results.sort_by_key(|(conn_index, _)| *conn_index);

    let mut total_rounds = 0usize;
    let mut failed = false;
    for (_, result) in results {
        match result {
            Ok(completed) => total_rounds += completed,
            Err(message) => {
                failed = true;
                eprintln!("client-error|{}", message);
            }
        }
    }
    let elapsed_secs = elapsed.as_secs_f64();
    if elapsed_secs <= 0.0 {
        eprintln!("client-error|impossible elapsed time {}", elapsed_secs);
        return 1;
    }
    if failed || total_rounds != expected_rounds {
        eprintln!(
            "client-error|incomplete session: rounds={} expected={}",
            total_rounds, expected_rounds
        );
        return 1;
    }
    let rounded_us = (elapsed_secs * 1_000_000.0).round();
    let elapsed_us = if rounded_us < 1.0 {
        1u64
    } else {
        rounded_us as u64
    };
    let rps = total_rounds as f64 / elapsed_secs;
    let mut out = io::stdout();
    if let Err(err) = writeln!(
        out,
        "client|rounds={}|elapsedUs={}|rps={:.1}",
        total_rounds, elapsed_us, rps
    ) {
        eprintln!("client-error|stdout write failed: {}", err);
        return 1;
    }
    if let Err(err) = out.flush() {
        eprintln!("client-error|stdout flush failed: {}", err);
        return 1;
    }
    0
}

fn echo_connection(mut stream: TcpStream) -> io::Result<()> {
    let mut buffer = [0u8; 65536];
    loop {
        match stream.read(&mut buffer) {
            Ok(0) => {
                stream.shutdown(Shutdown::Write)?;
                return Ok(());
            }
            Ok(count) => stream.write_all(&buffer[..count])?,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
}

fn run_serve(bind_host: &str, port: u16) -> i32 {
    let listener = match TcpListener::bind((bind_host, port)) {
        Ok(listener) => listener,
        Err(err) => {
            eprintln!("echo-client: bind failed: {}", err);
            return 1;
        }
    };
    loop {
        match listener.accept() {
            Ok((stream, _addr)) => {
                thread::spawn(move || {
                    if let Err(err) = echo_connection(stream) {
                        eprintln!("echo-client: socket error: {}", err);
                    }
                });
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => {
                eprintln!("echo-client: accept error: {}", err);
                return 1;
            }
        }
    }
}

fn run_serve_args(args: &[String]) -> i32 {
    if args.len() != 4 {
        eprintln!("usage: echo-client --serve <bind-host> <port>");
        return 2;
    }
    let bind_host = &args[2];
    let port_value = match parse_python_int(&args[3]) {
        Ok(value) => value,
        Err(message) => {
            eprintln!("client-error|invalid numeric argument: {}", message);
            return 2;
        }
    };
    if !(1..=65535).contains(&port_value) {
        eprintln!("client-error|arguments out of range: port={}", port_value);
        return 2;
    }
    run_serve(bind_host, port_value as u16)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let code = if args.get(1).map(|arg| arg.as_str()) == Some("--serve") {
        run_serve_args(&args)
    } else {
        run_client(&args)
    };
    std::process::exit(code);
}

