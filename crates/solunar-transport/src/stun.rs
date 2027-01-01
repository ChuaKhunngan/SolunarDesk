// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Minimal, zero-extra-dependency RFC 5389 STUN Binding client.
//!
//! Queries multiple independent public STUN servers concurrently so clients can
//! discover their public UDP address, detect symmetric NATs, and compute the
//! port-allocation step (`MappingClass` + `step`) without relying on a custom
//! `hbbs-udp-test-nat` server patch.
//!
//! Includes a raw UDP DNS A-record resolver bound to the physical NIC plus
//! verified numeric IPv4 fallback STUN endpoints so STUN discovery works out of
//! the box even when Clash/FlClash/Mihomo/Surge TUN returns `198.18.0.0/15`
//! Fake-IPs from OS DNS.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use hbb_common::futures::future::join_all;
use hbb_common::tokio::{self, net::UdpSocket, time::timeout};
use solunar_protocol::port_hint::{classify_mappings, MappingClass};

use crate::direct_p2p::{is_fake_tun_ip, require_udp_physical_nic};

const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;
const STUN_BINDING_REQUEST: u16 = 0x0001;
const STUN_BINDING_RESPONSE: u16 = 0x0101;
const ATTR_MAPPED_ADDRESS: u16 = 0x0001;
const ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;

static TX_SEQ: AtomicU64 = AtomicU64::new(1);

/// Multi-vendor public STUN servers used by default for NAT discovery.
/// Callers may override this list for private/air-gapped deployments.
pub const DEFAULT_PUBLIC_STUN_SERVERS: &[&str] = &[
    "stun.cloudflare.com:3478",
    "stun.miwifi.com:3478",
    "stun.qq.com:3478",
    "stun.l.google.com:19302",
    "stun.nextcloud.com:443",
];

/// Verified numeric IPv4 fallback endpoints for the default public STUN servers.
/// Used when OS DNS returns TUN Fake-IPs (`198.18.0.0/15`) or UDP/53 is blocked,
/// so cross-NAT STUN works out of the box even under Clash/FlClash/Mihomo/Surge TUN.
pub const DEFAULT_PUBLIC_STUN_FALLBACK_IPS: &[&str] = &[
    "162.159.207.0:3478",
    "74.125.250.129:19302",
    "46.225.95.169:443",
    "111.206.174.2:3478",
    "43.139.18.234:3478",
];

const BYPASS_DNS_SERVERS: &[&str] = &[
    "223.5.5.5:53",
    "1.1.1.1:53",
    "8.8.8.8:53",
];

const STUN_MULTI_REPLY_DRAIN: Duration = Duration::from_millis(250);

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

fn encode_dns_query(host: &str, qtype: u16, tx_id: u16) -> Option<Vec<u8>> {
    let trimmed = host.trim().trim_end_matches('.');
    if trimmed.is_empty() || trimmed.len() > 253 || !trimmed.is_ascii() {
        return None;
    }
    let mut pkt = Vec::with_capacity(12 + trimmed.len() + 6);
    pkt.extend_from_slice(&tx_id.to_be_bytes());
    pkt.extend_from_slice(&0x0100u16.to_be_bytes()); // standard query, RD=1
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT = 1
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ANCOUNT = 0
    pkt.extend_from_slice(&0u16.to_be_bytes()); // NSCOUNT = 0
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ARCOUNT = 0
    for label in trimmed.split('.') {
        if label.is_empty() || label.len() > 63 {
            return None;
        }
        pkt.push(label.len() as u8);
        pkt.extend_from_slice(label.as_bytes());
    }
    pkt.push(0); // root label
    pkt.extend_from_slice(&qtype.to_be_bytes());
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QCLASS = IN
    Some(pkt)
}

/// Encode a minimal RFC 1035 DNS A-record query packet (RD=1).
pub fn encode_dns_a_query(host: &str, tx_id: u16) -> Option<Vec<u8>> {
    encode_dns_query(host, 1, tx_id)
}

