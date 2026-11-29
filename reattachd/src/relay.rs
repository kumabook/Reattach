//! Experimental client for Reattach Relay. reattachd keeps one outbound
//! WebSocket to the relay, which forwards each device connection as frames
//! `[kind u8][connection u32 BE][payload]`. Every connection runs its own Noise
//! session, so the relay only ever handles ciphertext.

use std::collections::HashMap;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::Duration;

use base64::{engine::general_purpose::URL_SAFE_NO_PAD as BASE64URL, Engine};
use futures_util::{SinkExt, StreamExt};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as Frame};

use crate::noise::Endpoint;

const OPEN: u8 = 0;
const DATA: u8 = 1;
const CLOSE: u8 = 2;
const HEADER_LEN: usize = 5;
const QUEUE_LEN: usize = 64;
const MAX_CONNECTIONS: usize = 32;
const PING_INTERVAL: Duration = Duration::from_secs(30);
const IDENTITY_FILE: &str = "relay_identity.json";
const URL_FILE: &str = "relay_url";

/// The relay `reattachd init --relay` chose; `REATTACHD_RELAY_URL` overrides it.
pub fn configured_url(data_dir: &Path) -> Option<String> {
    std::env::var("REATTACHD_RELAY_URL")
        .ok()
        .or_else(|| std::fs::read_to_string(data_dir.join(URL_FILE)).ok())
        .map(|url| url.trim().trim_end_matches('/').to_string())
        .filter(|url| !url.is_empty())
}

pub fn save_url(data_dir: &Path, relay_url: Option<&str>) -> io::Result<()> {
    let path = data_dir.join(URL_FILE);
    match relay_url {
        Some(url) => std::fs::write(path, url),
        None => match std::fs::remove_file(path) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        },
    }
}

pub fn validate_url(relay_url: &str) -> Result<String, String> {
    let url = relay_url.trim_end_matches('/');
    let local = ["ws://127.0.0.1", "ws://localhost"]
        .iter()
        .any(|prefix| url.starts_with(prefix));
    if url.starts_with("wss://") || local {
        Ok(url.to_string())
    } else {
        Err("--relay must start with wss://".into())
    }
}

