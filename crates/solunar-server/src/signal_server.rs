// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Standalone `Signal v2` blind-forwarding router.
//!
//! Frame format (length-prefixed TCP; WSS carries the same payload frames verbatim):
//! - `0x08`                                                          : Client requests 32B auth challenge; server replies `0x08` + `32B nonce`.
//! - `0x01` + `u16 len` + `device_id` + `32B ed25519_pk` + `64B sig` : Authenticated register; server replies `0x09` (OK) or `0x0a` (ERR).
//! - `0x02` + `u32 len` + `SignalEnvelope`                           : Blind-forward E2E envelope to `env.to_id` (`env.from_id` must match registered ID).
//! - `0x03` + `u16 len` + `device_id (UTF-8)`                        : Server -> client offline notification.
//! - `0x04`                                                          : Client keepalive ping.
//! - `0x05`                                                          : Server keepalive pong.
//! - `0x06` + `u16 count` + `[u16 len + id]*`                        : Query online peer IDs.
//! - `0x07` + `u16 count` + `[u16 len + id]*`                        : Online peer IDs result.
//!
//! Server enforces Ed25519 registration ownership (optionally persisted to disk via
//! `SOLUNAR_SIGNAL_OWNERS_PATH`), `from_id` binding, bounded per-connection outbound queues,
//! idle/frame I/O timeouts, strict size caps (`MAX_ENVELOPE_BYTES`), and per-connection rate
//! limiting, and NEVER decrypts `kem_blob` or `ciphertext`.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{UnparsedPublicKey, ED25519};
use solunar_protocol::signal_v2::{SignalEnvelope, MAX_ENVELOPE_BYTES, MAX_ID_BYTES};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, RwLock};
use tokio::time::timeout;

pub const FRAME_REGISTER: u8 = 0x01;
pub const FRAME_ENVELOPE: u8 = 0x02;
pub const FRAME_OFFLINE: u8 = 0x03;
pub const FRAME_PING: u8 = 0x04;
pub const FRAME_PONG: u8 = 0x05;
pub const FRAME_QUERY_ONLINE: u8 = 0x06;
pub const FRAME_ONLINE_RESULT: u8 = 0x07;
pub const FRAME_AUTH_CHALLENGE: u8 = 0x08;
pub const FRAME_REGISTER_OK: u8 = 0x09;
pub const FRAME_REGISTER_ERR: u8 = 0x0a;

const REG_SIG_DOMAIN: &[u8] = b"SOLUNAR_SIG_V2_REG:";
const AUTH_CHALLENGE_TTL: Duration = Duration::from_secs(15);
const OWNER_EXPIRY_SECS: u64 = 180 * 86_400;
const MAX_QUERY_IDS: usize = 64;
const RATE_WINDOW: Duration = Duration::from_secs(10);
const MAX_MSGS_PER_WINDOW: usize = 40;
const OUTBOUND_QUEUE_CAP: usize = 64;
const IDLE_READ_TIMEOUT: Duration = Duration::from_secs(90);
const FRAME_IO_TIMEOUT: Duration = Duration::from_secs(10);

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn hex_encode_32(bytes: &[u8; 32]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn hex_decode_32(s: &str) -> Option<[u8; 32]> {
    let bytes = s.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for i in 0..32 {
        let hi = (bytes[i * 2] as char).to_digit(16)? as u8;
        let lo = (bytes[i * 2 + 1] as char).to_digit(16)? as u8;
        out[i] = (hi << 4) | lo;
    }
    Some(out)
}

fn load_owners_file(path: &Path) -> HashMap<String, ([u8; 32], u64)> {
    let mut map = HashMap::new();
    let Ok(text) = std::fs::read_to_string(path) else {
        return map;
    };
    let now = now_unix_secs();
    for line in text.lines() {
        let mut parts = line.split('\t');
        let (Some(id), Some(pk_hex), Some(ts_str)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        if id.is_empty() || id.len() > MAX_ID_BYTES {
            continue;
        }
        let (Some(pk), Ok(ts)) = (hex_decode_32(pk_hex), ts_str.parse::<u64>()) else {
            continue;
        };
        if now.saturating_sub(ts) < OWNER_EXPIRY_SECS {
            map.insert(id.to_owned(), (pk, ts));
        }
    }
    map
}

fn save_owners_file(path: &Path, owners: &HashMap<String, ([u8; 32], u64)>) {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            let _ = std::fs::create_dir_all(parent);
        }
    }
    let mut buf = String::with_capacity(owners.len() * 96);
    for (id, (pk, ts)) in owners {
        buf.push_str(id);
        buf.push('\t');
        buf.push_str(&hex_encode_32(pk));
        buf.push('\t');
        buf.push_str(&ts.to_string());
        buf.push('\n');
    }
    let tmp = path.with_extension("tmp");
    if std::fs::write(&tmp, buf).is_ok() {
        let _ = std::fs::rename(&tmp, path);
    }
}

