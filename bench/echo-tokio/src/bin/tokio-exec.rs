//! Tokio peer executor shapes for `bench/run.sh --suite executor`.
//!
//! Usage:
//!   tokio-exec --shape <spawn-join|cross-worker-wake|channel|mutex|semaphore|timer>
//!              [--flavor current_thread|multi_thread] [--workers N] [--iterations N]
//!
//! Prints one line:
//!   peer|shape=<...>|flavor=<...>|workers=<N>|carriers=<N>|iterations=<N>|wallNs=<N>|nsPerOp=<N>

use std::process::ExitCode;
use std::time::{Duration, Instant};

use tokio::sync::{mpsc, oneshot, Mutex, Semaphore};

const SHAPES: [&str; 6] = [
    "spawn-join",
    "cross-worker-wake",
    "channel",
    "mutex",
    "semaphore",
    "timer",
];

fn usage() {
    eprintln!(
        "usage: tokio-exec --shape <spawn-join|cross-worker-wake|channel|mutex|semaphore|timer> [--flavor current_thread|multi_thread] [--workers N] [--iterations N]"
    );
}

struct Options {
    shape: String,
    flavor: String,
    workers: usize,
    iterations: usize,
}

fn parse_args(args: &[String]) -> Result<Options, String> {
    let mut shape: Option<String> = None;
    let mut flavor = String::from("multi_thread");
    let mut workers: usize = 1;
    let mut iterations: usize = 1000;
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        let mut take_value = |name: &str| -> Result<String, String> {
            index += 1;
            if index >= args.len() {
                return Err(format!("{} needs a value", name));
            }
            Ok(args[index].clone())
        };
        if arg == "--shape" {
            shape = Some(take_value("--shape")?);
        } else if let Some(value) = arg.strip_prefix("--shape=") {
            shape = Some(value.to_string());
        } else if arg == "--flavor" {
            flavor = take_value("--flavor")?;
        } else if let Some(value) = arg.strip_prefix("--flavor=") {
            flavor = value.to_string();
        } else if arg == "--workers" {
            let raw = take_value("--workers")?;
            workers = raw
                .parse::<usize>()
                .map_err(|_| format!("--workers must be an integer in 1..64, got {}", raw))?;
        } else if let Some(value) = arg.strip_prefix("--workers=") {
            workers = value
                .parse::<usize>()
                .map_err(|_| format!("--workers must be an integer in 1..64, got {}", value))?;
        } else if arg == "--iterations" {
            let raw = take_value("--iterations")?;
            iterations = raw
                .parse::<usize>()
                .map_err(|_| format!("--iterations must be a positive integer, got {}", raw))?;
        } else if let Some(value) = arg.strip_prefix("--iterations=") {
            iterations = value
                .parse::<usize>()
                .map_err(|_| format!("--iterations must be a positive integer, got {}", value))?;
        } else if arg.starts_with('-') {
            return Err(format!("unknown option '{}'", arg));
        } else {
            return Err(format!("unexpected argument '{}'", arg));
        }
        index += 1;
    }
    let shape = shape.ok_or_else(|| "--shape is required".to_string())?;
    if !SHAPES.contains(&shape.as_str()) {
        return Err(format!(
            "unknown shape '{}' (expected spawn-join, cross-worker-wake, channel, mutex, semaphore or timer)",
            shape
        ));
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
    if iterations < 1 {
        return Err(format!(
            "--iterations must be a positive integer, got {}",
            iterations
        ));
    }
    if flavor == "current_thread" && workers != 1 {
        return Err(format!(
            "current_thread requires --workers 1, got {}",
            workers
        ));
    }
    if shape == "cross-worker-wake" && (flavor != "multi_thread" || workers < 2) {
        return Err(
            "cross-worker-wake requires --flavor multi_thread and --workers >= 2".to_string(),
        );
    }
    Ok(Options {
        shape,
        flavor,
        workers,
        iterations,
    })
}

async fn run_shape(shape: &str, iterations: usize) -> Result<u64, String> {
    let start = Instant::now();
    match shape {
        "spawn-join" => {
            for _ in 0..iterations {
                let handle = tokio::spawn(async { 1u64 });
                let value = handle
                    .await
                    .map_err(|err| format!("spawn-join: join failed: {}", err))?;
                if value != 1 {
                    return Err(String::from("spawn-join: unexpected value"));
                }
            }
        }
        "cross-worker-wake" => {
            for _ in 0..iterations {
                let (tx, rx) = oneshot::channel::<u64>();
                let waiter = tokio::spawn(async move { rx.await });
                tokio::task::yield_now().await;
                let waker = tokio::spawn(async move {
                    let _ = tx.send(7u64);
                });
                waker
                    .await
                    .map_err(|err| format!("cross-worker-wake: waker join failed: {}", err))?;
                let value = waiter
                    .await
                    .map_err(|err| format!("cross-worker-wake: waiter join failed: {}", err))?
                    .map_err(|err| format!("cross-worker-wake: receive failed: {}", err))?;
                if value != 7 {
                    return Err(String::from("cross-worker-wake: unexpected value"));
                }
            }
        }
        "channel" => {
            let (tx, mut rx) = mpsc::channel::<u64>(1);
            for i in 0..iterations {
                tx.send(i as u64)
                    .await
                    .map_err(|_| String::from("channel: send failed"))?;
                let got = rx
                    .recv()
                    .await
                    .ok_or_else(|| String::from("channel: receive returned none"))?;
                if got != i as u64 {
                    return Err(format!("channel: received {}, expected {}", got, i));
                }
            }
        }
        "mutex" => {
            let mutex = Mutex::new(0u64);
            for _ in 0..iterations {
                let mut guard = mutex.lock().await;
                *guard += 1;
            }
            let value = *mutex.lock().await;
            if value != iterations as u64 {
                return Err(String::from("mutex: counter mismatch"));
            }
        }
        "semaphore" => {
            let semaphore = Semaphore::new(1);
            for _ in 0..iterations {
                let permit = semaphore
                    .acquire()
                    .await
                    .map_err(|_| String::from("semaphore: acquire failed"))?;
                drop(permit);
            }
            if semaphore.available_permits() != 1 {
                return Err(String::from("semaphore: permit not returned"));
            }
        }
        "timer" => {
            for _ in 0..iterations {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        }
        _ => return Err(format!("unknown shape '{}'", shape)),
    }
    Ok(start.elapsed().as_nanos() as u64)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(|arg| arg.as_str()) == Some("--help")
        || args.first().map(|arg| arg.as_str()) == Some("-h")
    {
        usage();
        return ExitCode::SUCCESS;
    }
    let options = match parse_args(&args) {
        Ok(options) => options,
        Err(err) => {
            eprintln!("tokio-exec: {}", err);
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
            eprintln!("tokio-exec: runtime start failed: {}", err);
            return ExitCode::from(1);
        }
    };
    let wall_ns = match runtime.block_on(run_shape(&options.shape, options.iterations)) {
        Ok(wall_ns) => wall_ns,
        Err(err) => {
            eprintln!("tokio-exec: {}", err);
            return ExitCode::from(1);
        }
    };
    let ns_per_op = wall_ns / options.iterations as u64;
    println!(
        "peer|shape={}|flavor={}|workers={}|carriers={}|iterations={}|wallNs={}|nsPerOp={}",
        options.shape,
        options.flavor,
        options.workers,
        options.workers,
        options.iterations,
        wall_ns,
        ns_per_op
    );
    ExitCode::SUCCESS
}
