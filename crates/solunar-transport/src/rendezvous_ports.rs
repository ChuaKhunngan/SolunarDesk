// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Pick a rendezvous port group when the ID server was configured without one.
//!
//! The office path blocks 21116 and reaches the same hbbs on 31116. An explicit
//! port is left alone. The winner is remembered for the current gateway and
//! dropped when that registration fails, so the next attempt probes again.

use std::{
    sync::{Mutex, RwLock},
    time::Duration,
};

use hbb_common::{
    config::{Config, RELAY_PORT, RENDEZVOUS_PORT},
    futures_util::future::join_all,
    log, protobuf::Message as _,
    rendezvous_proto::*,
    socket_client::{check_port, connect_tcp_local, increase_port},
    tokio::{self, net::UdpSocket, time::timeout},
};
use solunar_protocol::plugin_abi::RendezvousPortProbe;

/// Office UDP allows 3478, 8443 and 443 and blocks 2111x. Home still answers 21116.
pub const CANDIDATES: &[u16] = solunar_protocol::ports::RENDEZVOUS_CANDIDATES;
/// hbbr listens on 21117. 31117 is the redirect that the office can open.
pub const RELAY_CANDIDATES: &[u16] = solunar_protocol::ports::RELAY_CANDIDATES;
const PROBE_TIMEOUT: Duration = Duration::from_millis(2500);

struct Cache {
    key: String,
    host: String,
    port: u16,
    udp_ok: bool,
    relays: Vec<u16>,
    reachable: String,
}

struct RelayCache {
    key: String,
    host: String,
    port: u16,
}

static CACHE: Mutex<Option<Cache>> = Mutex::new(None);
static RELAY_CACHE: Mutex<Option<RelayCache>> = Mutex::new(None);

type PortChooserFn = fn(&[RendezvousPortProbe]) -> Option<u16>;
static PORT_CHOOSER: RwLock<Option<PortChooserFn>> = RwLock::new(None);

/// Register a runtime rendezvous port chooser (e.g. dispatching into a loaded
/// `libsolunar_net` plugin). Pass `None` to restore the built-in default chooser.
pub fn set_port_chooser(chooser: Option<PortChooserFn>) {
    if let Ok(mut guard) = PORT_CHOOSER.write() {
        *guard = chooser;
    }
}

fn is_rustdesk_native_profile() -> bool {
    Config::get_option("solunar-net-profile") == "rustdesk-native"
}

pub fn has_explicit_port(host: &str) -> bool {
    let host = host.trim();
    if host.is_empty() {
        return false;
    }
    if hbb_common::is_ipv6_str(host) {
        return host.starts_with('[') && host.contains("]:");
    }
    host.contains(':')
}

pub fn invalidate() {
    *CACHE.lock().unwrap() = None;
    *RELAY_CACHE.lock().unwrap() = None;
    crate::direct_p2p::invalidate_egress();
    crate::direct_p2p::invalidate_network_cache();
}

/// Returns true if the cached port probe for `addr` confirmed TCP works while UDP did not
/// (e.g. Clash/Mihomo/Sing-box TUN or firewall dropping UDP to the rendezvous server).
pub fn is_tcp_only(addr: &str) -> bool {
    let Some((host, explicit_port)) = split_host_port(addr) else {
        return false;
    };
    let cache = CACHE.lock().unwrap();
    let Some(cache) = cache.as_ref() else {
        return false;
    };
    if !cache.host.eq_ignore_ascii_case(&host) {
        return false;
    }
    if let Some(p) = explicit_port {
        if cache.port != p {
            return false;
        }
    }
    !cache.udp_ok
}

/// Probe whether the rendezvous server at `addr` answers Solunar/RustDesk signaling over TCP.
pub async fn probe_tcp_reachable(addr: &str) -> bool {
    probe_tcp(addr.to_owned()).await
}

/// `host` is either `ip` or `ip:port`. A bare address is probed.
pub async fn resolve_one(host: String) -> String {
    let host = host.trim().to_owned();
    if host.is_empty() {
        return host;
    }
    if has_explicit_port(&host) || is_rustdesk_native_profile() {
        return check_port(host, RENDEZVOUS_PORT);
    }
    let key = network_key();
    if let Some(port) = cached(&key, &host) {
        log::debug!("p2p: rendezvous port {port} selected (cached for {host}, key {key})");
        return format!("{host}:{port}");
    }
    log::info!("p2p: probing rendezvous ports for {host} (cache key {key})");
    if let Some(port) = probe_and_store(&key, &host).await {
        log::info!("p2p: rendezvous port {port} selected");
        return format!("{host}:{port}");
    }
    log::info!("p2p: rendezvous port {RENDEZVOUS_PORT} selected");
    check_port(host, RENDEZVOUS_PORT)
}

