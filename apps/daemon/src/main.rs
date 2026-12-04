use std::{
    net::IpAddr,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
    time::Duration,
};

use clap::{Parser, Subcommand};
use reqwest::{Client, RequestBuilder};
use scribbleshot::{
    config::{Config, Paths},
    os,
    protocol::{DocSummary, valid_id},
    server::{AppState, router},
};
use tokio::{net::TcpListener, task::JoinSet};

#[derive(Parser)]
#[command(version, about = "ScribbleShot desktop daemon and image commands")]
struct Cli {
    /// Override the port in config.json (default: 7717).
    #[arg(long, global = true)]
    port: Option<u16>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Serve on loopback and Tailscale; explicit addresses replace those defaults.
    Serve {
        #[arg(long)]
        listen: Vec<IpAddr>,
    },
    /// Open images in new shared sessions (the daemon must already be running).
    Open {
        #[arg(required = true)]
        files: Vec<PathBuf>,
    },
    /// Capture a region, window, or screen through the desktop's screenshot tool.
    Capture {
        #[arg(value_parser = ["region", "window", "screen"])]
        mode: String,
        #[arg(long, default_value_t = 0, value_parser = clap::value_parser!(u64).range(0..=60))]
        delay: u64,
        #[arg(long)]
        pointer: bool,
    },
    /// Open the desktop clipboard image as a new session.
    Paste,
    /// Issue a single-use pairing code, valid for five minutes.
    Pair,
    /// Show connected editors.
    Status,
    /// List open sessions and their document IDs.
    List,
    /// Save a flattened PNG without closing its editable session.
    Export { doc_id: String, output: PathBuf },
    /// Report local capture, clipboard, and Tailscale prerequisites.
    Doctor,
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "info".into()))
        .with_writer(std::io::stderr)
        .init();
    if let Err(error) = run(Cli::parse()).await {
        eprintln!("scribbleshot: {error}");
        std::process::exit(1);
    }
}

async fn run(cli: Cli) -> Result<(), String> {
    if matches!(cli.command, Command::Doctor) {
        print!("{}", os::doctor());
        return Ok(());
    }
    let paths = Paths::from_env();
    let mut config = Config::load(&paths)?;
    if let Some(port) = cli.port {
        config.port = port;
    }
    if let Command::Serve { listen } = cli.command {
        return serve(paths, config, listen).await;
    }

    // Only the local daemon is a CLI target. Never put its token in argv, URLs, or logs.
    let token = std::fs::read_to_string(paths.local_token())
        .map_err(|_| "no local token; start `scribbleshot serve` first".to_owned())?;
    let client = Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(120))
        .build()
        .map_err(|e| e.to_string())?;
    let base = format!("http://127.0.0.1:{}", config.port);
    let authorize = |request: RequestBuilder| request.bearer_auth(token.trim());
    let request = match cli.command {
        Command::Open { files } => {
            for file in files {
                let bytes = std::fs::read(&file).map_err(|e| format!("{}: {e}", file.display()))?;
                let title = file.file_name().unwrap_or_default().to_string_lossy();
                let body = response(
                    authorize(client.post(format!("{base}/v1/docs")))
                        .query(&[("title", title.as_ref())])
                        .header("Content-Type", "application/octet-stream")
                        .body(bytes),
                )
                .await?;
                let doc: DocSummary = serde_json::from_slice(&body).map_err(|e| e.to_string())?;
                println!("{}\t{}", doc.id, doc.title);
            }
            return Ok(());
        }
        Command::Capture { mode, delay, pointer } => client.post(format!("{base}/v1/capture")).query(&[
            ("mode", mode),
            ("delay", delay.to_string()),
            ("pointer", pointer.to_string()),
        ]),
        Command::Paste => client.post(format!("{base}/v1/docs/from-clipboard")),
        Command::Pair => client.post(format!("{base}/v1/pairing-codes")),
        Command::Status => client.get(format!("{base}/v1/status")),
        Command::List => client.get(format!("{base}/v1/docs")),
        Command::Export { doc_id, output } => {
            if !valid_id(&doc_id) {
                return Err("invalid document ID".into());
            }
            let png = response(authorize(client.get(format!("{base}/v1/docs/{doc_id}/export.png")))).await?;
            std::fs::write(&output, png).map_err(|e| format!("{}: {e}", output.display()))?;
            println!("{}", output.display());
            return Ok(());
        }
        Command::Serve { .. } | Command::Doctor => unreachable!(),
    };
    let body = response(authorize(request)).await?;
    let value: serde_json::Value = serde_json::from_slice(&body).map_err(|e| e.to_string())?;
    println!("{}", serde_json::to_string_pretty(&value).unwrap());
    Ok(())
}

async fn response(request: RequestBuilder) -> Result<Vec<u8>, String> {
    let response = request.send().await.map_err(|e| format!("cannot reach the local daemon: {e}"))?;
    let status = response.status();
    let body = response.bytes().await.map_err(|e| e.to_string())?;
    if !status.is_success() {
        return Err(format!("{status}: {}", String::from_utf8_lossy(&body)));
    }
    Ok(body.to_vec())
}

async fn serve(paths: Paths, config: Config, mut listen: Vec<IpAddr>) -> Result<(), String> {
    if listen.is_empty() {
        listen = config
            .listen
            .iter()
            .map(|s| s.parse().map_err(|e| format!("invalid listen address {s}: {e}")))
            .collect::<Result<_, _>>()?;
    }
    if listen.is_empty() {
        listen.push(IpAddr::from([127, 0, 0, 1]));
        if let Some(tailscale) = os::tailscale_ipv4() {
            listen.push(tailscale);
        } else {
            tracing::warn!("Tailscale address unavailable; accepting local connections only");
        }
    }
    listen.sort();
    listen.dedup();
    let mut listeners = Vec::new();
    for ip in listen {
        listeners.push(
            TcpListener::bind((ip, config.port)).await.map_err(|e| format!("listen on {ip}:{}: {e}", config.port))?,
        );
    }
    // A second daemon on a different port must not become another authority for the same files.
    std::fs::create_dir_all(&paths.data_dir).map_err(|e| e.to_string())?;
    std::fs::set_permissions(&paths.data_dir, std::fs::Permissions::from_mode(0o700)).map_err(|e| e.to_string())?;
    let store_lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(paths.data_dir.join("daemon.lock"))
        .map_err(|e| e.to_string())?;
    store_lock.try_lock().map_err(|e| format!("document store is already in use or cannot be locked: {e}"))?;
    let state = AppState::new(paths, config).map_err(|e| e.to_string())?;
    let mut servers = JoinSet::new();
    let (shutdown, _) = tokio::sync::watch::channel(false);
    for listener in listeners {
        tracing::info!(address = %listener.local_addr().map_err(|e| e.to_string())?, "listening");
        let app = router(state.clone());
        let mut stop = shutdown.subscribe();
        servers.spawn(async move {
            axum::serve(listener, app)
                .with_graceful_shutdown(async move {
                    let _ = stop.changed().await;
                })
                .await
        });
    }
    tokio::select! {
        result = tokio::signal::ctrl_c() => result.map_err(|e| e.to_string())?,
        result = servers.join_next() => return Err(format!("server stopped: {result:?}")),
    }
    let _ = shutdown.send(true);
    while let Some(result) = servers.join_next().await {
        result.map_err(|e| e.to_string())?.map_err(|e| e.to_string())?;
    }
    Ok(())
}
