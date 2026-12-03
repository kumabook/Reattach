mod activity;
mod api;
mod apns;
mod attention;
mod auth;
mod init;
mod lan;
mod noise;
mod relay;
mod codex_attention;
mod notification_content;
mod permission_prompt;
mod tmux;
mod widget_push;

use std::sync::Arc;

use apns::{ApnsConfig, ApnsService};
use auth::{AuthService, SharedAuthService};
use axum::{
    extract::{Request, State},
    http::StatusCode,
    middleware::{self, Next},
    response::Response,
    routing::{delete, get, post},
    Router,
};
use clap::{Parser, Subcommand};
use tracing_subscriber::{layer::SubscriberExt, util::SubscriberInitExt};

const DEFAULT_PORT: u16 = 8787;
const DEFAULT_BIND_ADDR: &str = "127.0.0.1";
const HOOK_NOTIFY_COMMAND: &str = "reattachd notify";
const CODEX_NOTIFY_LINE: &str = "notify = [\"reattachd\", \"notify\"]";

#[derive(Parser)]
#[command(name = "reattachd")]
#[command(version)]
#[command(about = "Remote control daemon for tmux sessions")]
struct Cli {
    #[command(subcommand)]
    command: Option<Commands>,

    /// Path to TLS certificate file (PEM format)
    #[arg(long, global = true)]
    tls_cert: Option<String>,

    /// Path to TLS private key file (PEM format)
    #[arg(long, global = true)]
    tls_key: Option<String>,

    /// Auto-detect Tailscale hostname and generate TLS certs
    #[arg(long, global = true)]
    tailscale: bool,
}

#[derive(Subcommand)]
enum Commands {
    /// Set up reattachd on this computer: connection, background service, agent hooks, and pairing
    Init {
        /// HTTPS URL your phone uses to reach this computer (Cloudflare Tunnel or another proxy).
        /// Tailscale is detected automatically when omitted.
        #[arg(long)]
        url: Option<String>,
        /// Connect through Reattach Anywhere (subscription in the app): no VPN, domain, or
        /// inbound connection needed, and traffic is end-to-end encrypted.
        #[arg(long, conflicts_with_all = ["url", "relay"])]
        anywhere: bool,
        /// Like --anywhere, but through your own relay at this wss:// URL (see relay/README.md)
        #[arg(long, conflicts_with = "url")]
        relay: Option<String>,
        /// Connect only from the same Wi-Fi: your phone reaches this computer directly,
        /// end-to-end encrypted, with nothing else to set up.
        #[arg(long, conflicts_with_all = ["url", "relay", "anywhere"])]
        lan: bool,
        /// Do not install the background service
        #[arg(long)]
        no_service: bool,
        /// Do not install Claude Code / Codex notification hooks
        #[arg(long)]
        no_hooks: bool,
        /// Answer yes to every question
        #[arg(short, long)]
        yes: bool,
    },
    /// Start setup mode to register a new device
    Setup {
        /// External URL for the server (e.g., https://your-server.example.com).
        /// Auto-detected when --tailscale is used.
        #[arg(long)]
        url: Option<String>,
        /// Create a reusable token that can be used multiple times
        #[arg(long)]
        reusable: bool,
        /// Token expiration time (e.g., 10m, 1h, 1d, never). Default: 10m
        #[arg(long, default_value = "10m")]
        expires: String,
    },
    /// Manage registered devices
    Devices {
        #[command(subcommand)]
        action: Option<DeviceAction>,
    },
    /// Send a push notification to registered devices
    Notify {
        /// Agent event JSON payload. If omitted, JSON is read from stdin.
        #[arg(long)]
        from_agent_json: Option<String>,
        /// Agent event JSON payload (positional compatibility)
        agent_json: Option<String>,
        /// Manual notification body (debug override)
        #[arg(long)]
        body: Option<String>,
        /// Manual notification title (debug override)
        #[arg(short, long)]
        title: Option<String>,
        /// Tmux pane target (e.g., "dev:0.0"). Auto-detected if running inside tmux.
        #[arg(long)]
        target: Option<String>,
        /// Server port (default: 8787)
        #[arg(short, long, default_value = "8787")]
        port: u16,
        /// Print success output (default is silent)
        #[arg(short, long)]
        verbose: bool,
    },
    /// Report a permission lifecycle event from stdin (never approves requests)
    AgentEvent {
        #[arg(long, default_value = "8787")]
        port: u16,
    },
    /// Manage coding agent notification hooks
    Hooks {
        #[command(subcommand)]
        action: Option<HookAction>,
    },
}

#[derive(Subcommand)]
enum DeviceAction {
    /// List all registered devices
    List,
    /// Revoke a device by ID
    Revoke {
        /// Device ID to revoke
        id: String,
    },
}

#[derive(Subcommand)]
enum HookAction {
    /// Install Claude Code + Codex hooks
    Install,
    /// Uninstall Claude Code + Codex hooks
    Uninstall,
}

struct TailscaleInfo {
    hostname: String,
    ipv4: String,
}

fn parse_tailscale_info(json: &[u8]) -> Result<TailscaleInfo, String> {
    let value: serde_json::Value = serde_json::from_slice(json)
        .map_err(|e| format!("Failed to parse tailscale status JSON: {}", e))?;

    let hostname = value
        .pointer("/Self/DNSName")
        .and_then(|v| v.as_str())
        .ok_or("Could not find DNSName in tailscale status")?
        .trim_end_matches('.')
        .to_string();

    if hostname.is_empty() {
        return Err("Tailscale DNSName is empty".to_string());
    }

    let ipv4 = value
        .pointer("/Self/TailscaleIPs")
        .and_then(|v| v.as_array())
        .and_then(|ips| {
            ips.iter()
                .filter_map(|v| v.as_str())
                .find(|s| !s.contains(':'))
                .map(|s| s.to_string())
        })
        .ok_or("Could not find a Tailscale IPv4 address in tailscale status")?;

    Ok(TailscaleInfo { hostname, ipv4 })
}