/// Resolve a relay server address when configured without an explicit port.
///
/// - If `host` already contains a `:port` or the active profile is `rustdesk-native`,
///   fall back to the classic `check_port(host, RELAY_PORT)` (`:21117`).
/// - Otherwise (Solunar / Plugin mode with a bare IP or hostname such as `47.243.17.108`),
///   probe `RELAY_CANDIDATES` (`443, 8443, 3479, 5350, 21117, ...`) in parallel and cache
///   the highest-priority reachable port for the current gateway so users never have to
///   type `:443` manually.
pub async fn resolve_relay(host: String) -> String {
    let host = host.trim().to_owned();
    if host.is_empty() {
        return host;
    }
    if has_explicit_port(&host) || is_rustdesk_native_profile() {
        return check_port(host, RELAY_PORT);
    }
    let key = network_key();
    if let Some(port) = cached_relay(&key, &host) {
        log::info!("p2p: relay port {port} selected for {host} (cached)");
        return format!("{host}:{port}");
    }
    log::info!("p2p: probing relay ports for {host} (cache key {key})");
    let candidates = relay_port_candidates();
    let results = join_all(candidates.iter().copied().map(|port| {
        let host = host.clone();
        async move {
            let target = format!("{host}:{port}");
            let ok = connect_tcp_local(target, None, 1500).await.is_ok();
            (port, ok)
        }
    }))
    .await;
    if let Some((port, _)) = results.into_iter().find(|(_, ok)| *ok) {
        *RELAY_CACHE.lock().unwrap() = Some(RelayCache {
            key,
            host: host.clone(),
            port,
        });
        log::info!("p2p: relay port {port} selected for {host}");
        return format!("{host}:{port}");
    }
    // In Solunar mode, standalone `solunar-relay` defaults to 443 when all probes fail.
    log::info!("p2p: relay probe found no open port for {host}, defaulting to 443");
    format!("{host}:443")
}

fn cached_relay(key: &str, host: &str) -> Option<u16> {
    let guard = RELAY_CACHE.lock().unwrap();
    let cache = guard.as_ref()?;
    if cache.key == key && cache.host.eq_ignore_ascii_case(host) {
        Some(cache.port)
    } else {
        None
    }
}

fn relay_port_candidates() -> Vec<u16> {
    let mut out = Vec::new();
    for &p in RELAY_CANDIDATES {
        if p > 0 && !out.contains(&p) {
            out.push(p);
        }
    }
    let default_relay = RELAY_PORT as u16;
    if !out.contains(&default_relay) {
        out.push(default_relay);
    }
    out
}

/// A relay hbbs (or the user) named is used as given. An empty one follows a
/// relay port this network actually reached, then the rendezvous port plus one.
pub fn effective_relay(offered: &str, rendezvous: &str) -> String {
    let offered = offered.trim();
    if !offered.is_empty() {
        log::info!("p2p: relay negotiated {offered}");
        return offered.to_owned();
    }
    if let Some(port) = preferred_relay_port() {
        if let Some((host, _)) = split_host_port(rendezvous) {
            let derived = format!("{host}:{port}");
            log::info!("p2p: relay negotiated {derived}");
            return derived;
        }
    }
    let derived = increase_port(rendezvous, 1);
    log::info!("p2p: relay {derived} from rendezvous {rendezvous}");
    derived
}

pub fn probe_ports() -> Vec<u16> {
    port_candidates()
}

pub fn host_of(addr: &str) -> String {
    split_host_port(addr)
        .map(|(host, _)| host)
        .unwrap_or_else(|| addr.trim().to_owned())
}

