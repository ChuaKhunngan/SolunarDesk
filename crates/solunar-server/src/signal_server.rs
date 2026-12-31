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
//! Server enforces Ed25519 registration ownership, `from_id` binding, strict size caps
//! (`MAX_ENVELOPE_BYTES`), and per-connection rate limiting, and NEVER decrypts `kem_blob`
//! or `ciphertext`.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{UnparsedPublicKey, ED25519};
use solunar_protocol::signal_v2::{SignalEnvelope, MAX_ENVELOPE_BYTES, MAX_ID_BYTES};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, RwLock};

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
const OWNER_EXPIRY: Duration = Duration::from_secs(180 * 86_400);
const MAX_QUERY_IDS: usize = 64;
const RATE_WINDOW: Duration = Duration::from_secs(10);
const MAX_MSGS_PER_WINDOW: usize = 40;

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
    tx: mpsc::UnboundedSender<Vec<u8>>,
}

#[derive(Clone, Default)]
pub struct SignalHub {
    peers: Arc<RwLock<HashMap<String, PeerEntry>>>,
    owners: Arc<RwLock<HashMap<String, ([u8; 32], Instant)>>>,
    next_conn_id: Arc<AtomicU64>,
}

impl SignalHub {
    pub fn new() -> Self {
        Self::default()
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
        let now = Instant::now();
        let mut owners = self.owners.write().await;
        if let Some((existing_pk, last_seen)) = owners.get_mut(base_id) {
            if now.saturating_duration_since(*last_seen) < OWNER_EXPIRY {
                if *existing_pk != pk {
                    return false;
                }
                if !is_ephemeral {
                    *last_seen = now;
                }
                return true;
            }
        }
        if !is_ephemeral {
            owners.insert(base_id.to_string(), (pk, now));
        }
        true
    }

    async fn handle_conn(&self, stream: TcpStream) -> std::io::Result<()> {
        let conn_id = self.next_conn_id.fetch_add(1, Ordering::Relaxed) + 1;
        let (mut rd, mut wr) = stream.into_split();
        let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
        let rng = SystemRandom::new();

        let writer = tokio::spawn(async move {
            while let Some(frame) = rx.recv().await {
                if wr.write_all(&frame).await.is_err() {
                    break;
                }
            }
        });

        let mut registered_id: Option<String> = None;
        let mut pending_challenge: Option<([u8; 32], Instant)> = None;
        let mut window_start = Instant::now();
        let mut window_count: usize = 0;

        loop {
            let tag = match rd.read_u8().await {
                Ok(t) => t,
                Err(_) => break,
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
                    let _ = tx.send(vec![FRAME_PONG]);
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
                    let _ = tx.send(frame);
                }
                FRAME_REGISTER => {
                    let len = rd.read_u16().await? as usize;
                    if len == 0 || len > MAX_ID_BYTES {
                        let _ = tx.send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }
                    let mut id_buf = vec![0u8; len];
                    rd.read_exact(&mut id_buf).await?;
                    let mut pk = [0u8; 32];
                    rd.read_exact(&mut pk).await?;
                    let mut sig = [0u8; 64];
                    rd.read_exact(&mut sig).await?;

                    let Ok(id) = String::from_utf8(id_buf) else {
                        let _ = tx.send(vec![FRAME_REGISTER_ERR]);
                        break;
                    };

                    let Some((nonce, issued_at)) = pending_challenge.take() else {
                        let _ = tx.send(vec![FRAME_REGISTER_ERR]);
                        break;
                    };
                    if issued_at.elapsed() > AUTH_CHALLENGE_TTL {
                        let _ = tx.send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    let payload = build_register_sig_payload(&id, &nonce, &pk);
                    if UnparsedPublicKey::new(&ED25519, &pk)
                        .verify(&payload, &sig)
                        .is_err()
                    {
                        let _ = tx.send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    if !self.check_and_bind_owner(&id, pk).await {
                        let _ = tx.send(vec![FRAME_REGISTER_ERR]);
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
                    let _ = tx.send(vec![FRAME_REGISTER_OK]);
                }
                FRAME_QUERY_ONLINE => {
                    let count = rd.read_u16().await? as usize;
                    if count > MAX_QUERY_IDS {
                        break;
                    }
                    let mut query_ids = Vec::with_capacity(count);
                    let mut invalid = false;
                    for _ in 0..count {
                        let len = rd.read_u16().await? as usize;
                        if len == 0 || len > MAX_ID_BYTES {
                            invalid = true;
                            break;
                        }
                        let mut id_buf = vec![0u8; len];
                        rd.read_exact(&mut id_buf).await?;
                        match String::from_utf8(id_buf) {
                            Ok(id) => query_ids.push(id),
                            Err(_) => {
                                invalid = true;
                                break;
                            }
                        }
                    }
                    if invalid {
                        break;
                    }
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
                    let _ = tx.send(frame);
                }
                FRAME_ENVELOPE => {
                    let Some(sender_id) = registered_id.as_deref() else {
                        break;
                    };
                    let len = rd.read_u32().await? as usize;
                    if len == 0 || len > MAX_ENVELOPE_BYTES {
                        break;
                    }
                    let mut raw = vec![0u8; len];
                    rd.read_exact(&mut raw).await?;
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
                            if peer_tx.send(frame).is_err() {
                                let mut offline = Vec::with_capacity(3 + env.to_id.len());
                                offline.push(FRAME_OFFLINE);
                                offline.extend_from_slice(&(env.to_id.len() as u16).to_be_bytes());
                                offline.extend_from_slice(env.to_id.as_bytes());
                                let _ = tx.send(offline);
                            }
                        }
                        None => {
                            let mut frame = Vec::with_capacity(3 + env.to_id.len());
                            frame.push(FRAME_OFFLINE);
                            frame.extend_from_slice(&(env.to_id.len() as u16).to_be_bytes());
                            frame.extend_from_slice(env.to_id.as_bytes());
                            let _ = tx.send(frame);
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

pub async fn start_signal(bind: SocketAddr) -> std::io::Result<SocketAddr> {
    let listener = TcpListener::bind(bind).await?;
    let local = listener.local_addr()?;
    let hub = SignalHub::new();
    tokio::spawn(async move {
        let _ = hub.run(listener).await;
    });
    Ok(local)
}