// The Mac App Store build of Tailscale does not put its CLI on PATH.
fn tailscale_command() -> std::path::PathBuf {
    const MAC_APP_CLI: &str = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
    let on_path = std::env::var_os("PATH")
        .map(|paths| std::env::split_paths(&paths).any(|dir| dir.join("tailscale").is_file()))
        .unwrap_or(false);
    if !on_path && std::path::Path::new(MAC_APP_CLI).is_file() {
        MAC_APP_CLI.into()
    } else {
        "tailscale".into()
    }
}

fn get_tailscale_info() -> Result<TailscaleInfo, String> {
    let output = std::process::Command::new(tailscale_command())
        .args(["status", "--json"])
        .output()
        .map_err(|e| format!("Failed to run 'tailscale status': {}", e))?;

    if !output.status.success() {
        return Err("'tailscale status' failed. Is Tailscale running?".to_string());
    }

    parse_tailscale_info(&output.stdout)
}

const CERT_MIN_REMAINING_DAYS: i32 = 14;

fn cert_remaining_days(cert_path: &std::path::Path) -> Option<i32> {
    use openssl::asn1::Asn1Time;
    use openssl::x509::X509;

    let pem = std::fs::read(cert_path).ok()?;
    let cert = X509::from_pem(&pem).ok()?;
    let now = Asn1Time::days_from_now(0).ok()?;
    let diff = now.diff(cert.not_after()).ok()?;
    Some(diff.days)
}

#[cfg(unix)]
fn restrict_permissions(path: &std::path::Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    if let Err(e) = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)) {
        tracing::warn!("Failed to set permissions on {}: {}", path.display(), e);
    }
}

#[cfg(not(unix))]
fn restrict_permissions(_path: &std::path::Path, _mode: u32) {}

fn generate_tailscale_certs(
    hostname: &str,
    data_dir: &std::path::Path,
) -> Result<(String, String), String> {
    std::fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {}", e))?;
    restrict_permissions(data_dir, 0o700);

    let cert_path = data_dir.join(format!("{}.crt", hostname));
    let key_path = data_dir.join(format!("{}.key", hostname));

    let remaining = cert_remaining_days(&cert_path).filter(|_| key_path.exists());
    if let Some(days) = remaining {
        if days >= CERT_MIN_REMAINING_DAYS {
            tracing::info!(
                "Reusing existing TLS certificate (valid for {} more days)",
                days
            );
            restrict_permissions(&key_path, 0o600);
            return Ok((
                cert_path.to_string_lossy().to_string(),
                key_path.to_string_lossy().to_string(),
            ));
        }
        tracing::info!(
            "Existing TLS certificate expires in {} days; regenerating",
            days
        );
    }

    let status = std::process::Command::new(tailscale_command())
        .arg("cert")
        .arg("--cert-file")
        .arg(&cert_path)
        .arg("--key-file")
        .arg(&key_path)
        .arg(hostname)
        .status()
        .map_err(|e| format!("Failed to run 'tailscale cert': {}", e))?;

    if !status.success() {
        return Err(
            "'tailscale cert' failed. Make sure HTTPS is enabled in your Tailscale admin console."
                .to_string(),
        );
    }

    restrict_permissions(&key_path, 0o600);

    Ok((
        cert_path.to_string_lossy().to_string(),
        key_path.to_string_lossy().to_string(),
    ))
}

fn get_data_dir() -> std::path::PathBuf {
    std::env::var("REATTACHD_DATA_DIR")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|_| {
            dirs::data_local_dir()
                .unwrap_or_else(|| std::path::PathBuf::from("."))
                .join("reattachd")
        })
}

#[tokio::main]
async fn main() {
    let cli = Cli::parse();

    rustls::crypto::ring::default_provider()
        .install_default()
        .expect("Failed to install rustls ring crypto provider");

    tracing_subscriber::registry()
        .with(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "reattachd=debug".into()),
        )
        .with(tracing_subscriber::fmt::layer())
        .init();

    let data_dir = get_data_dir();

    let tailscale_info = if cli.tailscale {
        if cli.tls_cert.is_some() || cli.tls_key.is_some() {
            eprintln!("--tailscale cannot be combined with --tls-cert/--tls-key");
            std::process::exit(1);
        }
        match get_tailscale_info() {
            Ok(info) => Some(info),
            Err(e) => {
                eprintln!("{}", e);
                std::process::exit(1);
            }
        }
    } else {
        None
    };

    match cli.command {
        Some(Commands::Init {
            url,
            anywhere,
            relay,
            lan,
            no_service,
            no_hooks,
            yes,
        }) => {
            init::run(
                data_dir,
                init::InitOptions {
                    url,
                    relay: if anywhere {
                        Some(relay::ANYWHERE_URL.to_string())
                    } else {
                        relay
                    },
                    lan,
                    service: !no_service,
                    hooks: !no_hooks,
                    yes,
                },
            )
            .await;
        }
        Some(Commands::Setup {
            url,
            reusable,
            expires,
        }) => {
            let url = match (url, &tailscale_info) {
                (Some(u), _) => u,
                (None, Some(info)) => {
                    let port = std::env::var("REATTACHD_PORT")
                        .or_else(|_| std::env::var("PORT"))
                        .ok()
                        .and_then(|p| p.parse::<u16>().ok())
                        .unwrap_or(DEFAULT_PORT);
                    format!("https://{}:{}", info.hostname, port)
                }
                (None, None) if configured_pairing_url(&data_dir).is_some() => {
                    configured_pairing_url(&data_dir).unwrap()
                }
                (None, None) => {
                    eprintln!("--url is required (or use --tailscale to auto-detect)");
                    std::process::exit(1);
                }
            };
            run_setup_mode(data_dir, url, reusable, expires).await;
        }
        Some(Commands::Devices { action }) => {
            run_device_command(data_dir, action).await;
        }
        Some(Commands::Notify {
            from_agent_json,
            agent_json,
            body,
            title,
            target,
            port,
            verbose,
        }) => {
            run_notify_command(
                from_agent_json.or(agent_json),
                body,
                title,
                target,
                port,
                verbose,
            )
            .await;
        }
        Some(Commands::AgentEvent { port }) => {
            attention::run_hook(&data_dir, port).await;
        }
        Some(Commands::Hooks { action }) => {
            run_hooks_command(action);
        }
        None => {
            let tls_config = if let Some(ref info) = tailscale_info {
                match generate_tailscale_certs(&info.hostname, &data_dir) {
                    Ok(paths) => Some(paths),
                    Err(e) => {
                        eprintln!("{}", e);
                        std::process::exit(1);
                    }
                }
            } else {
                let tls_cert = cli
                    .tls_cert
                    .or_else(|| std::env::var("REATTACHD_TLS_CERT").ok());
                let tls_key = cli
                    .tls_key
                    .or_else(|| std::env::var("REATTACHD_TLS_KEY").ok());
                match (tls_cert, tls_key) {
                    (Some(cert), Some(key)) => Some((cert, key)),
                    (Some(_), None) | (None, Some(_)) => {
                        eprintln!("Both --tls-cert and --tls-key must be provided together");
                        std::process::exit(1);
                    }
                    (None, None) => None,
                }
            };
            run_daemon(data_dir, tls_config, tailscale_info).await;
        }
    }
}