/// Probe when registration used an explicit port and the bare-host probe did not run.
pub async fn ensure_probed(addr: &str) {
    if is_rustdesk_native_profile() {
        return;
    }
    let Some((host, explicit_port)) = split_host_port(addr) else {
        return;
    };
    let key = network_key();
    if let Some(p) = explicit_port {
        let already = {
            let cache = CACHE.lock().unwrap();
            cache.as_ref().is_some_and(|c| {
                c.host.eq_ignore_ascii_case(&host)
                    && c.port == p
                    && (c.key == key || c.key == "global" || key == "global")
            })
        };
        if already {
            return;
        }
        let target = format!("{host}:{p}");
        let (udp_ok, tcp_ok, relays) = tokio::join!(
            probe_udp(target.clone()),
            probe_tcp(target),
            probe_relays(host.clone())
        );
        if udp_ok || tcp_ok {
            let reachable = reachable_list(&[(p, udp_ok, tcp_ok)]);
            log::info!(
                "p2p: explicit rendezvous port {p} answered {}",
                if udp_ok { "UDP" } else { "TCP" }
            );
            *CACHE.lock().unwrap() = Some(Cache {
                key,
                host,
                port: p,
                udp_ok,
                relays,
                reachable,
            });
            return;
        }
    } else if cached(&key, &host).is_some() {
        return;
    }
    probe_and_store(&key, &host).await;
}

pub fn write_reach(msg: &mut impl hbb_common::protobuf::Message) {
    let relays = {
        let cache = CACHE.lock().unwrap();
        cache.as_ref().map(|cache| cache.relays.clone()).unwrap_or_default()
    };
    if relays.is_empty() {
        return;
    }
    let blob = relays
        .iter()
        .map(|port| port.to_string())
        .collect::<Vec<_>>()
        .join(",");
    crate::direct_p2p::write_text(msg, crate::direct_p2p::REACH_FIELD, &blob);
}

fn preferred_relay_port() -> Option<u16> {
    let cache = CACHE.lock().unwrap();
    let relays = cache.as_ref()?.relays.as_slice();
    if relays.contains(&443) {
        Some(443)
    } else {
        relays.first().copied()
    }
}

pub fn align_relay(relay: &str, rendezvous: &str) -> String {
    let Some((relay_host, _)) = split_host_port(relay) else {
        return relay.to_owned();
    };
    let Some((rendezvous_host, Some(rendezvous_port))) = split_host_port(rendezvous) else {
        return relay.to_owned();
    };
    if !relay_host.eq_ignore_ascii_case(&rendezvous_host) {
        return relay.to_owned();
    }
    format!("{relay_host}:{}", rendezvous_port.saturating_add(1))
}

fn cached(key: &str, host: &str) -> Option<u16> {
    let cache = CACHE.lock().unwrap();
    let cache = cache.as_ref()?;
    if cache.host != host {
        return None;
    }
    // A Mac with no gateway stores "global". A later lookup that does find a
    // gateway, or the reverse, still reuses that answer for the same host.
    if cache.key == key || cache.key == "global" || key == "global" {
        Some(cache.port)
    } else {
        None
    }
}

fn network_key() -> String {
    crate::direct_p2p::gateway_v4()
        .map(|ip| ip.to_string())
        .unwrap_or_else(|| "global".to_owned())
}

/// Parse dynamic port specifications (single ports like `443,31116` and ranges
/// like `35000-35005`), deduplicating while preserving priority order and capping
/// total probe fan-out to keep discovery fast and polite.
pub fn parse_dynamic_port_specs(spec: &str, max_ports: usize) -> Vec<u16> {
    let mut out = Vec::new();
    for raw in spec.split([',', ' ', ';']) {
        let token = raw.trim();
        if token.is_empty() {
            continue;
        }
        if let Some((a, b)) = token.split_once('-') {
            if let (Ok(start), Ok(end)) = (a.trim().parse::<u16>(), b.trim().parse::<u16>()) {
                let (lo, hi) = if start <= end { (start, end) } else { (end, start) };
                for p in lo..=hi {
                    if p > 0 && !out.contains(&p) {
                        out.push(p);
                        if out.len() >= max_ports {
                            return out;
                        }
                    }
                }
            }
        } else if let Ok(p) = token.parse::<u16>() {
            if p > 0 && !out.contains(&p) {
                out.push(p);
                if out.len() >= max_ports {
                    return out;
                }
            }
        }
    }
    out
}

fn port_candidates() -> Vec<u16> {
    const MAX_CANDIDATES: usize = 32;
    let custom = {
        let s = Config::get_option("solunar-probe-ports");
        if !s.trim().is_empty() {
            s
        } else {
            let legacy = Config::get_option("rendezvous-port-candidates");
            if !legacy.trim().is_empty() {
                legacy
            } else {
                std::env::var("SOLUNAR_PROBE_PORTS").unwrap_or_default()
            }
        }
    };
    let mut list = parse_dynamic_port_specs(&custom, MAX_CANDIDATES);
    for &p in CANDIDATES {
        if list.len() >= MAX_CANDIDATES {
            break;
        }
        if !list.contains(&p) {
            list.push(p);
        }
    }
    list
}

