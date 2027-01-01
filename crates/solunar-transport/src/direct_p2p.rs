// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Direct-path helpers for the punch: port-prediction spray, and a gateway
//! mapping (UPnP IGD, NAT-PMP, PCP) the controlled side can publish.
//!
//! A symmetric NAT gives the punch socket a new external port for the peer,
//! different from the port hbbs observed. The cone side has to aim at that
//! port. Sampling several mappings tells us the allocation step; the other
//! side sprays a bounded set around the prediction and always tries the
//! advertised port first, so a cone peer still connects on the first probe.

use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4},
    sync::{Mutex, Once},
    time::{Duration, Instant},
};

use hbb_common::{
    anyhow::bail,
    log,
    protobuf::Message as _,
    rendezvous_proto::*,
    tokio::{self, net::UdpSocket, time::timeout},
    ResultType,
};

/// Hard cap on ports one punch will probe. Phase 2 retransmits this set, so
/// the cap is also the cap on packet fan-out.
pub const MAX_SPRAY_PORTS: usize = 16;
/// How far past an unclassified mapping we look. A port-incrementing carrier
/// NAT moves by 1–3 per allocation; 12 covers that plus a few unrelated flows.
const UNKNOWN_SPRAY_SPAN: u16 = 12;
const MAP_LEASE_SECS: u32 = 7200;
const MAP_DESC: &str = "SolunarDesk";
/// LAN probes go out alone before the public punch, so a same-office path can win
/// without waiting on a NAT mapping that belongs to a different egress flow.
pub const LAN_HEAD_START: Duration = Duration::from_millis(400);
/// Unknown protobuf field carried inside punch messages (shared with `hbbs` via `solunar-protocol`).
pub use solunar_protocol::fields::{
    DIRECT_FIELD, EGRESS_FIELD, IPS_FIELD, REACH_FIELD, SENDER_FIELD,
};
pub use solunar_protocol::port_hint::{
    classify_mappings, pack_port_hint, unpack_port_hint, MappingClass, PortHint,
};

fn push_port(out: &mut Vec<u16>, port: u16) {
    if port > 0 && !out.contains(&port) && out.len() < MAX_SPRAY_PORTS {
        out.push(port);
    }
}

fn push_offset(out: &mut Vec<u16>, base: u16, add: u16) {
    let port = base.saturating_add(add);
    if port != base {
        push_port(out, port);
    }
}

/// Exact ports first (UPnP mapping, then the port hbbs observed), then the
/// predicted window. Cone classification adds nothing: the observed port is
/// the port the peer will answer on.
pub fn spray_ports(advertised: u16, upnp: u16, hint: PortHint) -> Vec<u16> {
    let mut out = Vec::with_capacity(MAX_SPRAY_PORTS);
    push_port(&mut out, upnp);
    push_port(&mut out, advertised);
    match hint.class {
        MappingClass::Cone => {}
        MappingClass::Sequential => {
            let stride = hint.stride.max(1);
            let steps = hint.allocated_after.saturating_add(1);
            let predicted = advertised.saturating_add(stride.saturating_mul(steps));
            if predicted != advertised {
                push_port(&mut out, predicted);
            }
            for i in 1..6 {
                push_offset(&mut out, predicted, stride.saturating_mul(i));
            }
            // The sample count can be off by a flow we did not see.
            for i in 1..=4 {
                push_offset(&mut out, advertised, i);
            }
        }
        MappingClass::Unknown => {
            for i in 1..=UNKNOWN_SPRAY_SPAN {
                push_offset(&mut out, advertised, i);
            }
        }
    }
    out
}

fn win_path(plan: &PunchPlan, from: SocketAddr) -> &'static str {
    if plan.lan.iter().any(|addr| addr.ip() == from.ip()) {
        "LAN"
    } else {
        path_name(from.port(), plan.advertised_port, plan.upnp_port)
    }
}

/// Unwrap IPv4-mapped IPv6 addresses (`::ffff:a.b.c.d`) into canonical `IpAddr::V4`.
pub fn normalize_ip(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(ip),
        IpAddr::V4(_) => ip,
    }
}

/// Unwrap IPv4-mapped IPv6 socket addresses into canonical `SocketAddr::V4`.
pub fn normalize_socket_addr(addr: SocketAddr) -> SocketAddr {
    SocketAddr::new(normalize_ip(addr.ip()), addr.port())
}

fn accepts_from(plan: &PunchPlan, from: SocketAddr) -> bool {
    let ip = normalize_ip(from.ip());
    plan.lan
        .iter()
        .chain(plan.exact.iter())
        .chain(plan.predicted.iter())
        .any(|addr| normalize_ip(addr.ip()) == ip)
}

pub fn is_lan_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            !ip.is_unspecified()
                && !ip.is_loopback()
                && !ip.is_broadcast()
                && !ip.is_multicast()
                && (ip.is_private() || ip.is_link_local())
        }
        // Unique-local (fc00::/7). Link-local needs a zone id and is not dialable from here.
        IpAddr::V6(ip) => (ip.segments()[0] & 0xfe00) == 0xfc00,
    }
}

/// Returns true when `ip` is a public, globally routable IPv6 unicast address
/// (`2000::/3`, excluding documentation `2001:db8::/32`, Teredo `2001::/32`, and 6to4 `2002::/16`).
pub fn is_global_unicast_ipv6(ip: std::net::Ipv6Addr) -> bool {
    let segs = ip.segments();
    if ip.is_unspecified()
        || ip.is_loopback()
        || ip.is_multicast()
        || ip.to_ipv4_mapped().is_some()
    {
        return false;
    }
    if (segs[0] & 0xffc0) == 0xfe80 || (segs[0] & 0xfe00) == 0xfc00 {
        return false;
    }
    if (segs[0] & 0xe000) != 0x2000 {
        return false;
    }
    if segs[0] == 0x2001 && (segs[1] == 0x0db8 || segs[1] == 0x0000) {
        return false;
    }
    if segs[0] == 0x2002 {
        return false;
    }
    true
}

/// Enumerate globally routable IPv6 unicast addresses on active physical NICs
/// (skipping TUN/virtual adapters), wired Ethernet first.
pub fn local_global_ipv6_addrs() -> Vec<std::net::Ipv6Addr> {
    let mut wired = Vec::new();
    let mut wireless = Vec::new();
    #[cfg(not(target_os = "ios"))]
    for interface in cached_interfaces() {
        if is_iface_tun_or_virtual(&interface) {
            continue;
        }
        let bucket = if is_wired_ethernet_iface(&interface) {
            &mut wired
        } else {
            &mut wireless
        };
        for ipv6 in &interface.ipv6 {
            if is_global_unicast_ipv6(ipv6.addr) && !bucket.contains(&ipv6.addr) {
                bucket.push(ipv6.addr);
            }
        }
    }
    let mut out = wired;
    for ip in wireless {
        if !out.contains(&ip) {
            out.push(ip);
        }
    }
    out.truncate(4);
    out
}

pub fn path_name(peer_port: u16, advertised: u16, upnp: u16) -> &'static str {
    if upnp > 0 && peer_port == upnp {
        "UPnP"
    } else if advertised > 0 && peer_port != advertised {
        "predicted"
    } else {
        "UDP"
    }
}

#[derive(Clone, Debug)]
pub struct PunchPlan {
    pub exact: Vec<SocketAddr>,
    pub predicted: Vec<SocketAddr>,
    /// LAN sockets tried for the first 400ms, then together with the public targets.
    pub lan: Vec<SocketAddr>,
    pub advertised_port: u16,
    pub upnp_port: u16,
    /// Extra local UDP sockets. They send the same probes so more egress flows exist.
    pub extras: Vec<std::sync::Arc<UdpSocket>>,
}

impl PunchPlan {
    /// `spray` is false when *our* NAT allocates a new port per destination:
    /// probing extra peer ports would mint extra mappings and walk off the
    /// port the peer was told to aim at. We then send only to the peer's
    /// exact addresses and let them spray us.
    pub fn v4(peer: SocketAddr, upnp: u16, hint: PortHint, spray: bool) -> Self {
        let advertised = peer.port();
        let hint = if spray { hint } else { PortHint::plain(0) };
        let mut hint = hint;
        if !spray {
            hint.class = MappingClass::Cone;
        }
        let ports = spray_ports(advertised, upnp, hint);
        let mut exact = Vec::new();
        let mut predicted = Vec::new();
        for port in ports {
            let mut addr = peer;
            addr.set_port(port);
            if port == upnp || port == advertised {
                exact.push(addr);
            } else if spray {
                predicted.push(addr);
            }
        }
        if exact.is_empty() {
            if advertised > 0 {
                exact.push(peer);
            } else if let Some(addr) = predicted.first().copied() {
                exact.push(addr);
            }
        }
        Self {
            exact,
            predicted,
            lan: Vec::new(),
            advertised_port: advertised,
            upnp_port: upnp,
            extras: Vec::new(),
        }
    }

    pub fn with_extras(mut self, extras: Vec<std::sync::Arc<UdpSocket>>) -> Self {
        self.extras = extras;
        self
    }

    /// Add Birthday-Paradox pseudo-random high ports (`10000..=64999`) across the peer's
    /// public egress IPs to maximize UDP NAT collision probability against symmetric NATs.
    pub fn with_birthday_spray(mut self, count: usize) -> Self {
        if count == 0 {
            return self;
        }
        let mut pub_ips: Vec<IpAddr> = Vec::new();
        for addr in self.exact.iter() {
            if !is_lan_ip(addr.ip()) && !pub_ips.contains(&addr.ip()) {
                pub_ips.push(addr.ip());
            }
        }
        if pub_ips.is_empty() {
            return self;
        }
        let mut seed = (hbb_common::time_based_rand() as u64)
            ^ ((self.advertised_port as u64) << 17)
            ^ 0x9E37_79B9_7F4A_7C15;
        let max_total = self.predicted.len().saturating_add(count).min(128);
        let mut attempts = 0usize;
        while self.predicted.len() < max_total && attempts < count * 4 {
            attempts += 1;
            // SplitMix64 step for uniform port dispersion across ephemeral range.
            seed = seed.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = seed;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^= z >> 31;
            let port = 10000u16 + (z % 55000) as u16;
            let ip = pub_ips[attempts % pub_ips.len()];
            let addr = SocketAddr::new(ip, port);
            if !self.exact.contains(&addr) && !self.predicted.contains(&addr) {
                self.predicted.push(addr);
            }
        }
        self
    }

