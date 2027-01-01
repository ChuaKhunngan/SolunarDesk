// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Standalone `Signal v2` blind-forwarding router.
//!
//! Transport auto-detection on a single listening port:
//! - **RFC 6455 WebSocket** (`ws://` direct or `wss://` behind Caddy/Nginx/Cloudflare):
//!   detected automatically when the connection begins with an HTTP `GET` upgrade request.
//!   Each WebSocket Binary message carries one complete Signal v2 frame verbatim; Text `"ping"`
//!   is answered with Text `"pong"` (matching Cloudflare Durable Object hibernation keepalive)
//!   and WebSocket Ping control frames are answered with Pong. Plain HTTP `GET` requests
//!   without `Sec-WebSocket-Key` receive `200 OK` for reverse-proxy / uptime health checks.
//! - **Raw length-prefixed TCP** (legacy `ip:port` / LAN / unit tests):
//!   detected automatically for all non-HTTP connections with zero handshake overhead.
//!
//! Frame format (shared across WebSocket Binary messages and raw TCP):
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

use ring::digest::{digest, SHA1_FOR_LEGACY_USE_ONLY};
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{UnparsedPublicKey, ED25519};
use solunar_protocol::signal_v2::{SignalEnvelope, MAX_ENVELOPE_BYTES, MAX_ID_BYTES};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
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
const WS_CTRL_QUEUE_CAP: usize = 8;
const IDLE_READ_TIMEOUT: Duration = Duration::from_secs(90);
const FRAME_IO_TIMEOUT: Duration = Duration::from_secs(10);

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_HTTP_HEADER_BYTES: usize = 8192;
const MAX_WS_MSG_BYTES: usize = MAX_ENVELOPE_BYTES + 64;
const WS_OP_CONT: u8 = 0x00;
const WS_OP_TEXT: u8 = 0x01;
const WS_OP_BINARY: u8 = 0x02;
const WS_OP_CLOSE: u8 = 0x08;
const WS_OP_PING: u8 = 0x09;
const WS_OP_PONG: u8 = 0x0a;

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    let mut i = 0;
    while i < input.len() {
        let b0 = input[i] as u32;
        let b1 = if i + 1 < input.len() { input[i + 1] as u32 } else { 0 };
        let b2 = if i + 2 < input.len() { input[i + 2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if i + 1 < input.len() {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if i + 2 < input.len() {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        i += 3;
    }
    out
}

fn compute_ws_accept(client_key: &str) -> String {
    let mut combined = String::with_capacity(client_key.len() + WS_GUID.len());
    combined.push_str(client_key);
    combined.push_str(WS_GUID);
    let hash = digest(&SHA1_FOR_LEGACY_USE_ONLY, combined.as_bytes());
    base64_encode(hash.as_ref())
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4)
        .position(|w| w == b"\r\n\r\n")
        .map(|pos| pos + 4)
}

/// Complete an RFC 6455 HTTP/1.1 WebSocket upgrade on `stream`.
/// Returns `Ok(Some(leftover_bytes))` on successful `101 Switching Protocols`,
/// or `Ok(None)` if the request was a plain HTTP health-check (already answered `200 OK`).
async fn accept_ws_handshake(stream: &mut TcpStream) -> std::io::Result<Option<Vec<u8>>> {
    let mut buf = Vec::with_capacity(1024);
    let mut tmp = [0u8; 1024];
    let header_end = loop {
        let n = timeout(FRAME_IO_TIMEOUT, stream.read(&mut tmp))
            .await
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "ws handshake timeout"))??;
        if n == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "eof during ws handshake",
            ));
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(end) = find_header_end(&buf) {
            break end;
        }
        if buf.len() > MAX_HTTP_HEADER_BYTES {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "http headers too large",
            ));
        }
    };

    let header_str = std::str::from_utf8(&buf[..header_end]).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid utf8 http headers")
    })?;
    let mut lines = header_str.split("\r\n");
    let request_line = lines.next().unwrap_or("");
    if !request_line.starts_with("GET ") {
        let _ = timeout(
            FRAME_IO_TIMEOUT,
            stream.write_all(
                b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            ),
        )
        .await;
        return Ok(None);
    }

    let mut ws_key: Option<&str> = None;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("sec-websocket-key") {
                let v = value.trim();
                if !v.is_empty() && v.len() <= 128 {
                    ws_key = Some(v);
                }
            }
        }
    }

    let Some(key) = ws_key else {
        // Plain HTTP probe (e.g. reverse-proxy / uptime health check).
        let _ = timeout(
            FRAME_IO_TIMEOUT,
            stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK",
            ),
        )
        .await;
        return Ok(None);
    };

    let accept = compute_ws_accept(key);
    let resp = format!(
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: {accept}\r\n\r\n"
    );
    timeout(FRAME_IO_TIMEOUT, stream.write_all(resp.as_bytes()))
        .await
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "ws 101 write timeout"))??;

    Ok(Some(buf[header_end..].to_vec()))
}