fn choose_port(results: &[(u16, bool, bool)]) -> Option<u16> {
    if let Ok(guard) = PORT_CHOOSER.read() {
        if let Some(chooser) = *guard {
            let probes: Vec<RendezvousPortProbe> = results
                .iter()
                .map(|&(port, udp, tcp)| RendezvousPortProbe {
                    port,
                    udp_ok: u8::from(udp),
                    tcp_ok: u8::from(tcp),
                })
                .collect();
            if let Some(port) = chooser(&probes) {
                return Some(port);
            }
        }
    }
    if let Some((port, _, _)) = results.iter().copied().find(|(_, udp, tcp)| *udp && *tcp) {
        return Some(port);
    }
    if let Some((port, _, _)) = results.iter().copied().find(|(_, _, tcp)| *tcp) {
        return Some(port);
    }
    results
        .iter()
        .copied()
        .find(|(_, udp, _)| *udp)
        .map(|(port, _, _)| port)
}

async fn probe_and_store(key: &str, host: &str) -> Option<u16> {
    let mut jobs = Vec::new();
    for port in port_candidates() {
        let addr = format!("{host}:{port}");
        jobs.push(async move {
            let (udp_ok, tcp_ok) = tokio::join!(probe_udp(addr.clone()), probe_tcp(addr));
            (port, udp_ok, tcp_ok)
        });
    }
    let relay_host = host.to_owned();
    let (results, relays) = tokio::join!(join_all(jobs), probe_relays(relay_host));
    let reachable = reachable_list(&results);
    if !reachable.is_empty() {
        log::info!("p2p: rendezvous ports reachable=[{reachable}]");
    }
    let port = choose_port(&results)?;
    let via_udp = results.iter().any(|(p, udp, _)| *p == port && *udp);
    log::info!(
        "p2p: rendezvous port {port} answered {}",
        if via_udp { "UDP" } else { "TCP" }
    );
    *CACHE.lock().unwrap() = Some(Cache {
        key: key.to_owned(),
        host: host.to_owned(),
        port,
        udp_ok: via_udp,
        relays,
        reachable,
    });
    Some(port)
}

fn reachable_list(results: &[(u16, bool, bool)]) -> String {
    results
        .iter()
        .filter_map(|(port, udp, tcp)| {
            if *udp {
                Some(format!("{port}/udp"))
            } else if *tcp {
                Some(format!("{port}/tcp"))
            } else {
                None
            }
        })
        .collect::<Vec<_>>()
        .join(",")
}

async fn probe_relays(host: String) -> Vec<u16> {
    let mut jobs = Vec::new();
    for port in RELAY_CANDIDATES {
        let addr = format!("{host}:{port}");
        jobs.push(async move {
            let ok = probe_relay_tcp(addr).await;
            (port, ok)
        });
    }
    let mut open = Vec::new();
    for (port, ok) in join_all(jobs).await {
        if ok {
            open.push(*port);
        }
    }
    open
}

async fn probe_relay_tcp(addr: String) -> bool {
    timeout(
        PROBE_TIMEOUT,
        tokio::net::TcpStream::connect(addr.as_str()),
    )
    .await
    .is_ok_and(|res| res.is_ok())
}

fn rendezvous_reply(buf: &[u8]) -> bool {
    let Ok(msg) = RendezvousMessage::parse_from_bytes(buf) else {
        return false;
    };
    matches!(
        msg.union,
        Some(
            rendezvous_message::Union::TestNatResponse(_)
                | rendezvous_message::Union::RegisterPeerResponse(_)
        )
    )
}

async fn probe_udp(addr: String) -> bool {
    let Ok(socket) = UdpSocket::bind("0.0.0.0:0").await else {
        return false;
    };
    let mut msg = RendezvousMessage::new();
    msg.set_test_nat_request(TestNatRequest::default());
    let Ok(bytes) = msg.write_to_bytes() else {
        return false;
    };
    if socket.send_to(&bytes, addr.as_str()).await.is_err() {
        return false;
    }
    let mut buf = [0u8; 1500];
    let deadline = std::time::Instant::now() + PROBE_TIMEOUT;
    while let Some(rest) = deadline.checked_duration_since(std::time::Instant::now()) {
        let Ok(Ok(n)) = timeout(rest, socket.recv(&mut buf)).await else {
            return false;
        };
        if rendezvous_reply(&buf[..n]) {
            return true;
        }
    }
    false
}

