//! Experimental end-to-end encrypted transport (`Noise_IK_25519_ChaChaPoly_SHA256`).
//!
//! A device opens a WebSocket to `/noise`, runs the IK handshake against the
//! machine's static key, then sends encrypted JSON requests that are replayed
//! against the regular HTTP routes. The device is identified by its Noise static
//! key: an unknown key may only call `POST /register`, which binds the key to the
//! new device. Enabled only when `REATTACHD_NOISE` is set.

use std::collections::HashMap;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::{
    body::Body,
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{header, Request, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Router,
};
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use futures_util::{SinkExt, StreamExt};
use hyper_util::{rt::TokioIo, service::TowerToHyperService};
use serde::{Deserialize, Serialize};
use tokio::io::DuplexStream;
use tokio::sync::mpsc;
use tokio_tungstenite::{
    tungstenite::{self, client::IntoClientRequest, Message as Frame},
    WebSocketStream,
};
use tower::ServiceExt;

use crate::auth::{AuthService, SharedAuthService};

pub const PATTERN: &str = "Noise_IK_25519_ChaChaPoly_SHA256";
const MAX_MESSAGE: usize = 65535;
const TAG_LEN: usize = 16;
pub const MAX_PLAINTEXT: usize = MAX_MESSAGE - TAG_LEN;
const KEY_FILE: &str = "noise_static_key";

pub struct MachineKey {
    private: Vec<u8>,
    pub public: Vec<u8>,
}

fn builder<'a>() -> snow::Builder<'a> {
    snow::Builder::new(PATTERN.parse().expect("valid Noise pattern"))
}

pub fn load_or_create_key(data_dir: &Path) -> io::Result<MachineKey> {
    let path = data_dir.join(KEY_FILE);
    match std::fs::read(&path) {
        Ok(bytes) if bytes.len() == 64 => {
            return Ok(MachineKey {
                private: bytes[..32].to_vec(),
                public: bytes[32..].to_vec(),
            })
        }
        Ok(_) => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("{} is not a Noise key", path.display()),
            ))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let keypair = builder()
        .generate_keypair()
        .map_err(|error| io::Error::other(error.to_string()))?;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)?;
    file.write_all(&keypair.private)?;
    file.write_all(&keypair.public)?;
    Ok(MachineKey {
        private: keypair.private,
        public: keypair.public,
    })
}

pub struct Accepted {
    pub reply: Vec<u8>,
    pub device_key: String,
    pub session: Session,
}

pub fn accept(key: &MachineKey, first: &[u8]) -> Result<Accepted, snow::Error> {
    respond(builder().local_private_key(&key.private)?, first, &[])
}

fn respond(
    builder: snow::Builder<'_>,
    first: &[u8],
    reply_payload: &[u8],
) -> Result<Accepted, snow::Error> {
    let mut handshake = builder.build_responder()?;
    let mut payload = vec![0; MAX_MESSAGE];
    handshake.read_message(first, &mut payload)?;
    let mut reply = vec![0; MAX_MESSAGE];
    let length = handshake.write_message(reply_payload, &mut reply)?;
    reply.truncate(length);
    let device_key = BASE64.encode(handshake.get_remote_static().unwrap_or_default());
    Ok(Accepted {
        reply,
        device_key,
        session: Session(handshake.into_transport_mode()?),
    })
}

/// Transport messages must arrive exactly once and in order. Any replayed,
/// reordered or altered message fails to decrypt, and the caller drops the session.
pub struct Session(snow::TransportState);

