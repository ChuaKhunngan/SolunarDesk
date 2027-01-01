// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Minimal zero-dependency RFC 6455 WebSocket server transport shared by
//! `signal_server` and `relay_server`.
//!
//! - Auto-detected by peeking the first byte (`b'G'` for HTTP `GET`).
//! - Plain HTTP `GET` without `Sec-WebSocket-Key` receives `200 OK` for health checks.
//! - Supports masked client frames, fragmented messages, Ping/Pong, and Close.

use std::time::Duration;

use ring::digest::{digest, SHA1_FOR_LEGACY_USE_ONLY};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio::time::timeout;

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_HTTP_HEADER_BYTES: usize = 8192;

pub const WS_OP_CONT: u8 = 0x00;
pub const WS_OP_TEXT: u8 = 0x01;
pub const WS_OP_BINARY: u8 = 0x02;
pub const WS_OP_CLOSE: u8 = 0x08;
pub const WS_OP_PING: u8 = 0x09;
pub const WS_OP_PONG: u8 = 0x0a;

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

pub fn compute_ws_accept(client_key: &str) -> String {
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
/// Returns `Ok(Some(leftover_bytes))` on `101 Switching Protocols`,
/// or `Ok(None)` if the request was a plain HTTP health check (answered `200 OK`).
pub async fn accept_ws_handshake(
    stream: &mut TcpStream,
    io_timeout: Duration,
) -> std::io::Result<Option<Vec<u8>>> {
    let mut buf = Vec::with_capacity(1024);
    let mut tmp = [0u8; 1024];
    let header_end = loop {
        let n = timeout(io_timeout, stream.read(&mut tmp))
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
            io_timeout,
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
        let _ = timeout(
            io_timeout,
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
    timeout(io_timeout, stream.write_all(resp.as_bytes()))
        .await
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "ws 101 write timeout"))??;

    Ok(Some(buf[header_end..].to_vec()))
}

pub enum WsIncoming {
    Binary(Vec<u8>),
    Text(Vec<u8>),
}

pub struct WsReader {
    rd: OwnedReadHalf,
    buf: Vec<u8>,
    pos: usize,
    max_msg_bytes: usize,
    frame_io_timeout: Duration,
}

impl WsReader {
    pub fn new(
        rd: OwnedReadHalf,
        leftover: Vec<u8>,
        max_msg_bytes: usize,
        frame_io_timeout: Duration,
    ) -> Self {
        Self {
            rd,
            buf: leftover,
            pos: 0,
            max_msg_bytes,
            frame_io_timeout,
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
        self.read_exact_with_timeout(&mut h[1..2], self.frame_io_timeout).await?;

        let fin = (h[0] & 0x80) != 0;
        let opcode = h[0] & 0x0f;
        let masked = (h[1] & 0x80) != 0;
        let len7 = (h[1] & 0x7f) as u64;

        let payload_len: usize = match len7 {
            0..=125 => len7 as usize,
            126 => {
                let mut ext = [0u8; 2];
                self.read_exact_with_timeout(&mut ext, self.frame_io_timeout).await?;
                u16::from_be_bytes(ext) as usize
            }
            127 => {
                let mut ext = [0u8; 8];
                self.read_exact_with_timeout(&mut ext, self.frame_io_timeout).await?;
                let v = u64::from_be_bytes(ext);
                if v > self.max_msg_bytes as u64 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "ws payload exceeds cap",
                    ));
                }
                v as usize
            }
            _ => unreachable!(),
        };

        if payload_len > self.max_msg_bytes {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "ws payload exceeds cap",
            ));
        }

        let mut mask_key = [0u8; 4];
        if masked {
            self.read_exact_with_timeout(&mut mask_key, self.frame_io_timeout).await?;
        }

        let mut payload = vec![0u8; payload_len];
        if payload_len > 0 {
            self.read_exact_with_timeout(&mut payload, self.frame_io_timeout).await?;
            if masked {
                for (i, b) in payload.iter_mut().enumerate() {
                    *b ^= mask_key[i & 3];
                }
            }
        }
        Ok((fin, opcode, payload))
    }

    /// Read one complete WebSocket data message (reassembling fragments).
    /// Control frames (Ping/Pong/Close) are handled automatically; if `pong_tx` is provided,
    /// incoming Ping payloads are queued for the writer to echo as Pong.
    pub async fn read_message(
        &mut self,
        idle_timeout: Duration,
        pong_tx: Option<&mpsc::Sender<(u8, Vec<u8>)>>,
    ) -> std::io::Result<Option<WsIncoming>> {
        let mut msg_opcode: Option<u8> = None;
        let mut assembled = Vec::new();
        loop {
            let wait = if msg_opcode.is_none() {
                idle_timeout
            } else {
                self.frame_io_timeout
            };
            let (fin, opcode, payload) = self.read_frame(wait).await?;
            match opcode {
                WS_OP_CLOSE => return Ok(None),
                WS_OP_PING => {
                    if payload.len() <= 125 {
                        if let Some(tx) = pong_tx {
                            let _ = tx.try_send((WS_OP_PONG, payload));
                        }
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
                        return Ok(Some(if opcode == WS_OP_TEXT {
                            WsIncoming::Text(payload)
                        } else {
                            WsIncoming::Binary(payload)
                        }));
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
                    if assembled.len().saturating_add(payload.len()) > self.max_msg_bytes {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "fragmented ws message exceeds cap",
                        ));
                    }
                    assembled.extend_from_slice(&payload);
                    if fin {
                        let full = std::mem::take(&mut assembled);
                        return Ok(Some(if op == WS_OP_TEXT {
                            WsIncoming::Text(full)
                        } else {
                            WsIncoming::Binary(full)
                        }));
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

pub async fn write_ws_frame(
    wr: &mut OwnedWriteHalf,
    opcode: u8,
    payload: &[u8],
) -> std::io::Result<()> {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ws_accept_key_matches_rfc6455_vector() {
        assert_eq!(
            compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }
}