    /// LAN addresses are probed immediately. Other extra sockets (recent egress
    /// observations) join the public exact set and wait out the LAN head start.
    pub fn with_peer_targets(mut self, extra: Vec<SocketAddr>) -> Self {
        for addr in extra {
            if addr.port() == 0 {
                continue;
            }
            if is_lan_ip(addr.ip()) {
                if !self.lan.iter().any(|have| have == &addr) {
                    self.lan.push(addr);
                }
            } else if !self.exact.iter().any(|have| have == &addr) {
                self.exact.push(addr);
            }
        }
        self
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DirectInfo {
    pub lan: Vec<SocketAddr>,
    pub egress: Vec<SocketAddr>,
    pub hard: bool,
}

impl DirectInfo {
    pub fn targets(&self) -> Vec<SocketAddr> {
        self.lan
            .iter()
            .chain(self.egress.iter())
            .copied()
            .collect()
    }
}

pub fn encode_direct(info: &DirectInfo) -> String {
    if info.lan.is_empty() && info.egress.is_empty() && !info.hard {
        return String::new();
    }
    let join = |addrs: &[SocketAddr], cap: usize| {
        addrs
            .iter()
            .take(cap)
            .map(|addr| addr.to_string())
            .collect::<Vec<_>>()
            .join(",")
    };
    format!(
        "{}|{}|{}",
        join(&info.lan, 8),
        join(&info.egress, MAX_EGRESS_SAMPLES),
        if info.hard { "h" } else { "" }
    )
}

pub fn decode_direct(blob: &str) -> DirectInfo {
    if blob.is_empty() {
        return DirectInfo::default();
    }
    let mut parts = blob.splitn(3, '|');
    DirectInfo {
        lan: parse_addrs(parts.next().unwrap_or("")),
        egress: parse_addrs(parts.next().unwrap_or("")),
        hard: parts.next().unwrap_or("").contains('h'),
    }
}

fn parse_addrs(text: &str) -> Vec<SocketAddr> {
    text.split(',')
        .filter(|item| !item.is_empty())
        .filter_map(|item| item.parse().ok())
        .collect()
}

pub fn write_text(msg: &mut impl hbb_common::protobuf::Message, field: u32, text: &str) {
    if text.is_empty() {
        return;
    }
    msg.mut_special_fields()
        .mut_unknown_fields()
        .add_length_delimited(field, text.as_bytes().to_vec());
}

pub fn read_text(msg: &impl hbb_common::protobuf::Message, field: u32) -> String {
    match msg.special_fields().unknown_fields().get(field) {
        Some(hbb_common::protobuf::UnknownValueRef::LengthDelimited(bytes)) => {
            String::from_utf8_lossy(bytes).into_owned()
        }
        _ => String::new(),
    }
}

/// One socket per public IP, all on the port the NAT kept.
pub fn egress_targets(ips: &str, port: u16) -> Vec<SocketAddr> {
    if port == 0 {
        return Vec::new();
    }
    let mut out = Vec::new();
    for item in ips.split([',', ' ']) {
        let Ok(raw_ip) = item.trim().parse::<IpAddr>() else {
            continue;
        };
        let ip = normalize_ip(raw_ip);
        if ip.is_unspecified() || ip.is_loopback() || is_lan_ip(ip) {
            continue;
        }
        let addr = SocketAddr::new(ip, port);
        if !out.contains(&addr) {
            out.push(addr);
        }
    }
    out.truncate(8);
    out
}

pub fn write_direct_blob(msg: &mut impl hbb_common::protobuf::Message, blob: &str) {
    if blob.is_empty() {
        return;
    }
    msg.mut_special_fields()
        .mut_unknown_fields()
        .add_length_delimited(DIRECT_FIELD, blob.as_bytes().to_vec());
}

pub fn read_direct_blob(msg: &impl hbb_common::protobuf::Message) -> String {
    match msg.special_fields().unknown_fields().get(DIRECT_FIELD) {
        Some(hbb_common::protobuf::UnknownValueRef::LengthDelimited(bytes)) => {
            String::from_utf8_lossy(bytes).into_owned()
        }
        _ => String::new(),
    }
}

pub fn note_egress_from_nat(msg: &TestNatResponse) {
    let Some(hbb_common::protobuf::UnknownValueRef::LengthDelimited(bytes)) =
        msg.special_fields().unknown_fields().get(EGRESS_FIELD)
    else {
        return;
    };
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    let Ok(ip) = text.parse::<IpAddr>() else {
        return;
    };
    note_egress(ip, msg.port as u16);
}

/// Send NAT tests from the punch sockets to every rendezvous port and collect
/// the public addresses hbbs writes back. Two passes, so a load-balanced NAT
/// can show more than one egress IP.
pub async fn learn_egress(
    sockets: &[std::sync::Arc<UdpSocket>],
    host: &str,
    ports: &[u16],
    id: &str,
) -> Vec<IpAddr> {
    if sockets.is_empty() || host.is_empty() || ports.is_empty() {
        return Vec::new();
    }
    // Pre-resolve the rendezvous host once and skip if it only resolves to a TUN Fake-IP
    // (e.g. 198.18.0.0/15 from Clash/Mihomo), which would blackhole on physical-NIC sockets.
    let resolved_ips: Vec<IpAddr> = match tokio::net::lookup_host((host, ports[0])).await {
        Ok(addrs) => {
            let mut ips = Vec::new();
            for addr in addrs {
                let ip = addr.ip();
                if !is_fake_tun_ip(ip) && !ips.contains(&ip) {
                    ips.push(ip);
                }
            }
            ips
        }
        Err(_) => Vec::new(),
    };
    if resolved_ips.is_empty() {
        return Vec::new();
    }
    let mut req = TestNatRequest::default();
    write_text(&mut req, SENDER_FIELD, id);
    let mut msg = RendezvousMessage::new();
    msg.set_test_nat_request(req);
    let Ok(bytes) = msg.write_to_bytes() else {
        return Vec::new();
    };
    for _ in 0..2 {
        for socket in sockets {
            for &ip in &resolved_ips {
                for &port in ports {
                    let dest = SocketAddr::new(ip, port);
                    socket.send_to(&bytes, dest).await.ok();
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    let deadline = Instant::now() + Duration::from_millis(700);
    let mut found = Vec::new();
    let mut buf = [0u8; 1500];
    while Instant::now() < deadline {
        let mut progress = false;
        for socket in sockets {
            let rest = deadline.saturating_duration_since(Instant::now());
            if rest.is_zero() {
                break;
            }
            let wait = rest.min(Duration::from_millis(40));
            if let Ok(Ok((n, _))) = timeout(wait, socket.recv_from(&mut buf)).await {
                progress = true;
                if let Some((ip, resp_port)) = egress_from_nat(&buf[..n]) {
                    let observed_port = if resp_port > 0 {
                        resp_port
                    } else {
                        socket.local_addr().map(|a| a.port()).unwrap_or(1)
                    };
                    note_egress(ip, observed_port);
                    if !found.contains(&ip) {
                        found.push(ip);
                    }
                }
            }
        }
        if !progress {
            break;
        }
    }
    if !found.is_empty() {
        log::info!(
            "p2p: egress set=[{}]",
            found
                .iter()
                .map(|ip| ip.to_string())
                .collect::<Vec<_>>()
                .join(",")
        );
    }
    found
}

fn egress_from_nat(buf: &[u8]) -> Option<(IpAddr, u16)> {
    let msg = RendezvousMessage::parse_from_bytes(buf).ok()?;
    let resp = match msg.union {
        Some(rendezvous_message::Union::TestNatResponse(resp)) => resp,
        _ => return None,
    };
    let text = read_text(&resp, EGRESS_FIELD);
    let ip = text.parse::<IpAddr>().ok()?;
    let port = u16::try_from(resp.port).unwrap_or(0);
    (!ip.is_unspecified() && !ip.is_loopback() && !is_lan_ip(ip)).then_some((ip, port))
}

const MAX_EGRESS_SAMPLES: usize = 12;
const EGRESS_SAMPLE_TTL: Duration = Duration::from_secs(600);

fn current_egress_network_key() -> String {
    let gw = gateway_v4()
        .map(|ip| ip.to_string())
        .unwrap_or_else(|| "none".to_owned());
    let local = outbound_lan_ip()
        .map(|ip| ip.to_string())
        .unwrap_or_else(|| "none".to_owned());
    format!("{gw}|{local}")
}

fn ensure_fresh_egress(state: &mut EgressState) {
    let now = Instant::now();
    let key = current_egress_network_key();
    if state.network_key != key {
        if !state.samples.is_empty() {
            log::info!(
                "p2p: network changed ({} -> {}), clearing {} stale egress IP(s)",
                state.network_key,
                key,
                state.samples.len()
            );
            state.samples.clear();
        }
        state.network_key = key;
    }
    state
        .samples
        .retain(|sample| now.saturating_duration_since(sample.observed_at) < EGRESS_SAMPLE_TTL);
}

/// Explicitly drop cached egress IPs (e.g. on network switch or profile change).
pub fn invalidate_egress() {
    let mut state = EGRESS.lock().unwrap();
    state.network_key.clear();
    state.samples.clear();
}

pub fn note_egress(ip: IpAddr, port: u16) {
    let ip = normalize_ip(ip);
    if port == 0 || ip.is_unspecified() || ip.is_loopback() || is_lan_ip(ip) {
        return;
    }
    let mut state = EGRESS.lock().unwrap();
    ensure_fresh_egress(&mut state);
    let now = Instant::now();
    if let Some(existing) = state.samples.iter_mut().find(|sample| sample.ip == ip) {
        existing.port = port;
        existing.observed_at = now;
        return;
    }
    state.samples.push(EgressSample {
        ip,
        port,
        observed_at: now,
    });
    if state.samples.len() > MAX_EGRESS_SAMPLES {
        state.samples.remove(0);
    }
}

pub fn egress_varies() -> bool {
    let mut state = EGRESS.lock().unwrap();
    ensure_fresh_egress(&mut state);
    let mut ips = state.samples.iter().map(|sample| sample.ip);
    let Some(first) = ips.next() else {
        return false;
    };
    ips.any(|ip| ip != first)
}

pub fn our_direct_info(udp_port: u16) -> DirectInfo {
    let mut state = EGRESS.lock().unwrap();
    ensure_fresh_egress(&mut state);
    let hard = {
        let mut ips = state.samples.iter().map(|sample| sample.ip);
        ips.next().map(|first| ips.any(|ip| ip != first)).unwrap_or(false)
    };
    // Under port-preserving multi-egress NAT (common in enterprise/carrier IP pools),
    // our primary punch socket keeps `udp_port` externally regardless of which pool IP
    // the 5-tuple hash picks. Advertising `(egress_ip, udp_port)` for every known pool IP
    // lets a remote Cone/Port-Restricted peer open pinholes to all of them simultaneously.
    let egress = if hard {
        state
            .samples
            .iter()
            .rev()
            .take(MAX_EGRESS_SAMPLES)
            .filter_map(|sample| {
                let port = if udp_port > 0 { udp_port } else { sample.port };
                (port > 0).then_some(SocketAddr::new(sample.ip, port))
            })
            .collect()
    } else {
        Vec::new()
    };
    drop(state);
    DirectInfo {
        lan: local_lan_sockets(udp_port),
        egress,
        hard,
    }
}

fn is_tun_or_virtual_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    const PATTERNS: &[&str] = &[
        "utun", "wintun", "clash", "mihomo", "flclash", "surge", "sing-box", "singbox",
        "sing-tun", "nekoray", "v2ray", "xray", "shadowsocks", "openclash", "tun", "tap",
        "tailscale", "wireguard", "zerotier", "vpn", "awdl", "llw", "bridge", "anpi",
        "vmnet", "vmware", "virtualbox", "vbox", "vethernet", "hyper-v", "docker", "wsl",
        "virtual", "bluetooth", "npcap", "wi-fi direct", "miniport", "teredo", "isatap",
        "6to4", "km-test", "loopback", "lo0", "gif", "stf", "feth", "ap1",
    ];
    PATTERNS.iter().any(|p| lower.contains(p))
}

fn is_proxy_tun_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    const PROXY_TUN_PATTERNS: &[&str] = &[
        "wintun", "clash", "mihomo", "flclash", "surge", "sing-box", "singbox",
        "sing-tun", "nekoray", "openclash", "meta",
    ];
    PROXY_TUN_PATTERNS.iter().any(|p| lower.contains(p))
}

fn is_tun_subnet_ipv4(ip: Ipv4Addr, prefix_len: u8) -> bool {
    if is_fake_tun_ipv4(ip) {
        return true;
    }
    // Sing-box / Clash Meta / FlClash default TUN subnets (172.18.0.x/30, 172.19.0.x/30).
    let o = ip.octets();
    prefix_len >= 30 && o[0] == 172 && (o[1] == 18 || o[1] == 19) && o[2] == 0
}

pub fn is_fake_tun_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_fake_tun_ipv4(v4),
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(is_fake_tun_ipv4).unwrap_or(false),
    }
}

/// Returns true when `ip` belongs to a proxy TUN subnet (`198.18.0.0/15`, `172.18.0.x`, `172.19.0.x`).
pub fn is_tun_local_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_fake_tun_ipv4(v4) || is_tun_subnet_ipv4(v4, 30),
        IpAddr::V6(v6) => v6
            .to_ipv4_mapped()
            .map(|v4| is_fake_tun_ipv4(v4) || is_tun_subnet_ipv4(v4, 30))
            .unwrap_or(false),
    }
}

fn is_fake_tun_ipv4(ip: Ipv4Addr) -> bool {
    // 198.18.0.0/15 is the benchmark range used by Clash/Mihomo/Surge TUN fake-ip.
    let o = ip.octets();
    o[0] == 198 && (o[1] == 18 || o[1] == 19)
}

const INTERFACE_CACHE_TTL: Duration = Duration::from_secs(15);

#[cfg(not(target_os = "ios"))]
static IFACE_CACHE: std::sync::OnceLock<Mutex<Option<(Instant, Vec<default_net::Interface>)>>> =
    std::sync::OnceLock::new();
static GW_CACHE: std::sync::OnceLock<Mutex<Option<(Instant, Option<Ipv4Addr>)>>> =
    std::sync::OnceLock::new();

