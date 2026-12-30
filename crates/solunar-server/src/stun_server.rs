// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Optional minimal stateless RFC 5389 UDP STUN responder for private/air-gapped
//! self-hosters. Public users can rely on multi-vendor public STUN directly.

use std::net::{IpAddr, SocketAddr};
use tokio::net::UdpSocket;

const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;
const STUN_BINDING_REQUEST: u16 = 0x0001;
const STUN_BINDING_RESPONSE: u16 = 0x0101;
const ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;

pub async fn start_stun(bind: SocketAddr) -> std::io::Result<SocketAddr> {
    let sock = UdpSocket::bind(bind).await?;
    let local = sock.local_addr()?;
    tokio::spawn(async move {
        let mut buf = [0u8; 512];
        loop {
            let Ok((n, peer)) = sock.recv_from(&mut buf).await else {
                break;
            };
            if n < 20 {
                continue;
            }
            let msg_type = u16::from_be_bytes([buf[0], buf[1]]);
            let cookie = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]);
            if msg_type != STUN_BINDING_REQUEST || cookie != STUN_MAGIC_COOKIE {
                continue;
            }
            let mut tx = [0u8; 12];
            tx.copy_from_slice(&buf[8..20]);
            let resp = encode_xor_response(tx, peer);
            let _ = sock.send_to(&resp, peer).await;
        }
    });
    Ok(local)
}

fn encode_xor_response(tx_id: [u8; 12], mapped: SocketAddr) -> Vec<u8> {
    let mut out = Vec::with_capacity(32);
    let attr_len: u16 = match mapped.ip() {
        IpAddr::V4(_) => 8,
        IpAddr::V6(_) => 20,
    };
    let msg_len = 4 + attr_len;
    out.extend_from_slice(&STUN_BINDING_RESPONSE.to_be_bytes());
    out.extend_from_slice(&msg_len.to_be_bytes());
    out.extend_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    out.extend_from_slice(&tx_id);
    out.extend_from_slice(&ATTR_XOR_MAPPED_ADDRESS.to_be_bytes());
    out.extend_from_slice(&attr_len.to_be_bytes());
    out.push(0);
    let xport = mapped.port() ^ (STUN_MAGIC_COOKIE >> 16) as u16;
    match mapped.ip() {
        IpAddr::V4(v4) => {
            out.push(0x01);
            out.extend_from_slice(&xport.to_be_bytes());
            let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
            for (i, b) in v4.octets().iter().enumerate() {
                out.push(b ^ cookie[i]);
            }
        }
        IpAddr::V6(v6) => {
            out.push(0x02);
            out.extend_from_slice(&xport.to_be_bytes());
            let mut mask = [0u8; 16];
            mask[0..4].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
            mask[4..16].copy_from_slice(&tx_id);
            for (i, b) in v6.octets().iter().enumerate() {
                out.push(b ^ mask[i]);
            }
        }
    }
    out
}
