//! Tokio echo peer for the benchmark instrument.
//!
//! Wire behavior matches `bench/echo-node.js` and the LeanIn `defuncEcho` server: every received
//! chunk is written back identically; on the client's half-close (read returning 0 bytes) the
//! server shuts down its write side; each connection is served by its own task.
//!
//! Usage: echo-tokio [--flavor current_thread|multi_thread] [--workers N] <port> [bind-host]
//!        echo-tokio --version

use std::process::ExitCode;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const VERSION_LINE: &str = "echo-tokio 0.1.0 (tokio 1.54.2)";

fn usage() {
    eprintln!("usage: echo-tokio [--flavor current_thread|multi_thread] [--workers N] <port> [bind-host]");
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

struct Options {
    flavor: String,
    workers: usize,
    port: u16,
    bind_host: String,
}

fn parse_args(args: &[String]) -> Result<Options, String> {
    let mut flavor = String::from("multi_thread");
    let mut workers: usize = 1;
    let mut positional: Vec<String> = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        if arg == "--flavor" {
            index += 1;
            if index >= args.len() {
                return Err("--flavor needs a value".to_string());
            }
            flavor = args[index].clone();
        } else if let Some(value) = arg.strip_prefix("--flavor=") {
            flavor = value.to_string();
        } else if arg == "--workers" {
            index += 1;
            if index >= args.len() {
                return Err("--workers needs a value".to_string());
            }
            workers = args[index]
                .parse::<usize>()
                .map_err(|_| format!("--workers must be an integer in 1..64, got {}", args[index]))?;
        } else if let Some(value) = arg.strip_prefix("--workers=") {
            workers = value
                .parse::<usize>()
                .map_err(|_| format!("--workers must be an integer in 1..64, got {}", value))?;
        } else if arg.starts_with('-') {
            return Err(format!("unknown option '{}'", arg));
        } else {
            positional.push(arg.to_string());
        }
        index += 1;
    }
    if positional.is_empty() || positional.len() > 2 {
        return Err("expected <port> [bind-host]".to_string());
    }
    let port = match positional[0].parse::<u16>() {
        Ok(value) if value >= 1 => value,
        _ => return Err(format!("invalid port '{}'", positional[0])),
    };
    let bind_host = positional
        .get(1)
        .cloned()
        .unwrap_or_else(|| String::from("127.0.0.1"));
    if bind_host.is_empty() {
        return Err("bind-host must be nonempty".to_string());
    }
    if flavor != "current_thread" && flavor != "multi_thread" {
        return Err(format!(
            "unknown flavor '{}' (expected current_thread or multi_thread)",
            flavor
        ));
    }
    if workers < 1 || workers > 64 {
        return Err(format!("--workers must be in 1..64, got {}", workers));
    }
    if flavor == "current_thread" && workers != 1 {
        return Err(format!(
            "current_thread requires --workers 1, got {}",
            workers
        ));
    }
    Ok(Options {
        flavor,
        workers,
        port,
        bind_host,
    })
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(|arg| arg.as_str()) == Some("--version") {
        println!("{}", VERSION_LINE);
        return ExitCode::SUCCESS;
    }
    if args.first().map(|arg| arg.as_str()) == Some("--help")
        || args.first().map(|arg| arg.as_str()) == Some("-h")
    {
        usage();
        return ExitCode::SUCCESS;
    }
    let options = match parse_args(&args) {
        Ok(options) => options,
        Err(err) => {
            eprintln!("echo-tokio: {}", err);
            usage();
            return ExitCode::from(2);
        }
    };
    let runtime = match if options.flavor == "current_thread" {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
    } else {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(options.workers)
            .enable_all()
            .build()
    } {
        Ok(runtime) => runtime,
        Err(err) => {
            eprintln!("echo-tokio: runtime start failed: {}", err);
            return ExitCode::from(1);
        }
    };
    runtime.block_on(serve(&options.bind_host, options.port))
}