/// Clear cached interface list and default gateway (call when network or TUN state changes).
pub fn invalidate_network_cache() {
    #[cfg(not(target_os = "ios"))]
    if let Some(cache) = IFACE_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            *guard = None;
        }
    }
    if let Some(cache) = GW_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            *guard = None;
        }
    }
}

#[cfg(not(target_os = "ios"))]
fn iface_display_label(iface: &default_net::Interface) -> String {
    let mut parts: Vec<&str> = Vec::new();
    if let Some(friendly) = iface.friendly_name.as_deref() {
        if !friendly.is_empty() {
            parts.push(friendly);
        }
    }
    if !iface.name.is_empty() && !parts.contains(&iface.name.as_str()) {
        parts.push(&iface.name);
    }
    if let Some(desc) = iface.description.as_deref() {
        if !desc.is_empty() && !parts.contains(&desc) {
            parts.push(desc);
        }
    }
    parts.join(" | ")
}

#[cfg(not(target_os = "ios"))]
fn is_iface_tun_or_virtual(iface: &default_net::Interface) -> bool {
    if matches!(
        iface.if_type,
        default_net::interface::InterfaceType::Tunnel
            | default_net::interface::InterfaceType::Ppp
    ) {
        return true;
    }
    let label = iface_display_label(iface);
    if is_tun_or_virtual_name(&label) {
        return true;
    }
    iface
        .ipv4
        .iter()
        .any(|n| is_tun_subnet_ipv4(n.addr, n.prefix_len))
}

#[cfg(not(target_os = "ios"))]
fn is_iface_active(iface: &default_net::Interface) -> bool {
    iface.is_up()
}

#[cfg(not(target_os = "ios"))]
fn cached_interfaces() -> Vec<default_net::Interface> {
    static REFRESHING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let cache = IFACE_CACHE.get_or_init(|| Mutex::new(None));
    let now = Instant::now();
    if let Ok(guard) = cache.lock() {
        if let Some((at, ref list)) = *guard {
            if now.saturating_duration_since(at) >= INTERFACE_CACHE_TTL
                && !REFRESHING.swap(true, std::sync::atomic::Ordering::AcqRel)
            {
                // Stale-while-revalidate: refresh in background so P2P punch NEVER blocks!
                std::thread::spawn(move || {
                    let fresh: Vec<_> = default_net::get_interfaces()
                        .into_iter()
                        .filter(is_iface_active)
                        .collect();
                    if let Ok(mut g) = cache.lock() {
                        *g = Some((Instant::now(), fresh));
                    }
                    REFRESHING.store(false, std::sync::atomic::Ordering::Release);
                });
            }
            return list.clone();
        }
    }
    let fresh: Vec<_> = default_net::get_interfaces()
        .into_iter()
        .filter(is_iface_active)
        .collect();
    if let Ok(mut guard) = cache.lock() {
        *guard = Some((Instant::now(), fresh.clone()));
    }
    fresh
}

/// Returns true when a proxy TUN interface (Clash/Mihomo/FlClash/Sing-box/Surge/WinTUN)
/// is currently active alongside a physical NIC.
pub fn is_tun_active() -> bool {
    #[cfg(any(target_os = "macos", windows))]
    {
        detect_tun_and_physical_nic().is_some()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        false
    }
}

/// Detects whether a proxy TUN interface (e.g. FlClash / Mihomo / WinTUN / Sing-box / Surge)
/// is currently active and returns the best physical NIC `(tun_name, if_index, nic_name)` to
/// bind P2P UDP sockets to so they bypass user-space TUN NAT remapping.
#[cfg(any(target_os = "macos", windows))]
fn detect_tun_and_physical_nic() -> Option<(String, u32, String)> {
    let ifaces = cached_interfaces();
    let mut active_tun: Option<String> = None;
    let mut best_phys: Option<(u8, u32, String)> = None;

    for iface in &ifaces {
        let label = iface_display_label(iface);
        let has_tun_ip = iface
            .ipv4
            .iter()
            .any(|n| is_tun_subnet_ipv4(n.addr, n.prefix_len));
        let is_tunnel_type = matches!(
            iface.if_type,
            default_net::interface::InterfaceType::Tunnel
        );
        if has_tun_ip || is_proxy_tun_name(&label) || (is_tunnel_type && !iface.ipv4.is_empty()) {
            if active_tun.is_none() {
                active_tun = Some(label.clone());
            }
            continue;
        }
        if iface.index == 0 || is_iface_tun_or_virtual(iface) {
            continue;
        }
        let has_usable_v4 = iface.ipv4.iter().any(|n| {
            let ip = n.addr;
            !ip.is_loopback()
                && !ip.is_link_local()
                && !ip.is_unspecified()
                && !is_tun_subnet_ipv4(ip, n.prefix_len)
        });
        if !has_usable_v4 {
            continue;
        }
        // Score: prefer active interface with a real non-TUN gateway, wired Ethernet if UP,
        // and on macOS prefer en0/en1.
        let mut score: u8 = 1;
        if let Some(gw) = iface.gateway.as_ref() {
            if !is_fake_tun_ip(gw.ip_addr) && !gw.ip_addr.is_unspecified() {
                score += 4;
            }
        }
        if is_wired_ethernet_iface(iface) {
            score += 2;
        }
        if iface.name == "en0" || iface.name == "en1" {
            score += 2;
        }
        let nic_display = iface
            .friendly_name
            .clone()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| iface.name.clone());
        if best_phys.as_ref().map_or(true, |(s, _, _)| score > *s) {
            best_phys = Some((score, iface.index, nic_display));
        }
    }

    let tun_name = active_tun?;
    let (_, if_index, nic_name) = best_phys?;
    Some((tun_name, if_index, nic_name))
}

/// Bind a P2P UDP socket to the physical NIC only when `target` is a real routable IP.
/// If `target` is a Clash/Mihomo/Surge Fake-IP (`198.18.0.0/15`), binding to the physical
/// NIC would send packets to `198.18.x.x` on the LAN router where they are blackholed!
pub fn bind_udp_to_physical_nic_for(socket: &UdpSocket, target: SocketAddr) -> Option<String> {
    if is_fake_tun_ip(target.ip()) {
        log::debug!(
            "p2p: skipping physical NIC bind for Fake-IP target {target} so signaling routes through TUN"
        );
        return None;
    }
    bind_udp_to_physical_nic(socket)
}

/// Returns true when a proxy TUN is active and strict physical-NIC bypass is enabled
/// (no explicit SOCKS5 proxy and `solunar-bypass-tun` is not set to `N`).
/// In strict bypass mode, SolunarDesk MUST NEVER leak UDP, TCP, or WSS traffic into TUN.
pub fn is_strict_bypass_active() -> bool {
    is_tun_active()
        && hbb_common::config::Config::get_socks().is_none()
        && !hbb_common::config::Config::get_option("solunar-bypass-tun").eq_ignore_ascii_case("N")
}

/// Bind `socket` to the physical NIC when strict TUN bypass is active.
/// Returns `Err` if strict bypass is active but physical NIC binding failed, so callers
/// never silently leak UDP probes/punches/STUN traffic through a VPN/proxy TUN.
pub fn require_udp_physical_nic(socket: &UdpSocket) -> ResultType<Option<String>> {
    if !is_strict_bypass_active() {
        return Ok(None);
    }
    match bind_udp_to_physical_nic(socket) {
        Some(nic) => Ok(Some(nic)),
        None => bail!("p2p: strict TUN bypass active but failed to bind UDP socket to physical NIC; refusing to leak UDP into TUN"),
    }
}

/// Bind a P2P UDP socket directly to the host's physical network interface when a
/// proxy TUN (FlClash/Mihomo/WinTUN) is active and no explicit SOCKS5 proxy is
/// configured. This prevents TUN user-space NAT from turning Cone NAT into
/// Symmetric NAT while keeping explicit proxy configs & TCP Relay untouched.
pub fn bind_udp_to_physical_nic(socket: &UdpSocket) -> Option<String> {
    if hbb_common::config::Config::get_socks().is_some()
        || hbb_common::config::Config::get_option("solunar-bypass-tun").eq_ignore_ascii_case("N")
    {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::io::AsRawFd;
        let (tun_name, if_index, nic_name) = detect_tun_and_physical_nic()?;
        let fd = socket.as_raw_fd();
        let is_v6 = socket.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        const IP_BOUND_IF: hbb_common::libc::c_int = 25;
        const IPV6_BOUND_IF: hbb_common::libc::c_int = 125;
        let idx = if_index as u32;
        let rc = unsafe {
            if is_v6 {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IPV6,
                    IPV6_BOUND_IF,
                    (&idx as *const u32) as *const hbb_common::libc::c_void,
                    std::mem::size_of::<u32>() as hbb_common::libc::socklen_t,
                )
            } else {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IP,
                    IP_BOUND_IF,
                    (&idx as *const u32) as *const hbb_common::libc::c_void,
                    std::mem::size_of::<u32>() as hbb_common::libc::socklen_t,
                )
            }
        };
        if rc == 0 {
            log::debug!(
                "p2p: TUN ({tun_name}) active -> bound UDP socket to physical NIC {nic_name} (if_index={if_index})"
            );
            return Some(nic_name);
        }
        None
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(s: usize, level: i32, optname: i32, optval: *const u8, optlen: i32)
                -> i32;
            fn WSAGetLastError() -> i32;
        }
        let (tun_name, if_index, nic_name) = detect_tun_and_physical_nic()?;
        let raw = socket.as_raw_socket() as usize;
        let is_v6 = socket.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        const IPPROTO_IP: i32 = 0;
        const IPPROTO_IPV6: i32 = 41;
        const IP_UNICAST_IF: i32 = 31;
        const IPV6_UNICAST_IF: i32 = 31;
        let rc = unsafe {
            if is_v6 {
                let idx_host = if_index;
                let r6 = setsockopt(
                    raw,
                    IPPROTO_IPV6,
                    IPV6_UNICAST_IF,
                    (&idx_host as *const u32) as *const u8,
                    std::mem::size_of::<u32>() as i32,
                );
                // Also bind IPv4-mapped sends on dual-stack sockets (best-effort).
                let idx_be = if_index.to_be();
                let _ = setsockopt(
                    raw,
                    IPPROTO_IP,
                    IP_UNICAST_IF,
                    (&idx_be as *const u32) as *const u8,
                    std::mem::size_of::<u32>() as i32,
                );
                r6
            } else {
                // Per Microsoft Docs, IP_UNICAST_IF takes the interface index in network byte order.
                let idx_be = if_index.to_be();
                setsockopt(
                    raw,
                    IPPROTO_IP,
                    IP_UNICAST_IF,
                    (&idx_be as *const u32) as *const u8,
                    std::mem::size_of::<u32>() as i32,
                )
            }
        };
        if rc == 0 {
            log::debug!(
                "p2p: TUN ({tun_name}) active -> bound UDP socket to physical NIC {nic_name} (if_index={if_index})"
            );
            return Some(nic_name);
        }
        let err = unsafe { WSAGetLastError() };
        log::warn!(
            "p2p: TUN ({tun_name}) active -> failed to bind UDP socket to physical NIC {nic_name} (if_index={if_index}, wsa_err={err})"
        );
        None
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = socket;
        None
    }
}

