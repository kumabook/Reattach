//! Pairing on the local network: devices on the same Wi-Fi connect straight to the Noise
//! endpoint, which listens on every interface while the rest of the API stays on loopback.

use std::io;
use std::net::{IpAddr, UdpSocket};
use std::path::Path;
use std::process::Command;

use base64::{engine::general_purpose::URL_SAFE_NO_PAD as BASE64URL, Engine};

const LAN_FILE: &str = "lan";

/// `REATTACHD_LAN_PORT`, or the port after the API's.
pub fn port(api_port: u16) -> u16 {
    std::env::var("REATTACHD_LAN_PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(api_port + 1)
}

pub fn configured(data_dir: &Path) -> bool {
    data_dir.join(LAN_FILE).exists()
}

pub fn save(data_dir: &Path, enabled: bool) -> io::Result<()> {
    let path = data_dir.join(LAN_FILE);
    if enabled {
        std::fs::write(path, "")
    } else {
        match std::fs::remove_file(path) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        }
    }
}

/// The Bonjour name on macOS, which survives the router handing out a new address;
/// elsewhere the private IPv4 address of the default route.
pub fn host() -> Option<String> {
    if cfg!(target_os = "macos") {
        let name = Command::new("scutil")
            .args(["--get", "LocalHostName"])
            .output()
            .ok()
            .filter(|out| out.status.success())
            .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
            .filter(|name| !name.is_empty());
        if let Some(name) = name {
            return Some(format!("{}.local", name));
        }
    }
    // Connecting a UDP socket only picks the route; nothing is sent.
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.0.2.1:9").ok()?;
    match socket.local_addr().ok()?.ip() {
        IpAddr::V4(ip) if ip.is_private() => Some(ip.to_string()),
        _ => None,
    }
}

pub fn pairing_url(host: &str, port: u16, machine_key: &[u8]) -> String {
    format!(
        "ws://{}:{}/noise?key={}",
        host,
        port,
        BASE64URL.encode(machine_key)
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_setting_is_a_marker_file() {
        let dir = std::env::temp_dir().join(format!("reattach-lan-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        assert!(!configured(&dir));
        save(&dir, true).unwrap();
        assert!(configured(&dir));
        save(&dir, false).unwrap();
        save(&dir, false).unwrap();
        assert!(!configured(&dir));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn pairing_url_points_at_the_noise_endpoint() {
        assert_eq!(
            pairing_url("mac.local", 8788, &[0xfb; 4]),
            "ws://mac.local:8788/noise?key=-_v7-w"
        );
    }
}