/// Encode a minimal RFC 9460 DNS HTTPS-record (TYPE=65) query packet (RD=1).
pub fn encode_dns_https_query(host: &str, tx_id: u16) -> Option<Vec<u8>> {
    encode_dns_query(host, 65, tx_id)
}

fn skip_dns_name(raw: &[u8], off: &mut usize) -> Option<()> {
    let mut steps = 0usize;
    while *off < raw.len() && steps < 128 {
        steps += 1;
        let b = raw[*off];
        if b == 0 {
            *off += 1;
            return Some(());
        }
        if (b & 0xC0) == 0xC0 {
            if *off + 2 > raw.len() {
                return None;
            }
            *off += 2;
            return Some(());
        }
        if (b & 0xC0) != 0 {
            return None;
        }
        let len = b as usize;
        *off += 1;
        if *off + len > raw.len() {
            return None;
        }
        *off += len;
    }
    None
}

/// Decode IPv4 A records from an RFC 1035 DNS response, skipping unspecified and
/// TUN Fake-IP (`198.18.0.0/15`) addresses.
pub fn decode_dns_a_response(raw: &[u8], expected_tx_id: u16) -> Vec<Ipv4Addr> {
    if raw.len() < 12 {
        return Vec::new();
    }
    let tx_id = u16::from_be_bytes([raw[0], raw[1]]);
    if tx_id != expected_tx_id {
        return Vec::new();
    }
    // Must be a response (QR=1) with NOERROR (RCODE=0).
    if (raw[2] & 0x80) == 0 || (raw[3] & 0x0F) != 0 {
        return Vec::new();
    }
    let qdcount = u16::from_be_bytes([raw[4], raw[5]]) as usize;
    let ancount = u16::from_be_bytes([raw[6], raw[7]]) as usize;
    let mut off = 12usize;
    for _ in 0..qdcount {
        if skip_dns_name(raw, &mut off).is_none() || off + 4 > raw.len() {
            return Vec::new();
        }
        off += 4; // QTYPE + QCLASS
    }
    let mut out = Vec::new();
    for _ in 0..ancount {
        if skip_dns_name(raw, &mut off).is_none() || off + 10 > raw.len() {
            break;
        }
        let rtype = u16::from_be_bytes([raw[off], raw[off + 1]]);
        let rclass = u16::from_be_bytes([raw[off + 2], raw[off + 3]]);
        let rdlen = u16::from_be_bytes([raw[off + 8], raw[off + 9]]) as usize;
        off += 10;
        if off + rdlen > raw.len() {
            break;
        }
        if rtype == 1 && rclass == 1 && rdlen == 4 {
            let ip = Ipv4Addr::new(raw[off], raw[off + 1], raw[off + 2], raw[off + 3]);
            if !ip.is_unspecified() && !is_fake_tun_ip(IpAddr::V4(ip)) && !out.contains(&ip) {
                out.push(ip);
            }
        }
        off += rdlen;
    }
    out
}

/// Resolve an IPv4 hostname directly via raw UDP DNS over the physical NIC,
/// bypassing OS TUN Fake-IP resolvers (Clash/FlClash/Mihomo/Surge).
pub async fn resolve_host_v4_bypass_fake_ip(host: &str, wait: Duration) -> Vec<Ipv4Addr> {
    let seq = TX_SEQ.fetch_add(1, Ordering::Relaxed);
    let tx_id = ((std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0)
        ^ seq.wrapping_mul(0x9E37_79B9_7F4A_7C15))
        & 0xFFFF) as u16;
    let Some(query) = encode_dns_a_query(host, tx_id) else {
        return Vec::new();
    };
    let Ok(sock) = UdpSocket::bind("0.0.0.0:0").await else {
        return Vec::new();
    };
    if let Err(err) = require_udp_physical_nic(&sock) {
        hbb_common::log::warn!("{err}");
        return Vec::new();
    }
    let mut sent = 0usize;
    for dns in BYPASS_DNS_SERVERS {
        if let Ok(addr) = dns.parse::<SocketAddr>() {
            if sock.send_to(&query, addr).await.is_ok() {
                sent += 1;
            }
        }
    }
    if sent == 0 {
        return Vec::new();
    }
    let mut buf = [0u8; 512];
    let deadline = tokio::time::Instant::now() + wait;
    while let Some(rem) = deadline.checked_duration_since(tokio::time::Instant::now()) {
        if rem.is_zero() {
            break;
        }
        let Ok(Ok((n, _from))) = timeout(rem, sock.recv_from(&mut buf)).await else {
            break;
        };
        let ips = decode_dns_a_response(&buf[..n], tx_id);
        if !ips.is_empty() {
            return ips;
        }
    }
    Vec::new()
}

