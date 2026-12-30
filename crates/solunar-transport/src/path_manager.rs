// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Clean Make-Before-Break path manager and 3-tier handshake routing policy
//! for SolunarDesk v2.
//!
//! Decoupled from legacy `src/client.rs` racing logic and `rendezvous_ports.rs`
//! port guessing. Drives `solunar-pulse`'s `PathSwitchSender` strictly from
//! verified full-MTU `PKT_PATH_CHALLENGE` / `PKT_PATH_RESPONSE` outcomes.

use std::collections::HashMap;
use std::net::IpAddr;
use std::time::{Duration, Instant};

/// Top-level 3-tier handshake routing decision.
///
/// Ensures:
/// 1. `rustdesk-native` stays completely isolated and untouched.
/// 2. `Solunar Signal v2` is always preferred for the Solunar kernel.
/// 3. Legacy `hbbs/hbbr` is only used as a frozen transition fallback when
///    Signal v2 reports the peer offline (e.g. older un-upgraded client).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectRoute {
    RustDeskNative,
    SolunarSignalV2,
    LegacyBridgeFallback,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct RouteContext {
    pub is_rustdesk_native_profile: bool,
    pub has_signal_v2_endpoint: bool,
    pub signal_v2_peer_offline: bool,
    pub has_legacy_hbbs_endpoint: bool,
}

pub fn select_connect_route(ctx: RouteContext) -> Option<ConnectRoute> {
    if ctx.is_rustdesk_native_profile {
        return Some(ConnectRoute::RustDeskNative);
    }
    if ctx.has_signal_v2_endpoint && !ctx.signal_v2_peer_offline {
        return Some(ConnectRoute::SolunarSignalV2);
    }
    if ctx.has_legacy_hbbs_endpoint {
        return Some(ConnectRoute::LegacyBridgeFallback);
    }
    None
}

/// Active transport path state for a single SLNP session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActivePath {
    Relay { path_id: u32, rtt_ms: Option<u32> },
    Direct { path_id: u32, peer_ip: IpAddr, rtt_ms: u32 },
}

/// Outcome returned by [`PathManager`] telling the caller whether to invoke
/// `PathSwitchSender::switch_to(...)` and which path is now active.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PathDecision {
    Stay,
    PromoteToDirect { path_id: u32, peer_ip: IpAddr, rtt_ms: u32 },
    FallbackToRelay { relay_path_id: u32, demoted_ip: IpAddr },
}

#[derive(Clone, Copy, Debug)]
struct PendingProbe {
    path_id: u32,
    peer_ip: IpAddr,
    nonce: [u8; 16],
    acks_received: u8,
}

/// Make-Before-Break controller guarding promotion to direct P2P and instant
/// fallback to a kept-alive BYOR relay on post-migration blackholes.
pub struct PathManager {
    relay_path_id: Option<u32>,
    relay_rtt_ms: Option<u32>,
    active: ActivePath,
    pending: Option<PendingProbe>,
    required_acks: u8,
    blackhole_fallback: Duration,
    demote_ttl: Duration,
    demoted_ips: HashMap<IpAddr, Instant>,
}

impl PathManager {
    pub const DEFAULT_REQUIRED_ACKS: u8 = 2;
    pub const DEFAULT_BLACKHOLE_FALLBACK: Duration = Duration::from_millis(1500);
    pub const DEFAULT_DEMOTE_TTL: Duration = Duration::from_secs(10 * 60);

    pub fn new_with_relay(relay_path_id: u32, relay_rtt_ms: Option<u32>) -> Self {
        Self {
            relay_path_id: Some(relay_path_id),
            relay_rtt_ms,
            active: ActivePath::Relay {
                path_id: relay_path_id,
                rtt_ms: relay_rtt_ms,
            },
            pending: None,
            required_acks: Self::DEFAULT_REQUIRED_ACKS,
            blackhole_fallback: Self::DEFAULT_BLACKHOLE_FALLBACK,
            demote_ttl: Self::DEFAULT_DEMOTE_TTL,
            demoted_ips: HashMap::new(),
        }
    }

    pub fn active(&self) -> ActivePath {
        self.active
    }

    pub fn update_relay_rtt(&mut self, rtt_ms: u32) {
        self.relay_rtt_ms = Some(rtt_ms);
        if let ActivePath::Relay { rtt_ms: ref mut r, .. } = self.active {
            *r = Some(rtt_ms);
        }
    }

    /// Begin background full-MTU validation on a candidate direct path.
    /// Does NOT switch traffic until `required_acks` matching responses arrive.
    pub fn start_direct_probe(&mut self, path_id: u32, peer_ip: IpAddr, nonce: [u8; 16]) {
        self.pending = Some(PendingProbe {
            path_id,
            peer_ip,
            nonce,
            acks_received: 0,
        });
    }