/// Connect a TCP stream directly over the detected physical NIC (bypassing active
/// proxy TUN interfaces such as Clash/FlClash/Mihomo/Surge/Sing-box).
/// Returns `(TcpStream, nic_name)` on success.
pub async fn connect_tcp_to_physical_nic(
    target: SocketAddr,
    wait: Duration,
) -> ResultType<(hbb_common::tokio::net::TcpStream, String)> {
    if hbb_common::config::Config::get_socks().is_some()
        || hbb_common::config::Config::get_option("solunar-bypass-tun").eq_ignore_ascii_case("N")
    {
        bail!("p2p: physical NIC TCP bypass disabled by proxy/config");
    }
    if is_fake_tun_ip(target.ip()) {
        bail!("p2p: refusing to bind Fake-IP TCP target {target} to physical NIC");
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::io::AsRawFd;
        let Some((tun_name, if_index, nic_name)) = detect_tun_and_physical_nic() else {
            bail!("p2p: no active TUN + physical NIC pair detected");
        };
        let sock = if target.is_ipv6() {
            hbb_common::tokio::net::TcpSocket::new_v6()?
        } else {
            hbb_common::tokio::net::TcpSocket::new_v4()?
        };
        let fd = sock.as_raw_fd();
        const IP_BOUND_IF: hbb_common::libc::c_int = 25;
        const IPV6_BOUND_IF: hbb_common::libc::c_int = 125;
        let idx = if_index as u32;
        let rc = unsafe {
            if target.is_ipv6() {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IPV6,
                    IPV6_BOUND_IF,
                    (&idx as *const u32) as *const hbb_common::libc::c_void,
                    std::mem::size_of::<u32>() as hbb_common::libc::socklen_t,
                )
            } else {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IP,
                    IP_BOUND_IF,
                    (&idx as *const u32) as *const hbb_common::libc::c_void,
                    std::mem::size_of::<u32>() as hbb_common::libc::socklen_t,
                )
            }
        };
        if rc != 0 {
            bail!("p2p: setsockopt(IP_BOUND_IF={if_index}) failed for TCP {target}");
        }
        let stream = timeout(wait, sock.connect(target))
            .await
            .map_err(|_| hbb_common::anyhow::anyhow!("physical NIC TCP connect timeout ({target})"))??;
        let _ = stream.set_nodelay(true);
        log::debug!(
            "p2p: TUN ({tun_name}) active -> connected TCP {target} via physical NIC {nic_name} (if_index={if_index})"
        );
        Ok((stream, nic_name))
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(s: usize, level: i32, optname: i32, optval: *const u8, optlen: i32)
                -> i32;
            fn WSAGetLastError() -> i32;
        }
        let Some((tun_name, if_index, nic_name)) = detect_tun_and_physical_nic() else {
            bail!("p2p: no active TUN + physical NIC pair detected");
        };
        let sock = if target.is_ipv6() {
            hbb_common::tokio::net::TcpSocket::new_v6()?
        } else {
            hbb_common::tokio::net::TcpSocket::new_v4()?
        };
        let raw = sock.as_raw_socket() as usize;
        const IPPROTO_IP: i32 = 0;
        const IPPROTO_IPV6: i32 = 41;
        const IP_UNICAST_IF: i32 = 31;
        const IPV6_UNICAST_IF: i32 = 31;
        let rc = unsafe {
            if target.is_ipv6() {
                let idx_host = if_index;
                setsockopt(
                    raw,
                    IPPROTO_IPV6,
                    IPV6_UNICAST_IF,
                    (&idx_host as *const u32) as *const u8,
                    std::mem::size_of::<u32>() as i32,
                )
            } else {
                let idx_be = if_index.to_be();
                setsockopt(
                    raw,
                    IPPROTO_IP,
                    IP_UNICAST_IF,
                    (&idx_be as *const u32) as *const u8,
                    std::mem::size_of::<u32>() as i32,
                )
            }
        };
        if rc != 0 {
            let err = unsafe { WSAGetLastError() };
            bail!("p2p: setsockopt(IP_UNICAST_IF={if_index}) failed for TCP {target} (wsa_err={err})");
        }
        let stream = timeout(wait, sock.connect(target))
            .await
            .map_err(|_| hbb_common::anyhow::anyhow!("physical NIC TCP connect timeout ({target})"))??;
        let _ = stream.set_nodelay(true);
        log::debug!(
            "p2p: TUN ({tun_name}) active -> connected TCP {target} via physical NIC {nic_name} (if_index={if_index})"
        );
        Ok((stream, nic_name))
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = (target, wait);
        bail!("p2p: physical NIC TCP bypass not supported on this platform")
    }
}

/// Apply WMM `AC_VO` / DSCP EF (`0xB8`) QoS marking to a dedicated voice/input UDP socket.
/// Never call on bulk video (`LANE_PRIMARY`), which MUST stay `BE` (`0x00`) to preserve
/// 802.11ac/ax Wi-Fi A-MPDU aggregation!
pub fn apply_nic_qos_voice(socket: &UdpSocket) -> bool {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::io::AsRawFd;
        let fd = socket.as_raw_fd();
        const SO_NET_SERVICE_TYPE: hbb_common::libc::c_int = 0x1116;
        const NET_SERVICE_TYPE_VO: hbb_common::libc::c_int = 3;
        const DSCP_EF: hbb_common::libc::c_int = 0xB8;
        let is_v6 = socket.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        unsafe {
            let r1 = hbb_common::libc::setsockopt(
                fd,
                hbb_common::libc::SOL_SOCKET,
                SO_NET_SERVICE_TYPE,
                (&NET_SERVICE_TYPE_VO as *const hbb_common::libc::c_int) as *const _,
                std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
            );
            let r2 = if is_v6 {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IPV6,
                    hbb_common::libc::IPV6_TCLASS,
                    (&DSCP_EF as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                )
            } else {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IP,
                    hbb_common::libc::IP_TOS,
                    (&DSCP_EF as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                )
            };
            r1 == 0 || r2 == 0
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(s: usize, level: i32, optname: i32, optval: *const u8, optlen: i32)
                -> i32;
        }
        let raw = socket.as_raw_socket() as usize;
        const IPPROTO_IP: i32 = 0;
        const IP_TOS: i32 = 3;
        let tos: i32 = 0xB8;
        unsafe {
            setsockopt(
                raw,
                IPPROTO_IP,
                IP_TOS,
                (&tos as *const i32) as *const u8,
                std::mem::size_of::<i32>() as i32,
            ) == 0
        }
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::io::AsRawFd;
        let fd = socket.as_raw_fd();
        let tos: hbb_common::libc::c_int = 0xB8;
        let prio: hbb_common::libc::c_int = 6;
        let is_v6 = socket.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        unsafe {
            let r1 = if is_v6 {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IPV6,
                    hbb_common::libc::IPV6_TCLASS,
                    (&tos as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                )
            } else {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IP,
                    hbb_common::libc::IP_TOS,
                    (&tos as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                )
            };
            let r2 = hbb_common::libc::setsockopt(
                fd,
                hbb_common::libc::SOL_SOCKET,
                hbb_common::libc::SO_PRIORITY,
                (&prio as *const hbb_common::libc::c_int) as *const _,
                std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
            );
            r1 == 0 || r2 == 0
        }
    }
    #[cfg(not(any(target_os = "macos", windows, target_os = "linux")))]
    {
        let _ = socket;
        false
    }
}

/// Restore Best-Effort (`BE` / `IP_TOS = 0x00`) on a shared NAT-punched UDP socket
/// after emitting a Priority-0/1 voice/input packet.
#[inline]
fn restore_nic_qos_be(socket: &UdpSocket) {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::io::AsRawFd;
        let fd = socket.as_raw_fd();
        const SO_NET_SERVICE_TYPE: hbb_common::libc::c_int = 0x1116;
        const NET_SERVICE_TYPE_BE: hbb_common::libc::c_int = 0;
        const TOS_BE: hbb_common::libc::c_int = 0;
        let is_v6 = socket.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        unsafe {
            hbb_common::libc::setsockopt(
                fd,
                hbb_common::libc::SOL_SOCKET,
                SO_NET_SERVICE_TYPE,
                (&NET_SERVICE_TYPE_BE as *const hbb_common::libc::c_int) as *const _,
                std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
            );
            if is_v6 {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IPV6,
                    hbb_common::libc::IPV6_TCLASS,
                    (&TOS_BE as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                );
            } else {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IP,
                    hbb_common::libc::IP_TOS,
                    (&TOS_BE as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                );
            }
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(s: usize, level: i32, optname: i32, optval: *const u8, optlen: i32)
                -> i32;
        }
        let raw = socket.as_raw_socket() as usize;
        let tos: i32 = 0;
        unsafe {
            setsockopt(raw, 0, 3, (&tos as *const i32) as *const u8, 4);
        }
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::io::AsRawFd;
        let fd = socket.as_raw_fd();
        let tos: hbb_common::libc::c_int = 0;
        let prio: hbb_common::libc::c_int = 0;
        let is_v6 = socket.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        unsafe {
            if is_v6 {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IPV6,
                    hbb_common::libc::IPV6_TCLASS,
                    (&tos as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                );
            } else {
                hbb_common::libc::setsockopt(
                    fd,
                    hbb_common::libc::IPPROTO_IP,
                    hbb_common::libc::IP_TOS,
                    (&tos as *const hbb_common::libc::c_int) as *const _,
                    std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
                );
            }
            hbb_common::libc::setsockopt(
                fd,
                hbb_common::libc::SOL_SOCKET,
                hbb_common::libc::SO_PRIORITY,
                (&prio as *const hbb_common::libc::c_int) as *const _,
                std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t,
            );
        }
    }
    #[cfg(not(any(target_os = "macos", windows, target_os = "linux")))]
    {
        let _ = socket;
    }
}

/// Send a single Priority-0/1 (`LANE_INPUT` / `LANE_AUDIO`) datagram with WMM `AC_VO`
/// (`DSCP EF 0xB8`) marking on the shared NAT-punched socket, immediately restoring `BE`
/// afterwards so bulk video stays in `AC_BE`.
pub fn send_udp_voice(socket: &UdpSocket, pkt: &[u8]) -> std::io::Result<usize> {
    let marked = apply_nic_qos_voice(socket);
    let res = socket.try_send(pkt);
    if marked {
        restore_nic_qos_be(socket);
    }
    res
}

/// Send a batch of `BE` UDP datagrams in a single kernel syscall where supported:
/// - macOS: `sendmsg_x` (+61% throughput, -29% sender CPU on gigabit LAN)
/// - Linux: `sendmmsg`
/// - Windows / fallback: zero-await `try_send` burst
/// Returns the number of packets accepted by the kernel (`0..=packets.len()`).
pub fn send_udp_batch<T: AsRef<[u8]>>(socket: &UdpSocket, packets: &[T]) -> usize {
    if packets.is_empty() {
        return 0;
    }
    if packets.len() == 1 {
        return usize::from(socket.try_send(packets[0].as_ref()).is_ok());
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::io::AsRawFd;
        #[repr(C)]
        struct MsghdrX {
            msg_name: *mut hbb_common::libc::c_void,
            msg_namelen: hbb_common::libc::socklen_t,
            msg_iov: *mut hbb_common::libc::iovec,
            msg_iovlen: hbb_common::libc::c_int,
            msg_control: *mut hbb_common::libc::c_void,
            msg_controllen: hbb_common::libc::socklen_t,
            msg_flags: hbb_common::libc::c_int,
            msg_datalen: usize,
        }
        extern "C" {
            fn sendmsg_x(
                s: hbb_common::libc::c_int,
                msgp: *const MsghdrX,
                cnt: hbb_common::libc::c_uint,
                flags: hbb_common::libc::c_int,
            ) -> isize;
        }
        let n = packets.len().min(32);
        let mut iovs: Vec<hbb_common::libc::iovec> = packets[..n]
            .iter()
            .map(|p| {
                let s = p.as_ref();
                hbb_common::libc::iovec {
                    iov_base: s.as_ptr() as *mut hbb_common::libc::c_void,
                    iov_len: s.len(),
                }
            })
            .collect();
        let mut msgs: Vec<MsghdrX> = Vec::with_capacity(n);
        for i in 0..n {
            msgs.push(MsghdrX {
                msg_name: std::ptr::null_mut(),
                msg_namelen: 0,
                msg_iov: &mut iovs[i] as *mut _,
                msg_iovlen: 1,
                msg_control: std::ptr::null_mut(),
                msg_controllen: 0,
                msg_flags: 0,
                msg_datalen: packets[i].as_ref().len(),
            });
        }
        let rc = unsafe { sendmsg_x(socket.as_raw_fd(), msgs.as_ptr(), n as u32, 0) };
        if rc > 0 {
            return rc as usize;
        }
        // Fallback if kernel returned EAGAIN/EINVAL
        let mut sent = 0;
        for p in &packets[..n] {
            if socket.try_send(p.as_ref()).is_ok() {
                sent += 1;
            } else {
                break;
            }
        }
        sent
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::io::AsRawFd;
        let n = packets.len().min(32);
        let mut iovs: Vec<hbb_common::libc::iovec> = packets[..n]
            .iter()
            .map(|p| {
                let s = p.as_ref();
                hbb_common::libc::iovec {
                    iov_base: s.as_ptr() as *mut hbb_common::libc::c_void,
                    iov_len: s.len(),
                }
            })
            .collect();
        let mut msgs: Vec<hbb_common::libc::mmsghdr> = Vec::with_capacity(n);
        for i in 0..n {
            let mut hdr: hbb_common::libc::msghdr = unsafe { std::mem::zeroed() };
            hdr.msg_iov = &mut iovs[i] as *mut _;
            hdr.msg_iovlen = 1;
            msgs.push(hbb_common::libc::mmsghdr {
                msg_hdr: hdr,
                msg_len: 0,
            });
        }
        let rc = unsafe {
            hbb_common::libc::sendmmsg(socket.as_raw_fd(), msgs.as_mut_ptr(), n as u32, 0)
        };
        if rc > 0 {
            return rc as usize;
        }
        let mut sent = 0;
        for p in &packets[..n] {
            if socket.try_send(p.as_ref()).is_ok() {
                sent += 1;
            } else {
                break;
            }
        }
        sent
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let mut sent = 0;
        for p in packets {
            if socket.try_send(p.as_ref()).is_ok() {
                sent += 1;
            } else {
                break;
            }
        }
        sent
    }
}