enum IncomingMsg {
    Frame(Vec<u8>),
    WsTextPing,
}

struct WsReader {
    rd: OwnedReadHalf,
    buf: Vec<u8>,
    pos: usize,
}

impl WsReader {
    fn new(rd: OwnedReadHalf, leftover: Vec<u8>) -> Self {
        Self {
            rd,
            buf: leftover,
            pos: 0,
        }
    }

    async fn read_exact_with_timeout(
        &mut self,
        dst: &mut [u8],
        wait: Duration,
    ) -> std::io::Result<()> {
        let mut filled = 0;
        if self.pos < self.buf.len() {
            let avail = self.buf.len() - self.pos;
            let take = avail.min(dst.len());
            dst[..take].copy_from_slice(&self.buf[self.pos..self.pos + take]);
            self.pos += take;
            filled += take;
            if self.pos == self.buf.len() {
                self.buf.clear();
                self.pos = 0;
            }
        }
        if filled < dst.len() {
            timeout(wait, self.rd.read_exact(&mut dst[filled..]))
                .await
                .map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "ws read timeout"))??;
        }
        Ok(())
    }

    async fn read_frame(&mut self, first_timeout: Duration) -> std::io::Result<(bool, u8, Vec<u8>)> {
        let mut h = [0u8; 2];
        self.read_exact_with_timeout(&mut h[..1], first_timeout).await?;
        self.read_exact_with_timeout(&mut h[1..2], FRAME_IO_TIMEOUT).await?;

        let fin = (h[0] & 0x80) != 0;
        let opcode = h[0] & 0x0f;
        let masked = (h[1] & 0x80) != 0;
        let len7 = (h[1] & 0x7f) as u64;

        let payload_len: usize = match len7 {
            0..=125 => len7 as usize,
            126 => {
                let mut ext = [0u8; 2];
                self.read_exact_with_timeout(&mut ext, FRAME_IO_TIMEOUT).await?;
                u16::from_be_bytes(ext) as usize
            }
            127 => {
                let mut ext = [0u8; 8];
                self.read_exact_with_timeout(&mut ext, FRAME_IO_TIMEOUT).await?;
                let v = u64::from_be_bytes(ext);
                if v > MAX_WS_MSG_BYTES as u64 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "ws payload exceeds cap",
                    ));
                }
                v as usize
            }
            _ => unreachable!(),
        };

        if payload_len > MAX_WS_MSG_BYTES {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "ws payload exceeds cap",
            ));
        }

        let mut mask_key = [0u8; 4];
        if masked {
            self.read_exact_with_timeout(&mut mask_key, FRAME_IO_TIMEOUT).await?;
        }

        let mut payload = vec![0u8; payload_len];
        if payload_len > 0 {
            self.read_exact_with_timeout(&mut payload, FRAME_IO_TIMEOUT).await?;
            if masked {
                for (i, b) in payload.iter_mut().enumerate() {
                    *b ^= mask_key[i & 3];
                }
            }
        }
        Ok((fin, opcode, payload))
    }

    async fn read_message(
        &mut self,
        ctrl_tx: &mpsc::Sender<(u8, Vec<u8>)>,
    ) -> std::io::Result<Option<IncomingMsg>> {
        let mut msg_opcode: Option<u8> = None;
        let mut assembled = Vec::new();
        loop {
            let wait = if msg_opcode.is_none() {
                IDLE_READ_TIMEOUT
            } else {
                FRAME_IO_TIMEOUT
            };
            let (fin, opcode, payload) = self.read_frame(wait).await?;
            match opcode {
                WS_OP_CLOSE => return Ok(None),
                WS_OP_PING => {
                    if payload.len() <= 125 {
                        let _ = ctrl_tx.try_send((WS_OP_PONG, payload));
                    }
                    continue;
                }
                WS_OP_PONG => continue,
                WS_OP_TEXT | WS_OP_BINARY => {
                    if msg_opcode.is_some() {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "interleaved ws data frame",
                        ));
                    }
                    if fin {
                        if opcode == WS_OP_TEXT {
                            if payload == b"ping" {
                                return Ok(Some(IncomingMsg::WsTextPing));
                            }
                            continue;
                        }
                        return Ok(Some(IncomingMsg::Frame(payload)));
                    }
                    msg_opcode = Some(opcode);
                    assembled = payload;
                }
                WS_OP_CONT => {
                    let Some(op) = msg_opcode else {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "unexpected ws continuation frame",
                        ));
                    };
                    if assembled.len().saturating_add(payload.len()) > MAX_WS_MSG_BYTES {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "fragmented ws message exceeds cap",
                        ));
                    }
                    assembled.extend_from_slice(&payload);
                    if fin {
                        let full = std::mem::take(&mut assembled);
                        if op == WS_OP_TEXT {
                            if full == b"ping" {
                                return Ok(Some(IncomingMsg::WsTextPing));
                            }
                            msg_opcode = None;
                            continue;
                        }
                        return Ok(Some(IncomingMsg::Frame(full)));
                    }
                }
                _ => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "unknown ws opcode",
                    ));
                }
            }
        }
    }
}