    /// Process a decoded `PKT_PATH_RESPONSE`. Promotes to direct ONLY when the
    /// path_id and nonce match the active probe and `required_acks` is reached.
    pub fn on_path_response(
        &mut self,
        path_id: u32,
        nonce: [u8; 16],
        rtt_ms: u32,
    ) -> PathDecision {
        let Some(ref mut pending) = self.pending else {
            return PathDecision::Stay;
        };
        if pending.path_id != path_id || pending.nonce != nonce {
            return PathDecision::Stay;
        }
        pending.acks_received = pending.acks_received.saturating_add(1);
        if pending.acks_received < self.required_acks {
            return PathDecision::Stay;
        }
        // Reject promotion only if relay is measurably faster by a wide margin (>2x + 30ms).
        if let Some(relay_rtt) = self.relay_rtt_ms {
            if rtt_ms > relay_rtt.saturating_mul(2).saturating_add(30) {
                self.pending = None;
                return PathDecision::Stay;
            }
        }
        let promoted_ip = pending.peer_ip;
        self.pending = None;
        self.demoted_ips.remove(&promoted_ip);
        self.active = ActivePath::Direct {
            path_id,
            peer_ip: promoted_ip,
            rtt_ms,
        };
        PathDecision::PromoteToDirect {
            path_id,
            peer_ip: promoted_ip,
            rtt_ms,
        }
    }

    /// Monitor an active direct link. If silent beyond `blackhole_fallback`,
    /// demote that egress IP and fall back to the kept-alive BYOR relay
    /// immediately without tearing down the session.
    pub fn on_direct_silence(&mut self, silent_for: Duration, now: Instant) -> PathDecision {
        let (ActivePath::Direct { peer_ip, .. }, Some(relay_id)) = (self.active, self.relay_path_id)
        else {
            return PathDecision::Stay;
        };
        if silent_for < self.blackhole_fallback {
            return PathDecision::Stay;
        }
        self.demoted_ips.insert(peer_ip, now);
        self.pending = None;
        self.active = ActivePath::Relay {
            path_id: relay_id,
            rtt_ms: self.relay_rtt_ms,
        };
        PathDecision::FallbackToRelay {
            relay_path_id: relay_id,
            demoted_ip: peer_ip,
        }
    }

    /// Pick the first candidate IP that is not currently demoted.
    pub fn next_healthy_candidate(&mut self, candidates: &[IpAddr], now: Instant) -> Option<IpAddr> {
        let ttl = self.demote_ttl;
        self.demoted_ips
            .retain(|_, recorded_at| now.saturating_duration_since(*recorded_at) < ttl);
        candidates
            .iter()
            .copied()
            .find(|ip| !self.demoted_ips.contains_key(ip))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn route_selection_respects_three_tier_isolation() {
        assert_eq!(
            select_connect_route(RouteContext {
                is_rustdesk_native_profile: true,
                has_signal_v2_endpoint: true,
                signal_v2_peer_offline: false,
                has_legacy_hbbs_endpoint: true,
            }),
            Some(ConnectRoute::RustDeskNative)
        );
        assert_eq!(
            select_connect_route(RouteContext {
                is_rustdesk_native_profile: false,
                has_signal_v2_endpoint: true,
                signal_v2_peer_offline: false,
                has_legacy_hbbs_endpoint: true,
            }),
            Some(ConnectRoute::SolunarSignalV2)
        );
        assert_eq!(
            select_connect_route(RouteContext {
                is_rustdesk_native_profile: false,
                has_signal_v2_endpoint: true,
                signal_v2_peer_offline: true,
                has_legacy_hbbs_endpoint: true,
            }),
            Some(ConnectRoute::LegacyBridgeFallback)
        );
        assert_eq!(
            select_connect_route(RouteContext {
                is_rustdesk_native_profile: false,
                has_signal_v2_endpoint: true,
                signal_v2_peer_offline: true,
                has_legacy_hbbs_endpoint: false,
            }),
            None
        );
    }

    #[test]
    fn make_before_break_promote_fallback_and_demote_stalled_ip() {
        let ip_bad: IpAddr = "198.51.100.1".parse().unwrap();
        let ip_good: IpAddr = "198.51.100.2".parse().unwrap();
        let nonce = [0x5Au8; 16];
        let now = Instant::now();

        let mut pm = PathManager::new_with_relay(1, Some(45));
        assert_eq!(
            pm.active(),
            ActivePath::Relay {
                path_id: 1,
                rtt_ms: Some(45)
            }
        );

        // Start probing ip_bad on path 2.
        pm.start_direct_probe(2, ip_bad, nonce);
        // Wrong nonce is ignored.
        assert_eq!(pm.on_path_response(2, [0x00; 16], 18), PathDecision::Stay);
        // First valid ACK holds on relay until required_acks (2) is met.
        assert_eq!(pm.on_path_response(2, nonce, 18), PathDecision::Stay);
        // Second valid ACK promotes atomically to direct.
        assert_eq!(
            pm.on_path_response(2, nonce, 16),
            PathDecision::PromoteToDirect {
                path_id: 2,
                peer_ip: ip_bad,
                rtt_ms: 16
            }
        );

        // Brief jitter (< 1.5s) keeps direct.
        assert_eq!(
            pm.on_direct_silence(Duration::from_millis(800), now),
            PathDecision::Stay
        );
        // Blackhole (>= 1.5s) instantly falls back to relay and demotes ip_bad.
        assert_eq!(
            pm.on_direct_silence(Duration::from_millis(1500), now),
            PathDecision::FallbackToRelay {
                relay_path_id: 1,
                demoted_ip: ip_bad
            }
        );

        // Next candidate selection skips demoted ip_bad and picks ip_good.
        assert_eq!(
            pm.next_healthy_candidate(&[ip_bad, ip_good], now),
            Some(ip_good)
        );
    }
}