/// Decode the raw TLS ECHConfigList (`SvcParamKey = 5`) from an RFC 9460 DNS
/// HTTPS (TYPE=65) response.
pub fn decode_dns_https_ech_response(raw: &[u8], expected_tx_id: u16) -> Option<Vec<u8>> {
    if raw.len() < 12 {
        return None;
    }
    let tx_id = u16::from_be_bytes([raw[0], raw[1]]);
    if tx_id != expected_tx_id {
        return None;
    }
    if (raw[2] & 0x80) == 0 || (raw[3] & 0x0F) != 0 {
        return None;
    }
    let qdcount = u16::from_be_bytes([raw[4], raw[5]]) as usize;
    let ancount = u16::from_be_bytes([raw[6], raw[7]]) as usize;
    let mut off = 12usize;
    for _ in 0..qdcount {
        skip_dns_name(raw, &mut off)?;
        if off + 4 > raw.len() {
            return None;
        }
        off += 4;
    }
    for _ in 0..ancount {
        skip_dns_name(raw, &mut off)?;
        if off + 10 > raw.len() {
            break;
        }
        let rtype = u16::from_be_bytes([raw[off], raw[off + 1]]);
        let rclass = u16::from_be_bytes([raw[off + 2], raw[off + 3]]);
        let rdlen = u16::from_be_bytes([raw[off + 8], raw[off + 9]]) as usize;
        off += 10;
        if off + rdlen > raw.len() {
            break;
        }
        let rdata_end = off + rdlen;
        if rtype == 65 && rclass == 1 && rdlen >= 3 {
            let mut pos = off + 2; // skip SvcPriority
            if skip_dns_name(raw, &mut pos).is_some() {
                while pos + 4 <= rdata_end {
                    let key = u16::from_be_bytes([raw[pos], raw[pos + 1]]);
                    let vlen = u16::from_be_bytes([raw[pos + 2], raw[pos + 3]]) as usize;
                    pos += 4;
                    if pos + vlen > rdata_end {
                        break;
                    }
                    if key == 5 && vlen > 0 {
                        return Some(raw[pos..pos + vlen].to_vec());
                    }
                    pos += vlen;
                }
            }
        }
        off = rdata_end;
    }
    None
}

/// Resolve a domain's TLS ECHConfigList (DNS HTTPS RR TYPE=65, SvcParamKey=5)
/// directly over the physical NIC, bypassing TUN Fake-IP DNS resolvers.
pub async fn resolve_host_ech_bypass_fake_ip(host: &str, wait: Duration) -> Option<Vec<u8>> {
    let seq = TX_SEQ.fetch_add(1, Ordering::Relaxed);
    let tx_id = ((std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0)
        ^ seq.wrapping_mul(0x9E37_79B9_7F4A_7C15))
        & 0xFFFF) as u16;
    let query = encode_dns_https_query(host, tx_id)?;
    let sock = UdpSocket::bind("0.0.0.0:0").await.ok()?;
    if let Err(err) = require_udp_physical_nic(&sock) {
        hbb_common::log::warn!("{err}");
        return None;
    }
    let mut sent = 0usize;
    for dns in BYPASS_DNS_SERVERS {
        if let Ok(addr) = dns.parse::<SocketAddr>() {
            if sock.send_to(&query, addr).await.is_ok() {
                sent += 1;
            }
        }
    }
    if sent == 0 {
        return None;
    }
    let mut buf = [0u8; 1500];
    let deadline = tokio::time::Instant::now() + wait;
    while let Some(rem) = deadline.checked_duration_since(tokio::time::Instant::now()) {
        if rem.is_zero() {
            break;
        }
        let Ok(Ok((n, _from))) = timeout(rem, sock.recv_from(&mut buf)).await else {
            break;
        };
        if let Some(ech) = decode_dns_https_ech_response(&buf[..n], tx_id) {
            return Some(ech);
        }
    }
    None
}