/// Bind `count` ephemeral IPv4 UDP sockets for Birthday-Paradox symmetric NAT punching.
pub async fn spawn_birthday_sockets(count: usize) -> Vec<std::sync::Arc<UdpSocket>> {
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        match UdpSocket::bind("0.0.0.0:0").await {
            Ok(sock) => {
                if let Err(err) = require_udp_physical_nic(&sock) {
                    log::warn!("{err}");
                    return Vec::new();
                }
                out.push(std::sync::Arc::new(sock));
            }
            Err(_) => break,
        }
    }
    out
}

#[cfg(not(target_os = "ios"))]
fn is_wired_ethernet_iface(iface: &default_net::Interface) -> bool {
    let lower_label = iface_display_label(iface).to_ascii_lowercase();
    if lower_label.contains("wi-fi")
        || lower_label.contains("wifi")
        || lower_label.contains("wlan")
        || lower_label.contains("wireless")
        || lower_label.contains("802.11")
    {
        return false;
    }
    matches!(
        iface.if_type,
        default_net::interface::InterfaceType::Ethernet
            | default_net::interface::InterfaceType::GigabitEthernet
            | default_net::interface::InterfaceType::FastEthernetT
            | default_net::interface::InterfaceType::FastEthernetFx
            | default_net::interface::InterfaceType::Ethernet3Megabit
    ) || lower_label.contains("ethernet")
        || lower_label.contains("以太网")
}

fn local_lan_sockets(udp_port: u16) -> Vec<SocketAddr> {
    if udp_port == 0 {
        return Vec::new();
    }
    let mut wired = Vec::new();
    let mut wireless = Vec::new();
    let mut link_local = Vec::new();
    #[cfg(not(target_os = "ios"))]
    for interface in cached_interfaces() {
        if is_iface_tun_or_virtual(&interface) {
            continue;
        }
        let target_bucket = if is_wired_ethernet_iface(&interface) {
            &mut wired
        } else {
            &mut wireless
        };
        for ipv4 in &interface.ipv4 {
            if is_tun_subnet_ipv4(ipv4.addr, ipv4.prefix_len) {
                continue;
            }
            let ip = IpAddr::V4(ipv4.addr);
            if ipv4.addr.is_link_local() {
                link_local.push(SocketAddr::new(ip, udp_port));
            } else if is_lan_ip(ip) {
                target_bucket.push(SocketAddr::new(ip, udp_port));
            }
        }
        for ipv6 in &interface.ipv6 {
            if is_lan_ip(IpAddr::V6(ipv6.addr)) {
                target_bucket.push(SocketAddr::new(IpAddr::V6(ipv6.addr), udp_port));
            }
        }
    }
    let mut out = wired;
    out.extend(wireless);
    out.extend(link_local);
    if out.is_empty() {
        if let Some(ip) = outbound_lan_ip() {
            out.push(SocketAddr::new(ip, udp_port));
            log::info!("p2p: LAN address without a default gateway: {ip}:{udp_port}");
        }
    }
    out.truncate(8);
    out
}

pub fn outbound_lan_ip() -> Option<IpAddr> {
    // Prefer an active physical NIC's private IPv4 address first so a proxy TUN
    // (198.18.0.1 or 172.19.0.1/30) owning the default route never shadows the LAN IP.
    #[cfg(not(target_os = "ios"))]
    {
        let mut fallback = None;
        for interface in cached_interfaces() {
            if is_iface_tun_or_virtual(&interface) {
                continue;
            }
            for ipv4 in &interface.ipv4 {
                if is_tun_subnet_ipv4(ipv4.addr, ipv4.prefix_len) || ipv4.addr.is_link_local() {
                    continue;
                }
                let ip = IpAddr::V4(ipv4.addr);
                if is_lan_ip(ip) {
                    if interface.gateway.is_some() {
                        return Some(ip);
                    }
                    if fallback.is_none() {
                        fallback = Some(ip);
                    }
                }
            }
        }
        if fallback.is_some() {
            return fallback;
        }
    }
    if let Ok(socket) = std::net::UdpSocket::bind("0.0.0.0:0") {
        if socket.connect("1.1.1.1:80").is_ok() {
            if let Ok(addr) = socket.local_addr() {
                if is_lan_ip(addr.ip()) && !is_fake_tun_ip(addr.ip()) {
                    return Some(addr.ip());
                }
            }
        }
    }
    None
}

pub(crate) fn gateway_v4() -> Option<Ipv4Addr> {
    static GW_REFRESHING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let cache = GW_CACHE.get_or_init(|| Mutex::new(None));
    let now = Instant::now();
    if let Ok(guard) = cache.lock() {
        if let Some((at, gw)) = *guard {
            if now.saturating_duration_since(at) >= INTERFACE_CACHE_TTL
                && !GW_REFRESHING.swap(true, std::sync::atomic::Ordering::AcqRel)
            {
                std::thread::spawn(move || {
                    let resolved = resolve_gateway_v4_blocking();
                    if let Ok(mut g) = cache.lock() {
                        *g = Some((Instant::now(), resolved));
                    }
                    GW_REFRESHING.store(false, std::sync::atomic::Ordering::Release);
                });
            }
            return gw;
        }
    }
    let resolved = resolve_gateway_v4_blocking();
    if let Ok(mut guard) = cache.lock() {
        *guard = Some((Instant::now(), resolved));
    }
    resolved
}

fn resolve_gateway_v4_blocking() -> Option<Ipv4Addr> {
    if let Ok(gw) = default_net::get_default_gateway() {
        if let IpAddr::V4(ip) = gw.ip_addr {
            if !ip.is_unspecified()
                && !ip.is_loopback()
                && !ip.is_broadcast()
                && !is_fake_tun_ipv4(ip)
                && !is_tun_subnet_ipv4(ip, 30)
            {
                return Some(ip);
            }
        }
    }
    // When a proxy TUN owns the OS default route (e.g. 198.18.0.2 or 172.19.0.2),
    // recover the real physical router's IPv4 gateway so UPnP/NAT-PMP and network_key work.
    #[cfg(not(target_os = "ios"))]
    for iface in cached_interfaces() {
        if is_iface_tun_or_virtual(&iface) {
            continue;
        }
        if let Some(gw) = iface.gateway.as_ref() {
            if let IpAddr::V4(ip) = gw.ip_addr {
                if !ip.is_unspecified()
                    && !ip.is_loopback()
                    && !ip.is_broadcast()
                    && !is_fake_tun_ipv4(ip)
                    && !is_tun_subnet_ipv4(ip, 30)
                {
                    return Some(ip);
                }
            }
        }
    }
    routing_table_gateway(&routing_table_text())
}

