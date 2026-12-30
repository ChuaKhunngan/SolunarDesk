// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Minimal, zero-extra-dependency RFC 5389 STUN Binding client.
//!
//! Queries multiple independent public STUN servers concurrently so clients can
//! discover their public UDP address, detect symmetric NATs, and compute the
//! port-allocation step (`MappingClass` + `step`) without relying on a custom
//! `hbbs-udp-test-nat` server patch.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Duration;

use hbb_common::futures::future::join_all;
use hbb_common::tokio::{self, net::UdpSocket, time::timeout};
use solunar_protocol::port_hint::{classify_mappings, MappingClass};

const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;
const STUN_BINDING_REQUEST: u16 = 0x0001;
const STUN_BINDING_RESPONSE: u16 = 0x0101;
const ATTR_MAPPED_ADDRESS: u16 = 0x0001;
const ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;

/// Multi-vendor public STUN servers used by default for NAT discovery.
/// Callers may override this list for private/air-gapped deployments.
pub const DEFAULT_PUBLIC_STUN_SERVERS: &[&str] = &[
    "stun.cloudflare.com:3478",
    "stun.miwifi.com:3478",
    "stun.qq.com:3478",
    "stun.l.google.com:19302",
    "stun.nextcloud.com:443",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StunProbeResult {
    pub server: SocketAddr,
    pub mapped: SocketAddr,
    pub rtt_ms: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NatDiscovery {
    pub mapping: MappingClass,
    pub port_step: u16,
    pub probes: Vec<StunProbeResult>,
}

/// Build a 20-byte RFC 5389 STUN Binding Request with the given 96-bit transaction ID.
pub fn encode_binding_request(tx_id: [u8; 12]) -> [u8; 20] {
    let mut pkt = [0u8; 20];
    pkt[0..2].copy_from_slice(&STUN_BINDING_REQUEST.to_be_bytes());
    pkt[2..4].copy_from_slice(&0u16.to_be_bytes()); // message length = 0
    pkt[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    pkt[8..20].copy_from_slice(&tx_id);
    pkt
}

/// Parse an RFC 5389 STUN Binding Success Response, verifying `tx_id` and
/// preferring `XOR-MAPPED-ADDRESS` over legacy `MAPPED-ADDRESS`.
pub fn decode_binding_response(raw: &[u8], expected_tx_id: &[u8; 12]) -> Option<SocketAddr> {
    if raw.len() < 20 {
        return None;
    }
    let msg_type = u16::from_be_bytes([raw[0], raw[1]]);
    let msg_len = u16::from_be_bytes([raw[2], raw[3]]) as usize;
    let cookie = u32::from_be_bytes([raw[4], raw[5], raw[6], raw[7]]);
    if msg_type != STUN_BINDING_RESPONSE || cookie != STUN_MAGIC_COOKIE {
        return None;
    }
    if &raw[8..20] != expected_tx_id || raw.len() < 20 + msg_len {
        return None;
    }

    let mut fallback: Option<SocketAddr> = None;
    let mut off = 20;
    let end = 20 + msg_len;
    while off + 4 <= end {
        let attr_type = u16::from_be_bytes([raw[off], raw[off + 1]]);
        let attr_len = u16::from_be_bytes([raw[off + 2], raw[off + 3]]) as usize;
        off += 4;
        if off + attr_len > end {
            break;
        }
        let val = &raw[off..off + attr_len];
        match attr_type {
            ATTR_XOR_MAPPED_ADDRESS => {
                if let Some(addr) = parse_addr_attr(val, true, expected_tx_id) {
                    return Some(addr);
                }
            }
            ATTR_MAPPED_ADDRESS => {
                if fallback.is_none() {
                    fallback = parse_addr_attr(val, false, expected_tx_id);
                }
            }
            _ => {}
        }
        // RFC 5389 attributes are padded to 4-byte boundaries.
        off += (attr_len + 3) & !3;
    }
    fallback
}

fn parse_addr_attr(val: &[u8], xor: bool, tx_id: &[u8; 12]) -> Option<SocketAddr> {
    if val.len() < 8 {
        return None;
    }
    let family = val[1];
    let raw_port = u16::from_be_bytes([val[2], val[3]]);
    let port = if xor {
        raw_port ^ (STUN_MAGIC_COOKIE >> 16) as u16
    } else {
        raw_port
    };
    match family {
        0x01 => {
            let mut octets = [val[4], val[5], val[6], val[7]];
            if xor {
                let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
                for i in 0..4 {
                    octets[i] ^= cookie[i];
                }
            }
            Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::from(octets)), port))
        }
        0x02 if val.len() >= 20 => {
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&val[4..20]);
            if xor {
                let mut mask = [0u8; 16];
                mask[0..4].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
                mask[4..16].copy_from_slice(tx_id);
                for i in 0..16 {
                    octets[i] ^= mask[i];
                }
            }
            Some(SocketAddr::new(IpAddr::V6(Ipv6Addr::from(octets)), port))
        }
        _ => None,
    }
}