fn parse_duration(s: &str) -> Option<chrono::Duration> {
    if s == "never" {
        return Some(chrono::Duration::days(365 * 100));
    }

    let s = s.trim();
    if s.is_empty() {
        return None;
    }

    let (num_str, unit) = s.split_at(s.len() - 1);
    let num: i64 = num_str.parse().ok()?;

    match unit {
        "m" => Some(chrono::Duration::minutes(num)),
        "h" => Some(chrono::Duration::hours(num)),
        "d" => Some(chrono::Duration::days(num)),
        _ => None,
    }
}

fn configured_port() -> u16 {
    std::env::var("REATTACHD_PORT")
        .or_else(|_| std::env::var("PORT"))
        .ok()
        .and_then(|p| p.parse::<u16>().ok())
        .unwrap_or(DEFAULT_PORT)
}

/// The URL `reattachd setup` pairs with when no --url is given. Data directories set up
/// before init saved the server URL still have the Reattach Anywhere or local network
/// setting, so the pairing URL is rebuilt from it.
fn configured_pairing_url(data_dir: &std::path::Path) -> Option<String> {
    if let Some(url) = init::saved_server_url(data_dir) {
        return Some(url);
    }
    if let Some(relay_url) = relay::configured_url(data_dir) {
        let identity = relay::load_or_create_identity(data_dir).ok()?;
        let key = noise::load_or_create_key(data_dir).ok()?;
        return Some(relay::pairing_url(&relay_url, &identity, &key.public));
    }
    if lan::configured(data_dir) {
        let key = noise::load_or_create_key(data_dir).ok()?;
        return Some(lan::pairing_url(&lan::host()?, lan::port(configured_port()), &key.public));
    }
    None
}

fn setup_url(url: &str, token: &str) -> String {
    named_setup_url(url, token, computer_name().as_deref())
}

/// Noise pairing URLs carry the computer's name, since the app would otherwise name every
/// Reattach Anywhere server after the relay's host.
fn named_setup_url(url: &str, token: &str, name: Option<&str>) -> String {
    let separator = if url.contains('?') { '&' } else { '?' };
    let mut setup = format!("{}{}setup_token={}", url, separator, token);
    if let (true, Some(name)) = (url.starts_with("ws://") || url.starts_with("wss://"), name) {
        setup.push_str(&format!("&name={}", init::percent_encode(name)));
    }
    setup
}

fn computer_name() -> Option<String> {
    let mut command = if cfg!(target_os = "macos") {
        let mut command = std::process::Command::new("scutil");
        command.args(["--get", "ComputerName"]);
        command
    } else {
        std::process::Command::new("hostname")
    };
    command
        .output()
        .ok()
        .filter(|out| out.status.success())
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .filter(|name| !name.is_empty())
}

fn print_setup_qr(setup_url: &str, token_note: &str) {
    use qrcode::QrCode;
    let code = QrCode::new(setup_url).expect("Failed to generate QR code");
    let qr_string = code
        .render::<char>()
        .quiet_zone(false)
        .module_dimensions(2, 1)
        .build();

    println!("\n  Scan this QR code with the Reattach iOS app:\n");
    println!("{}", qr_string);
    println!("\n  URL: {}", setup_url);
    println!("\n  Token: {}", token_note);
}

fn token_note_from_expires(expires: &str, reusable: bool) -> String {
    let mut notes = vec![];
    if reusable {
        notes.push("reusable".to_string());
    }
    if expires == "never" {
        notes.push("no expiration".to_string());
    } else {
        notes.push(format!("expires in {}", expires));
    }
    notes.join(", ")
}

async fn run_setup_mode(
    data_dir: std::path::PathBuf,
    url: String,
    reusable: bool,
    expires: String,
) {
    let duration = parse_duration(&expires).unwrap_or_else(|| {
        eprintln!("Invalid expiration format: {}. Using default 10m.", expires);
        chrono::Duration::minutes(10)
    });

    let auth_service = AuthService::new(data_dir.clone())
        .await
        .expect("Failed to initialize auth service");

    let setup_token = auth_service.generate_setup_token(reusable, duration).await;
    let setup_url = setup_url(&url, &setup_token);

    print_setup_qr(&setup_url, &token_note_from_expires(&expires, reusable));
    println!("  Make sure reattachd daemon is running.\n");
}