fn routing_table_text() -> String {
    #[cfg(target_os = "macos")]
    {
        if let Ok(out) = std::process::Command::new("/sbin/route")
            .args(["-n", "get", "default"])
            .output()
        {
            return String::from_utf8_lossy(&out.stdout).into_owned();
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Ok(out) = std::process::Command::new("route")
            .args(["print", "-4"])
            .output()
        {
            return String::from_utf8_lossy(&out.stdout).into_owned();
        }
    }
    String::new()
}

fn routing_table_gateway(text: &str) -> Option<Ipv4Addr> {
    for line in text.lines() {
        let line = line.trim();
        if let Some(rest) = line.strip_prefix("gateway:") {
            if let Ok(ip) = rest.trim().parse::<Ipv4Addr>() {
                if !ip.is_unspecified() && !ip.is_loopback() {
                    return Some(ip);
                }
            }
        }
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() >= 3 && cols[0] == "0.0.0.0" && cols[1] == "0.0.0.0" {
            if let Ok(ip) = cols[2].parse::<Ipv4Addr>() {
                if !ip.is_unspecified() && !ip.is_loopback() {
                    return Some(ip);
                }
            }
        }
    }
    None
}

struct EgressSample {
    ip: IpAddr,
    port: u16,
    observed_at: Instant,
}

struct EgressState {
    network_key: String,
    samples: Vec<EgressSample>,
}

static EGRESS: Mutex<EgressState> = Mutex::new(EgressState {
    network_key: String::new(),
    samples: Vec::new(),
});

pub struct PunchWin {
    pub peer: SocketAddr,
    pub path: &'static str,
    pub init: Option<hbb_common::bytes::BytesMut>,
    pub probes_sent: u32,
    /// The local socket the winning packet arrived on. KCP uses this one.
    pub socket: std::sync::Arc<UdpSocket>,
}

async fn recv_first(
    sockets: &[std::sync::Arc<UdpSocket>],
) -> (usize, std::io::Result<(Vec<u8>, SocketAddr)>) {
    use hbb_common::futures_util::future::select_all;
    if sockets.is_empty() {
        return (
            0,
            Err(std::io::Error::new(
                std::io::ErrorKind::NotConnected,
                "no punch socket",
            )),
        );
    }
    let futs: Vec<_> = sockets
        .iter()
        .cloned()
        .map(|socket| {
            Box::pin(async move {
                let mut buf = vec![0u8; 1500];
                match socket.recv_from(&mut buf).await {
                    Ok((n, from)) => {
                        buf.truncate(n);
                        Ok((buf, from))
                    }
                    Err(err) => Err(err),
                }
            })
        })
        .collect();
    let (res, idx, _) = select_all(futs).await;
    (idx, res)
}

/// Probe `plan` until a verified candidate wins (connector) or the peer's first
/// real datagram arrives (listener). On WAN paths, the connector screens out
/// small-packet-only blackhole egresses by verifying bidirectional 1200B MTU
/// delivery (`PUNCH_MTU_PROBE` -> `PUNCH_MTU_ACK`) before nominating a peer,
/// while continuing to probe all other candidate egresses in parallel.
pub async fn punch_candidates(
    socket: std::sync::Arc<UdpSocket>,
    plan: &PunchPlan,
    listen: bool,
) -> ResultType<PunchWin> {
    use crate::punch_packet::{
        punch_mtu_packet, punch_mtu_tid, punch_packet, punch_tid, PUNCH_ACK, PUNCH_MTU_ACK,
        PUNCH_MTU_PROBE, PUNCH_PACKET_LEN, PUNCH_PROBE,
    };
    use hbb_common::tokio::time::Instant;

    if plan.exact.is_empty() && plan.predicted.is_empty() && plan.lan.is_empty() {
        bail!("p2p: no UDP punch destination");
    }
    if !plan.lan.is_empty() {
        log::info!(
            "p2p: trying LAN {}",
            plan.lan
                .iter()
                .map(|addr| addr.to_string())
                .collect::<Vec<_>>()
                .join(", ")
        );
    }
    let tid = ((hbb_common::time_based_rand() as u64) << 32) | hbb_common::time_based_rand() as u64;
    let probe = punch_packet(&PUNCH_PROBE, tid);
    let mtu_probe = punch_mtu_packet(&PUNCH_MTU_PROBE, tid);
    let mut data = [0u8; 1500];
    let sockets: Vec<std::sync::Arc<UdpSocket>> = std::iter::once(socket.clone())
        .chain(plan.extras.iter().cloned())
        .collect();
    for sock in &sockets {
        loop {
            match sock.try_recv_from(&mut data) {
                Ok(_) => {}
                Err(_) => break,
            }
        }
    }

    let phase1 = Duration::from_millis(350);
    let public_ips: std::collections::HashSet<IpAddr> = plan
        .exact
        .iter()
        .chain(plan.predicted.iter())
        .map(|addr| addr.ip())
        .filter(|ip| !is_lan_ip(*ip))
        .collect();
    // Keep host-side listener alive for 8s (aligned with DIRECT_ACCEPT_TTL=10s) so
    // 2-3s WSS reply transit + 1200B MTU verification never race against a 3s cutoff.
    // Several public IPs on connector also gets 6s; relay is already racing underneath.
    let deadline = if listen {
        Duration::from_secs(8)
    } else if public_ips.len() > 1 {
        Duration::from_secs(6)
    } else {
        Duration::from_secs(3)
    };
    let mut retry = if sockets.len() > 8 {
        Duration::from_millis(60)
    } else {
        Duration::from_millis(30)
    };
    let max_interval = Duration::from_millis(250);
    let started = Instant::now();
    let mut next_probe = started;
    let mut probes_sent = 0u32;
    let mut probes_seen = 0u32;
    let mut acked = false;
    // Track peers observed via valid PUNCH_PROBE / matching PUNCH_ACK even when their
    // source IP comes from an unsampled corporate multi-egress NAT pool address.
    let mut seen_peers: Vec<SocketAddr> = Vec::new();
    // WAN candidates that answered the 12B PUNCH_ACK and are undergoing 1200B
    // bidirectional MTU verification before nomination (ICE-style blackhole screening).
    const MTU_VERIFY_FALLBACK_WINDOW: Duration = Duration::from_millis(1200);
    let mut mtu_pending: Vec<(usize, SocketAddr)> = Vec::new();
    let mut first_small_ack_at: Option<Instant> = None;

    loop {
        let now = Instant::now();
        let port_count = plan.lan.len() + plan.exact.len() + plan.predicted.len();
        if now.duration_since(started) >= deadline {
            if !listen {
                if let Some(&(best_idx, best_peer)) = mtu_pending.first() {
                    log::warn!(
                        "p2p: punch deadline reached during WAN 1200B MTU verify; falling back to small-ACK candidate {best_peer}"
                    );
                    return Ok(PunchWin {
                        path: win_path(&plan, best_peer),
                        peer: best_peer,
                        init: None,
                        probes_sent,
                        socket: sockets
                            .get(best_idx)
                            .cloned()
                            .unwrap_or_else(|| socket.clone()),
                    });
                }
            }
            bail!(
                "p2p: UDP punch is timed out, {probes_sent} probes sent across {port_count} ports, {probes_seen} probes received, acked: {acked}"
            );
        }
        let head = if plan.lan.is_empty() {
            Duration::ZERO
        } else {
            LAN_HEAD_START
        };
        let mtu_fallback_deadline = first_small_ack_at
            .map(|t| t + MTU_VERIFY_FALLBACK_WINDOW)
            .unwrap_or_else(|| started + deadline);
        tokio::select! {
            _ = tokio::time::sleep_until(started + deadline) => {
                if !listen {
                    if let Some(&(best_idx, best_peer)) = mtu_pending.first() {
                        log::warn!(
                            "p2p: punch deadline reached during WAN 1200B MTU verify; falling back to small-ACK candidate {best_peer}"
                        );
                        return Ok(PunchWin {
                            path: win_path(&plan, best_peer),
                            peer: best_peer,
                            init: None,
                            probes_sent,
                            socket: sockets
                                .get(best_idx)
                                .cloned()
                                .unwrap_or_else(|| socket.clone()),
                        });
                    }
                }
                bail!(
                    "p2p: UDP punch is timed out, {probes_sent} probes sent across {port_count} ports, {probes_seen} probes received, acked: {acked}"
                );
            }
            _ = tokio::time::sleep_until(mtu_fallback_deadline), if !listen && !mtu_pending.is_empty() => {
                let (best_idx, best_peer) = mtu_pending[0];
                log::warn!(
                    "p2p: WAN 1200B MTU verify timed out across {} candidate(s) (legacy peer or MTU drop); falling back to {best_peer}",
                    mtu_pending.len()
                );
                return Ok(PunchWin {
                    path: win_path(&plan, best_peer),
                    peer: best_peer,
                    init: None,
                    probes_sent,
                    socket: sockets
                        .get(best_idx)
                        .cloned()
                        .unwrap_or_else(|| socket.clone()),
                });
            }
            _ = tokio::time::sleep_until(next_probe) => {
                let elapsed = started.elapsed();
                let public_ok = elapsed >= head;
                let spray = elapsed >= head + phase1;
                let mut dests: Vec<SocketAddr> = plan
                    .lan
                    .iter()
                    .chain(plan.exact.iter().filter(|_| public_ok))
                    .chain(plan.predicted.iter().filter(|_| spray))
                    .copied()
                    .collect();
                for &peer in &seen_peers {
                    if !dests.contains(&peer) {
                        dests.push(peer);
                    }
                }
                for sock in &sockets {
                    for dest in &dests {
                        if sock.send_to(&probe, *dest).await.is_ok() {
                            probes_sent += 1;
                        }
                    }
                }
                if !listen {
                    for &(c_idx, c_peer) in &mtu_pending {
                        if let Some(sock) = sockets.get(c_idx) {
                            let _ = sock.send_to(&mtu_probe, c_peer).await;
                        }
                    }
                }
                retry = std::cmp::min(retry.mul_f64(1.5), max_interval);
                next_probe = Instant::now() + retry;
            }
            (idx, res) = recv_first(&sockets) => match res {
                Err(e) => {
                    log::trace!("p2p: punch recv error (treated as loss): {e}");
                    hbb_common::sleep(0.01).await;
                }
                Ok((bytes, raw_from)) => {
                    let from = normalize_socket_addr(raw_from);
                    let n = bytes.len();
                    let ack = punch_tid(&bytes, &PUNCH_ACK);
                    let mtu_ack = punch_mtu_tid(&bytes, &PUNCH_MTU_ACK);
                    if mtu_ack == Some(tid) {
                        if !seen_peers.contains(&from) && seen_peers.len() < 8 {
                            seen_peers.push(from);
                        }
                        if !listen {
                            log::info!("p2p: punch candidate won {from} (1200B bidirectional MTU verified)");
                            return Ok(PunchWin {
                                path: win_path(&plan, from),
                                peer: from,
                                init: None,
                                probes_sent,
                                socket: sockets.get(idx).cloned().unwrap_or_else(|| socket.clone()),
                            });
                        }
                        acked = true;
                    } else if let Some(peer_tid) = punch_mtu_tid(&bytes, &PUNCH_MTU_PROBE) {
                        probes_seen += 1;
                        if !seen_peers.contains(&from) && seen_peers.len() < 8 {
                            seen_peers.push(from);
                        }
                        if let Some(sock) = sockets.get(idx) {
                            let mtu_reply = punch_mtu_packet(&PUNCH_MTU_ACK, peer_tid);
                            let _ = sock.send_to(&mtu_reply, from).await;
                        }
                    } else if ack == Some(tid) {
                        if !seen_peers.contains(&from) && seen_peers.len() < 8 {
                            seen_peers.push(from);
                        }
                        if !listen {
                            if is_lan_ip(from.ip()) || from.ip().is_loopback() {
                                log::info!("p2p: punch candidate won {from}");
                                return Ok(PunchWin {
                                    path: win_path(&plan, from),
                                    peer: from,
                                    init: None,
                                    probes_sent,
                                    socket: sockets.get(idx).cloned().unwrap_or_else(|| socket.clone()),
                                });
                            }
                            if !mtu_pending.contains(&(idx, from)) && mtu_pending.len() < 8 {
                                log::info!(
                                    "p2p: WAN candidate {from} passed 12B PUNCH_ACK; verifying 1200B bidirectional MTU before nominating"
                                );
                                mtu_pending.push((idx, from));
                                if first_small_ack_at.is_none() {
                                    first_small_ack_at = Some(Instant::now());
                                }
                            }
                            if let Some(sock) = sockets.get(idx) {
                                let _ = sock.send_to(&mtu_probe, from).await;
                            }
                        } else {
                            acked = true;
                        }
                    } else if let Some(peer_tid) = punch_tid(&bytes, &PUNCH_PROBE) {
                        // Accept valid PUNCH_PROBE even from an unsampled multi-egress NAT IP:
                        // reply with PUNCH_ACK + our probe, and record `from` so KCP init is accepted
                        // (session identity is still strictly authenticated by Ed25519 SignedId).
                        probes_seen += 1;
                        if !seen_peers.contains(&from) && seen_peers.len() < 8 {
                            seen_peers.push(from);
                        }
                        if let Some(sock) = sockets.get(idx) {
                            sock.send_to(&punch_packet(&PUNCH_ACK, peer_tid), from)
                                .await
                                .ok();
                            sock.send_to(&probe, from).await.ok();
                        }
                    } else if ack.is_none() && mtu_ack.is_none() && n > 0 && n != PUNCH_PACKET_LEN {
                        if !accepts_from(&plan, from) && !seen_peers.contains(&from) {
                            log::debug!("p2p: ignoring {n}B non-punch packet from unlisted peer {from}");
                            continue;
                        }
                        if rendezvous_message_is_nat_test(&bytes) {
                            continue;
                        }
                        log::info!("p2p: punch candidate won {from}");
                        return Ok(PunchWin {
                            path: win_path(&plan, from),
                            peer: from,
                            init: Some(hbb_common::bytes::BytesMut::from(&bytes[..])),
                            probes_sent,
                            socket: sockets.get(idx).cloned().unwrap_or_else(|| socket.clone()),
                        });
                    }
                }
            }
        }
    }
}

fn rendezvous_message_is_nat_test(buf: &[u8]) -> bool {
    let Ok(msg) = RendezvousMessage::parse_from_bytes(buf) else {
        return false;
    };
    matches!(
        msg.union,
        Some(rendezvous_message::Union::TestNatResponse(_))
            | Some(rendezvous_message::Union::TestNatRequest(_))
    )
}

#[derive(Clone, Debug)]
pub struct Advertisement {
    pub packed_udp_port: i32,
    pub upnp_port: i32,
    pub local_symmetric: bool,
}

/// Map `socket` on the gateway when one answers. `mapped_port` is the port
/// hbbs already reported for this socket.
///
/// A second socket cannot tell cone from symmetric: both hand out a new
/// external port per socket. The hint therefore stays "unknown", and the peer
/// tries the advertised port immediately, then a short window past it. Opening
/// extra sockets here would only burn mappings the punch still needs.
pub async fn advertise_udp(
    socket: &UdpSocket,
    mapped_port: u16,
    map_wait: Duration,
) -> Advertisement {
    let local = socket.local_addr().ok();
    let mapped = match local {
        Some(local) => map_local(local, map_wait).await,
        None => None,
    };
    let upnp_port = mapped.as_ref().map(|m| m.external_port as i32).unwrap_or(0);
    let packed = if mapped_port > 0 {
        pack_port_hint(PortHint::plain(mapped_port))
    } else if upnp_port > 0 {
        // NAT test missed, but the router will forward this port. Old hbbs
        // that only copy `udp_port` still deliver it.
        upnp_port
    } else {
        0
    };
    if let Some(m) = &mapped {
        log::info!(
            "p2p: {} mapped local {:?} -> public udp {} tcp_mapped={}",
            m.method,
            local,
            m.external_port,
            m.tcp_mapped
        );
    }
    log::info!("p2p: udp advertisement port={mapped_port} upnp={upnp_port}");
    Advertisement {
        packed_udp_port: packed,
        upnp_port,
        local_symmetric: false,
    }
}

#[derive(Clone, Debug)]
pub struct GatewayMap {
    pub method: &'static str,
    pub external_port: u16,
    pub external_ip: Option<Ipv4Addr>,
    pub tcp_mapped: bool,
}

struct Discover {
    done: bool,
    gateway: Option<Ipv4Addr>,
    natpmp: bool,
    pcp: bool,
    igd: Option<igd_next::Gateway>,
    external_ip: Option<Ipv4Addr>,
}

fn discover_slot() -> std::sync::MutexGuard<'static, Option<Discover>> {
    static DISCOVER: Mutex<Option<Discover>> = Mutex::new(None);
    DISCOVER.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn warm_gateway() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        std::thread::spawn(|| {
            #[cfg(not(target_os = "ios"))]
            let _ = cached_interfaces();
            let _ = gateway_v4();
            let found = std::panic::catch_unwind(discover).ok();
            let mut slot = discover_slot();
            *slot = found.or(Some(Discover {
                done: true,
                gateway: None,
                natpmp: false,
                pcp: false,
                igd: None,
                external_ip: None,
            }));
        });
    });
}

