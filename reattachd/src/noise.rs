//! Experimental end-to-end encrypted transport (`Noise_IK_25519_ChaChaPoly_SHA256`).
//!
//! A device opens a WebSocket to `/noise`, runs the IK handshake against the
//! machine's static key, then sends encrypted JSON requests that are replayed
//! against the regular HTTP routes. Enabled only when `REATTACHD_NOISE` is set.

use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::Arc;

use axum::{
    body::Body,
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{header, Request},
    response::Response,
    routing::get,
    Router,
};
use serde::{Deserialize, Serialize};
use tower::ServiceExt;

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
    pub payload: Vec<u8>,
    pub reply: Vec<u8>,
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
    let length = handshake.read_message(first, &mut payload)?;
    payload.truncate(length);
    let mut reply = vec![0; MAX_MESSAGE];
    let length = handshake.write_message(reply_payload, &mut reply)?;
    reply.truncate(length);
    Ok(Accepted {
        payload,
        reply,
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
}

#[derive(Debug, Default, Deserialize)]
struct Hello {
    device_token: Option<String>,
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

struct NoiseState {
    key: MachineKey,
    app: Router,
}

pub fn router(key: MachineKey, app: Router) -> Router {
    Router::new()
        .route("/noise", get(upgrade))
        .with_state(Arc::new(NoiseState { key, app }))
}

async fn upgrade(ws: WebSocketUpgrade, State(state): State<Arc<NoiseState>>) -> Response {
    ws.max_message_size(MAX_MESSAGE)
        .on_upgrade(move |socket| serve(socket, state))
}

async fn serve(mut socket: WebSocket, state: Arc<NoiseState>) {
    let Some(Ok(Message::Binary(first))) = socket.recv().await else {
        return;
    };
    let accepted = match accept(&state.key, &first) {
        Ok(accepted) => accepted,
        Err(error) => {
            tracing::debug!("Noise handshake failed: {}", error);
            return;
        }
    };
    let hello = if accepted.payload.is_empty() {
        Hello::default()
    } else {
        match serde_json::from_slice::<Hello>(&accepted.payload) {
            Ok(hello) => hello,
            Err(_) => return,
        }
    };
    if socket
        .send(Message::Binary(accepted.reply.into()))
        .await
        .is_err()
    {
        return;
    }
    let mut session = accepted.session;

    while let Some(Ok(message)) = socket.recv().await {
        let ciphertext = match message {
            Message::Binary(bytes) => bytes,
            Message::Ping(_) | Message::Pong(_) => continue,
            Message::Text(_) | Message::Close(_) => break,
        };
        let Ok(plaintext) = session.decrypt(&ciphertext) else {
            tracing::warn!("Dropping Noise session: a message failed to decrypt");
            break;
        };
        let Ok(request) = serde_json::from_slice::<RelayRequest>(&plaintext) else {
            break;
        };
        let response = dispatch(&state.app, hello.device_token.as_deref(), request).await;
        let Ok(message) = session.encrypt(&response) else {
            break;
        };
        if socket.send(Message::Binary(message.into())).await.is_err() {
            break;
        }
    }
}

pub async fn dispatch(app: &Router, device_token: Option<&str>, request: RelayRequest) -> Vec<u8> {
    let id = request.id;
    let reply = |status: u16, body: serde_json::Value| {
        serde_json::to_vec(&RelayResponse { id, status, body }).expect("serializable response")
    };
    if !request.path.starts_with('/') || request.path.starts_with("/noise") {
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
    let Ok(bytes) = axum::body::to_bytes(response.into_body(), MAX_PLAINTEXT).await else {
        return reply(502, "response too large".into());
    };
    let body = serde_json::from_slice(&bytes)
        .unwrap_or_else(|_| serde_json::Value::String(String::from_utf8_lossy(&bytes).into_owned()));
    let encoded = reply(status, body);
    if encoded.len() > MAX_PLAINTEXT {
        return reply(502, "response too large".into());
    }
    encoded
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{http::HeaderMap, routing::post};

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
            let length = handshake.read_message(&hex(&first.ciphertext), &mut buffer).unwrap();
            assert_eq!(buffer[..length], hex(&first.payload));
            let length = handshake.write_message(&hex(&second.payload), &mut buffer).unwrap();
            assert_eq!(buffer[..length], hex(&second.ciphertext));
            assert_eq!(handshake.get_handshake_hash(), hex(&vector.handshake_hash));

            let mut session = Session(handshake.into_transport_mode().unwrap());
            for (index, message) in vector.messages.iter().enumerate().skip(2) {
                if index % 2 == 0 {
                    assert_eq!(session.decrypt(&hex(&message.ciphertext)).unwrap(), hex(&message.payload));
                } else {
                    assert_eq!(session.encrypt(&hex(&message.payload)).unwrap(), hex(&message.ciphertext));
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
        assert_eq!(accepted.payload, b"{}");
        let mut payload = vec![0; MAX_MESSAGE];
        initiator.read_message(&accepted.reply, &mut payload).unwrap();
        (Session(initiator.into_transport_mode().unwrap()), accepted.session)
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
        let response: RelayResponse =
            serde_json::from_slice(&dispatch(&app, Some("secret"), request).await).unwrap();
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
        let response: RelayResponse =
            serde_json::from_slice(&dispatch(&app, None, request).await).unwrap();
        assert_eq!(response.status, 400);
    }
}
