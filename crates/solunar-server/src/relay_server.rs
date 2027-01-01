// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Standalone persistent Home-Relay (`BYOR Relay v2`).
//!
//! Completely independent of `signal_server` — stores zero global device state,
//! authenticates callers with a short-lived keyed SHA-256 token signed by the
//! relay owner's secret key, and never inspects the E2E-encrypted session payload.
//!
//! Transport auto-detection on a single listening port:
//! - **RFC 6455 WebSocket** (`ws://` direct or `wss://` behind Caddy/Nginx/Cloudflare):
//!   detected automatically when the connection begins with an HTTP `GET` upgrade request.
//!   - Host sends 1 Binary frame: `[0x10][u16 BE id_len][device_id][u64 BE exp_ms][32B token]`
//!   - Controller sends 1 Binary frame: `[0x11][u16 BE id_len][device_id][u64 BE exp_ms][32B token]`
//!   - Server replies 1-byte Binary frame `[0x00]` (`RELAY_OK`) or `[0x01]` (`RELAY_ERR`).
//!   - Once paired, server bridges WebSocket Binary frames 1-to-1 between host and controller
//!     (answering WebSocket Ping with Pong), matching `hbb_common::Stream::WebSocket` natively.
//!   - Plain HTTP `GET` without `Sec-WebSocket-Key` receives `200 OK` for health checks.
//! - **Raw TCP** (direct `ip:port` / LAN / legacy clients):
//!   detected automatically for all non-HTTP connections; identical handshake header followed
//!   by raw bidirectional byte piping.

use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use sha2::{Digest, Sha256};
use solunar_protocol::signal_v2::MAX_ID_BYTES;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::OwnedWriteHalf;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, Mutex, Semaphore};
use tokio::time::timeout;

use crate::ws::{
    accept_ws_handshake, write_ws_frame, WsIncoming, WsReader, WS_OP_BINARY, WS_OP_CLOSE,
};

pub const RELAY_HOST_REGISTER: u8 = 0x10;
pub const RELAY_CLIENT_PAIR: u8 = 0x11;
pub const RELAY_OK: u8 = 0x00;
pub const RELAY_ERR: u8 = 0x01;

const MAX_WAIT_TTL: Duration = Duration::from_secs(75);
const MAX_WAIT_PER_DEVICE: usize = 4;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const FRAME_IO_TIMEOUT: Duration = Duration::from_secs(15);
const RELAY_IDLE_TIMEOUT: Duration = Duration::from_secs(300);
const DEFAULT_MAX_CONCURRENT_SESSIONS: usize = 256;
const MAX_RELAY_WS_FRAME_BYTES: usize = 16 << 20; // 16 MiB (matches hbb_common WsFramedStream)
const RATE_WINDOW: Duration = Duration::from_secs(10);
const MAX_CONNS_PER_IP_PER_WINDOW: usize = 30;
const WS_PUMP_QUEUE_CAP: usize = 64;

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

enum ParkedConn {
    Tcp(TcpStream),
    Ws { reader: WsReader, writer: OwnedWriteHalf },
}

impl ParkedConn {
    fn is_ws(&self) -> bool {
        matches!(self, Self::Ws { .. })
    }
}

struct ParkedEntry {
    token: [u8; 32],
    conn: ParkedConn,
    inserted_at: Instant,
}

struct HandshakeHeader {
    role: u8,
    device_id: String,
    expires_at_ms: u64,
    token: [u8; 32],
}

fn parse_handshake_bytes(buf: &[u8]) -> Option<HandshakeHeader> {
    if buf.len() < 3 {
        return None;
    }
    let role = buf[0];
    let id_len = u16::from_be_bytes([buf[1], buf[2]]) as usize;
    if id_len == 0 || id_len > MAX_ID_BYTES {
        return None;
    }
    let expected_len = 3 + id_len + 8 + 32;
    if buf.len() != expected_len {
        return None;
    }
    let id_end = 3 + id_len;
    let device_id = std::str::from_utf8(&buf[3..id_end]).ok()?.to_owned();
    let exp_end = id_end + 8;
    let expires_at_ms = u64::from_be_bytes(buf[id_end..exp_end].try_into().ok()?);
    let mut token = [0u8; 32];
    token.copy_from_slice(&buf[exp_end..exp_end + 32]);
    Some(HandshakeHeader {
        role,
        device_id,
        expires_at_ms,
        token,
    })
}