fn discover() -> Discover {
    let gateway = resolve_gateway_v4_blocking();
    if let Some(gw) = gateway {
        log::info!("p2p: physical default gateway {gw}");
    } else {
        log::info!("p2p: no usable IPv4 default gateway found");
    }
    let mut found = Discover {
        done: true,
        gateway,
        natpmp: false,
        pcp: false,
        igd: None,
        external_ip: None,
    };
    if let Some(gw) = gateway {
        match natpmp_public(gw) {
            Ok(ip) => {
                found.natpmp = true;
                found.external_ip = Some(ip);
                log::info!("p2p: NAT-PMP gateway {gw} external {ip}");
            }
            Err(err) => log::info!("p2p: NAT-PMP not available on {gw}: {err}"),
        }
        match pcp_announce(gw) {
            Ok(()) => {
                found.pcp = true;
                log::info!("p2p: PCP gateway {gw}");
            }
            Err(err) => log::info!("p2p: PCP not available on {gw}: {err}"),
        }
    }
    match igd_search() {
        Ok((gw, ip)) => {
            log::info!("p2p: UPnP IGD {} external {ip:?}", gw.addr);
            if found.external_ip.is_none() {
                found.external_ip = ip;
            }
            found.igd = Some(gw);
        }
        Err(err) => log::info!("p2p: UPnP IGD not available: {err}"),
    }
    if !found.natpmp && !found.pcp && found.igd.is_none() {
        log::info!("p2p: no UPnP/NAT-PMP/PCP gateway; port mapping disabled");
    }
    found
}

