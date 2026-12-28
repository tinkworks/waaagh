//! `waaagh` — one binary for every face of waaagh.

mod backend;
mod cmd;
mod tlsargs;

use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(name = "waaagh", version, about = "waaagh: server, client, load generator")]
struct Cli {
    /// Log filter, e.g. `info`, `waaagh_server=debug` (also `RUST_LOG`).
    #[arg(long, global = true, env = "RUST_LOG", default_value = "info")]
    log: String,
    /// Log format: `text` (human) or `json` (one object per line).
    #[arg(long, global = true, env = "WAAAGH_LOG_FORMAT", default_value = "text")]
    log_format: waaagh_telemetry::LogFormat,
    /// Export traces over OTLP/HTTP to this collector (e.g. <http://localhost:4318>). Needs a build
    /// with `--features otel`.
    #[arg(long, global = true, env = "OTEL_EXPORTER_OTLP_ENDPOINT")]
    otlp_endpoint: Option<String>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run the server (HTTP/1.1 + HTTP/2, optional TLS).
    Serve(cmd::serve::Args),
    /// The local build scheduler: its daemon, and running a command in one of its grants.
    Build(cmd::build::Args),
    /// Make an HTTP request and print the response.
    Get(cmd::get::Args),
    /// Generate load against a URL and report throughput and latency percentiles.
    Loadgen(cmd::loadgen::Args),
    /// Write a self-signed development certificate and key.
    Cert(cmd::cert::Args),
    /// Schema migrations (golang-migrate compatible; `--fake` needs no database).
    Migrate(cmd::migrate::Args),
    /// Background jobs: enqueue, counts, run workers.
    #[command(subcommand)]
    Jobs(cmd::jobs::Command),
    /// Lane safety: judge an agent's shell command, or run one under the deletion guard.
    #[command(subcommand)]
    Lane(cmd::lane::Command),
    /// Local stack via docker compose: up, down, ps, logs, env.
    Devup(cmd::devup::Args),
    /// Generate a crate or an `waaagh` subcommand.
    Scaffold(cmd::scaffold::Args),
    /// Event-bus demo: synthetic producers with a live counter report.
    Inspect(cmd::inspect::Args),
}

fn main() -> anyhow::Result<()> {
    let cli = Cli::parse();
    // Before any logging: its stdout is the hook's answer, or the command's own.
    if let Command::Lane(c) = cli.command {
        return cmd::lane::run(c);
    }
    let telemetry = waaagh_telemetry::Config {
        filter: cli.log.clone(),
        format: cli.log_format,
        otlp_endpoint: cli.otlp_endpoint.clone(),
        service_name: "waaagh".into(),
    };

    // Synchronous commands skip building a runtime entirely (and never export traces).
    if matches!(cli.command, Command::Cert(_) | Command::Devup(_) | Command::Scaffold(_)) {
        let _guard = waaagh_telemetry::init(&waaagh_telemetry::Config { otlp_endpoint: None, ..telemetry })?;
        return match cli.command {
            Command::Cert(a) => cmd::cert::run(a),
            Command::Devup(a) => cmd::devup::run(a),
            Command::Scaffold(a) => cmd::scaffold::run(a),
            _ => unreachable!("matched above"),
        };
    }

    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
    rt.block_on(async move {
        // Inside the runtime: the OTLP exporter sends spans on it. The guard flushes on exit.
        let _guard = waaagh_telemetry::init(&telemetry)?;
        match cli.command {
            Command::Serve(a) => cmd::serve::run(a).await,
            Command::Get(a) => cmd::get::run(a).await,
            Command::Loadgen(a) => cmd::loadgen::run(a).await,
            Command::Migrate(a) => cmd::migrate::run(a).await,
            Command::Jobs(c) => cmd::jobs::run(c).await,
            Command::Inspect(a) => cmd::inspect::run(a).await,
            Command::Build(a) => {
                let code = cmd::build::run(a).await?;
                if code != 0 {
                    // The command's own code (or 69, 75, 2), as the scripts read it.
                    std::process::exit(code);
                }
                Ok(())
            }
            Command::Cert(_) | Command::Devup(_) | Command::Scaffold(_) | Command::Lane(_) => {
                unreachable!("handled above")
            }
        }
    })
}