async fn read_tcp_handshake(stream: &mut TcpStream) -> std::io::Result<Option<HandshakeHeader>> {
    let res = timeout(HANDSHAKE_TIMEOUT, async {
        let role = stream.read_u8().await?;
        let id_len = stream.read_u16().await? as usize;
        if id_len == 0 || id_len > MAX_ID_BYTES {
            return Ok(None);
        }
        let mut id_buf = vec![0u8; id_len];
        stream.read_exact(&mut id_buf).await?;
        let Ok(device_id) = String::from_utf8(id_buf) else {
            return Ok(None);
        };
        let expires_at_ms = stream.read_u64().await?;
        let mut token = [0u8; 32];
        stream.read_exact(&mut token).await?;
        Ok::<Option<HandshakeHeader>, std::io::Error>(Some(HandshakeHeader {
            role,
            device_id,
            expires_at_ms,
            token,
        }))
    })
    .await;
    match res {
        Ok(inner) => inner,
        Err(_) => Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "relay tcp handshake timeout",
        )),
    }
}

async fn copy_tcp_with_idle(mut a: TcpStream, mut b: TcpStream) {
    let (mut ra, mut wa) = a.split();
    let (mut rb, mut wb) = b.split();
    let a_to_b = async {
        let mut buf = vec![0u8; 32 * 1024];
        loop {
            let n = match timeout(RELAY_IDLE_TIMEOUT, ra.read(&mut buf)).await {
                Ok(Ok(0)) | Err(_) | Ok(Err(_)) => break,
                Ok(Ok(n)) => n,
            };
            if timeout(FRAME_IO_TIMEOUT, wb.write_all(&buf[..n]))
                .await
                .ok()
                .and_then(|r| r.ok())
                .is_none()
            {
                break;
            }
        }
        let _ = wb.shutdown().await;
    };
    let b_to_a = async {
        let mut buf = vec![0u8; 32 * 1024];
        loop {
            let n = match timeout(RELAY_IDLE_TIMEOUT, rb.read(&mut buf)).await {
                Ok(Ok(0)) | Err(_) | Ok(Err(_)) => break,
                Ok(Ok(n)) => n,
            };
            if timeout(FRAME_IO_TIMEOUT, wa.write_all(&buf[..n]))
                .await
                .ok()
                .and_then(|r| r.ok())
                .is_none()
            {
                break;
            }
        }
        let _ = wa.shutdown().await;
    };
    tokio::select! {
        _ = a_to_b => {},
        _ = b_to_a => {},
    }
}

async fn bridge_ws_pair(
    mut host_rd: WsReader,
    mut host_wr: OwnedWriteHalf,
    mut ctrl_rd: WsReader,
    mut ctrl_wr: OwnedWriteHalf,
) {
    let (host_tx, mut host_rx) = mpsc::channel::<(u8, Vec<u8>)>(WS_PUMP_QUEUE_CAP);
    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(u8, Vec<u8>)>(WS_PUMP_QUEUE_CAP);

    let host_writer = tokio::spawn(async move {
        while let Some((op, payload)) = host_rx.recv().await {
            if timeout(FRAME_IO_TIMEOUT, write_ws_frame(&mut host_wr, op, &payload))
                .await
                .ok()
                .and_then(|r| r.ok())
                .is_none()
            {
                break;
            }
        }
        let _ = timeout(
            Duration::from_secs(2),
            write_ws_frame(&mut host_wr, WS_OP_CLOSE, &[]),
        )
        .await;
    });

    let ctrl_writer = tokio::spawn(async move {
        while let Some((op, payload)) = ctrl_rx.recv().await {
            if timeout(FRAME_IO_TIMEOUT, write_ws_frame(&mut ctrl_wr, op, &payload))
                .await
                .ok()
                .and_then(|r| r.ok())
                .is_none()
            {
                break;
            }
        }
        let _ = timeout(
            Duration::from_secs(2),
            write_ws_frame(&mut ctrl_wr, WS_OP_CLOSE, &[]),
        )
        .await;
    });

    let host_pong_tx = host_tx.clone();
    let ctrl_pong_tx = ctrl_tx.clone();

    let host_to_ctrl = async {
        loop {
            match host_rd
                .read_message(RELAY_IDLE_TIMEOUT, Some(&host_pong_tx))
                .await
            {
                Ok(Some(WsIncoming::Binary(data))) => {
                    if ctrl_tx.send((WS_OP_BINARY, data)).await.is_err() {
                        break;
                    }
                }
                Ok(Some(WsIncoming::Text(_))) => continue,
                Ok(None) | Err(_) => break,
            }
        }
    };

    let ctrl_to_host = async {
        loop {
            match ctrl_rd
                .read_message(RELAY_IDLE_TIMEOUT, Some(&ctrl_pong_tx))
                .await
            {
                Ok(Some(WsIncoming::Binary(data))) => {
                    if host_tx.send((WS_OP_BINARY, data)).await.is_err() {
                        break;
                    }
                }
                Ok(Some(WsIncoming::Text(_))) => continue,
                Ok(None) | Err(_) => break,
            }
        }
    };

    tokio::select! {
        _ = host_to_ctrl => {},
        _ = ctrl_to_host => {},
    }

    drop(host_tx);
    drop(ctrl_tx);
    drop(host_pong_tx);
    drop(ctrl_pong_tx);
    let _ = host_writer.await;
    let _ = ctrl_writer.await;
}