/// Wait until gateway discovery finishes (or `wait` elapses), then map
/// `local`. Returns `None` when the network has no mapper; that is normal
/// on a carrier CGNAT and must not fail the punch.
pub async fn map_local(local: SocketAddr, wait: Duration) -> Option<GatewayMap> {
    let v4 = routable_v4(local)?;
    warm_gateway();
    let start = std::time::Instant::now();
    let discovered = loop {
        if let Some(found) = discover_slot().as_ref() {
            if found.done {
                break found.clone_flags();
            }
        }
        if start.elapsed() >= wait {
            log::info!("p2p: gateway discovery not finished within {wait:?}");
            return None;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    if !discovered.natpmp && !discovered.pcp && !discovered.have_igd {
        return None;
    }
    let apply_wait = wait.saturating_sub(start.elapsed()).max(Duration::from_millis(200));
    let joined = timeout(
        apply_wait,
        tokio::task::spawn_blocking(move || apply_mapping(v4, &discovered)),
    )
    .await;
    match joined {
        Ok(Ok(Ok(mapped))) => Some(mapped),
        Ok(Ok(Err(err))) => {
            log::info!("p2p: gateway mapping failed: {err}");
            None
        }
        Ok(Err(err)) => {
            log::info!("p2p: gateway mapping task failed: {err}");
            None
        }
        Err(_) => {
            log::info!("p2p: gateway mapping timed out");
            None
        }
    }
}

struct DiscoverFlags {
    gateway: Option<Ipv4Addr>,
    natpmp: bool,
    pcp: bool,
    have_igd: bool,
    external_ip: Option<Ipv4Addr>,
}

impl Discover {
    fn clone_flags(&self) -> DiscoverFlags {
        DiscoverFlags {
            gateway: self.gateway,
            natpmp: self.natpmp,
            pcp: self.pcp,
            have_igd: self.igd.is_some(),
            external_ip: self.external_ip,
        }
    }
}

fn apply_mapping(local: SocketAddrV4, flags: &DiscoverFlags) -> Result<GatewayMap, String> {
    if flags.natpmp {
        if let Some(gw) = flags.gateway {
            if let Ok(port) = natpmp_map(gw, 1, local.port(), local.port(), MAP_LEASE_SECS) {
                let tcp = natpmp_map(gw, 2, local.port(), port, MAP_LEASE_SECS).is_ok();
                return Ok(GatewayMap {
                    method: "nat-pmp",
                    external_port: port,
                    external_ip: flags.external_ip,
                    tcp_mapped: tcp,
                });
            }
        }
    }
    if flags.pcp {
        if let Some(gw) = flags.gateway {
            if let Ok(port) = pcp_map(gw, *local.ip(), 17, local.port(), local.port(), MAP_LEASE_SECS)
            {
                let tcp = pcp_map(gw, *local.ip(), 6, local.port(), port, MAP_LEASE_SECS).is_ok();
                return Ok(GatewayMap {
                    method: "pcp",
                    external_port: port,
                    external_ip: flags.external_ip,
                    tcp_mapped: tcp,
                });
            }
        }
    }
    if flags.have_igd {
        if let Some(mapped) = igd_map(local) {
            return Ok(mapped);
        }
    }
    Err("no mapper accepted the port".to_owned())
}

fn igd_map(local: SocketAddrV4) -> Option<GatewayMap> {
    let igd = discover_slot().as_ref().and_then(|d| d.igd.clone())?;
    let addr = SocketAddr::V4(local);
    let udp_port = if igd
        .add_port(
            igd_next::PortMappingProtocol::UDP,
            local.port(),
            addr,
            MAP_LEASE_SECS,
            MAP_DESC,
        )
        .is_ok()
    {
        local.port()
    } else {
        igd.add_any_port(
            igd_next::PortMappingProtocol::UDP,
            addr,
            MAP_LEASE_SECS,
            MAP_DESC,
        )
        .ok()?
    };
    let tcp_mapped = igd
        .add_port(
            igd_next::PortMappingProtocol::TCP,
            udp_port,
            addr,
            MAP_LEASE_SECS,
            MAP_DESC,
        )
        .is_ok();
    let external_ip = igd.get_external_ip().ok().and_then(|ip| match ip {
        IpAddr::V4(v4) => Some(v4),
        IpAddr::V6(_) => None,
    });
    Some(GatewayMap {
        method: "upnp",
        external_port: udp_port,
        external_ip,
        tcp_mapped,
    })
}

fn routable_v4(local: SocketAddr) -> Option<SocketAddrV4> {
    let port = local.port();
    if port == 0 {
        return None;
    }
    let ip = match local.ip() {
        IpAddr::V4(ip) if !ip.is_unspecified() && !ip.is_loopback() => ip,
        _ => match default_net::interface::get_local_ipaddr() {
            Some(IpAddr::V4(ip)) if !ip.is_loopback() && !ip.is_unspecified() => ip,
            _ => return None,
        },
    };
    Some(SocketAddrV4::new(ip, port))
}

fn udp_exchange(gateway: Ipv4Addr, payload: &[u8], timeouts: &[Duration]) -> Result<Vec<u8>, String> {
    let sock = std::net::UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).map_err(|e| e.to_string())?;
    let dest = SocketAddr::new(IpAddr::V4(gateway), 5351);
    let mut buf = [0u8; 1100];
    let mut last = "no response".to_owned();
    for wait in timeouts {
        sock.set_read_timeout(Some(*wait)).map_err(|e| e.to_string())?;
        sock.send_to(payload, dest).map_err(|e| e.to_string())?;
        match sock.recv_from(&mut buf) {
            Ok((n, _)) if n > 0 => return Ok(buf[..n].to_vec()),
            Ok(_) => last = "empty response".to_owned(),
            Err(err) => last = err.to_string(),
        }
    }
    Err(last)
}

const PORT_MAP_TIMEOUTS: [Duration; 2] = [Duration::from_millis(250), Duration::from_millis(500)];

fn natpmp_public(gateway: Ipv4Addr) -> Result<Ipv4Addr, String> {
    let buf = udp_exchange(gateway, &[0, 0], &PORT_MAP_TIMEOUTS)?;
    if buf.len() < 12 || buf[0] != 0 || buf[1] != 128 {
        return Err(format!("unexpected NAT-PMP public-address reply {buf:?}"));
    }
    let result = u16::from_be_bytes([buf[2], buf[3]]);
    if result != 0 {
        return Err(format!("NAT-PMP result {result}"));
    }
    Ok(Ipv4Addr::new(buf[8], buf[9], buf[10], buf[11]))
}

pub(crate) fn natpmp_map_request(opcode: u8, internal: u16, external: u16, lifetime: u32) -> [u8; 12] {
    let mut req = [0u8; 12];
    req[1] = opcode;
    req[4..6].copy_from_slice(&internal.to_be_bytes());
    req[6..8].copy_from_slice(&external.to_be_bytes());
    req[8..12].copy_from_slice(&lifetime.to_be_bytes());
    req
}

fn natpmp_map(
    gateway: Ipv4Addr,
    opcode: u8,
    internal: u16,
    external: u16,
    lifetime: u32,
) -> Result<u16, String> {
    let req = natpmp_map_request(opcode, internal, external, lifetime);
    let buf = udp_exchange(gateway, &req, &PORT_MAP_TIMEOUTS)?;
    if buf.len() < 16 || buf[0] != 0 || buf[1] != opcode.wrapping_add(128) {
        return Err(format!("unexpected NAT-PMP map reply {buf:?}"));
    }
    let result = u16::from_be_bytes([buf[2], buf[3]]);
    if result != 0 {
        return Err(format!("NAT-PMP map result {result}"));
    }
    let port = u16::from_be_bytes([buf[10], buf[11]]);
    if port == 0 {
        return Err("NAT-PMP mapped port 0".to_owned());
    }
    Ok(port)
}

pub(crate) fn pcp_map_request(
    client: Ipv4Addr,
    protocol: u8,
    internal: u16,
    external: u16,
    lifetime: u32,
    nonce: &[u8; 12],
) -> [u8; 60] {
    let mut req = [0u8; 60];
    req[0] = 2;
    req[1] = 1;
    req[4..8].copy_from_slice(&lifetime.to_be_bytes());
    req[18] = 0xff;
    req[19] = 0xff;
    req[20..24].copy_from_slice(&client.octets());
    req[24..36].copy_from_slice(nonce);
    req[36] = protocol;
    req[40..42].copy_from_slice(&internal.to_be_bytes());
    req[42..44].copy_from_slice(&external.to_be_bytes());
    req
}

fn pcp_announce(gateway: Ipv4Addr) -> Result<(), String> {
    let mut req = [0u8; 24];
    req[0] = 2;
    let buf = udp_exchange(gateway, &req, &PORT_MAP_TIMEOUTS)?;
    if buf.len() < 24 || buf[0] != 2 || (buf[1] & 0x7f) != 0 || (buf[1] & 0x80) == 0 {
        return Err(format!("unexpected PCP announce reply {buf:?}"));
    }
    let result = u16::from_be_bytes([buf[2], buf[3]]);
    if result != 0 {
        return Err(format!("PCP announce result {result}"));
    }
    Ok(())
}

fn pcp_map(
    gateway: Ipv4Addr,
    client: Ipv4Addr,
    protocol: u8,
    internal: u16,
    external: u16,
    lifetime: u32,
) -> Result<u16, String> {
    let mut nonce = [0u8; 12];
    for chunk in nonce.chunks_mut(4) {
        chunk.copy_from_slice(&hbb_common::time_based_rand().to_le_bytes());
    }
    let req = pcp_map_request(client, protocol, internal, external, lifetime, &nonce);
    let buf = udp_exchange(gateway, &req, &PORT_MAP_TIMEOUTS)?;
    if buf.len() < 44 || buf[0] != 2 || (buf[1] & 0x7f) != 1 || (buf[1] & 0x80) == 0 {
        return Err(format!("unexpected PCP map reply {buf:?}"));
    }
    let result = u16::from_be_bytes([buf[2], buf[3]]);
    if result != 0 {
        return Err(format!("PCP map result {result}"));
    }
    if buf[24..36] != nonce {
        return Err("PCP map nonce mismatch".to_owned());
    }
    let port = u16::from_be_bytes([buf[42], buf[43]]);
    if port == 0 {
        return Err("PCP mapped port 0".to_owned());
    }
    Ok(port)
}

fn igd_search() -> Result<(igd_next::Gateway, Option<Ipv4Addr>), String> {
    let opts = igd_next::SearchOptions {
        timeout: Some(Duration::from_millis(1200)),
        ..Default::default()
    };
    let gw = igd_next::search_gateway(opts).map_err(|e| e.to_string())?;
    let ip = gw.get_external_ip().ok().and_then(|ip| match ip {
        IpAddr::V4(v4) => Some(v4),
        IpAddr::V6(_) => None,
    });
    Ok((gw, ip))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_cone_sequential_and_unknown() {
        assert_eq!(classify_mappings(&[]), (MappingClass::Unknown, 0));
        assert_eq!(classify_mappings(&[42547]), (MappingClass::Unknown, 0));
        assert_eq!(
            classify_mappings(&[2000, 2000, 2000]),
            (MappingClass::Cone, 0)
        );
        assert_eq!(
            classify_mappings(&[100, 102, 104]),
            (MappingClass::Sequential, 2)
        );
        assert_eq!(
            classify_mappings(&[42547, 42549, 42552]),
            (MappingClass::Unknown, 0)
        );
        assert_eq!(classify_mappings(&[10, 8]), (MappingClass::Unknown, 0));
        assert_eq!(classify_mappings(&[10, 50]), (MappingClass::Unknown, 0));
    }

    #[test]
    fn spray_keeps_exact_ports_first_and_bounds_the_window() {
        let cone = spray_ports(4000, 4000, PortHint {
            port: 4000,
            stride: 0,
            allocated_after: 0,
            class: MappingClass::Cone,
        });
        assert_eq!(cone, vec![4000]);

        let unknown = spray_ports(42547, 0, PortHint::plain(42547));
        assert_eq!(unknown[0], 42547);
        assert_eq!(unknown[1], 42548);
        assert!(unknown.len() <= MAX_SPRAY_PORTS);
        assert!(!unknown.contains(&0));
        assert!(unknown.windows(2).all(|w| w[1] > w[0]));

        let sequential = PortHint {
            port: 100,
            stride: 2,
            allocated_after: 2,
            class: MappingClass::Sequential,
        };
        let ports = spray_ports(100, 90, sequential);
        assert_eq!(&ports[..2], &[90, 100]);
        // Two samples after 100, stride 2 → the next mapping is 100+6.
        assert!(ports.contains(&106), "{ports:?}");
        assert!(ports.len() <= MAX_SPRAY_PORTS);
    }

    #[test]
    fn spray_does_not_wrap_past_65535() {
        let ports = spray_ports(65530, 0, PortHint::plain(65530));
        assert!(ports.iter().all(|p| *p >= 65530));
        assert!(!ports.contains(&0));
        assert!(!ports.contains(&1));
    }

    #[test]
    fn egress_targets_use_the_preserved_port() {
        let targets = egress_targets(
            "198.51.100.10, 203.0.113.20, 10.0.0.4, not-an-ip",
            59419,
        );
        assert_eq!(
            targets,
            vec![
                "198.51.100.10:59419".parse().unwrap(),
                "203.0.113.20:59419".parse().unwrap(),
            ]
        );
        assert!(egress_targets("198.51.100.10", 0).is_empty());
    }

    fn pack_roundtrip_and_low_16_is_the_port() {
        let hint = PortHint {
            port: 42547,
            stride: 3,
            allocated_after: 2,
            class: MappingClass::Sequential,
        };
        let packed = pack_port_hint(hint);
        assert!(packed > 0);
        assert_eq!(packed as u16, 42547);
        assert_eq!(unpack_port_hint(packed), hint);
        assert_eq!(unpack_port_hint(42547), PortHint::plain(42547));
        assert_eq!(unpack_port_hint(0), PortHint::plain(0));
    }

    #[test]
    fn path_name_distinguishes_upnp_prediction_and_plain_punch() {
        assert_eq!(path_name(90, 100, 90), "UPnP");
        assert_eq!(path_name(106, 100, 0), "predicted");
        assert_eq!(path_name(100, 100, 0), "UDP");
        assert_eq!(path_name(100, 100, 100), "UPnP");
    }

    #[test]
    fn symmetric_plan_does_not_spray_extra_destinations() {
        let peer = SocketAddr::from(([1, 2, 3, 4], 42547));
        let hint = PortHint {
            port: 42547,
            stride: 2,
            allocated_after: 2,
            class: MappingClass::Sequential,
        };
        let plan = PunchPlan::v4(peer, 0, hint, false);
        assert!(plan.predicted.is_empty());
        assert_eq!(plan.exact.len(), 1);
        assert_eq!(plan.exact[0].port(), 42547);
    }

    #[test]
    fn cone_plan_sprays_the_peer_prediction() {
        let peer = SocketAddr::from(([112, 96, 64, 15], 42547));
        let hint = PortHint {
            port: 42547,
            stride: 2,
            allocated_after: 2,
            class: MappingClass::Sequential,
        };
        let plan = PunchPlan::v4(peer, 0, hint, true);
        assert_eq!(plan.exact[0].port(), 42547);
        assert!(plan.predicted.iter().any(|a| a.port() == 42553));
        assert!(plan.exact.len() + plan.predicted.len() <= MAX_SPRAY_PORTS);
    }

    #[test]
    fn natpmp_and_pcp_requests_match_the_rfcs() {
        let req = natpmp_map_request(1, 5000, 5000, 7200);
        assert_eq!(req[0], 0);
        assert_eq!(req[1], 1);
        assert_eq!(u16::from_be_bytes([req[4], req[5]]), 5000);
        assert_eq!(u16::from_be_bytes([req[6], req[7]]), 5000);
        assert_eq!(u32::from_be_bytes(req[8..12].try_into().unwrap()), 7200);

        let nonce = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        let req = pcp_map_request(Ipv4Addr::new(192, 168, 0, 195), 17, 5000, 5000, 7200, &nonce);
        assert_eq!(req.len(), 60);
        assert_eq!(req[0], 2);
        assert_eq!(req[1], 1);
        assert_eq!(&req[18..20], &[0xff, 0xff]);
        assert_eq!(&req[20..24], &[192, 168, 0, 195]);
        assert_eq!(&req[24..36], &nonce);
        assert_eq!(req[36], 17);
        assert_eq!(u16::from_be_bytes([req[40], req[41]]), 5000);
        assert_eq!(u16::from_be_bytes([req[42], req[43]]), 5000);
    }

    #[test]
    fn lan_blob_roundtrip_and_private_addresses_are_lan() {
        let info = DirectInfo {
            lan: vec![SocketAddr::from(([192, 168, 0, 5], 40000))],
            egress: vec![SocketAddr::from(([198, 51, 100, 42], 42547))],
            hard: true,
        };
        let back = decode_direct(&encode_direct(&info));
        assert_eq!(back, info);
        assert!(decode_direct("").targets().is_empty());
        assert!(is_lan_ip(IpAddr::V4(Ipv4Addr::new(10, 1, 2, 3))));
        assert!(!is_lan_ip(IpAddr::V4(Ipv4Addr::new(198, 51, 100, 42))));
        let plan = PunchPlan::v4(SocketAddr::from(([1, 2, 3, 4], 9)), 0, PortHint::plain(9), false)
            .with_peer_targets(info.targets());
        assert_eq!(plan.lan, info.lan);
        assert!(plan.exact.iter().any(|addr| addr.ip().to_string() == "198.51.100.42"));
    }

    #[test]
    fn routing_table_gateway_reads_macos_and_windows() {
        let macos = "destination: default\ngateway: 192.168.0.1\ninterface: en0\n";
        assert_eq!(
            routing_table_gateway(macos),
            Some(Ipv4Addr::new(192, 168, 0, 1))
        );
        let windows = "Network Destination        Netmask          Gateway\n          0.0.0.0          0.0.0.0     10.1.1.1\n";
        assert_eq!(
            routing_table_gateway(windows),
            Some(Ipv4Addr::new(10, 1, 1, 1))
        );
        assert_eq!(routing_table_gateway("gateway: 0.0.0.0\n"), None);
    }

    #[test]
    fn tun_and_virtual_detection_covers_windows_proxy_clients() {
        assert!(is_proxy_tun_name("Mihomo | {GUID} | Wintun Userspace Tunnel"));
        assert!(is_proxy_tun_name("FlClash | {GUID}"));
        assert!(is_proxy_tun_name("sing-tun | sing-box"));
        assert!(is_proxy_tun_name("Meta | Wintun"));
        assert!(!is_proxy_tun_name("以太网 | Realtek PCIe GbE Family Controller"));
        assert!(!is_proxy_tun_name("WLAN | Intel(R) Wi-Fi 6E AX211 160MHz"));

        assert!(is_tun_or_virtual_name("vEthernet (WSL)"));
        assert!(is_tun_or_virtual_name("Microsoft Wi-Fi Direct Virtual Adapter"));
        assert!(is_tun_or_virtual_name("Bluetooth Device (Personal Area Network)"));
        assert!(!is_tun_or_virtual_name("以太网 | Realtek PCIe GbE Family Controller"));

        assert!(is_tun_subnet_ipv4(Ipv4Addr::new(198, 18, 0, 1), 16));
        assert!(is_tun_subnet_ipv4(Ipv4Addr::new(172, 19, 0, 1), 30));
        assert!(!is_tun_subnet_ipv4(Ipv4Addr::new(172, 19, 10, 5), 24));
        assert!(!is_tun_subnet_ipv4(Ipv4Addr::new(192, 168, 0, 175), 24));

        assert!(is_tun_local_ip(IpAddr::V4(Ipv4Addr::new(198, 18, 0, 1))));
        assert!(is_tun_local_ip(IpAddr::V4(Ipv4Addr::new(172, 18, 0, 1))));
        assert!(is_tun_local_ip(IpAddr::V4(Ipv4Addr::new(172, 19, 0, 1))));
        assert!(!is_tun_local_ip(IpAddr::V4(Ipv4Addr::new(192, 168, 0, 195))));
    }

    #[test]
    fn global_unicast_ipv6_classification() {
        use std::net::Ipv6Addr;
        assert!(is_global_unicast_ipv6("240e:3b4:1234::1".parse::<Ipv6Addr>().unwrap()));
        assert!(is_global_unicast_ipv6("2606:4700:4700::1111".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6(Ipv6Addr::UNSPECIFIED));
        assert!(!is_global_unicast_ipv6(Ipv6Addr::LOCALHOST));
        assert!(!is_global_unicast_ipv6("fe80::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("fd12:3456::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("fc00::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("ff02::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("2001:db8::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("2001:0::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("2002:cb00:7101::1".parse::<Ipv6Addr>().unwrap()));
        assert!(!is_global_unicast_ipv6("::ffff:192.168.1.1".parse::<Ipv6Addr>().unwrap()));
    }

    #[test]
    fn normalize_unwraps_ipv4_mapped_ipv6_and_punch_accepts_unsampled_egress() {
        let mapped: SocketAddr = "[::ffff:203.0.113.42]:51913".parse().unwrap();
        assert_eq!(
            normalize_socket_addr(mapped),
            "203.0.113.42:51913".parse::<SocketAddr>().unwrap()
        );
        assert_eq!(
            egress_targets("::ffff:203.0.113.42, 203.0.113.42", 51913),
            vec!["203.0.113.42:51913".parse::<SocketAddr>().unwrap()]
        );

        // Simulate a host whose PunchPlan only listed an unsampled/different IP (198.51.100.99),
        // while the connector's actual probe arrives from 127.0.0.1 (different egress IP).
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let host_sock = std::sync::Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
            let ctrl_sock = std::sync::Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
            let host_addr = host_sock.local_addr().unwrap();
            let ctrl_addr = ctrl_sock.local_addr().unwrap();

            let stale_egress: SocketAddr = "198.51.100.99:51913".parse().unwrap();
            let host_plan = PunchPlan::v4(stale_egress, 0, PortHint::plain(51913), false);
            let ctrl_plan = PunchPlan::v4(host_addr, 0, PortHint::plain(host_addr.port()), false);

            let host_task = tokio::spawn(async move {
                punch_candidates(host_sock, &host_plan, true).await.unwrap()
            });
            let ctrl_win = punch_candidates(ctrl_sock.clone(), &ctrl_plan, false)
                .await
                .unwrap();
            assert_eq!(ctrl_win.peer, host_addr);
            // Connector sends first KCP-like payload after receiving PUNCH_ACK.
            ctrl_sock.send_to(b"kcp-init-frame-0123456789", host_addr).await.unwrap();
            let host_win = host_task.await.unwrap();
            assert_eq!(host_win.peer, ctrl_addr);
            assert_eq!(host_win.init.as_deref(), Some(&b"kcp-init-frame-0123456789"[..]));
        });
    }
}