/// Resolve STUN server host:port entries to real IPv4 `SocketAddr`s, automatically
/// bypassing TUN Fake-IPs (`198.18.0.0/15`) via physical-NIC raw UDP DNS and
/// appending verified numeric IPv4 fallbacks when needed.
pub async fn resolve_stun_servers_bypass_fake_ip(servers: &[&str]) -> Vec<SocketAddr> {
    let mut resolved = Vec::new();
    let mut need_bypass: Vec<(String, u16)> = Vec::new();

    for &entry in servers {
        if let Ok(sa) = entry.parse::<SocketAddr>() {
            if !is_fake_tun_ip(sa.ip()) && !resolved.contains(&sa) {
                resolved.push(sa);
            }
            continue;
        }
        let Some((host, port_str)) = entry.rsplit_once(':') else {
            continue;
        };
        let Ok(port) = port_str.parse::<u16>() else {
            continue;
        };
        let mut got_real_v4 = false;
        if let Ok(Ok(addrs)) = timeout(
            Duration::from_millis(450),
            tokio::net::lookup_host(entry),
        )
        .await
        {
            for sa in addrs {
                if sa.is_ipv4() && !sa.ip().is_unspecified() && !is_fake_tun_ip(sa.ip()) {
                    got_real_v4 = true;
                    if !resolved.contains(&sa) {
                        resolved.push(sa);
                    }
                }
            }
        }
        if !got_real_v4 {
            need_bypass.push((host.to_owned(), port));
        }
    }

    if !need_bypass.is_empty() {
        let bypass_results = join_all(need_bypass.into_iter().map(|(host, port)| async move {
            let ips = resolve_host_v4_bypass_fake_ip(&host, Duration::from_millis(600)).await;
            (ips, port)
        }))
        .await;
        for (ips, port) in bypass_results {
            for ip in ips {
                let sa = SocketAddr::new(IpAddr::V4(ip), port);
                if !resolved.contains(&sa) {
                    resolved.push(sa);
                }
            }
        }
    }

    if servers == DEFAULT_PUBLIC_STUN_SERVERS || resolved.len() < 3 {
        for &fb in DEFAULT_PUBLIC_STUN_FALLBACK_IPS {
            if let Ok(sa) = fb.parse::<SocketAddr>() {
                if !resolved.contains(&sa) {
                    resolved.push(sa);
                }
            }
        }
    }
    resolved
}

fn next_stun_tx_id(salt: u16) -> [u8; 12] {
    let seq = TX_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let mut tx_id = [0u8; 12];
    tx_id[0..8].copy_from_slice(&(nanos ^ seq.wrapping_mul(0x9E37_79B9_7F4A_7C15)).to_le_bytes());
    tx_id[8..10].copy_from_slice(&salt.to_le_bytes());
    tx_id[10..12].copy_from_slice(&((seq as u16) ^ 0xA55A).to_le_bytes());
    tx_id
}