async fn write_ws_frame(wr: &mut OwnedWriteHalf, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    let mut header = [0u8; 10];
    header[0] = 0x80 | (opcode & 0x0f);
    let hdr_len = if payload.len() <= 125 {
        header[1] = payload.len() as u8;
        2
    } else if payload.len() <= u16::MAX as usize {
        header[1] = 126;
        header[2..4].copy_from_slice(&(payload.len() as u16).to_be_bytes());
        4
    } else {
        header[1] = 127;
        header[2..10].copy_from_slice(&(payload.len() as u64).to_be_bytes());
        10
    };
    wr.write_all(&header[..hdr_len]).await?;
    if !payload.is_empty() {
        wr.write_all(payload).await?;
    }
    Ok(())
}

/// Read one complete Signal v2 frame from a raw length-prefixed TCP stream into the
/// exact same wire layout carried inside a WebSocket Binary message.
async fn read_tcp_frame(rd: &mut OwnedReadHalf) -> std::io::Result<Option<IncomingMsg>> {
    let tag = match timeout(IDLE_READ_TIMEOUT, rd.read_u8()).await {
        Ok(Ok(t)) => t,
        _ => return Ok(None),
    };
    match tag {
        FRAME_PING | FRAME_AUTH_CHALLENGE => Ok(Some(IncomingMsg::Frame(vec![tag]))),
        FRAME_REGISTER => {
            let Ok(Ok(len)) = timeout(FRAME_IO_TIMEOUT, rd.read_u16()).await else {
                return Ok(None);
            };
            let id_len = len as usize;
            if id_len == 0 || id_len > MAX_ID_BYTES {
                let mut frame = Vec::with_capacity(3);
                frame.push(FRAME_REGISTER);
                frame.extend_from_slice(&len.to_be_bytes());
                return Ok(Some(IncomingMsg::Frame(frame)));
            }
            let mut frame = vec![0u8; 3 + id_len + 32 + 64];
            frame[0] = FRAME_REGISTER;
            frame[1..3].copy_from_slice(&len.to_be_bytes());
            if !matches!(
                timeout(FRAME_IO_TIMEOUT, rd.read_exact(&mut frame[3..])).await,
                Ok(Ok(_))
            ) {
                return Ok(None);
            }
            Ok(Some(IncomingMsg::Frame(frame)))
        }
        FRAME_QUERY_ONLINE => {
            let Ok(Ok(count)) = timeout(FRAME_IO_TIMEOUT, rd.read_u16()).await else {
                return Ok(None);
            };
            if (count as usize) > MAX_QUERY_IDS {
                return Ok(None);
            }
            let mut frame = Vec::with_capacity(3 + (count as usize) * 16);
            frame.push(FRAME_QUERY_ONLINE);
            frame.extend_from_slice(&count.to_be_bytes());
            let read_res = timeout(FRAME_IO_TIMEOUT, async {
                for _ in 0..count {
                    let len = rd.read_u16().await?;
                    let id_len = len as usize;
                    if id_len == 0 || id_len > MAX_ID_BYTES {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "invalid query id len",
                        ));
                    }
                    frame.extend_from_slice(&len.to_be_bytes());
                    let start = frame.len();
                    frame.resize(start + id_len, 0);
                    rd.read_exact(&mut frame[start..]).await?;
                }
                Ok::<(), std::io::Error>(())
            })
            .await;
            if !matches!(read_res, Ok(Ok(()))) {
                return Ok(None);
            }
            Ok(Some(IncomingMsg::Frame(frame)))
        }
        FRAME_ENVELOPE => {
            let Ok(Ok(len)) = timeout(FRAME_IO_TIMEOUT, rd.read_u32()).await else {
                return Ok(None);
            };
            let env_len = len as usize;
            if env_len == 0 || env_len > MAX_ENVELOPE_BYTES {
                return Ok(None);
            }
            let mut frame = vec![0u8; 5 + env_len];
            frame[0] = FRAME_ENVELOPE;
            frame[1..5].copy_from_slice(&len.to_be_bytes());
            if !matches!(
                timeout(FRAME_IO_TIMEOUT, rd.read_exact(&mut frame[5..])).await,
                Ok(Ok(_))
            ) {
                return Ok(None);
            }
            Ok(Some(IncomingMsg::Frame(frame)))
        }
        _ => Ok(None),
    }
}

