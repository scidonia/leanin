//! Tokio echo peer for the benchmark instrument.
//!
//! Wire behavior matches `bench/echo-node.js` and the LeanIn `defuncEcho` server: every received
//! chunk is written back identically; on the client's half-close (read returning 0 bytes) the
//! server shuts down its write side; each connection is served by its own task.
//!
//! Usage: echo-tokio <port> [bind-host]    (bind-host default 127.0.0.1)
//!        echo-tokio --version

use std::process::ExitCode;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const VERSION_LINE: &str = "echo-tokio 0.1.0 (tokio 1.54.2)";

fn usage() {
    eprintln!("usage: echo-tokio <port> [bind-host]");
}

async fn echo_connection(mut stream: TcpStream) -> std::io::Result<()> {
    let mut buffer = vec![0u8; 65536];
    loop {
        let count = stream.read(&mut buffer).await?;
        if count == 0 {
            stream.shutdown().await?;
            return Ok(());
        }
        stream.write_all(&buffer[..count]).await?;
    }
}

async fn serve(bind_host: &str, port: u16) -> ExitCode {
    let listener = match TcpListener::bind((bind_host, port)).await {
        Ok(listener) => listener,
        Err(err) => {
            eprintln!("echo-tokio: bind failed: {}", err);
            return ExitCode::from(1);
        }
    };
    loop {
        match listener.accept().await {
            Ok((stream, _addr)) => {
                tokio::spawn(async move {
                    if let Err(err) = echo_connection(stream).await {
                        eprintln!("echo-tokio: socket error: {}", err);
                    }
                });
            }
            Err(err) => {
                eprintln!("echo-tokio: accept error: {}", err);
                return ExitCode::from(1);
            }
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(|arg| arg.as_str()) == Some("--version") {
        println!("{}", VERSION_LINE);
        return ExitCode::SUCCESS;
    }
    if args.len() < 2 || args.len() > 3 {
        usage();
        return ExitCode::from(2);
    }
    let port = match args[1].parse::<u16>() {
        Ok(value) if value >= 1 => value,
        _ => {
            usage();
            return ExitCode::from(2);
        }
    };
    let bind_host = args
        .get(2)
        .map(|arg| arg.as_str())
        .unwrap_or("127.0.0.1");
    if bind_host.is_empty() {
        usage();
        return ExitCode::from(2);
    }
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(err) => {
            eprintln!("echo-tokio: runtime start failed: {}", err);
            return ExitCode::from(1);
        }
    };
    runtime.block_on(serve(bind_host, port))
}