/// Canonical byte payload signed by a client's Ed25519 identity key during `FRAME_REGISTER`.
pub fn build_register_sig_payload(id: &str, nonce: &[u8; 32], pk: &[u8; 32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(REG_SIG_DOMAIN.len() + 2 + id.len() + 32 + 32);
    out.extend_from_slice(REG_SIG_DOMAIN);
    out.extend_from_slice(&(id.len() as u16).to_le_bytes());
    out.extend_from_slice(id.as_bytes());
    out.extend_from_slice(nonce);
    out.extend_from_slice(pk);
    out
}

#[derive(Clone)]
struct PeerEntry {
    conn_id: u64,
    tx: mpsc::Sender<Vec<u8>>,
}

#[derive(Clone, Default)]
pub struct SignalHub {
    peers: Arc<RwLock<HashMap<String, PeerEntry>>>,
    owners: Arc<RwLock<HashMap<String, ([u8; 32], u64)>>>,
    owners_path: Option<Arc<PathBuf>>,
    next_conn_id: Arc<AtomicU64>,
}

impl SignalHub {
    pub fn new() -> Self {
        match std::env::var_os("SOLUNAR_SIGNAL_OWNERS_PATH") {
            Some(p) if !p.is_empty() => Self::with_owners_path(PathBuf::from(p)),
            _ => Self::default(),
        }
    }

    pub fn with_owners_path(path: PathBuf) -> Self {
        let loaded = load_owners_file(&path);
        Self {
            peers: Arc::new(RwLock::new(HashMap::new())),
            owners: Arc::new(RwLock::new(loaded)),
            owners_path: Some(Arc::new(path)),
            next_conn_id: Arc::new(AtomicU64::new(0)),
        }
    }

    pub async fn run(&self, listener: TcpListener) -> std::io::Result<()> {
        loop {
            let (stream, _addr) = listener.accept().await?;
            let _ = stream.set_nodelay(true);
            let hub = self.clone();
            tokio::spawn(async move {
                let _ = hub.handle_conn(stream).await;
            });
        }
    }

    async fn check_and_bind_owner(&self, peer_id: &str, pk: [u8; 32]) -> bool {
        let (base_id, is_ephemeral) = match peer_id.find(":c:") {
            Some(idx) => (&peer_id[..idx], true),
            None => (peer_id, false),
        };
        if base_id.is_empty() {
            return false;
        }
        let now = now_unix_secs();
        let mut owners = self.owners.write().await;
        let mut changed = false;
        if let Some((existing_pk, last_seen)) = owners.get_mut(base_id) {
            if now.saturating_sub(*last_seen) < OWNER_EXPIRY_SECS {
                if *existing_pk != pk {
                    return false;
                }
                if !is_ephemeral {
                    *last_seen = now;
                    changed = true;
                }
                if changed {
                    if let Some(ref path) = self.owners_path {
                        save_owners_file(path, &owners);
                    }
                }
                return true;
            }
        }
        if !is_ephemeral {
            owners.insert(base_id.to_string(), (pk, now));
            if let Some(ref path) = self.owners_path {
                save_owners_file(path, &owners);
            }
        }
        true
    }

    async fn handle_conn(&self, stream: TcpStream) -> std::io::Result<()> {
        let conn_id = self.next_conn_id.fetch_add(1, Ordering::Relaxed) + 1;
        let (mut rd, mut wr) = stream.into_split();
        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(OUTBOUND_QUEUE_CAP);
        let rng = SystemRandom::new();

        let writer = tokio::spawn(async move {
            while let Some(frame) = rx.recv().await {
                if timeout(FRAME_IO_TIMEOUT, wr.write_all(&frame))
                    .await
                    .ok()
                    .and_then(|r| r.ok())
                    .is_none()
                {
                    break;
                }
            }
        });

        let mut registered_id: Option<String> = None;
        let mut pending_challenge: Option<([u8; 32], Instant)> = None;
        let mut window_start = Instant::now();
        let mut window_count: usize = 0;

        loop {
            let tag = match timeout(IDLE_READ_TIMEOUT, rd.read_u8()).await {
                Ok(Ok(t)) => t,
                _ => break,
            };

            if window_start.elapsed() >= RATE_WINDOW {
                window_start = Instant::now();
                window_count = 0;
            }
            window_count += 1;
            if window_count > MAX_MSGS_PER_WINDOW {
                // Hard anti-spam drop.
                break;
            }

            match tag {
                FRAME_PING => {
                    if tx.try_send(vec![FRAME_PONG]).is_err() {
                        break;
                    }
                }
                FRAME_AUTH_CHALLENGE => {
                    let mut nonce = [0u8; 32];
                    if rng.fill(&mut nonce).is_err() {
                        break;
                    }
                    pending_challenge = Some((nonce, Instant::now()));
                    let mut frame = Vec::with_capacity(33);
                    frame.push(FRAME_AUTH_CHALLENGE);
                    frame.extend_from_slice(&nonce);
                    if tx.try_send(frame).is_err() {
                        break;
                    }
                }
                FRAME_REGISTER => {
                    let Ok(Ok(len)) = timeout(FRAME_IO_TIMEOUT, rd.read_u16()).await else {
                        break;
                    };
                    let len = len as usize;
                    if len == 0 || len > MAX_ID_BYTES {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }
                    let mut id_buf = vec![0u8; len];
                    let mut pk = [0u8; 32];
                    let mut sig = [0u8; 64];
                    let read_res = timeout(FRAME_IO_TIMEOUT, async {
                        rd.read_exact(&mut id_buf).await?;
                        rd.read_exact(&mut pk).await?;
                        rd.read_exact(&mut sig).await?;
                        Ok::<(), std::io::Error>(())
                    })
                    .await;
                    if !matches!(read_res, Ok(Ok(()))) {
                        break;
                    }

                    let Ok(id) = String::from_utf8(id_buf) else {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    };

                    let Some((nonce, issued_at)) = pending_challenge.take() else {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    };
                    if issued_at.elapsed() > AUTH_CHALLENGE_TTL {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    let payload = build_register_sig_payload(&id, &nonce, &pk);
                    if UnparsedPublicKey::new(&ED25519, &pk)
                        .verify(&payload, &sig)
                        .is_err()
                    {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    if !self.check_and_bind_owner(&id, pk).await {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    let mut peers = self.peers.write().await;
                    if let Some(old) = registered_id.replace(id.clone()) {
                        if peers.get(&old).is_some_and(|e| e.conn_id == conn_id) {
                            peers.remove(&old);
                        }
                    }
                    peers.insert(
                        id,
                        PeerEntry {
                            conn_id,
                            tx: tx.clone(),
                        },
                    );
                    if tx.try_send(vec![FRAME_REGISTER_OK]).is_err() {
                        break;
                    }
                }
                FRAME_QUERY_ONLINE => {
                    let Ok(Ok(count)) = timeout(FRAME_IO_TIMEOUT, rd.read_u16()).await else {
                        break;
                    };
                    let count = count as usize;
                    if count > MAX_QUERY_IDS {
                        break;
                    }
                    let read_ids = timeout(FRAME_IO_TIMEOUT, async {
                        let mut query_ids = Vec::with_capacity(count);
                        for _ in 0..count {
                            let len = rd.read_u16().await? as usize;
                            if len == 0 || len > MAX_ID_BYTES {
                                return Err(std::io::Error::new(
                                    std::io::ErrorKind::InvalidData,
                                    "invalid query id len",
                                ));
                            }
                            let mut id_buf = vec![0u8; len];
                            rd.read_exact(&mut id_buf).await?;
                            let id = String::from_utf8(id_buf).map_err(|_| {
                                std::io::Error::new(
                                    std::io::ErrorKind::InvalidData,
                                    "invalid utf8 query id",
                                )
                            })?;
                            query_ids.push(id);
                        }
                        Ok::<Vec<String>, std::io::Error>(query_ids)
                    })
                    .await;
                    let Ok(Ok(query_ids)) = read_ids else {
                        break;
                    };
                    let peers = self.peers.read().await;
                    let online_ids: Vec<&str> = query_ids
                        .iter()
                        .filter(|id| peers.contains_key(id.as_str()))
                        .map(String::as_str)
                        .collect();
                    let mut total = 3;
                    for id in &online_ids {
                        total += 2 + id.len();
                    }
                    let mut frame = Vec::with_capacity(total);
                    frame.push(FRAME_ONLINE_RESULT);
                    frame.extend_from_slice(&(online_ids.len() as u16).to_be_bytes());
                    for id in online_ids {
                        frame.extend_from_slice(&(id.len() as u16).to_be_bytes());
                        frame.extend_from_slice(id.as_bytes());
                    }
                    if tx.try_send(frame).is_err() {
                        break;
                    }
                }
                FRAME_ENVELOPE => {
                    let Some(sender_id) = registered_id.as_deref() else {
                        break;
                    };
                    let Ok(Ok(len)) = timeout(FRAME_IO_TIMEOUT, rd.read_u32()).await else {
                        break;
                    };
                    let len = len as usize;
                    if len == 0 || len > MAX_ENVELOPE_BYTES {
                        break;
                    }
                    let mut raw = vec![0u8; len];
                    if !matches!(timeout(FRAME_IO_TIMEOUT, rd.read_exact(&mut raw)).await, Ok(Ok(_)))
                    {
                        break;
                    }
                    let Ok(env) = SignalEnvelope::decode(&raw) else {
                        break;
                    };
                    if env.from_id != sender_id {
                        break;
                    }
                    let target_tx = self.peers.read().await.get(&env.to_id).map(|e| e.tx.clone());
                    match target_tx {
                        Some(peer_tx) => {
                            let mut frame = Vec::with_capacity(5 + raw.len());
                            frame.push(FRAME_ENVELOPE);
                            frame.extend_from_slice(&(raw.len() as u32).to_be_bytes());
                            frame.extend_from_slice(&raw);
                            if peer_tx.try_send(frame).is_err() {
                                let mut offline = Vec::with_capacity(3 + env.to_id.len());
                                offline.push(FRAME_OFFLINE);
                                offline.extend_from_slice(&(env.to_id.len() as u16).to_be_bytes());
                                offline.extend_from_slice(env.to_id.as_bytes());
                                let _ = tx.try_send(offline);
                            }
                        }
                        None => {
                            let mut frame = Vec::with_capacity(3 + env.to_id.len());
                            frame.push(FRAME_OFFLINE);
                            frame.extend_from_slice(&(env.to_id.len() as u16).to_be_bytes());
                            frame.extend_from_slice(env.to_id.as_bytes());
                            let _ = tx.try_send(frame);
                        }
                    }
                }
                _ => break,
            }
        }

        if let Some(id) = registered_id {
            let mut peers = self.peers.write().await;
            if peers.get(&id).is_some_and(|e| e.conn_id == conn_id) {
                peers.remove(&id);
            }
        }
        drop(tx);
        let _ = writer.await;
        Ok(())
    }
}

pub async fn serve(bind: SocketAddr) -> std::io::Result<()> {
    let listener = TcpListener::bind(bind).await?;
    let hub = SignalHub::new();
    hub.run(listener).await
}

pub async fn start_signal(bind: SocketAddr) -> std::io::Result<SocketAddr> {
    let listener = TcpListener::bind(bind).await?;
    let local = listener.local_addr()?;
    let hub = SignalHub::new();
    tokio::spawn(async move {
        let _ = hub.run(listener).await;
    });
    Ok(local)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn owners_persist_across_signal_hub_restarts() {
        let tmp_path = std::env::temp_dir().join(format!(
            "solunar_signal_owners_test_{}.tsv",
            now_unix_secs()
        ));
        let _ = std::fs::remove_file(&tmp_path);

        let pk_a = [0x11u8; 32];
        let pk_b = [0x22u8; 32];

        {
            let hub1 = SignalHub::with_owners_path(tmp_path.clone());
            assert!(hub1.check_and_bind_owner("173551113", pk_a).await);
            assert!(!hub1.check_and_bind_owner("173551113", pk_b).await);
        }

        // Simulate process restart: new SignalHub loads owners from disk.
        {
            let hub2 = SignalHub::with_owners_path(tmp_path.clone());
            assert!(
                !hub2.check_and_bind_owner("173551113", pk_b).await,
                "hijacker must be rejected even immediately after server restart"
            );
            assert!(hub2.check_and_bind_owner("173551113", pk_a).await);
            assert!(hub2.check_and_bind_owner("173551113:c:ephem1", pk_a).await);
            assert!(!hub2.check_and_bind_owner("173551113:c:ephem2", pk_b).await);
        }

        let _ = std::fs::remove_file(&tmp_path);
    }
}
