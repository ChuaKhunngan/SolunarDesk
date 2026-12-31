// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Standalone persistent Home-Relay (`BYOR Relay v2`).
//!
//! Completely independent of `signal_server` — stores zero global device state
//! and authenticates callers with a short-lived HMAC-SHA256 token signed by
//! the relay owner's secret key.
//!
//! Control framing before switching into raw bidirectional byte piping:
//! - `0x10` + `u16 id_len` + `device_id` + `u64 exp_ms` + `32B sig` : Host registers Home-Relay.
//! - `0x11` + `u16 id_len` + `device_id` + `u64 exp_ms` + `32B sig` : Controller pairs immediately.
//! - Server responds `0x00` (OK / paired) or `0x01` (rejected / host offline).

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use sha2::{Digest, Sha256};
use solunar_protocol::signal_v2::MAX_ID_BYTES;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Mutex;

pub const RELAY_HOST_REGISTER: u8 = 0x10;
pub const RELAY_CLIENT_PAIR: u8 = 0x11;
pub const RELAY_OK: u8 = 0x00;
pub const RELAY_ERR: u8 = 0x01;

const MAX_WAIT_TTL: Duration = Duration::from_secs(75);
const MAX_WAIT_PER_DEVICE: usize = 4;

fn ct_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff: u8 = 0;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Compute a 32-byte keyed SHA-256 token for `(device_id, expires_at_ms)`.
pub fn sign_relay_token(secret: &[u8], device_id: &str, expires_at_ms: u64) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(b"SOLUNAR_BYOR_V2:");
    h.update((secret.len() as u32).to_le_bytes());
    h.update(secret);
    h.update((device_id.len() as u16).to_le_bytes());
    h.update(device_id.as_bytes());
    h.update(expires_at_ms.to_le_bytes());
    h.finalize().into()
}

pub fn verify_relay_token(secret: &[u8], device_id: &str, expires_at_ms: u64, token: &[u8]) -> bool {
    if token.len() != 32 {
        return false;
    }
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    if expires_at_ms < now_ms {
        return false;
    }
    let expected = sign_relay_token(secret, device_id, expires_at_ms);
    let mut tok_arr = [0u8; 32];
    tok_arr.copy_from_slice(token);
    ct_eq_32(&expected, &tok_arr)
}

#[derive(Clone)]
pub struct RelayServer {
    secret: Arc<Vec<u8>>,
    waiting_hosts: Arc<Mutex<HashMap<String, VecDeque<([u8; 32], TcpStream, Instant)>>>>,
}

impl RelayServer {
    pub fn new(secret: Vec<u8>) -> Self {
        Self {
            secret: Arc::new(secret),
            waiting_hosts: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub async fn run(&self, listener: TcpListener) -> std::io::Result<()> {
        loop {
            let (stream, _addr) = listener.accept().await?;
            let _ = stream.set_nodelay(true);
            let srv = self.clone();
            tokio::spawn(async move {
                let _ = srv.handle_conn(stream).await;
            });
        }
    }

    fn prune_expired(hosts: &mut HashMap<String, VecDeque<([u8; 32], TcpStream, Instant)>>) {
        hosts.retain(|_, q| {
            q.retain(|(_, _, inserted_at)| inserted_at.elapsed() < MAX_WAIT_TTL);
            !q.is_empty()
        });
    }

    async fn handle_conn(&self, mut stream: TcpStream) -> std::io::Result<()> {
        let role = stream.read_u8().await?;
        let id_len = stream.read_u16().await? as usize;
        if id_len == 0 || id_len > MAX_ID_BYTES {
            let _ = stream.write_u8(RELAY_ERR).await;
            return Ok(());
        }
        let mut id_buf = vec![0u8; id_len];
        stream.read_exact(&mut id_buf).await?;
        let Ok(device_id) = String::from_utf8(id_buf) else {
            let _ = stream.write_u8(RELAY_ERR).await;
            return Ok(());
        };
        let expires_at_ms = stream.read_u64().await?;
        let mut token = [0u8; 32];
        stream.read_exact(&mut token).await?;

        if !verify_relay_token(&self.secret, &device_id, expires_at_ms, &token) {
            let _ = stream.write_u8(RELAY_ERR).await;
            return Ok(());
        }

        let now = Instant::now();
        match role {
            RELAY_HOST_REGISTER => {
                // Keep up to MAX_WAIT_PER_DEVICE parked host sockets per device_id,
                // matched by exact token so concurrent requests cannot evict each other.
                let mut hosts = self.waiting_hosts.lock().await;
                Self::prune_expired(&mut hosts);
                let queue = hosts.entry(device_id).or_default();
                while queue.len() >= MAX_WAIT_PER_DEVICE {
                    queue.pop_front();
                }
                queue.push_back((token, stream, now));
            }
            RELAY_CLIENT_PAIR => {
                let maybe_host = {
                    let mut hosts = self.waiting_hosts.lock().await;
                    Self::prune_expired(&mut hosts);
                    let mut matched = None;
                    if let Some(queue) = hosts.get_mut(&device_id) {
                        if let Some(pos) = queue.iter().position(|(t, _, _)| ct_eq_32(t, &token)) {
                            matched = queue.remove(pos).map(|(_, s, _)| s);
                        }
                        if queue.is_empty() {
                            hosts.remove(&device_id);
                        }
                    }
                    matched
                };
                let Some(mut host_stream) = maybe_host else {
                    let _ = stream.write_u8(RELAY_ERR).await;
                    return Ok(());
                };
                if host_stream.write_u8(RELAY_OK).await.is_err() {
                    let _ = stream.write_u8(RELAY_ERR).await;
                    return Ok(());
                }
                stream.write_u8(RELAY_OK).await?;
                let _ = tokio::io::copy_bidirectional(&mut stream, &mut host_stream).await;
            }
            _ => {
                let _ = stream.write_u8(RELAY_ERR).await;
            }
        }
        Ok(())
    }
}

pub async fn start_relay(bind: SocketAddr, secret: Vec<u8>) -> std::io::Result<SocketAddr> {
    let listener = TcpListener::bind(bind).await?;
    let local = listener.local_addr()?;
    let srv = RelayServer::new(secret);
    tokio::spawn(async move {
        let _ = srv.run(listener).await;
    });
    Ok(local)
}