/// Probe a single STUN server socket address using the provided UDP socket.
pub async fn probe_stun_addr(
    socket: &UdpSocket,
    server: SocketAddr,
    tx_id: [u8; 12],
    wait: Duration,
) -> Option<StunProbeResult> {
    let req = encode_binding_request(tx_id);
    let started = std::time::Instant::now();
    socket.send_to(&req, server).await.ok()?;
    let mut buf = [0u8; 512];
    let deadline = tokio::time::Instant::now() + wait;
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return None;
        }
        let Ok(Ok((n, from))) = timeout(remaining, socket.recv_from(&mut buf)).await else {
            return None;
        };
        if from != server {
            continue;
        }
        if let Some(mapped) = decode_binding_response(&buf[..n], &tx_id) {
            return Some(StunProbeResult {
                server,
                mapped,
                rtt_ms: started.elapsed().as_millis().min(u32::MAX as u128) as u32,
            });
        }
    }
}

/// Probe multiple resolved STUN endpoints concurrently from distinct ephemeral
/// sockets (one per server) so port allocation behavior matches real peer paths.
pub async fn detect_nat_mapping(servers: &[SocketAddr], wait: Duration) -> NatDiscovery {
    let probes: Vec<StunProbeResult> = join_all(servers.iter().copied().enumerate().map(|(idx, server)| async move {
        let bind_addr: SocketAddr = if server.is_ipv6() {
            "[::]:0".parse().unwrap()
        } else {
            "0.0.0.0:0".parse().unwrap()
        };
        let sock = UdpSocket::bind(bind_addr).await.ok()?;
        let mut tx_id = [0u8; 12];
        let seed = (std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(0))
            .wrapping_add((idx as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15));
        tx_id[0..8].copy_from_slice(&seed.to_le_bytes());
        tx_id[8..12].copy_from_slice(&(idx as u32).to_le_bytes());
        probe_stun_addr(&sock, server, tx_id, wait).await
    }))
    .await
    .into_iter()
    .flatten()
    .collect();

    let ports: Vec<u16> = probes.iter().map(|p| p.mapped.port()).collect();
    let (mapping, port_step) = classify_mappings(&ports);
    NatDiscovery {
        mapping,
        port_step,
        probes,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_mock_xor_response(tx_id: [u8; 12], mapped: SocketAddr) -> Vec<u8> {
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
        match mapped.ip() {
            IpAddr::V4(v4) => {
                out.push(0x01);
                let xport = mapped.port() ^ (STUN_MAGIC_COOKIE >> 16) as u16;
                out.extend_from_slice(&xport.to_be_bytes());
                let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
                for (i, b) in v4.octets().iter().enumerate() {
                    out.push(b ^ cookie[i]);
                }
            }
            IpAddr::V6(v6) => {
                out.push(0x02);
                let xport = mapped.port() ^ (STUN_MAGIC_COOKIE >> 16) as u16;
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

    #[test]
    fn stun_xor_mapped_ipv4_ipv6_and_tx_id_check() {
        let tx = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        let v4: SocketAddr = "203.0.113.42:54321".parse().unwrap();
        let resp_v4 = encode_mock_xor_response(tx, v4);
        assert_eq!(decode_binding_response(&resp_v4, &tx), Some(v4));
        assert_eq!(decode_binding_response(&resp_v4, &[0u8; 12]), None);

        let v6: SocketAddr = "[2001:db8::1]:42424".parse().unwrap();
        let resp_v6 = encode_mock_xor_response(tx, v6);
        assert_eq!(decode_binding_response(&resp_v6, &tx), Some(v6));
    }

    #[tokio::test]
    async fn loopback_detect_nat_mapping_reports_port_step() {
        let s1 = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let s2 = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let a1 = s1.local_addr().unwrap();
        let a2 = s2.local_addr().unwrap();

        let h1 = tokio::spawn(async move {
            let mut buf = [0u8; 128];
            let (n, peer) = s1.recv_from(&mut buf).await.unwrap();
            let mut tx = [0u8; 12];
            tx.copy_from_slice(&buf[8..20]);
            let resp = encode_mock_xor_response(tx, "198.51.100.10:40000".parse().unwrap());
            s1.send_to(&resp, peer).await.unwrap();
            assert!(n >= 20);
        });
        let h2 = tokio::spawn(async move {
            let mut buf = [0u8; 128];
            let (n, peer) = s2.recv_from(&mut buf).await.unwrap();
            let mut tx = [0u8; 12];
            tx.copy_from_slice(&buf[8..20]);
            let resp = encode_mock_xor_response(tx, "198.51.100.10:40002".parse().unwrap());
            s2.send_to(&resp, peer).await.unwrap();
            assert!(n >= 20);
        });

        let discovery = detect_nat_mapping(&[a1, a2], Duration::from_secs(2)).await;
        let _ = (h1.await, h2.await);
        assert_eq!(discovery.probes.len(), 2);
        assert_eq!(discovery.mapping, MappingClass::Sequential);
        assert_eq!(discovery.port_step, 2);
    }
}