enum ConnReader {
    Tcp(OwnedReadHalf),
    Ws(WsReader),
}

impl ConnReader {
    async fn next_msg(
        &mut self,
        ws_ctrl_tx: &mpsc::Sender<(u8, Vec<u8>)>,
    ) -> std::io::Result<Option<IncomingMsg>> {
        match self {
            Self::Tcp(rd) => read_tcp_frame(rd).await,
            Self::Ws(ws) => ws.read_message(ws_ctrl_tx).await,
        }
    }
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

    async fn handle_conn(&self, mut stream: TcpStream) -> std::io::Result<()> {
        // Peek the first byte: HTTP WebSocket upgrades start with 'G' ("GET "),
        // while all Signal v2 binary frame tags are in 0x01..=0x0a.
        let mut first = [0u8; 1];
        match timeout(IDLE_READ_TIMEOUT, stream.peek(&mut first)).await {
            Ok(Ok(n)) if n > 0 => {}
            _ => return Ok(()),
        }

        let is_ws = first[0] == b'G';
        let ws_leftover = if is_ws {
            match accept_ws_handshake(&mut stream).await {
                Ok(Some(leftover)) => leftover,
                Ok(None) | Err(_) => return Ok(()),
            }
        } else {
            Vec::new()
        };

        let conn_id = self.next_conn_id.fetch_add(1, Ordering::Relaxed) + 1;
        let (rd, mut wr) = stream.into_split();
        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(OUTBOUND_QUEUE_CAP);
        let (ws_ctrl_tx, mut ws_ctrl_rx) = mpsc::channel::<(u8, Vec<u8>)>(WS_CTRL_QUEUE_CAP);
        let rng = SystemRandom::new();

        let writer = tokio::spawn(async move {
            if is_ws {
                loop {
                    tokio::select! {
                        biased;
                        Some((op, payload)) = ws_ctrl_rx.recv() => {
                            if timeout(FRAME_IO_TIMEOUT, write_ws_frame(&mut wr, op, &payload))
                                .await
                                .ok()
                                .and_then(|r| r.ok())
                                .is_none()
                            {
                                break;
                            }
                        }
                        frame_opt = rx.recv() => {
                            let Some(frame) = frame_opt else { break; };
                            if timeout(FRAME_IO_TIMEOUT, write_ws_frame(&mut wr, WS_OP_BINARY, &frame))
                                .await
                                .ok()
                                .and_then(|r| r.ok())
                                .is_none()
                            {
                                break;
                            }
                        }
                    }
                }
            } else {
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
            }
        });

        let mut reader = if is_ws {
            ConnReader::Ws(WsReader::new(rd, ws_leftover))
        } else {
            ConnReader::Tcp(rd)
        };

        let mut registered_id: Option<String> = None;
        let mut pending_challenge: Option<([u8; 32], Instant)> = None;
        let mut window_start = Instant::now();
        let mut window_count: usize = 0;

        loop {
            let msg = match reader.next_msg(&ws_ctrl_tx).await {
                Ok(Some(m)) => m,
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

            let frame = match msg {
                IncomingMsg::WsTextPing => {
                    if ws_ctrl_tx.try_send((WS_OP_TEXT, b"pong".to_vec())).is_err() {
                        break;
                    }
                    continue;
                }
                IncomingMsg::Frame(f) => f,
            };
            if frame.is_empty() {
                continue;
            }

            match frame[0] {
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
                    let mut reply = Vec::with_capacity(33);
                    reply.push(FRAME_AUTH_CHALLENGE);
                    reply.extend_from_slice(&nonce);
                    if tx.try_send(reply).is_err() {
                        break;
                    }
                }
                FRAME_REGISTER => {
                    if frame.len() < 3 {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }
                    let id_len = u16::from_be_bytes([frame[1], frame[2]]) as usize;
                    if id_len == 0 || id_len > MAX_ID_BYTES || frame.len() != 3 + id_len + 32 + 64 {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }
                    let id_end = 3 + id_len;
                    let pk_end = id_end + 32;
                    let Ok(id) = std::str::from_utf8(&frame[3..id_end]) else {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    };
                    let mut pk = [0u8; 32];
                    pk.copy_from_slice(&frame[id_end..pk_end]);
                    let sig = &frame[pk_end..pk_end + 64];

                    let Some((nonce, issued_at)) = pending_challenge.take() else {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    };
                    if issued_at.elapsed() > AUTH_CHALLENGE_TTL {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    let payload = build_register_sig_payload(id, &nonce, &pk);
                    if UnparsedPublicKey::new(&ED25519, &pk)
                        .verify(&payload, sig)
                        .is_err()
                    {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    if !self.check_and_bind_owner(id, pk).await {
                        let _ = tx.try_send(vec![FRAME_REGISTER_ERR]);
                        break;
                    }

                    let id_owned = id.to_owned();
                    let mut peers = self.peers.write().await;
                    if let Some(old) = registered_id.replace(id_owned.clone()) {
                        if peers.get(&old).is_some_and(|e| e.conn_id == conn_id) {
                            peers.remove(&old);
                        }
                    }
                    peers.insert(
                        id_owned,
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
                    if frame.len() < 3 {
                        break;
                    }
                    let count = u16::from_be_bytes([frame[1], frame[2]]) as usize;
                    if count > MAX_QUERY_IDS {
                        break;
                    }
                    let mut off = 3;
                    let mut query_ids = Vec::with_capacity(count);
                    let mut parse_ok = true;
                    for _ in 0..count {
                        if off + 2 > frame.len() {
                            parse_ok = false;
                            break;
                        }
                        let len = u16::from_be_bytes([frame[off], frame[off + 1]]) as usize;
                        off += 2;
                        if len == 0 || len > MAX_ID_BYTES || off + len > frame.len() {
                            parse_ok = false;
                            break;
                        }
                        let Ok(id) = std::str::from_utf8(&frame[off..off + len]) else {
                            parse_ok = false;
                            break;
                        };
                        off += len;
                        query_ids.push(id.to_owned());
                    }
                    if !parse_ok || off != frame.len() {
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
                    let mut reply = Vec::with_capacity(total);
                    reply.push(FRAME_ONLINE_RESULT);
                    reply.extend_from_slice(&(online_ids.len() as u16).to_be_bytes());
                    for id in online_ids {
                        reply.extend_from_slice(&(id.len() as u16).to_be_bytes());
                        reply.extend_from_slice(id.as_bytes());
                    }
                    if tx.try_send(reply).is_err() {
                        break;
                    }
                }
                FRAME_ENVELOPE => {
                    let Some(sender_id) = registered_id.as_deref() else {
                        break;
                    };
                    if frame.len() < 5 {
                        break;
                    }
                    let len = u32::from_be_bytes([frame[1], frame[2], frame[3], frame[4]]) as usize;
                    if len == 0 || len > MAX_ENVELOPE_BYTES || 5 + len != frame.len() {
                        break;
                    }
                    let raw = &frame[5..];
                    let Ok(env) = SignalEnvelope::decode(raw) else {
                        break;
                    };
                    if env.from_id != sender_id {
                        break;
                    }
                    let target_tx = self.peers.read().await.get(&env.to_id).map(|e| e.tx.clone());
                    match target_tx {
                        Some(peer_tx) => {
                            if peer_tx.try_send(frame).is_err() {
                                let mut offline = Vec::with_capacity(3 + env.to_id.len());
                                offline.push(FRAME_OFFLINE);
                                offline.extend_from_slice(&(env.to_id.len() as u16).to_be_bytes());
                                offline.extend_from_slice(env.to_id.as_bytes());
                                let _ = tx.try_send(offline);
                            }
                        }
                        None => {
                            let mut offline = Vec::with_capacity(3 + env.to_id.len());
                            offline.push(FRAME_OFFLINE);
                            offline.extend_from_slice(&(env.to_id.len() as u16).to_be_bytes());
                            offline.extend_from_slice(env.to_id.as_bytes());
                            let _ = tx.try_send(offline);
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
        drop(ws_ctrl_tx);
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
    use ring::signature::{Ed25519KeyPair, KeyPair};
    use solunar_protocol::signal_v2::{SigAlg, SuiteId};

    #[test]
    fn ws_accept_key_matches_rfc6455_vector() {
        assert_eq!(
            compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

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

    async fn send_client_ws_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) {
        let mask = [0x37u8, 0xfa, 0x21, 0x3d];
        let mut out = Vec::with_capacity(14 + payload.len());
        out.push(0x80 | opcode);
        if payload.len() <= 125 {
            out.push(0x80 | (payload.len() as u8));
        } else if payload.len() <= u16::MAX as usize {
            out.push(0x80 | 126);
            out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        } else {
            out.push(0x80 | 127);
            out.extend_from_slice(&(payload.len() as u64).to_be_bytes());
        }
        out.extend_from_slice(&mask);
        for (i, &b) in payload.iter().enumerate() {
            out.push(b ^ mask[i & 3]);
        }
        stream.write_all(&out).await.unwrap();
    }

    async fn recv_server_ws_frame(stream: &mut TcpStream) -> (u8, Vec<u8>) {
        let mut h = [0u8; 2];
        stream.read_exact(&mut h).await.unwrap();
        let opcode = h[0] & 0x0f;
        let len7 = h[1] & 0x7f;
        let len = match len7 {
            0..=125 => len7 as usize,
            126 => {
                let mut ext = [0u8; 2];
                stream.read_exact(&mut ext).await.unwrap();
                u16::from_be_bytes(ext) as usize
            }
            127 => {
                let mut ext = [0u8; 8];
                stream.read_exact(&mut ext).await.unwrap();
                u64::from_be_bytes(ext) as usize
            }
            _ => unreachable!(),
        };
        let mut payload = vec![0u8; len];
        if len > 0 {
            stream.read_exact(&mut payload).await.unwrap();
        }
        (opcode, payload)
    }

    #[tokio::test]
    async fn ws_and_tcp_full_roundtrip_auth_query_and_cross_transport_envelope() {
        let addr = start_signal("127.0.0.1:0".parse().unwrap()).await.unwrap();
        let rng = SystemRandom::new();

        // 1) Plain HTTP GET health check -> 200 OK
        {
            let mut hc = TcpStream::connect(addr).await.unwrap();
            hc.write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
                .await
                .unwrap();
            let mut resp = Vec::new();
            hc.read_to_end(&mut resp).await.unwrap();
            let text = String::from_utf8_lossy(&resp);
            assert!(text.starts_with("HTTP/1.1 200 OK"), "resp={text}");
        }

        // 2) Connect Peer A over RFC 6455 WebSocket (/v2)
        let mut ws_a = TcpStream::connect(addr).await.unwrap();
        ws_a.write_all(
            b"GET /v2 HTTP/1.1\r\n\
              Host: signal.example.com\r\n\
              Upgrade: websocket\r\n\
              Connection: Upgrade\r\n\
              Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
              Sec-WebSocket-Version: 13\r\n\r\n",
        )
        .await
        .unwrap();
        let mut hdr_buf = Vec::new();
        let mut one = [0u8; 1];
        while !hdr_buf.ends_with(b"\r\n\r\n") {
            ws_a.read_exact(&mut one).await.unwrap();
            hdr_buf.push(one[0]);
        }
        let hdr_str = String::from_utf8(hdr_buf).unwrap();
        assert!(hdr_str.starts_with("HTTP/1.1 101 Switching Protocols"));
        assert!(hdr_str.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));

        // Text "ping" -> Text "pong" (matches SignalWriter::write_ping over WSS)
        send_client_ws_frame(&mut ws_a, WS_OP_TEXT, b"ping").await;
        let (op, pl) = recv_server_ws_frame(&mut ws_a).await;
        assert_eq!(op, WS_OP_TEXT);
        assert_eq!(pl, b"pong");

        // WS Control Ping -> WS Control Pong
        send_client_ws_frame(&mut ws_a, WS_OP_PING, b"hi").await;
        let (op, pl) = recv_server_ws_frame(&mut ws_a).await;
        assert_eq!(op, WS_OP_PONG);
        assert_eq!(pl, b"hi");

        // Auth challenge + Ed25519 register for peer-ws
        let kp_a = Ed25519KeyPair::from_pkcs8(
            Ed25519KeyPair::generate_pkcs8(&rng).unwrap().as_ref(),
        )
        .unwrap();
        let pk_a: [u8; 32] = kp_a.public_key().as_ref().try_into().unwrap();
        send_client_ws_frame(&mut ws_a, WS_OP_BINARY, &[FRAME_AUTH_CHALLENGE]).await;
        let (op, ch_frame) = recv_server_ws_frame(&mut ws_a).await;
        assert_eq!(op, WS_OP_BINARY);
        assert_eq!(ch_frame.len(), 33);
        assert_eq!(ch_frame[0], FRAME_AUTH_CHALLENGE);
        let nonce_a: [u8; 32] = ch_frame[1..33].try_into().unwrap();
        let sig_a = kp_a.sign(&build_register_sig_payload("peer-ws", &nonce_a, &pk_a));
        let mut reg_a = Vec::new();
        reg_a.push(FRAME_REGISTER);
        reg_a.extend_from_slice(&(7u16).to_be_bytes());
        reg_a.extend_from_slice(b"peer-ws");
        reg_a.extend_from_slice(&pk_a);
        reg_a.extend_from_slice(sig_a.as_ref());
        send_client_ws_frame(&mut ws_a, WS_OP_BINARY, &reg_a).await;
        let (op, ack_a) = recv_server_ws_frame(&mut ws_a).await;
        assert_eq!(op, WS_OP_BINARY);
        assert_eq!(ack_a, vec![FRAME_REGISTER_OK]);

        // 3) Connect Peer B over raw TCP (backward compatibility)
        let mut tcp_b = TcpStream::connect(addr).await.unwrap();
        let kp_b = Ed25519KeyPair::from_pkcs8(
            Ed25519KeyPair::generate_pkcs8(&rng).unwrap().as_ref(),
        )
        .unwrap();
        let pk_b: [u8; 32] = kp_b.public_key().as_ref().try_into().unwrap();
        tcp_b.write_u8(FRAME_AUTH_CHALLENGE).await.unwrap();
        assert_eq!(tcp_b.read_u8().await.unwrap(), FRAME_AUTH_CHALLENGE);
        let mut nonce_b = [0u8; 32];
        tcp_b.read_exact(&mut nonce_b).await.unwrap();
        let sig_b = kp_b.sign(&build_register_sig_payload("peer-tcp", &nonce_b, &pk_b));
        tcp_b.write_u8(FRAME_REGISTER).await.unwrap();
        tcp_b.write_u16(8).await.unwrap();
        tcp_b.write_all(b"peer-tcp").await.unwrap();
        tcp_b.write_all(&pk_b).await.unwrap();
        tcp_b.write_all(sig_b.as_ref()).await.unwrap();
        assert_eq!(tcp_b.read_u8().await.unwrap(), FRAME_REGISTER_OK);

        // 4) WS Peer A queries online status for [peer-ws, peer-tcp, peer-none]
        let mut q = vec![FRAME_QUERY_ONLINE];
        q.extend_from_slice(&(3u16).to_be_bytes());
        for id in ["peer-ws", "peer-tcp", "peer-none"] {
            q.extend_from_slice(&(id.len() as u16).to_be_bytes());
            q.extend_from_slice(id.as_bytes());
        }
        send_client_ws_frame(&mut ws_a, WS_OP_BINARY, &q).await;
        let (op, q_resp) = recv_server_ws_frame(&mut ws_a).await;
        assert_eq!(op, WS_OP_BINARY);
        assert_eq!(q_resp[0], FRAME_ONLINE_RESULT);
        assert_eq!(u16::from_be_bytes([q_resp[1], q_resp[2]]), 2);

        // 5) Cross-transport envelope forwarding: WS Peer A -> Raw TCP Peer B
        let env = SignalEnvelope {
            to_id: "peer-tcp".to_owned(),
            from_id: "peer-ws".to_owned(),
            msg_id: 42,
            ts_ms: 1_700_000_000_000,
            ttl_ms: 15_000,
            suite_id: SuiteId::X25519,
            sig_alg: SigAlg::Ed25519,
            kem_blob: vec![0xaa; 32],
            ciphertext: b"hello-from-ws".to_vec(),
        };
        let raw_env = env.encode().unwrap();
        let mut env_frame = Vec::with_capacity(5 + raw_env.len());
        env_frame.push(FRAME_ENVELOPE);
        env_frame.extend_from_slice(&(raw_env.len() as u32).to_be_bytes());
        env_frame.extend_from_slice(&raw_env);
        send_client_ws_frame(&mut ws_a, WS_OP_BINARY, &env_frame).await;

        assert_eq!(tcp_b.read_u8().await.unwrap(), FRAME_ENVELOPE);
        let recv_len = tcp_b.read_u32().await.unwrap() as usize;
        let mut recv_raw = vec![0u8; recv_len];
        tcp_b.read_exact(&mut recv_raw).await.unwrap();
        let decoded = SignalEnvelope::decode(&recv_raw).unwrap();
        assert_eq!(decoded.from_id, "peer-ws");
        assert_eq!(decoded.ciphertext, b"hello-from-ws");
    }
}