/// What the pairing QR carries: where devices connect, plus the machine's Noise key,
/// which the relay never sees in the clear and devices use to authenticate this computer.
pub fn pairing_url(relay_url: &str, identity: &Identity, machine_key: &[u8]) -> String {
    format!("{}?key={}", device_url(relay_url, identity), BASE64URL.encode(machine_key))
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Identity {
    pub machine_id: String,
    token: String,
}

pub fn load_or_create_identity(data_dir: &Path) -> io::Result<Identity> {
    let path = data_dir.join(IDENTITY_FILE);
    match std::fs::read(&path) {
        Ok(bytes) => return serde_json::from_slice(&bytes).map_err(io::Error::other),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let random = |length: usize| {
        let mut bytes = vec![0; length];
        rand::thread_rng().fill_bytes(&mut bytes);
        BASE64URL.encode(bytes)
    };
    let identity = Identity {
        machine_id: random(16),
        token: random(32),
    };
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)?;
    file.write_all(&serde_json::to_vec(&identity)?)?;
    Ok(identity)
}

pub fn device_url(relay_url: &str, identity: &Identity) -> String {
    format!("{}/machines/{}/devices", relay_url.trim_end_matches('/'), identity.machine_id)
}

fn machine_url(relay_url: &str, identity: &Identity) -> String {
    format!("{}/machines/{}/connect", relay_url.trim_end_matches('/'), identity.machine_id)
}

pub fn spawn(relay_url: String, identity: Identity, endpoint: Endpoint) {
    tokio::spawn(async move {
        let mut backoff = Duration::from_secs(1);
        loop {
            match connect(&relay_url, &identity).await {
                Ok(socket) => {
                    tracing::info!("Connected to the relay");
                    backoff = Duration::from_secs(1);
                    run(socket, &endpoint).await;
                    tracing::warn!("Disconnected from the relay");
                }
                Err(error) => tracing::warn!("Relay connection failed: {}", error),
            }
            tokio::time::sleep(backoff).await;
            backoff = (backoff * 2).min(Duration::from_secs(60));
        }
    });
}

type RelaySocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn connect(relay_url: &str, identity: &Identity) -> Result<RelaySocket, String> {
    let mut request = machine_url(relay_url, identity)
        .into_client_request()
        .map_err(|error| error.to_string())?;
    request.headers_mut().insert(
        "Authorization",
        format!("Bearer {}", identity.token)
            .parse()
            .map_err(|_| "invalid token".to_string())?,
    );
    let (socket, _) = tokio_tungstenite::connect_async(request)
        .await
        .map_err(|error| error.to_string())?;
    Ok(socket)
}

fn frame(kind: u8, connection: u32, payload: &[u8]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(HEADER_LEN + payload.len());
    bytes.push(kind);
    bytes.extend_from_slice(&connection.to_be_bytes());
    bytes.extend_from_slice(payload);
    bytes
}

fn parse(bytes: &[u8]) -> Option<(u8, u32, &[u8])> {
    if bytes.len() < HEADER_LEN {
        return None;
    }
    let connection = u32::from_be_bytes(bytes[1..HEADER_LEN].try_into().ok()?);
    Some((bytes[0], connection, &bytes[HEADER_LEN..]))
}

async fn run<S>(socket: S, endpoint: &Endpoint)
where
    S: futures_util::Stream<Item = Result<Frame, tokio_tungstenite::tungstenite::Error>>
        + futures_util::Sink<Frame>
        + Unpin,
{
    let (mut sink, mut source) = socket.split();
    let (outgoing, mut queued) = mpsc::channel::<Vec<u8>>(QUEUE_LEN);
    let (ended, mut finished) = mpsc::unbounded_channel::<u32>();
    let mut connections: HashMap<u32, mpsc::Sender<Vec<u8>>> = HashMap::new();
    let mut ping = tokio::time::interval(PING_INTERVAL);
    ping.tick().await;

    loop {
        let reply = tokio::select! {
            message = source.next() => match message {
                Some(Ok(Frame::Binary(bytes))) => {
                    let Some((kind, connection, payload)) = parse(&bytes) else { continue };
                    match kind {
                        OPEN if connections.len() >= MAX_CONNECTIONS || connections.contains_key(&connection) => {
                            Some(frame(CLOSE, connection, &[]))
                        }
                        OPEN => {
                            let (inbound, inbox) = mpsc::channel(QUEUE_LEN);
                            connections.insert(connection, inbound);
                            tokio::spawn(session(endpoint.clone(), connection, inbox, outgoing.clone(), ended.clone()));
                            None
                        }
                        DATA => match connections.get(&connection).map(|inbound| inbound.try_send(payload.to_vec())) {
                            Some(Ok(())) => None,
                            Some(Err(_)) => {
                                connections.remove(&connection);
                                Some(frame(CLOSE, connection, &[]))
                            }
                            None => Some(frame(CLOSE, connection, &[])),
                        },
                        CLOSE => {
                            connections.remove(&connection);
                            None
                        }
                        _ => None,
                    }
                }
                Some(Ok(Frame::Close(_))) | Some(Err(_)) | None => break,
                Some(Ok(_)) => None,
            },
            Some(bytes) = queued.recv() => Some(bytes),
            Some(connection) = finished.recv() => {
                connections.remove(&connection).map(|_| frame(CLOSE, connection, &[]))
            }
            _ = ping.tick() => {
                if sink.send(Frame::Ping(Vec::new().into())).await.is_err() {
                    break;
                }
                None
            }
        };
        if let Some(bytes) = reply {
            if sink.send(Frame::Binary(bytes.into())).await.is_err() {
                break;
            }
        }
    }
}

async fn session(
    endpoint: Endpoint,
    connection: u32,
    inbox: mpsc::Receiver<Vec<u8>>,
    outgoing: mpsc::Sender<Vec<u8>>,
    ended: mpsc::UnboundedSender<u32>,
) {
    let (outbound, mut outbox) = mpsc::channel::<Vec<u8>>(QUEUE_LEN);
    let forward = async {
        while let Some(payload) = outbox.recv().await {
            if outgoing.send(frame(DATA, connection, &payload)).await.is_err() {
                break;
            }
        }
    };
    tokio::join!(endpoint.serve(inbox, outbound), forward);
    let _ = ended.send(connection);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_round_trip() {
        let bytes = frame(DATA, 0xdead_beef, b"cipher");
        assert_eq!(bytes[..HEADER_LEN], [DATA, 0xde, 0xad, 0xbe, 0xef]);
        assert_eq!(parse(&bytes), Some((DATA, 0xdead_beef, &b"cipher"[..])));
        assert_eq!(parse(&[OPEN, 0, 0]), None);
    }

    #[test]
    fn identity_is_created_once() {
        let dir = std::env::temp_dir().join(format!("reattachd-relay-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let first = load_or_create_identity(&dir).unwrap();
        let second = load_or_create_identity(&dir).unwrap();
        assert_eq!(first.machine_id, second.machine_id);
        assert_eq!(first.token, second.token);
        assert_eq!(first.machine_id.len(), 22);
        assert_eq!(
            device_url("wss://relay.example/", &first),
            format!("wss://relay.example/machines/{}/devices", first.machine_id)
        );
    }
}