impl Session {
    pub fn encrypt(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, snow::Error> {
        let mut message = vec![0; plaintext.len() + TAG_LEN];
        let length = self.0.write_message(plaintext, &mut message)?;
        message.truncate(length);
        Ok(message)
    }

    pub fn decrypt(&mut self, message: &[u8]) -> Result<Vec<u8>, snow::Error> {
        let mut plaintext = vec![0; message.len()];
        let length = self.0.read_message(message, &mut plaintext)?;
        plaintext.truncate(length);
        Ok(plaintext)
    }

    /// Splits an envelope into Noise messages. Each plaintext starts with a flag
    /// byte: `FRAME_MORE` when another frame of the same envelope follows, `FRAME_END` on the last.
    pub fn seal(&mut self, envelope: &[u8]) -> Result<Vec<Vec<u8>>, snow::Error> {
        let chunks: Vec<&[u8]> = if envelope.is_empty() {
            vec![&[]]
        } else {
            envelope.chunks(MAX_PLAINTEXT - 1).collect()
        };
        let last = chunks.len() - 1;
        chunks
            .into_iter()
            .enumerate()
            .map(|(index, chunk)| {
                let mut plaintext = Vec::with_capacity(chunk.len() + 1);
                plaintext.push(if index == last { FRAME_END } else { FRAME_MORE });
                plaintext.extend_from_slice(chunk);
                self.encrypt(&plaintext)
            })
            .collect()
    }
}

const FRAME_MORE: u8 = 0;
const FRAME_END: u8 = 1;
const MAX_ENVELOPE: usize = 8 * 1024 * 1024;
const MAX_STREAMS: usize = 16;
const QUEUE_LEN: usize = 64;

#[derive(Default)]
pub struct Reassembler(Vec<u8>);

impl Reassembler {
    /// Returns the envelope once its last frame arrives, or `Err` for a malformed or oversized one.
    #[allow(clippy::result_unit_err)]
    pub fn push(&mut self, frame: &[u8]) -> Result<Option<Vec<u8>>, ()> {
        let (&flag, chunk) = frame.split_first().ok_or(())?;
        if self.0.len() + chunk.len() > MAX_ENVELOPE {
            return Err(());
        }
        self.0.extend_from_slice(chunk);
        match flag {
            FRAME_MORE => Ok(None),
            FRAME_END => Ok(Some(std::mem::take(&mut self.0))),
            _ => Err(()),
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct RelayRequest {
    id: u64,
    method: String,
    path: String,
    #[serde(default)]
    body: Option<serde_json::Value>,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
pub struct RelayResponse {
    id: u64,
    status: u16,
    body: serde_json::Value,
}

/// Envelopes from the device. `open` starts a stream on one of the WebSocket
/// routes (`/panes/{target}/stream`, `/sessions/stream`); `send` and `close` act on it.
#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientMessage {
    Request(RelayRequest),
    Open { stream: u64, path: String },
    Send { stream: u64, text: String },
    Close { stream: u64 },
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerMessage {
    Response(RelayResponse),
    Opened {
        stream: u64,
    },
    Message {
        stream: u64,
        text: String,
    },
    Closed {
        stream: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
}

struct NoiseState {
    key: MachineKey,
    app: Router,
    auth: SharedAuthService,
    /// Ephemeral keys of recent exchanges, so a captured exchange cannot be replayed.
    seen: Mutex<HashMap<Vec<u8>, Instant>>,
}

// An exchange is accepted while its timestamp is this close to the machine's
// clock, and its ephemeral key is remembered for longer than that window.
const EXCHANGE_CLOCK_SKEW_SECS: i64 = 120;
const EXCHANGE_REPLAY_WINDOW: Duration = Duration::from_secs(300);
const EXCHANGE_MAX_REMEMBERED: usize = 10_000;
const KEY_LEN: usize = 32;

impl NoiseState {
    fn remember(&self, ephemeral: &[u8]) -> bool {
        let mut seen = self.seen.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let now = Instant::now();
        seen.retain(|_, at| now.duration_since(*at) < EXCHANGE_REPLAY_WINDOW);
        if seen.len() >= EXCHANGE_MAX_REMEMBERED {
            return false;
        }
        seen.insert(ephemeral.to_vec(), now).is_none()
    }
}

/// The request an exchange carries in the handshake's first message.
#[derive(Deserialize)]
struct ExchangeRequest {
    /// Unix seconds on the device.
    timestamp: i64,
    method: String,
    path: String,
    #[serde(default)]
    body: Option<serde_json::Value>,
}

/// Serves Noise sessions from any frame transport: a direct WebSocket on `/noise`, or connections relayed through Reattach Relay.
#[derive(Clone)]
pub struct Endpoint(Arc<NoiseState>);

impl Endpoint {
    pub fn new(key: MachineKey, app: Router, auth: SharedAuthService) -> Self {
        Self(Arc::new(NoiseState {
            key,
            app,
            auth,
            seen: Mutex::default(),
        }))
    }

    /// One request in one round trip, for clients that cannot keep a WebSocket open
    /// (watchOS allows only plain HTTP requests). The request rides encrypted in the
    /// handshake's first message, which also authenticates the device; a timestamp and
    /// the remembered ephemeral key reject replays. The reply is length-prefixed
    /// (`u32` BE) records: the handshake's second message, then the response envelope
    /// sealed into transport frames. Returns `None` when the exchange is rejected.
    pub async fn exchange(&self, message: &[u8]) -> Option<Vec<u8>> {
        exchange(&self.0, message).await
    }

    /// Runs one session. Ends when `inbound` closes or the session fails; dropping `outbound` tells the transport to close.
    pub async fn serve(&self, inbound: mpsc::Receiver<Vec<u8>>, outbound: mpsc::Sender<Vec<u8>>) {
        serve(inbound, outbound, self.0.clone()).await
    }
}

pub fn router(endpoint: Endpoint) -> Router {
    Router::new()
        .route("/noise", get(upgrade))
        .route("/noise/exchange", post(exchange_over_http))
        .with_state(endpoint)
}

async fn exchange_over_http(State(endpoint): State<Endpoint>, body: axum::body::Bytes) -> Response {
    match endpoint.exchange(&body).await {
        Some(reply) => ([(header::CONTENT_TYPE, "application/octet-stream")], reply).into_response(),
        None => StatusCode::FORBIDDEN.into_response(),
    }
}

async fn exchange(state: &NoiseState, message: &[u8]) -> Option<Vec<u8>> {
    let mut handshake = builder()
        .local_private_key(&state.key.private)
        .ok()?
        .build_responder()
        .ok()?;
    let mut payload = vec![0; MAX_MESSAGE];
    let length = handshake.read_message(message, &mut payload).ok()?;
    let request: ExchangeRequest = serde_json::from_slice(&payload[..length]).ok()?;
    let skew = (chrono::Utc::now().timestamp() - request.timestamp).abs();
    if skew > EXCHANGE_CLOCK_SKEW_SECS {
        tracing::debug!("Rejecting a Noise exchange {} seconds off the clock", skew);
        return None;
    }
    if !state.remember(&message[..KEY_LEN]) {
        tracing::warn!("Rejecting a replayed Noise exchange");
        return None;
    }
    let device_key = BASE64.encode(handshake.get_remote_static()?);
    let Peer::Paired { device_token } = identify(&state.auth, &device_key).await else {
        return None;
    };
    let request = RelayRequest {
        id: 0,
        method: request.method,
        path: request.path,
        body: request.body,
    };
    let response = dispatch(&state.app, Some(&device_token), request).await;

    let mut reply = vec![0; MAX_MESSAGE];
    let length = handshake.write_message(&[], &mut reply).ok()?;
    reply.truncate(length);
    let mut session = Session(handshake.into_transport_mode().ok()?);
    let envelope = serde_json::to_vec(&response).ok()?;
    let mut body = Vec::new();
    for record in std::iter::once(reply).chain(session.seal(&envelope).ok()?) {
        body.extend_from_slice(&(record.len() as u32).to_be_bytes());
        body.extend_from_slice(&record);
    }
    Some(body)
}

pub enum Peer {
    Paired { device_token: String },
    Unpaired,
}

pub async fn identify(auth: &AuthService, device_key: &str) -> Peer {
    match auth.device_for_noise_key(device_key).await {
        Some(device) => Peer::Paired {
            device_token: device.token,
        },
        None => Peer::Unpaired,
    }
}

async fn upgrade(ws: WebSocketUpgrade, State(endpoint): State<Endpoint>) -> Response {
    ws.max_message_size(MAX_MESSAGE)
        .on_upgrade(move |socket| serve_socket(socket, endpoint))
}

async fn serve_socket(socket: WebSocket, endpoint: Endpoint) {
    let (mut sink, mut source) = socket.split();
    let (inbound, inbox) = mpsc::channel::<Vec<u8>>(QUEUE_LEN);
    let (outbound, mut outbox) = mpsc::channel::<Vec<u8>>(QUEUE_LEN);
    let writer = tokio::spawn(async move {
        while let Some(frame) = outbox.recv().await {
            if sink.send(Message::Binary(frame.into())).await.is_err() {
                break;
            }
        }
        let _ = sink.close().await;
    });
    let reader = async move {
        while let Some(Ok(message)) = source.next().await {
            match message {
                Message::Binary(bytes) => {
                    if inbound.send(bytes.to_vec()).await.is_err() {
                        break;
                    }
                }
                Message::Ping(_) | Message::Pong(_) => {}
                Message::Text(_) | Message::Close(_) => break,
            }
        }
    };
    tokio::select! {
        _ = reader => {}
        _ = endpoint.serve(inbox, outbound) => {}
    }
    let _ = writer.await;
}

async fn send_sealed(
    outbound: &mpsc::Sender<Vec<u8>>,
    session: &mut Session,
    message: &ServerMessage,
) -> Result<(), ()> {
    let envelope = serde_json::to_vec(message).expect("serializable message");
    let frames = session.seal(&envelope).map_err(|_| ())?;
    for frame in frames {
        outbound.send(frame).await.map_err(|_| ())?;
    }
    Ok(())
}

fn valid_path(path: &str) -> bool {
    path.starts_with('/') && !path.starts_with("/noise")
}

async fn serve(
    mut inbound: mpsc::Receiver<Vec<u8>>,
    outbound: mpsc::Sender<Vec<u8>>,
    state: Arc<NoiseState>,
) {
    let Some(first) = inbound.recv().await else {
        return;
    };
    let accepted = match accept(&state.key, &first) {
        Ok(accepted) => accepted,
        Err(error) => {
            tracing::debug!("Noise handshake failed: {}", error);
            return;
        }
    };
    let mut peer = identify(&state.auth, &accepted.device_key).await;
    if outbound.send(accepted.reply).await.is_err() {
        return;
    }
    let mut session = accepted.session;
    let device_key = accepted.device_key;
    let (outgoing, mut queued) = mpsc::channel::<ServerMessage>(QUEUE_LEN);
    let mut streams: HashMap<u64, mpsc::Sender<String>> = HashMap::new();
    let mut incoming = Reassembler::default();

    loop {
        let reply = tokio::select! {
            ciphertext = inbound.recv() => {
                let Some(ciphertext) = ciphertext else { break };
                let Ok(frame) = session.decrypt(&ciphertext) else {
                    tracing::warn!("Dropping Noise session: a message failed to decrypt");
                    break;
                };
                let Ok(envelope) = incoming.push(&frame) else { break };
                let Some(envelope) = envelope else { continue };
                let Ok(message) = serde_json::from_slice::<ClientMessage>(&envelope) else { break };
                match message {
                    ClientMessage::Request(request) => match &peer {
                        Peer::Paired { device_token } => {
                            let (app, token, outgoing) = (state.app.clone(), device_token.clone(), outgoing.clone());
                            tokio::spawn(async move {
                                let response = dispatch(&app, Some(&token), request).await;
                                let _ = outgoing.send(ServerMessage::Response(response)).await;
                            });
                            None
                        }
                        Peer::Unpaired => Some(ServerMessage::Response(
                            handle(&state.app, &state.auth, &device_key, &mut peer, request).await,
                        )),
                    },
                    ClientMessage::Open { stream, path } => {
                        let reject = |error: &str| Some(ServerMessage::Closed { stream, error: Some(error.into()) });
                        match &peer {
                            Peer::Unpaired => reject("not paired"),
                            _ if streams.contains_key(&stream) => reject("stream already open"),
                            _ if streams.len() >= MAX_STREAMS => reject("too many streams"),
                            _ if !valid_path(&path) => reject("invalid path"),
                            Peer::Paired { device_token } => {
                                let (input, inbox) = mpsc::channel(QUEUE_LEN);
                                streams.insert(stream, input);
                                tokio::spawn(run_stream(state.app.clone(), device_token.clone(), stream, path, inbox, outgoing.clone()));
                                None
                            }
                        }
                    }
                    ClientMessage::Send { stream, text } => match streams.get(&stream).map(|input| input.try_send(text)) {
                        None | Some(Ok(())) => None,
                        Some(Err(_)) => {
                            streams.remove(&stream);
                            Some(ServerMessage::Closed { stream, error: Some("input overflow".into()) })
                        }
                    },
                    ClientMessage::Close { stream } => {
                        streams.remove(&stream);
                        None
                    }
                }
            }
            Some(message) = queued.recv() => {
                if let ServerMessage::Closed { stream, .. } = &message {
                    streams.remove(stream);
                }
                Some(message)
            }
        };
        if let Some(reply) = reply {
            if send_sealed(&outbound, &mut session, &reply).await.is_err() {
                break;
            }
        }
    }
}

/// Bridges one stream to the existing WebSocket route by serving the router over
/// an in-memory connection, so the route handlers stay unchanged.
async fn run_stream(
    app: Router,
    device_token: String,
    stream: u64,
    path: String,
    mut inbox: mpsc::Receiver<String>,
    outgoing: mpsc::Sender<ServerMessage>,
) {
    let error = match connect(app, &path, &device_token).await {
        Err(error) => Some(error),
        Ok(socket) => {
            if outgoing.send(ServerMessage::Opened { stream }).await.is_err() {
                return;
            }
            pump(socket, stream, &mut inbox, &outgoing).await
        }
    };
    let _ = outgoing.send(ServerMessage::Closed { stream, error }).await;
}

async fn connect(
    app: Router,
    path: &str,
    device_token: &str,
) -> Result<WebSocketStream<DuplexStream>, String> {
    let (client, server) = tokio::io::duplex(MAX_MESSAGE * 4);
    let service = TowerToHyperService::new(app);
    tokio::spawn(async move {
        let _ = hyper::server::conn::http1::Builder::new()
            .serve_connection(TokioIo::new(server), service)
            .with_upgrades()
            .await;
    });
    let mut request = format!("ws://reattachd{}", path)
        .into_client_request()
        .map_err(|error| error.to_string())?;
    request.headers_mut().insert(
        header::AUTHORIZATION,
        format!("Bearer {}", device_token)
            .parse()
            .map_err(|_| "invalid token".to_string())?,
    );
    match tokio_tungstenite::client_async(request, client).await {
        Ok((socket, _)) => Ok(socket),
        Err(tungstenite::Error::Http(response)) => Err(format!("HTTP {}", response.status().as_u16())),
        Err(error) => Err(error.to_string()),
    }
}

async fn pump(
    socket: WebSocketStream<DuplexStream>,
    stream: u64,
    inbox: &mut mpsc::Receiver<String>,
    outgoing: &mpsc::Sender<ServerMessage>,
) -> Option<String> {
    let (mut sink, mut source) = socket.split();
    loop {
        tokio::select! {
            frame = source.next() => match frame {
                Some(Ok(Frame::Text(text))) => {
                    let message = ServerMessage::Message { stream, text: text.to_string() };
                    if outgoing.send(message).await.is_err() {
                        return None;
                    }
                }
                Some(Ok(Frame::Ping(payload))) => {
                    if sink.send(Frame::Pong(payload)).await.is_err() {
                        return None;
                    }
                }
                Some(Ok(Frame::Close(_))) | None => return None,
                Some(Ok(_)) => {}
                Some(Err(error)) => return Some(error.to_string()),
            },
            text = inbox.recv() => match text {
                Some(text) => {
                    if sink.send(Frame::Text(text.into())).await.is_err() {
                        return None;
                    }
                }
                None => {
                    let _ = sink.send(Frame::Close(None)).await;
                    return None;
                }
            },
        }
    }
}

pub async fn handle(
    app: &Router,
    auth: &AuthService,
    device_key: &str,
    peer: &mut Peer,
    request: RelayRequest,
) -> RelayResponse {
    if let Peer::Paired { device_token } = peer {
        return dispatch(app, Some(device_token), request).await;
    }
    let id = request.id;
    let reply = |status: u16, body: &str| RelayResponse {
        id,
        status,
        body: body.into(),
    };
    if request.method != "POST" || request.path != "/register" {
        return reply(401, "This device is not paired. Scan the QR code again.");
    }
    let response = dispatch(app, None, request).await;
    if response.status != 200 {
        return response;
    }
    let field = |name: &str| {
        response
            .body
            .get(name)
            .and_then(|v| v.as_str())
            .map(str::to_string)
    };
    let (Some(device_id), Some(device_token)) = (field("device_id"), field("device_token")) else {
        return reply(502, "unexpected registration response");
    };
    if !auth.bind_noise_key(&device_token, device_key).await {
        auth.revoke_device(&device_id).await;
        return reply(409, "This device key is already paired.");
    }
    *peer = Peer::Paired { device_token };
    response
}

pub async fn dispatch(app: &Router, device_token: Option<&str>, request: RelayRequest) -> RelayResponse {
    let id = request.id;
    let reply = |status: u16, body: serde_json::Value| RelayResponse { id, status, body };
    if !valid_path(&request.path) {
        return reply(400, "invalid path".into());
    }

    let mut builder = Request::builder()
        .method(request.method.as_str())
        .uri(&request.path);
    if let Some(token) = device_token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {}", token));
    }
    let body = match &request.body {
        Some(value) => {
            builder = builder.header(header::CONTENT_TYPE, "application/json");
            Body::from(serde_json::to_vec(value).expect("serializable body"))
        }
        None => Body::empty(),
    };
    let Ok(http_request) = builder.body(body) else {
        return reply(400, "invalid request".into());
    };

    let response = match app.clone().oneshot(http_request).await {
        Ok(response) => response,
        Err(never) => match never {},
    };
    let status = response.status().as_u16();
    let Ok(bytes) = axum::body::to_bytes(response.into_body(), MAX_ENVELOPE / 2).await else {
        return reply(502, "response too large".into());
    };
    let body = serde_json::from_slice(&bytes).unwrap_or_else(|_| {
        serde_json::Value::String(String::from_utf8_lossy(&bytes).into_owned())
    });
    reply(status, body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{http::HeaderMap, routing::post};

    async fn auth_service() -> SharedAuthService {
        let dir = std::env::temp_dir().join(format!("reattachd-noise-{}", uuid::Uuid::new_v4()));
        Arc::new(AuthService::new(dir).await.unwrap())
    }

    fn whoami_app(auth: SharedAuthService) -> Router {
        Router::new()
            .route("/register", post(crate::api::register_with_setup_token))
            .with_state(auth)
            .route(
                "/whoami",
                get(|headers: HeaderMap| async move {
                    headers
                        .get(header::AUTHORIZATION)
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or_default()
                        .to_string()
                }),
            )
    }

    fn relay_request(
        id: u64,
        method: &str,
        path: &str,
        body: Option<serde_json::Value>,
    ) -> RelayRequest {
        RelayRequest {
            id,
            method: method.into(),
            path: path.into(),
            body,
        }
    }

    async fn call(
        app: &Router,
        auth: &AuthService,
        key: &str,
        peer: &mut Peer,
        request: RelayRequest,
    ) -> RelayResponse {
        handle(app, auth, key, peer, request).await
    }

    #[tokio::test]
    async fn unpaired_key_can_only_register_and_is_then_bound() {
        let auth = auth_service().await;
        let app = whoami_app(auth.clone());
        let key = "device-key";
        let mut peer = identify(&auth, key).await;
        assert!(matches!(peer, Peer::Unpaired));

        let rejected = call(
            &app,
            &auth,
            key,
            &mut peer,
            relay_request(1, "GET", "/whoami", None),
        )
        .await;
        assert_eq!(rejected.status, 401);

        let setup_token = auth
            .generate_setup_token(false, chrono::Duration::minutes(10))
            .await;
        let registered = call(
            &app,
            &auth,
            key,
            &mut peer,
            relay_request(
                2,
                "POST",
                "/register",
                Some(serde_json::json!({ "setup_token": setup_token, "device_name": "iPhone" })),
            ),
        )
        .await;
        assert_eq!(registered.status, 200);
        let token = registered.body["device_token"]
            .as_str()
            .unwrap()
            .to_string();

        let whoami = call(
            &app,
            &auth,
            key,
            &mut peer,
            relay_request(3, "GET", "/whoami", None),
        )
        .await;
        assert_eq!(
            whoami.body,
            serde_json::Value::String(format!("Bearer {}", token))
        );

        let mut reconnected = identify(&auth, key).await;
        let whoami = call(
            &app,
            &auth,
            key,
            &mut reconnected,
            relay_request(1, "GET", "/whoami", None),
        )
        .await;
        assert_eq!(
            whoami.body,
            serde_json::Value::String(format!("Bearer {}", token))
        );

        assert!(matches!(
            identify(&auth, "another-key").await,
            Peer::Unpaired
        ));
    }

    #[tokio::test]
    async fn failed_registration_leaves_the_key_unpaired() {
        let auth = auth_service().await;
        let app = whoami_app(auth.clone());
        let mut peer = Peer::Unpaired;
        let response = call(
            &app,
            &auth,
            "device-key",
            &mut peer,
            relay_request(
                1,
                "POST",
                "/register",
                Some(serde_json::json!({ "setup_token": "wrong", "device_name": "iPhone" })),
            ),
        )
        .await;
        assert_eq!(response.status, 401);
        assert!(matches!(peer, Peer::Unpaired));
        assert!(auth.device_for_noise_key("device-key").await.is_none());
    }

    #[tokio::test]
    async fn revoked_device_key_is_unpaired() {
        let auth = auth_service().await;
        let app = whoami_app(auth.clone());
        let mut peer = Peer::Unpaired;
        let setup_token = auth
            .generate_setup_token(false, chrono::Duration::minutes(10))
            .await;
        let registered = call(
            &app,
            &auth,
            "device-key",
            &mut peer,
            relay_request(
                1,
                "POST",
                "/register",
                Some(serde_json::json!({ "setup_token": setup_token, "device_name": "iPhone" })),
            ),
        )
        .await;
        let device_id = registered.body["device_id"].as_str().unwrap();
        assert!(auth.revoke_device(device_id).await);
        assert!(matches!(
            identify(&auth, "device-key").await,
            Peer::Unpaired
        ));
    }

    #[tokio::test]
    async fn a_key_binds_to_one_device_only() {
        let auth = auth_service().await;
        let reusable = auth
            .generate_setup_token(true, chrono::Duration::minutes(10))
            .await;
        let first = auth.register_device(&reusable, "first").await.unwrap();
        let second = auth.register_device(&reusable, "second").await.unwrap();
        assert!(auth.bind_noise_key(&first.token, "key").await);
        assert!(!auth.bind_noise_key(&second.token, "key").await);
        assert!(!auth.bind_noise_key(&first.token, "other").await);
    }

    #[derive(Deserialize)]
    struct Vectors {
        vectors: Vec<Vector>,
    }

    #[derive(Deserialize)]
    struct Vector {
        protocol_name: String,
        resp_prologue: String,
        resp_static: String,
        resp_ephemeral: String,
        handshake_hash: String,
        messages: Vec<VectorMessage>,
    }

    #[derive(Deserialize)]
    struct VectorMessage {
        payload: String,
        ciphertext: String,
    }

    fn hex(value: &str) -> Vec<u8> {
        (0..value.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&value[i..i + 2], 16).unwrap())
            .collect()
    }

    fn vectors() -> Vec<Vector> {
        serde_json::from_str::<Vectors>(include_str!("../tests/data/cacophony-ik.json"))
            .unwrap()
            .vectors
    }

    #[test]
    fn responder_matches_cacophony_vectors() {
        let vectors = vectors();
        assert!(!vectors.is_empty());
        for vector in vectors {
            assert_eq!(vector.protocol_name, PATTERN);
            let private = hex(&vector.resp_static);
            let ephemeral = hex(&vector.resp_ephemeral);
            let prologue = hex(&vector.resp_prologue);
            let builder = builder()
                .local_private_key(&private)
                .unwrap()
                .prologue(&prologue)
                .unwrap()
                .fixed_ephemeral_key_for_testing_only(&ephemeral);

            let first = &vector.messages[0];
            let second = &vector.messages[1];
            let mut handshake = builder.build_responder().unwrap();
            let mut buffer = vec![0; MAX_MESSAGE];
            let length = handshake
                .read_message(&hex(&first.ciphertext), &mut buffer)
                .unwrap();
            assert_eq!(buffer[..length], hex(&first.payload));
            let length = handshake
                .write_message(&hex(&second.payload), &mut buffer)
                .unwrap();
            assert_eq!(buffer[..length], hex(&second.ciphertext));
            assert_eq!(handshake.get_handshake_hash(), hex(&vector.handshake_hash));

            let mut session = Session(handshake.into_transport_mode().unwrap());
            for (index, message) in vector.messages.iter().enumerate().skip(2) {
                if index % 2 == 0 {
                    assert_eq!(
                        session.decrypt(&hex(&message.ciphertext)).unwrap(),
                        hex(&message.payload)
                    );
                } else {
                    assert_eq!(
                        session.encrypt(&hex(&message.payload)).unwrap(),
                        hex(&message.ciphertext)
                    );
                }
            }
        }
    }

    fn paired() -> (MachineKey, snow::HandshakeState) {
        let machine = builder().generate_keypair().unwrap();
        let device = builder().generate_keypair().unwrap();
        let initiator = builder()
            .local_private_key(&device.private)
            .unwrap()
            .remote_public_key(&machine.public)
            .unwrap()
            .build_initiator()
            .unwrap();
        (
            MachineKey {
                private: machine.private,
                public: machine.public,
            },
            initiator,
        )
    }

    fn connect() -> (Session, Session) {
        let (key, mut initiator) = paired();
        let mut first = vec![0; MAX_MESSAGE];
        let length = initiator.write_message(b"{}", &mut first).unwrap();
        let accepted = accept(&key, &first[..length]).unwrap();
        let mut payload = vec![0; MAX_MESSAGE];
        initiator
            .read_message(&accepted.reply, &mut payload)
            .unwrap();
        (
            Session(initiator.into_transport_mode().unwrap()),
            accepted.session,
        )
    }

    #[test]
    fn replayed_message_is_rejected() {
        let (mut device, mut machine) = connect();
        let message = device.encrypt(b"rm -rf build").unwrap();
        assert_eq!(machine.decrypt(&message).unwrap(), b"rm -rf build");
        assert!(machine.decrypt(&message).is_err());
    }

    #[test]
    fn reordered_messages_are_rejected() {
        let (mut device, mut machine) = connect();
        let first = device.encrypt(b"first").unwrap();
        let second = device.encrypt(b"second").unwrap();
        assert!(machine.decrypt(&second).is_err());
        assert_eq!(machine.decrypt(&first).unwrap(), b"first");
    }

    #[test]
    fn altered_message_is_rejected() {
        let (mut device, mut machine) = connect();
        let mut message = device.encrypt(b"allow").unwrap();
        message[0] ^= 1;
        assert!(machine.decrypt(&message).is_err());
    }

    #[test]
    fn handshake_for_another_machine_is_rejected() {
        let (_, mut initiator) = paired();
        let (other, _) = paired();
        let mut first = vec![0; MAX_MESSAGE];
        let length = initiator.write_message(&[], &mut first).unwrap();
        assert!(accept(&other, &first[..length]).is_err());
    }

    #[tokio::test]
    async fn dispatch_forwards_to_routes_with_the_device_token() {
        let app = Router::new().route(
            "/echo",
            post(|headers: HeaderMap, body: String| async move {
                let auth = headers
                    .get(header::AUTHORIZATION)
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or_default()
                    .to_string();
                axum::Json(serde_json::json!({ "auth": auth, "body": body }))
            }),
        );
        let request: RelayRequest = serde_json::from_value(serde_json::json!({
            "id": 7, "method": "POST", "path": "/echo", "body": { "text": "ls" }
        }))
        .unwrap();
        let response = dispatch(&app, Some("secret"), request).await;
        assert_eq!(
            response,
            RelayResponse {
                id: 7,
                status: 200,
                body: serde_json::json!({ "auth": "Bearer secret", "body": "{\"text\":\"ls\"}" }),
            }
        );

        let request: RelayRequest = serde_json::from_value(serde_json::json!({
            "id": 8, "method": "GET", "path": "/noise"
        }))
        .unwrap();
        let response = dispatch(&app, None, request).await;
        assert_eq!(response.status, 400);
    }

    #[test]
    fn large_envelopes_are_split_and_reassembled() {
        let (mut device, mut machine) = connect();
        let envelope: Vec<u8> = (0..200_000).map(|i| (i % 251) as u8).collect();
        let frames = device.seal(&envelope).unwrap();
        assert_eq!(frames.len(), 4);
        assert!(frames.iter().all(|frame| frame.len() <= MAX_MESSAGE));
        let mut reassembler = Reassembler::default();
        let mut result = None;
        for frame in frames {
            assert!(result.is_none());
            result = reassembler.push(&machine.decrypt(&frame).unwrap()).unwrap();
        }
        assert_eq!(result.unwrap(), envelope);

        let empty = device.seal(&[]).unwrap();
        assert_eq!(empty.len(), 1);
        assert_eq!(
            reassembler.push(&machine.decrypt(&empty[0]).unwrap()).unwrap(),
            Some(Vec::new())
        );
    }

    #[test]
    fn malformed_or_oversized_frames_are_rejected() {
        let mut reassembler = Reassembler::default();
        assert!(reassembler.push(&[]).is_err());
        assert!(reassembler.push(&[7, 1, 2]).is_err());
        let mut reassembler = Reassembler::default();
        let chunk = vec![0u8; MAX_PLAINTEXT];
        let mut result = Ok(None);
        for _ in 0..=(MAX_ENVELOPE / (MAX_PLAINTEXT - 1)) {
            result = reassembler.push(&chunk);
            if result.is_err() {
                break;
            }
        }
        assert!(result.is_err());
    }

    fn echo_stream_app() -> Router {
        use axum::extract::ws::{Message as WsMessage, WebSocketUpgrade};
        Router::new().route(
            "/echo/stream",
            get(|ws: WebSocketUpgrade, headers: HeaderMap| async move {
                let auth = headers
                    .get(header::AUTHORIZATION)
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or_default()
                    .to_string();
                ws.on_upgrade(move |mut socket| async move {
                    let _ = socket.send(WsMessage::Text(auth.into())).await;
                    let _ = socket.send(WsMessage::Ping(Vec::new().into())).await;
                    while let Some(Ok(message)) = socket.recv().await {
                        match message {
                            WsMessage::Text(text) => {
                                let _ = socket.send(WsMessage::Text(format!("echo {}", text.as_str()).into())).await;
                            }
                            WsMessage::Pong(_) => {
                                let _ = socket.send(WsMessage::Text("pong".into())).await;
                            }
                            WsMessage::Close(_) => break,
                            _ => {}
                        }
                    }
                })
            }),
        )
    }

    #[tokio::test]
    async fn streams_bridge_to_websocket_routes() {
        let (input, inbox) = mpsc::channel(QUEUE_LEN);
        let (outgoing, mut queued) = mpsc::channel(QUEUE_LEN);
        tokio::spawn(run_stream(echo_stream_app(), "secret".into(), 3, "/echo/stream".into(), inbox, outgoing));

        assert_eq!(queued.recv().await, Some(ServerMessage::Opened { stream: 3 }));
        assert_eq!(
            queued.recv().await,
            Some(ServerMessage::Message { stream: 3, text: "Bearer secret".into() })
        );
        assert_eq!(
            queued.recv().await,
            Some(ServerMessage::Message { stream: 3, text: "pong".into() })
        );
        input.send("ls".into()).await.unwrap();
        assert_eq!(
            queued.recv().await,
            Some(ServerMessage::Message { stream: 3, text: "echo ls".into() })
        );
        drop(input);
        assert_eq!(queued.recv().await, Some(ServerMessage::Closed { stream: 3, error: None }));
    }

    #[tokio::test]
    async fn missing_stream_route_closes_with_an_error() {
        let (_input, inbox) = mpsc::channel(QUEUE_LEN);
        let (outgoing, mut queued) = mpsc::channel(QUEUE_LEN);
        run_stream(echo_stream_app(), "secret".into(), 4, "/missing".into(), inbox, outgoing).await;
        assert_eq!(
            queued.recv().await,
            Some(ServerMessage::Closed { stream: 4, error: Some("HTTP 404".into()) })
        );
    }

    fn exchange_message(device: &snow::Keypair, machine: &[u8], timestamp: i64) -> (snow::HandshakeState, Vec<u8>) {
        let mut initiator = builder()
            .local_private_key(&device.private)
            .unwrap()
            .remote_public_key(machine)
            .unwrap()
            .build_initiator()
            .unwrap();
        let payload = serde_json::json!({ "timestamp": timestamp, "method": "GET", "path": "/whoami" });
        let mut message = vec![0; MAX_MESSAGE];
        let length = initiator
            .write_message(&serde_json::to_vec(&payload).unwrap(), &mut message)
            .unwrap();
        message.truncate(length);
        (initiator, message)
    }

    fn open_exchange(mut initiator: snow::HandshakeState, reply: &[u8]) -> serde_json::Value {
        let mut records = Vec::new();
        let mut rest = reply;
        while !rest.is_empty() {
            let length = u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize;
            records.push(&rest[4..4 + length]);
            rest = &rest[4 + length..];
        }
        let mut payload = vec![0; MAX_MESSAGE];
        initiator.read_message(records[0], &mut payload).unwrap();
        let mut session = Session(initiator.into_transport_mode().unwrap());
        let mut reassembler = Reassembler::default();
        let mut envelope = None;
        for record in &records[1..] {
            envelope = reassembler.push(&session.decrypt(record).unwrap()).unwrap();
        }
        serde_json::from_slice(&envelope.unwrap()).unwrap()
    }

    #[tokio::test]
    async fn exchanges_answer_paired_devices_once_and_only_while_fresh() {
        let auth = auth_service().await;
        let machine = builder().generate_keypair().unwrap();
        let device = builder().generate_keypair().unwrap();
        let setup = auth.generate_setup_token(false, chrono::Duration::minutes(10)).await;
        let registered = auth.register_device(&setup, "Watch").await.ok().unwrap();
        assert!(auth.bind_noise_key(&registered.token, &BASE64.encode(&device.public)).await);
        let endpoint = Endpoint::new(
            MachineKey { private: machine.private.clone(), public: machine.public.clone() },
            whoami_app(auth.clone()),
            auth,
        );
        let now = chrono::Utc::now().timestamp();

        let (initiator, message) = exchange_message(&device, &machine.public, now);
        let reply = endpoint.exchange(&message).await.expect("a fresh exchange is answered");
        let response = open_exchange(initiator, &reply);
        assert_eq!(response["status"], 200);
        assert_eq!(response["body"], format!("Bearer {}", registered.token));
        assert!(endpoint.exchange(&message).await.is_none(), "a replay is rejected");

        let (_, stale) = exchange_message(&device, &machine.public, now - 600);
        assert!(endpoint.exchange(&stale).await.is_none());

        let stranger = builder().generate_keypair().unwrap();
        let (_, unpaired) = exchange_message(&stranger, &machine.public, now);
        assert!(endpoint.exchange(&unpaired).await.is_none());
    }

    #[test]
    fn client_messages_use_a_type_tag() {
        let open: ClientMessage =
            serde_json::from_str(r#"{"type":"open","stream":1,"path":"/sessions/stream"}"#).unwrap();
        assert!(matches!(open, ClientMessage::Open { stream: 1, .. }));
        let request: ClientMessage =
            serde_json::from_str(r#"{"type":"request","id":2,"method":"GET","path":"/sessions"}"#).unwrap();
        assert!(matches!(request, ClientMessage::Request(RelayRequest { id: 2, .. })));
        assert_eq!(
            serde_json::to_value(ServerMessage::Closed { stream: 1, error: None }).unwrap(),
            serde_json::json!({ "type": "closed", "stream": 1 })
        );
    }
}