async fn probe_tcp(addr: String) -> bool {
    let Ok(Ok(mut stream)) = timeout(
        PROBE_TIMEOUT,
        connect_tcp_local(addr.as_str(), None, PROBE_TIMEOUT.as_millis() as u64),
    )
    .await
    else {
        return false;
    };
    let mut msg = RendezvousMessage::new();
    msg.set_test_nat_request(TestNatRequest::default());
    if timeout(PROBE_TIMEOUT, stream.send(&msg)).await.is_err() {
        return false;
    }
    let Ok(Some(Ok(bytes))) = timeout(PROBE_TIMEOUT, stream.next()).await else {
        return false;
    };
    rendezvous_reply(&bytes)
}

fn split_host_port(addr: &str) -> Option<(String, Option<u16>)> {
    let addr = addr.trim();
    if addr.is_empty() {
        return None;
    }
    if let Some(rest) = addr.strip_prefix('[') {
        let (host, port) = rest.split_once("]:")?;
        let port = if port.is_empty() {
            None
        } else {
            Some(port.parse().ok()?)
        };
        return Some((format!("[{host}]"), port));
    }
    if hbb_common::is_ipv6_str(addr) {
        return Some((addr.to_owned(), None));
    }
    match addr.rsplit_once(':') {
        Some((host, port)) if !host.is_empty() => {
            Some((host.to_owned(), port.parse().ok()))
        }
        _ => Some((addr.to_owned(), None)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_port_is_honored_and_bare_host_is_not() {
        assert!(has_explicit_port("82.108.73.185:31116"));
        assert!(!has_explicit_port("82.108.73.185"));
        assert!(!has_explicit_port("2001:db8::1"));
        assert!(has_explicit_port("[2001:db8::1]:21116"));
    }

    #[test]
    fn udp_answer_beats_a_tcp_handshake_on_the_blocked_port() {
        let results = [(21116, false, true), (31116, true, true)];
        assert_eq!(choose_port(&results), Some(31116));
        // A port that answered TCP must beat a port where only UDP answered
        // (signaling/punch requests require TCP on the selected port).
        assert_eq!(
            choose_port(&[(21116, false, true), (31116, true, false)]),
            Some(21116)
        );
        assert_eq!(choose_port(&[(21116, true, false)]), Some(21116));
        assert_eq!(choose_port(&[(21116, false, true)]), Some(21116));
        assert_eq!(choose_port(&[(21116, false, false)]), None);
    }

    #[test]
    fn empty_relay_uses_the_rendezvous_group() {
        assert_eq!(
            effective_relay("", "82.108.73.185:31116"),
            "82.108.73.185:31117"
        );
        // hbbs already picked this relay. Do not move it onto the rendezvous group.
        assert_eq!(
            effective_relay("82.108.73.185:31117", "82.108.73.185:21116"),
            "82.108.73.185:31117"
        );
        assert_eq!(
            effective_relay("82.108.73.185:21117", "82.108.73.185:31116"),
            "82.108.73.185:21117"
        );
    }

    fn reachable_list_prefers_udp_label() {
        assert_eq!(
            reachable_list(&[(21116, true, true), (443, false, true), (3478, false, false)]),
            "21116/udp,443/tcp"
        );
    }

    #[test]
    fn relay_port_follows_the_rendezvous_group() {
        assert_eq!(
            align_relay("82.108.73.185:21117", "82.108.73.185:31116"),
            "82.108.73.185:31117"
        );
        assert_eq!(
            align_relay("82.108.73.185:31117", "82.108.73.185:31116"),
            "82.108.73.185:31117"
        );
        assert_eq!(
            align_relay("10.0.0.2:21117", "82.108.73.185:31116"),
            "10.0.0.2:21117"
        );
    }

    #[test]
    fn tcp_only_cache_flag_tracks_udp_reachability() {
        invalidate();
        assert!(!is_tcp_only("example.com:8443"));
        *CACHE.lock().unwrap() = Some(Cache {
            key: "global".to_owned(),
            host: "example.com".to_owned(),
            port: 8443,
            udp_ok: false,
            relays: vec![443],
            reachable: "8443/tcp".to_owned(),
        });
        assert!(is_tcp_only("example.com:8443"));
        assert!(is_tcp_only("example.com"));
        assert!(!is_tcp_only("example.com:21116"));
        assert!(!is_tcp_only("other.com:8443"));
        invalidate();
        assert!(!is_tcp_only("example.com:8443"));
    }
}