async fn run_device_command(data_dir: std::path::PathBuf, action: Option<DeviceAction>) {
    let auth_service = AuthService::new(data_dir)
        .await
        .expect("Failed to initialize auth service");

    match action {
        Some(DeviceAction::Revoke { id }) => {
            if auth_service.revoke_device(&id).await {
                println!("Device {} revoked successfully", id);
            } else {
                println!("Device {} not found", id);
            }
        }
        Some(DeviceAction::List) | None => {
            let devices = auth_service.list_devices().await;
            if devices.is_empty() {
                println!("No registered devices");
                println!("\nRun 'reattachd setup --url <URL>' to register a device");
            } else {
                println!("Registered devices:\n");
                for device in devices {
                    println!("  ID:          {}", device.id);
                    println!("  Name:        {}", device.name);
                    println!("  Registered:  {}", device.registered_at);
                    if let Some(last_seen) = device.last_seen_at {
                        println!("  Last seen:   {}", last_seen);
                    }
                    println!();
                }
            }
        }
    }
}

struct NotifyPayload {
    title: String,
    body: String,
    cwd: Option<String>,
    pane_target: Option<String>,
}

fn extract_last_assistant_message(transcript_path: &str) -> Option<String> {
    let content = std::fs::read_to_string(transcript_path).ok()?;
    for line in content.lines().rev() {
        let value: serde_json::Value = serde_json::from_str(line).ok()?;
        let role = value.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if role != "assistant" {
            continue;
        }

        let texts = value
            .pointer("/message/content")
            .and_then(|v| v.as_array())
            .map(|items| {
                items
                    .iter()
                    .filter_map(|item| {
                        let t = item.get("type").and_then(|v| v.as_str())?;
                        if t != "text" {
                            return None;
                        }
                        item.get("text")
                            .and_then(|v| v.as_str())
                            .map(str::to_string)
                    })
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();

        if !texts.is_empty() {
            return Some(texts.join("\n"));
        }
    }
    None
}

fn parse_agent_notify_payload(input: &str) -> Result<Option<NotifyPayload>, String> {
    let value: serde_json::Value =
        serde_json::from_str(input).map_err(|e| format!("Invalid JSON input: {}", e))?;

    let event_type = value.get("type").and_then(|v| v.as_str());
    if let Some(t) = event_type {
        if t != "agent-turn-complete" {
            return Ok(None);
        }
    }

    let cwd = value
        .get("cwd")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .filter(|s| !s.is_empty());

    let mut title = if let Some(agent) = value.get("agent").and_then(|v| v.as_str()) {
        if !agent.is_empty() {
            agent.to_string()
        } else if event_type.is_some() {
            "Codex".to_string()
        } else {
            "Coding Agent".to_string()
        }
    } else if event_type.is_some() {
        "Codex".to_string()
    } else {
        "Coding Agent".to_string()
    };

    let mut body = value
        .get("last-assistant-message")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Waiting for input".to_string());

    if body == "Waiting for input" {
        if let Some(path) = value.get("transcript_path").and_then(|v| v.as_str()) {
            if !path.is_empty() {
                if let Some(last) = extract_last_assistant_message(path) {
                    body = last;
                }
            }
        }
    }

    if notification_content::is_background_generation(&body) {
        return Ok(None);
    }

    if let Some(ref c) = cwd {
        if let Some(dir_name) = std::path::Path::new(c).file_name().and_then(|v| v.to_str()) {
            title = dir_name.to_string();
        }
    }

    Ok(Some(NotifyPayload {
        title,
        body,
        cwd,
        pane_target: None,
    }))
}

fn auto_detect_tmux_target_from_env() -> Option<String> {
    let tmux_pane = std::env::var("TMUX_PANE").ok()?;
    let output = std::process::Command::new("tmux")
        .args([
            "display-message",
            "-p",
            "-t",
            &tmux_pane,
            "#{session_name}:#{window_index}.#{pane_index}",
        ])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    String::from_utf8(output.stdout)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn auto_detect_tmux_target_from_cwd(cwd: &str) -> Option<String> {
    let output = std::process::Command::new("tmux")
        .args([
            "list-panes",
            "-a",
            "-F",
            "#{session_name}:#{window_index}.#{pane_index}:#{pane_current_path}",
        ])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }

    let out = String::from_utf8(output.stdout).ok()?;
    out.lines().find_map(|line| {
        line.rfind(':').and_then(|idx| {
            let (target, path_part) = line.split_at(idx);
            let path = path_part.strip_prefix(':').unwrap_or(path_part);
            if path == cwd {
                Some(target.to_string())
            } else {
                None
            }
        })
    })
}

fn title_for_target_and_cwd(target: &str, cwd: Option<&str>) -> String {
    if let Some(c) = cwd {
        if let Some(dir_name) = std::path::Path::new(c).file_name().and_then(|v| v.to_str()) {
            let session_window = target.split('.').next().unwrap_or(target);
            return format!("{} · {}", session_window, dir_name);
        }
    }
    target.to_string()
}

fn read_stdin_if_available() -> Option<String> {
    use std::io::IsTerminal;
    use std::io::Read;

    if std::io::stdin().is_terminal() {
        return None;
    }

    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_ok() {
        let trimmed = input.trim().to_string();
        if !trimmed.is_empty() {
            return Some(trimmed);
        }
    }
    None
}

fn run_hooks_command(action: Option<HookAction>) {
    match action.unwrap_or(HookAction::Install) {
        HookAction::Install => {
            install_claude_hooks();
            install_codex_hooks();
        }
        HookAction::Uninstall => {
            uninstall_claude_hooks();
            uninstall_codex_hooks();
        }
    }
}

fn home_file(path: &str) -> Option<std::path::PathBuf> {
    let mut home = dirs::home_dir()?;
    home.push(path);
    Some(home)
}

fn ensure_claude_event_hook(
    hooks_obj: &mut serde_json::Map<String, serde_json::Value>,
    event_name: &str,
    matcher: &str,
) {
    let event = hooks_obj
        .entry(event_name.to_string())
        .or_insert_with(|| serde_json::json!([]));
    if !event.is_array() {
        *event = serde_json::json!([]);
    }
    let event_arr = event.as_array_mut().expect("array expected");

    let has_entry = event_arr.iter().any(|entry| {
        entry.get("matcher").and_then(|v| v.as_str()) == Some(matcher)
            && entry
                .get("hooks")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter().any(|h| {
                        h.get("type").and_then(|v| v.as_str()) == Some("command")
                            && h.get("command").and_then(|v| v.as_str())
                                == Some(HOOK_NOTIFY_COMMAND)
                    })
                })
                .unwrap_or(false)
    });

    if !has_entry {
        event_arr.push(serde_json::json!({
            "matcher": matcher,
            "hooks": [{
                "type": "command",
                "command": HOOK_NOTIFY_COMMAND,
                "timeout": 10
            }]
        }));
    }
}