#[derive(Clone)]
pub struct RelayServer {
    secret: Arc<Vec<u8>>,
    waiting_hosts: Arc<Mutex<HashMap<String, VecDeque<ParkedEntry>>>>,
    session_permits: Arc<Semaphore>,
    ip_rates: Arc<Mutex<HashMap<IpAddr, (Instant, usize)>>>,
}

impl RelayServer {
    pub fn new(secret: Vec<u8>) -> Self {
        let max_sessions = std::env::var("SOLUNAR_RELAY_MAX_SESSIONS")
            .ok()
            .and_then(|s| s.parse::<usize>().ok())
            .filter(|&n| n > 0)
            .unwrap_or(DEFAULT_MAX_CONCURRENT_SESSIONS);
        Self::with_max_sessions(secret, max_sessions)
    }

    pub fn with_max_sessions(secret: Vec<u8>, max_sessions: usize) -> Self {
        Self {
            secret: Arc::new(secret),
            waiting_hosts: Arc::new(Mutex::new(HashMap::new())),
            session_permits: Arc::new(Semaphore::new(max_sessions)),
            ip_rates: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    async fn check_ip_rate(&self, ip: IpAddr) -> bool {
        // Never rate-limit loopback (local tests / reverse proxy on 127.0.0.1).
        if ip.is_loopback() {
            return true;
        }
        let now = Instant::now();
        let mut rates = self.ip_rates.lock().await;
        if rates.len() > 4096 {
            rates.retain(|_, (start, _)| now.duration_since(*start) < RATE_WINDOW);
        }
        let entry = rates.entry(ip).or_insert((now, 0));
        if now.duration_since(entry.0) >= RATE_WINDOW {
            *entry = (now, 1);
            true
        } else {
            entry.1 += 1;
            entry.1 <= MAX_CONNS_PER_IP_PER_WINDOW
        }
    }

    pub async fn run(&self, listener: TcpListener) -> std::io::Result<()> {
        loop {
            let (stream, addr) = listener.accept().await?;
            if !self.check_ip_rate(addr.ip()).await {
                drop(stream);
                continue;
            }
            let _ = stream.set_nodelay(true);
            let srv = self.clone();
            tokio::spawn(async move {
                let _ = srv.handle_conn(stream).await;
            });
        }
    }

    fn prune_expired(hosts: &mut HashMap<String, VecDeque<ParkedEntry>>) {
        hosts.retain(|_, q| {
            q.retain(|entry| entry.inserted_at.elapsed() < MAX_WAIT_TTL);
            !q.is_empty()
        });
    }

    async fn send_err(conn: &mut ParkedConn) {
        match conn {
            ParkedConn::Tcp(s) => {
                let _ = timeout(FRAME_IO_TIMEOUT, s.write_u8(RELAY_ERR)).await;
            }
            ParkedConn::Ws { writer, .. } => {
                let _ = timeout(
                    FRAME_IO_TIMEOUT,
                    write_ws_frame(writer, WS_OP_BINARY, &[RELAY_ERR]),
                )
                .await;
            }
        }
    }

    async fn handle_conn(&self, mut stream: TcpStream) -> std::io::Result<()> {
        let mut first = [0u8; 1];
        match timeout(HANDSHAKE_TIMEOUT, stream.peek(&mut first)).await {
            Ok(Ok(n)) if n > 0 => {}
            _ => return Ok(()),
        }

        let (hdr, mut conn) = if first[0] == b'G' {
            let Some(leftover) = accept_ws_handshake(&mut stream, HANDSHAKE_TIMEOUT).await? else {
                // Plain HTTP health check answered with 200 OK.
                return Ok(());
            };
            let (rd, mut wr) = stream.into_split();
            let mut ws_rd = WsReader::new(rd, leftover, MAX_RELAY_WS_FRAME_BYTES, FRAME_IO_TIMEOUT);
            let Some(WsIncoming::Binary(frame)) =
                ws_rd.read_message(HANDSHAKE_TIMEOUT, None).await?
            else {
                let _ = write_ws_frame(&mut wr, WS_OP_BINARY, &[RELAY_ERR]).await;
                return Ok(());
            };
            let Some(hdr) = parse_handshake_bytes(&frame) else {
                let _ = write_ws_frame(&mut wr, WS_OP_BINARY, &[RELAY_ERR]).await;
                return Ok(());
            };
            (hdr, ParkedConn::Ws { reader: ws_rd, writer: wr })
        } else {
            let Some(hdr) = read_tcp_handshake(&mut stream).await? else {
                let _ = stream.write_u8(RELAY_ERR).await;
                return Ok(());
            };
            (hdr, ParkedConn::Tcp(stream))
        };

        if !verify_relay_token(&self.secret, &hdr.device_id, hdr.expires_at_ms, &hdr.token) {
            Self::send_err(&mut conn).await;
            return Ok(());
        }

        let now = Instant::now();
        let want_ws = conn.is_ws();

        match hdr.role {
            RELAY_HOST_REGISTER => {
                // Keep up to MAX_WAIT_PER_DEVICE parked host sockets per device_id,
                // matched by exact token + transport so concurrent requests cannot evict each other.
                let mut hosts = self.waiting_hosts.lock().await;
                Self::prune_expired(&mut hosts);
                let queue = hosts.entry(hdr.device_id).or_default();
                while queue.len() >= MAX_WAIT_PER_DEVICE {
                    queue.pop_front();
                }
                queue.push_back(ParkedEntry {
                    token: hdr.token,
                    conn,
                    inserted_at: now,
                });
            }
            RELAY_CLIENT_PAIR => {
                let Ok(_permit) = self.session_permits.clone().try_acquire_owned() else {
                    Self::send_err(&mut conn).await;
                    return Ok(());
                };

                let maybe_host = {
                    let mut hosts = self.waiting_hosts.lock().await;
                    Self::prune_expired(&mut hosts);
                    let mut matched = None;
                    if let Some(queue) = hosts.get_mut(&hdr.device_id) {
                        if let Some(pos) = queue
                            .iter()
                            .position(|e| e.conn.is_ws() == want_ws && ct_eq_32(&e.token, &hdr.token))
                        {
                            matched = queue.remove(pos).map(|e| e.conn);
                        }
                        if queue.is_empty() {
                            hosts.remove(&hdr.device_id);
                        }
                    }
                    matched
                };

                let Some(host_conn) = maybe_host else {
                    Self::send_err(&mut conn).await;
                    return Ok(());
                };

                match (host_conn, conn) {
                    (ParkedConn::Tcp(mut host_s), ParkedConn::Tcp(mut ctrl_s)) => {
                        if timeout(FRAME_IO_TIMEOUT, host_s.write_u8(RELAY_OK))
                            .await
                            .ok()
                            .and_then(|r| r.ok())
                            .is_none()
                        {
                            let _ = ctrl_s.write_u8(RELAY_ERR).await;
                            return Ok(());
                        }
                        timeout(FRAME_IO_TIMEOUT, ctrl_s.write_u8(RELAY_OK))
                            .await
                            .map_err(|_| {
                                std::io::Error::new(std::io::ErrorKind::TimedOut, "ctrl ok timeout")
                            })??;
                        copy_tcp_with_idle(ctrl_s, host_s).await;
                    }
                    (
                        ParkedConn::Ws {
                            reader: host_rd,
                            writer: mut host_wr,
                        },
                        ParkedConn::Ws {
                            reader: ctrl_rd,
                            writer: mut ctrl_wr,
                        },
                    ) => {
                        if timeout(
                            FRAME_IO_TIMEOUT,
                            write_ws_frame(&mut host_wr, WS_OP_BINARY, &[RELAY_OK]),
                        )
                        .await
                        .ok()
                        .and_then(|r| r.ok())
                        .is_none()
                        {
                            let _ = write_ws_frame(&mut ctrl_wr, WS_OP_BINARY, &[RELAY_ERR]).await;
                            return Ok(());
                        }
                        timeout(
                            FRAME_IO_TIMEOUT,
                            write_ws_frame(&mut ctrl_wr, WS_OP_BINARY, &[RELAY_OK]),
                        )
                        .await
                        .map_err(|_| {
                            std::io::Error::new(std::io::ErrorKind::TimedOut, "ctrl ws ok timeout")
                        })??;
                        bridge_ws_pair(host_rd, host_wr, ctrl_rd, ctrl_wr).await;
                    }
                    _ => unreachable!("transport matched above"),
                }
            }
            _ => {
                Self::send_err(&mut conn).await;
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ws::{WS_OP_PING, WS_OP_PONG};

    fn future_exp_ms() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis() as u64
            + 60_000
    }

    fn build_handshake(role: u8, id: &str, exp_ms: u64, token: &[u8; 32]) -> Vec<u8> {
        let mut out = Vec::with_capacity(3 + id.len() + 8 + 32);
        out.push(role);
        out.extend_from_slice(&(id.len() as u16).to_be_bytes());
        out.extend_from_slice(id.as_bytes());
        out.extend_from_slice(&exp_ms.to_be_bytes());
        out.extend_from_slice(token);
        out
    }

    async fn ws_upgrade(addr: SocketAddr, path: &str) -> TcpStream {
        let mut s = TcpStream::connect(addr).await.unwrap();
        let req = format!(
            "GET {path} HTTP/1.1\r\n\
             Host: relay.example.com\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
             Sec-WebSocket-Version: 13\r\n\r\n"
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut hdr = Vec::new();
        let mut one = [0u8; 1];
        while !hdr.ends_with(b"\r\n\r\n") {
            s.read_exact(&mut one).await.unwrap();
            hdr.push(one[0]);
        }
        let text = String::from_utf8(hdr).unwrap();
        assert!(text.starts_with("HTTP/1.1 101 Switching Protocols"), "{text}");
        s
    }

    async fn send_client_ws_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) {
        let mask = [0x12u8, 0x34, 0x56, 0x78];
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
    async fn http_health_check_returns_200_ok() {
        let addr = start_relay("127.0.0.1:0".parse().unwrap(), b"secret".to_vec())
            .await
            .unwrap();
        let mut hc = TcpStream::connect(addr).await.unwrap();
        hc.write_all(b"GET /relay HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .await
            .unwrap();
        let mut resp = Vec::new();
        hc.read_to_end(&mut resp).await.unwrap();
        let text = String::from_utf8_lossy(&resp);
        assert!(text.starts_with("HTTP/1.1 200 OK"), "resp={text}");
    }

    #[tokio::test]
    async fn tcp_relay_pairs_and_pipes_bytes() {
        let secret = b"top-secret-key".to_vec();
        let addr = start_relay("127.0.0.1:0".parse().unwrap(), secret.clone())
            .await
            .unwrap();
        let exp = future_exp_ms();
        let tok = sign_relay_token(&secret, "866473352", exp);

        let mut host = TcpStream::connect(addr).await.unwrap();
        host.write_all(&build_handshake(RELAY_HOST_REGISTER, "866473352", exp, &tok))
            .await
            .unwrap();

        tokio::time::sleep(Duration::from_millis(30)).await;

        let mut ctrl = TcpStream::connect(addr).await.unwrap();
        ctrl.write_all(&build_handshake(RELAY_CLIENT_PAIR, "866473352", exp, &tok))
            .await
            .unwrap();

        assert_eq!(host.read_u8().await.unwrap(), RELAY_OK);
        assert_eq!(ctrl.read_u8().await.unwrap(), RELAY_OK);

        ctrl.write_all(b"hello-tcp-host").await.unwrap();
        let mut buf = [0u8; 14];
        host.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"hello-tcp-host");

        host.write_all(b"pong-tcp-ctrl").await.unwrap();
        let mut buf2 = [0u8; 13];
        ctrl.read_exact(&mut buf2).await.unwrap();
        assert_eq!(&buf2, b"pong-tcp-ctrl");
    }

    #[tokio::test]
    async fn ws_relay_pairs_and_bridges_binary_frames_and_ping() {
        let secret = b"ws-secret-key".to_vec();
        let addr = start_relay("127.0.0.1:0".parse().unwrap(), secret.clone())
            .await
            .unwrap();
        let exp = future_exp_ms();
        let tok = sign_relay_token(&secret, "173551113", exp);

        let mut host = ws_upgrade(addr, "/relay").await;
        let host_hs = build_handshake(RELAY_HOST_REGISTER, "173551113", exp, &tok);
        send_client_ws_frame(&mut host, WS_OP_BINARY, &host_hs).await;

        tokio::time::sleep(Duration::from_millis(30)).await;

        let mut ctrl = ws_upgrade(addr, "/relay").await;
        let ctrl_hs = build_handshake(RELAY_CLIENT_PAIR, "173551113", exp, &tok);
        send_client_ws_frame(&mut ctrl, WS_OP_BINARY, &ctrl_hs).await;

        assert_eq!(recv_server_ws_frame(&mut host).await, (WS_OP_BINARY, vec![RELAY_OK]));
        assert_eq!(recv_server_ws_frame(&mut ctrl).await, (WS_OP_BINARY, vec![RELAY_OK]));

        // Controller -> Host binary frame (preserves message boundary)
        send_client_ws_frame(&mut ctrl, WS_OP_BINARY, b"e2e-frame-1").await;
        assert_eq!(
            recv_server_ws_frame(&mut host).await,
            (WS_OP_BINARY, b"e2e-frame-1".to_vec())
        );

        // Host -> Controller binary frame + Ping/Pong
        send_client_ws_frame(&mut host, WS_OP_PING, b"ka").await;
        assert_eq!(recv_server_ws_frame(&mut host).await, (WS_OP_PONG, b"ka".to_vec()));

        send_client_ws_frame(&mut host, WS_OP_BINARY, b"e2e-frame-2").await;
        assert_eq!(
            recv_server_ws_frame(&mut ctrl).await,
            (WS_OP_BINARY, b"e2e-frame-2".to_vec())
        );
    }

    #[tokio::test]
    async fn ws_relay_rejects_bad_token_and_transport_mismatch() {
        let secret = b"strict-secret".to_vec();
        let addr = start_relay("127.0.0.1:0".parse().unwrap(), secret.clone())
            .await
            .unwrap();
        let exp = future_exp_ms();

        // 1) Invalid token over WS -> RELAY_ERR
        let mut bad = ws_upgrade(addr, "/relay").await;
        let bad_hs = build_handshake(RELAY_CLIENT_PAIR, "866473352", exp, &[0x99u8; 32]);
        send_client_ws_frame(&mut bad, WS_OP_BINARY, &bad_hs).await;
        assert_eq!(recv_server_ws_frame(&mut bad).await, (WS_OP_BINARY, vec![RELAY_ERR]));

        // 2) Host registers over WS, controller tries over raw TCP -> RELAY_ERR
        let tok = sign_relay_token(&secret, "866473352", exp);
        let mut host = ws_upgrade(addr, "/relay").await;
        send_client_ws_frame(
            &mut host,
            WS_OP_BINARY,
            &build_handshake(RELAY_HOST_REGISTER, "866473352", exp, &tok),
        )
        .await;
        tokio::time::sleep(Duration::from_millis(30)).await;

        let mut tcp_ctrl = TcpStream::connect(addr).await.unwrap();
        tcp_ctrl
            .write_all(&build_handshake(RELAY_CLIENT_PAIR, "866473352", exp, &tok))
            .await
            .unwrap();
        assert_eq!(tcp_ctrl.read_u8().await.unwrap(), RELAY_ERR);
    }
}