/// Probe `servers` from an existing UDP socket and collect **all** distinct valid
/// non-Fake-IP reflexive `(ip, port)` replies so multi-egress NAT IP pools are
/// captured in one pass. Retransmits up to twice (at 350ms / 700ms) while no
/// reply has arrived yet so transient CGNAT / router UDP drops never yield `port=0`.
pub async fn probe_socket_reflexive_addrs(
    socket: &UdpSocket,
    servers: &[SocketAddr],
    wait: Duration,
) -> Vec<SocketAddr> {
    if servers.is_empty() {
        return Vec::new();
    }
    let salt = socket.local_addr().map(|a| a.port()).unwrap_or(0);
    let tx_id = next_stun_tx_id(salt);
    let req = encode_binding_request(tx_id);
    let mut sent = 0usize;
    for &server in servers {
        if !is_fake_tun_ip(server.ip()) && socket.send_to(&req, server).await.is_ok() {
            sent += 1;
        }
    }
    if sent == 0 {
        return Vec::new();
    }

    const STUN_RETRY_INTERVAL: Duration = Duration::from_millis(350);
    const MAX_STUN_RETRIES: usize = 2;

    let mut out = Vec::new();
    let mut buf = [0u8; 512];
    let mut deadline = tokio::time::Instant::now() + wait;
    let mut next_retry = tokio::time::Instant::now() + STUN_RETRY_INTERVAL;
    let mut retries = 0usize;
    while let Some(rem) = deadline.checked_duration_since(tokio::time::Instant::now()) {
        if rem.is_zero() {
            break;
        }
        let step = if out.is_empty() && retries < MAX_STUN_RETRIES {
            let until_retry = next_retry.saturating_duration_since(tokio::time::Instant::now());
            rem.min(until_retry)
        } else {
            rem
        };
        match timeout(step, socket.recv_from(&mut buf)).await {
            Ok(Ok((n, _from))) => {
                if let Some(mapped) = decode_binding_response(&buf[..n], &tx_id) {
                    if !mapped.ip().is_unspecified() && !is_fake_tun_ip(mapped.ip()) {
                        if out.is_empty() {
                            let drain_end = tokio::time::Instant::now() + STUN_MULTI_REPLY_DRAIN;
                            if drain_end < deadline {
                                deadline = drain_end;
                            }
                        }
                        if !out.contains(&mapped) {
                            out.push(mapped);
                            if out.len() >= sent {
                                break;
                            }
                        }
                    }
                }
            }
            Ok(Err(_)) => break,
            Err(_) => {
                if out.is_empty() && retries < MAX_STUN_RETRIES {
                    retries += 1;
                    for &server in servers {
                        if !is_fake_tun_ip(server.ip()) {
                            let _ = socket.send_to(&req, server).await;
                        }
                    }
                    next_retry = tokio::time::Instant::now() + STUN_RETRY_INTERVAL;
                } else {
                    break;
                }
            }
        }
    }
    out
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
        if let Err(err) = require_udp_physical_nic(&sock) {
            hbb_common::log::warn!("{err}");
            return None;
        }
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

    #[test]
    fn dns_a_query_and_response_encode_decode_skips_fake_ip() {
        let q = encode_dns_a_query("stun.cloudflare.com", 0x1234).unwrap();
        assert_eq!(&q[0..2], &[0x12, 0x34]);
        assert_eq!(u16::from_be_bytes([q[4], q[5]]), 1);
        assert!(encode_dns_a_query("", 1).is_none());
        assert!(encode_dns_a_query("bad..host", 1).is_none());

        // Synthetic DNS response with one Fake-IP (198.19.0.1) and one real IP (162.159.207.0).
        let mut resp = Vec::new();
        resp.extend_from_slice(&0x1234u16.to_be_bytes());
        resp.extend_from_slice(&0x8180u16.to_be_bytes());
        resp.extend_from_slice(&1u16.to_be_bytes());
        resp.extend_from_slice(&2u16.to_be_bytes());
        resp.extend_from_slice(&0u16.to_be_bytes());
        resp.extend_from_slice(&0u16.to_be_bytes());
        resp.extend_from_slice(&q[12..]);
        // Answer 1: Fake-IP 198.19.0.1 -> filtered
        resp.extend_from_slice(&[0xC0, 0x0C]);
        resp.extend_from_slice(&1u16.to_be_bytes());
        resp.extend_from_slice(&1u16.to_be_bytes());
        resp.extend_from_slice(&60u32.to_be_bytes());
        resp.extend_from_slice(&4u16.to_be_bytes());
        resp.extend_from_slice(&[198, 19, 0, 1]);
        // Answer 2: real IP 162.159.207.0 -> kept
        resp.extend_from_slice(&[0xC0, 0x0C]);
        resp.extend_from_slice(&1u16.to_be_bytes());
        resp.extend_from_slice(&1u16.to_be_bytes());
        resp.extend_from_slice(&60u32.to_be_bytes());
        resp.extend_from_slice(&4u16.to_be_bytes());
        resp.extend_from_slice(&[162, 159, 207, 0]);

        let ips = decode_dns_a_response(&resp, 0x1234);
        assert_eq!(ips, vec![Ipv4Addr::new(162, 159, 207, 0)]);
        assert!(decode_dns_a_response(&resp, 0x9999).is_empty());
    }

    #[tokio::test]
    async fn loopback_probe_socket_reflexive_addrs_collects_multi_egress_replies() {
        let s1 = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let s2 = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let a1 = s1.local_addr().unwrap();
        let a2 = s2.local_addr().unwrap();

        let h1 = tokio::spawn(async move {
            let mut buf = [0u8; 128];
            let (_, peer) = s1.recv_from(&mut buf).await.unwrap();
            let mut tx = [0u8; 12];
            tx.copy_from_slice(&buf[8..20]);
            let resp = encode_mock_xor_response(tx, "198.51.100.10:50953".parse().unwrap());
            s1.send_to(&resp, peer).await.unwrap();
        });
        let h2 = tokio::spawn(async move {
            let mut buf = [0u8; 128];
            let (_, peer) = s2.recv_from(&mut buf).await.unwrap();
            let mut tx = [0u8; 12];
            tx.copy_from_slice(&buf[8..20]);
            let resp = encode_mock_xor_response(tx, "203.0.113.20:50953".parse().unwrap());
            s2.send_to(&resp, peer).await.unwrap();
        });

        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addrs = probe_socket_reflexive_addrs(&client, &[a1, a2], Duration::from_secs(2)).await;
        let _ = (h1.await, h2.await);
        assert_eq!(addrs.len(), 2);
        assert!(addrs.contains(&"198.51.100.10:50953".parse().unwrap()));
        assert!(addrs.contains(&"203.0.113.20:50953".parse().unwrap()));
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

    #[test]
    fn dns_https_ech_query_and_response_extracts_ech_config_list() {
        let tx_id = 0x51A7;
        let query = encode_dns_https_query("solunardesk.chuakhunngan.uk", tx_id).unwrap();
        assert_eq!(&query[0..2], &tx_id.to_be_bytes());
        assert_eq!(&query[query.len() - 4..query.len() - 2], &65u16.to_be_bytes());

        let mut resp = query.clone();
        resp[2] = 0x81;
        resp[3] = 0x80;
        resp[6..8].copy_from_slice(&1u16.to_be_bytes());

        let fake_ech = [0x00, 0x06, 0xFE, 0x0D, 0x01, 0x02, 0x03, 0x04];
        let mut rdata = Vec::new();
        rdata.extend_from_slice(&1u16.to_be_bytes());
        rdata.push(0);
        rdata.extend_from_slice(&1u16.to_be_bytes());
        rdata.extend_from_slice(&3u16.to_be_bytes());
        rdata.extend_from_slice(&[2, b'h', b'2']);
        rdata.extend_from_slice(&5u16.to_be_bytes());
        rdata.extend_from_slice(&(fake_ech.len() as u16).to_be_bytes());
        rdata.extend_from_slice(&fake_ech);

        resp.extend_from_slice(&[0xC0, 0x0C]);
        resp.extend_from_slice(&65u16.to_be_bytes());
        resp.extend_from_slice(&1u16.to_be_bytes());
        resp.extend_from_slice(&300u32.to_be_bytes());
        resp.extend_from_slice(&(rdata.len() as u16).to_be_bytes());
        resp.extend_from_slice(&rdata);

        assert_eq!(decode_dns_https_ech_response(&resp, tx_id).as_deref(), Some(&fake_ech[..]));
        assert_eq!(decode_dns_https_ech_response(&resp, tx_id ^ 1), None);
    }
}