fn prune_claude_event_hook(
    hooks_obj: &mut serde_json::Map<String, serde_json::Value>,
    event_name: &str,
) {
    let Some(event) = hooks_obj.get_mut(event_name) else {
        return;
    };
    let Some(event_arr) = event.as_array_mut() else {
        return;
    };

    event_arr.retain(|entry| {
        let has_reattach = entry
            .get("hooks")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter().any(|h| {
                    h.get("type").and_then(|v| v.as_str()) == Some("command")
                        && h.get("command").and_then(|v| v.as_str()) == Some(HOOK_NOTIFY_COMMAND)
                })
            })
            .unwrap_or(false);
        !has_reattach
    });
}

fn install_claude_hooks() {
    let claude_file = match home_file(".claude/settings.json") {
        Some(p) => p,
        None => {
            eprintln!("Failed to resolve home directory for Claude settings");
            return;
        }
    };
    if let Some(dir) = claude_file.parent() {
        if let Err(e) = std::fs::create_dir_all(dir) {
            eprintln!("Failed to create {}: {}", dir.display(), e);
            return;
        }
    }

    let mut root: serde_json::Value = if claude_file.exists() {
        match std::fs::read_to_string(&claude_file)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
        {
            Some(v) => v,
            None => serde_json::json!({}),
        }
    } else {
        serde_json::json!({})
    };

    if !root.is_object() {
        root = serde_json::json!({});
    }
    let root_obj = root.as_object_mut().expect("object expected");
    let hooks = root_obj
        .entry("hooks")
        .or_insert_with(|| serde_json::json!({}));
    if !hooks.is_object() {
        *hooks = serde_json::json!({});
    }
    let hooks_obj = hooks.as_object_mut().expect("object expected");
    ensure_claude_event_hook(hooks_obj, "Stop", "");
    ensure_claude_event_hook(hooks_obj, "Notification", "permission_prompt");

    match serde_json::to_string_pretty(&root)
        .ok()
        .and_then(|s| std::fs::write(&claude_file, format!("{}\n", s)).ok())
    {
        Some(_) => println!("Updated {}", claude_file.display()),
        None => eprintln!("Failed to write {}", claude_file.display()),
    }
}

fn uninstall_claude_hooks() {
    let claude_file = match home_file(".claude/settings.json") {
        Some(p) => p,
        None => {
            eprintln!("Failed to resolve home directory for Claude settings");
            return;
        }
    };
    if !claude_file.exists() {
        println!("No Claude settings file found");
        return;
    }

    let mut root: serde_json::Value = match std::fs::read_to_string(&claude_file)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
    {
        Some(v) => v,
        None => {
            eprintln!("Failed to parse {}", claude_file.display());
            return;
        }
    };
    if let Some(hooks) = root.get_mut("hooks").and_then(|v| v.as_object_mut()) {
        prune_claude_event_hook(hooks, "Stop");
        prune_claude_event_hook(hooks, "Notification");
    }

    match serde_json::to_string_pretty(&root)
        .ok()
        .and_then(|s| std::fs::write(&claude_file, format!("{}\n", s)).ok())
    {
        Some(_) => println!("Updated {}", claude_file.display()),
        None => eprintln!("Failed to write {}", claude_file.display()),
    }
}

fn install_codex_hooks() {
    let codex_file = match home_file(".codex/config.toml") {
        Some(p) => p,
        None => {
            eprintln!("Failed to resolve home directory for Codex config");
            return;
        }
    };
    if let Some(dir) = codex_file.parent() {
        if let Err(e) = std::fs::create_dir_all(dir) {
            eprintln!("Failed to create {}: {}", dir.display(), e);
            return;
        }
    }
    let existing = std::fs::read_to_string(&codex_file).unwrap_or_default();
    let has_other_notify = existing.lines().any(|line| {
        let t = line.trim();
        t.starts_with("notify =") && t != CODEX_NOTIFY_LINE
    });
    if has_other_notify {
        println!(
            "Skipped Codex update: notify is already configured in {}",
            codex_file.display()
        );
        println!("Add Reattach manually if needed: {}", CODEX_NOTIFY_LINE);
        return;
    }

    let filtered: Vec<&str> = existing
        .lines()
        .filter(|line| {
            let t = line.trim();
            t != "# Reattach push notification hook" && t != CODEX_NOTIFY_LINE
        })
        .collect();
    let mut out = format!("# Reattach push notification hook\n{}\n", CODEX_NOTIFY_LINE);
    if !filtered.is_empty() {
        out.push('\n');
        out.push_str(&filtered.join("\n"));
        out.push('\n');
    }
    match std::fs::write(&codex_file, out) {
        Ok(_) => println!("Updated {}", codex_file.display()),
        Err(e) => eprintln!("Failed to write {}: {}", codex_file.display(), e),
    }
}

fn uninstall_codex_hooks() {
    let codex_file = match home_file(".codex/config.toml") {
        Some(p) => p,
        None => {
            eprintln!("Failed to resolve home directory for Codex config");
            return;
        }
    };
    if !codex_file.exists() {
        println!("No Codex config file found");
        return;
    }
    let existing = std::fs::read_to_string(&codex_file).unwrap_or_default();
    let filtered: Vec<&str> = existing
        .lines()
        .filter(|line| {
            let t = line.trim();
            t != "# Reattach push notification hook" && t != CODEX_NOTIFY_LINE
        })
        .collect();
    let mut out = filtered.join("\n");
    if !out.is_empty() {
        out.push('\n');
    }
    match std::fs::write(&codex_file, out) {
        Ok(_) => println!("Updated {}", codex_file.display()),
        Err(e) => eprintln!("Failed to write {}: {}", codex_file.display(), e),
    }
}

async fn run_notify_command(
    from_agent_json: Option<String>,
    body: Option<String>,
    title: Option<String>,
    target: Option<String>,
    port: u16,
    verbose: bool,
) {
    use serde_json::json;

    let mut payload = if body.is_some() || title.is_some() {
        NotifyPayload {
            title: title.unwrap_or_else(|| "Reattach".to_string()),
            body: body.unwrap_or_else(|| "Notification".to_string()),
            cwd: None,
            pane_target: None,
        }
    } else {
        let input = from_agent_json.or_else(read_stdin_if_available).unwrap_or_else(|| {
            eprintln!("No input provided.");
            eprintln!(
                "Use --from-agent-json '<json>' or pipe JSON via stdin, or pass --body/--title for debug."
            );
            std::process::exit(2);
        });

        match parse_agent_notify_payload(&input) {
            Ok(Some(p)) => p,
            Ok(None) => {
                // Non-target event type; skip as success.
                return;
            }
            Err(e) => {
                eprintln!("{}", e);
                std::process::exit(2);
            }
        }
    };

    let pane_target = target
        .or(payload.pane_target.clone())
        .or_else(auto_detect_tmux_target_from_env)
        .or_else(|| {
            payload
                .cwd
                .as_deref()
                .and_then(auto_detect_tmux_target_from_cwd)
        });

    if let Some(ref t) = pane_target {
        payload.title = title_for_target_and_cwd(t, payload.cwd.as_deref());
    }

    let url = format!("http://localhost:{}/notify", port);
    let body = json!({
        "title": payload.title,
        "body": payload.body,
        "pane_target": pane_target,
    });

    let client = reqwest::Client::new();
    match client
        .post(&url)
        .header("Content-Type", "application/json")
        .json(&body)
        .send()
        .await
    {
        Ok(response) => {
            if response.status().is_success() {
                if verbose {
                    if let Some(ref t) = pane_target {
                        println!("Notification sent successfully (target: {})", t);
                    } else {
                        println!("Notification sent successfully");
                    }
                }
            } else {
                eprintln!("Failed to send notification: HTTP {}", response.status());
                std::process::exit(1);
            }
        }
        Err(e) => {
            eprintln!("Failed to connect to reattachd: {}", e);
            eprintln!("Make sure reattachd daemon is running on port {}", port);
            std::process::exit(1);
        }
    }
}

async fn run_daemon(
    data_dir: std::path::PathBuf,
    tls_config: Option<(String, String)>,
    tailscale_info: Option<TailscaleInfo>,
) {
    let auth_service = AuthService::new(data_dir.clone())
        .await
        .expect("Failed to initialize auth service");
    let auth_service = Arc::new(auth_service);

    if !auth_service.has_devices().await {
        if let Some(ref info) = tailscale_info {
            let port = std::env::var("REATTACHD_PORT")
                .or_else(|_| std::env::var("PORT"))
                .ok()
                .and_then(|p| p.parse::<u16>().ok())
                .unwrap_or(DEFAULT_PORT);
            let url = format!("https://{}:{}", info.hostname, port);
            let expires =
                std::env::var("REATTACHD_SETUP_EXPIRES").unwrap_or_else(|_| "10m".to_string());
            let duration = parse_duration(&expires).unwrap_or_else(|| {
                tracing::warn!("Invalid REATTACHD_SETUP_EXPIRES '{}', using 10m", expires);
                chrono::Duration::minutes(10)
            });
            let setup_token = auth_service.generate_setup_token(false, duration).await;
            let setup_url = setup_url(&url, &setup_token);
            print_setup_qr(&setup_url, &token_note_from_expires(&expires, false));
            println!();
        } else {
            tracing::warn!(
                "No devices registered. Run 'reattachd setup --url <URL>' to register a device."
            );
        }
        tracing::info!("Starting in open mode (no authentication required)");
    }

    let activity_service =
        activity::Service::new(&data_dir).expect("Failed to initialize pane activity");
    activity_service.clone().start();
    let apns_service = init_apns_service(data_dir.clone()).await;
    let attention_service = attention::Service::new(&data_dir, apns_service.clone())
        .expect("Failed to initialize agent event service");

    let auth_for_middleware = auth_service.clone();

    // Base routes with authentication
    attention::start_widget_monitor(
        attention_service.clone(),
        auth_service.clone(),
        activity_service.clone(),
    );

    let base_routes = Router::new()
        .route("/sessions", get(api::list_sessions))
        .route("/sessions", post(api::create_session))
        .route("/sessions/stream", get(api::stream_sessions))
        .route("/windows", post(api::create_window))
        .route("/panes/{target}", delete(api::delete_pane))
        .route("/panes/{target}/select", post(api::select_pane))
        .route("/panes/{target}/split", post(api::split_pane))
        .route("/panes/{target}/input", post(api::send_input))
        .route("/panes/{target}/escape", post(api::send_escape))
        .route("/panes/{target}/output", get(api::get_output))
        .route("/panes/{target}/stream", get(api::stream_pane))
        .layer(middleware::from_fn_with_state(
            auth_for_middleware,
            auth_middleware,
        ));

    let base_routes = base_routes
        .merge(
            Router::new()
                .route("/attention", get(attention::list))
                .route("/attention/prompts", get(attention::prompts))
                .route("/attention/respond", post(attention::respond))
                .with_state(attention_service.clone())
                .layer(middleware::from_fn_with_state(
                    auth_service.clone(),
                    auth_middleware,
                )),
        )
        .merge(
            Router::new()
                .route("/agent-events", post(attention::record))
                .with_state(attention_service),
        );

    let base_routes = base_routes.merge(
        Router::new()
            .route("/activity", get(activity::list))
            .route("/activity/read", post(activity::read))
            .with_state((activity_service, auth_service.clone())),
    );

    // Registration endpoint (no auth required)
    let register_routes = Router::new()
        .route("/register", post(api::register_with_setup_token))
        .with_state(auth_service.clone());

    let app = if let Some(apns) = apns_service {
        let devices_route = Router::new()
            .route("/devices", post(api::register_apns_device))
            .with_state((Arc::clone(&apns), auth_service.clone()))
            .layer(middleware::from_fn_with_state(
                auth_service.clone(),
                auth_middleware,
            ));
        let widget_route = Router::new()
            .route("/widget-devices", post(widget_push::register))
            .with_state((apns.clone(), auth_service.clone()));
        let notify_route = Router::new()
            .route("/notify", post(api::send_notification))
            .with_state((apns, auth_service.clone()));
        base_routes
            .merge(devices_route)
            .merge(widget_route)
            .merge(notify_route)
            .merge(register_routes)
    } else {
        base_routes.merge(register_routes)
    };

    let local_noise = std::env::var_os("REATTACHD_NOISE").is_some();
    let relay_url = relay::configured_url(&data_dir);
    let lan = lan::configured(&data_dir);
    let app = if local_noise || relay_url.is_some() || lan {
        let key = noise::load_or_create_key(&data_dir).expect("Failed to load the Noise key");
        tracing::info!(
            "Noise enabled (machine key {})",
            base64::Engine::encode(&base64::engine::general_purpose::STANDARD, &key.public)
        );
        let endpoint = noise::Endpoint::new(key, app.clone(), auth_service.clone());
        if let Some(relay_url) = relay_url {
            let identity =
                relay::load_or_create_identity(&data_dir).expect("Failed to load the Reattach Anywhere identity");
            tracing::info!(
                "Reattach Anywhere enabled: devices connect to {}",
                relay::device_url(&relay_url, &identity)
            );
            relay::spawn(relay_url, identity, endpoint.clone());
        }
        if lan {
            let addr = format!("0.0.0.0:{}", lan::port(configured_port()));
            let router = noise::router(endpoint.clone());
            tokio::spawn(async move {
                match tokio::net::TcpListener::bind(&addr).await {
                    Ok(listener) => {
                        tracing::info!("Local network pairing enabled on {}", addr);
                        if let Err(e) = axum::serve(listener, router).await {
                            tracing::warn!("Local network listener stopped: {}", e);
                        }
                    }
                    Err(e) => {
                        tracing::warn!("Could not listen on {} for the local network: {}", addr, e)
                    }
                }
            });
        }
        if local_noise {
            tracing::info!("Noise endpoint enabled at /noise");
            app.merge(noise::router(endpoint))
        } else {
            app
        }
    } else {
        app
    };

    let port = std::env::var("REATTACHD_PORT")
        .or_else(|_| std::env::var("PORT"))
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(DEFAULT_PORT);

    let default_bind: &str = match &tailscale_info {
        Some(info) => &info.ipv4,
        None => DEFAULT_BIND_ADDR,
    };
    let bind_addr =
        std::env::var("REATTACHD_BIND_ADDR").unwrap_or_else(|_| default_bind.to_string());
    let addr = format!("{}:{}", bind_addr, port);

    if let Some((cert_path, key_path)) = tls_config {
        tracing::info!("Starting reattachd with TLS on {}", addr);
        let rustls_config =
            axum_server::tls_rustls::RustlsConfig::from_pem_file(&cert_path, &key_path)
                .await
                .unwrap_or_else(|e| {
                    eprintln!("Failed to load TLS cert/key: {}", e);
                    std::process::exit(1);
                });
        let socket_addr: std::net::SocketAddr = addr.parse().unwrap_or_else(|e| {
            eprintln!("Invalid bind address {}: {}", addr, e);
            std::process::exit(1);
        });
        axum_server::bind_rustls(socket_addr, rustls_config)
            .serve(app.into_make_service())
            .await
            .unwrap();
    } else {
        tracing::info!("Starting reattachd on {}", addr);
        let listener = tokio::net::TcpListener::bind(&addr).await.unwrap();
        axum::serve(listener, app).await.unwrap();
    }
}

async fn auth_middleware(
    State(auth_service): State<SharedAuthService>,
    request: Request,
    next: Next,
) -> Result<Response, StatusCode> {
    // If no devices registered, allow all requests
    if !auth_service.has_devices().await {
        return Ok(next.run(request).await);
    }

    // Check Authorization header
    let auth_header = request
        .headers()
        .get("Authorization")
        .and_then(|v| v.to_str().ok());

    let token = match auth_header {
        Some(header) if header.starts_with("Bearer ") => &header[7..],
        _ => return Err(StatusCode::UNAUTHORIZED),
    };

    match auth_service.validate_device_token(token).await {
        Some(device) => {
            auth_service.update_last_seen(&device.id).await;
            Ok(next.run(request).await)
        }
        None => Err(StatusCode::UNAUTHORIZED),
    }
}

include!(concat!(env!("OUT_DIR"), "/apns_config.rs"));

const XOR_KEY: &[u8] = b"reattachd_obfuscation_key_2026";

fn xor_decode(hex_input: &str) -> Option<String> {
    let bytes: Vec<u8> = (0..hex_input.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex_input[i..i + 2], 16))
        .collect::<Result<Vec<u8>, _>>()
        .ok()?;

    let decoded: Vec<u8> = bytes
        .iter()
        .enumerate()
        .map(|(i, b)| b ^ XOR_KEY[i % XOR_KEY.len()])
        .collect();

    String::from_utf8(decoded).ok()
}

fn get_apns_config() -> Option<(String, String, String, String)> {
    let key_base64 = APNS_KEY_BASE64_OBFUSCATED
        .and_then(xor_decode)
        .or_else(|| std::env::var("APNS_KEY_BASE64").ok())?;
    let key_id = APNS_KEY_ID_OBFUSCATED
        .and_then(xor_decode)
        .or_else(|| std::env::var("APNS_KEY_ID").ok())?;
    let team_id = APNS_TEAM_ID_OBFUSCATED
        .and_then(xor_decode)
        .or_else(|| std::env::var("APNS_TEAM_ID").ok())?;
    let bundle_id = APNS_BUNDLE_ID_OBFUSCATED
        .and_then(xor_decode)
        .or_else(|| std::env::var("APNS_BUNDLE_ID").ok())?;

    Some((key_base64, key_id, team_id, bundle_id))
}

async fn init_apns_service(data_dir: std::path::PathBuf) -> Option<Arc<ApnsService>> {
    let (key_base64, key_id, team_id, bundle_id) = match get_apns_config() {
        Some(config) => config,
        None => {
            tracing::info!("APNs not configured");
            return None;
        }
    };

    use base64::{engine::general_purpose::STANDARD, Engine as _};
    let key = match STANDARD.decode(&key_base64) {
        Ok(bytes) => match String::from_utf8(bytes) {
            Ok(s) => s,
            Err(e) => {
                tracing::error!("Invalid UTF-8 in APNS key: {}", e);
                return None;
            }
        },
        Err(e) => {
            tracing::error!("Invalid base64 in APNS key: {}", e);
            return None;
        }
    };

    let apns_config = ApnsConfig {
        key,
        key_id,
        team_id,
        bundle_id,
        data_dir,
    };

    match ApnsService::new(apns_config).await {
        Ok(service) => {
            tracing::info!("APNs service initialized");
            Some(Arc::new(service))
        }
        Err(e) => {
            tracing::warn!("Failed to initialize APNs service: {:?}", e);
            None
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn setup_rebuilds_the_relay_pairing_url_without_a_saved_server_url() {
        let dir = std::env::temp_dir().join(format!("reattach-setup-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(configured_pairing_url(&dir), None);
        relay::save_url(&dir, Some("wss://relay.example")).unwrap();
        let url = configured_pairing_url(&dir).unwrap();
        let identity = relay::load_or_create_identity(&dir).unwrap();
        let key = noise::load_or_create_key(&dir).unwrap();
        assert_eq!(url, relay::pairing_url("wss://relay.example", &identity, &key.public));
        std::fs::remove_dir_all(dir).unwrap();
    }

    use super::*;

    #[test]
    fn background_completion_does_not_become_a_notification() {
        for body in [
            r#"{"exclude":[]}"#,
            r#"{"suggestions":[{"title":"候補"}]}"#,
            r#"{ "title": "xxxx" }"#,
        ] {
            let event = serde_json::json!({
                "type": "agent-turn-complete", "last-assistant-message": body
            });
            assert!(parse_agent_notify_payload(&event.to_string())
                .unwrap()
                .is_none());
        }
        let event = serde_json::json!({
            "type": "agent-turn-complete", "last-assistant-message": r#"{"result":"ok"}"#
        });
        let parsed = parse_agent_notify_payload(&event.to_string())
            .unwrap()
            .unwrap();
        assert_eq!(parsed.body, r#"{"result":"ok"}"#);
        let permission = serde_json::json!({"hook_event_name":"Notification", "notification_type":"permission_prompt"});
        assert!(parse_agent_notify_payload(&permission.to_string())
            .unwrap()
            .is_some());
    }

    #[test]
    fn parse_tailscale_info_strips_trailing_dot_and_picks_ipv4() {
        let json = br#"{
            "Self": {
                "DNSName": "host.tailnet.ts.net.",
                "TailscaleIPs": ["100.64.1.2", "fd7a:115c:a1e0::1"]
            }
        }"#;
        let info = parse_tailscale_info(json).expect("parse succeeds");
        assert_eq!(info.hostname, "host.tailnet.ts.net");
        assert_eq!(info.ipv4, "100.64.1.2");
    }

    #[test]
    fn parse_tailscale_info_picks_ipv4_when_ipv6_listed_first() {
        let json = br#"{
            "Self": {
                "DNSName": "host.tailnet.ts.net",
                "TailscaleIPs": ["fd7a:115c:a1e0::1", "100.64.1.2"]
            }
        }"#;
        let info = parse_tailscale_info(json).expect("parse succeeds");
        assert_eq!(info.ipv4, "100.64.1.2");
    }

    #[test]
    fn parse_tailscale_info_rejects_missing_dns_name() {
        let json = br#"{ "Self": { "TailscaleIPs": ["100.64.1.2"] } }"#;
        assert!(parse_tailscale_info(json).is_err());
    }

    #[test]
    fn parse_tailscale_info_rejects_empty_dns_name() {
        let json = br#"{ "Self": { "DNSName": "", "TailscaleIPs": ["100.64.1.2"] } }"#;
        assert!(parse_tailscale_info(json).is_err());
    }

    #[test]
    fn parse_tailscale_info_rejects_when_only_ipv6_present() {
        let json = br#"{
            "Self": {
                "DNSName": "host.tailnet.ts.net",
                "TailscaleIPs": ["fd7a:115c:a1e0::1"]
            }
        }"#;
        assert!(parse_tailscale_info(json).is_err());
    }

    #[test]
    fn parse_tailscale_info_rejects_missing_tailscale_ips() {
        let json = br#"{ "Self": { "DNSName": "host.tailnet.ts.net" } }"#;
        assert!(parse_tailscale_info(json).is_err());
    }

    #[test]
    fn parse_tailscale_info_rejects_invalid_json() {
        assert!(parse_tailscale_info(b"not json").is_err());
    }
}
