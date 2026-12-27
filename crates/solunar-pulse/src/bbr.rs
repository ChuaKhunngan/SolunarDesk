// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Unified Delay-Gradient & Continuous Acceleration/Deceleration Congestion Controller
//! for Solunar Pulse v1.7 (Wired 1G/2.5G, Strong/Weak Wi-Fi, and WAN).
//!
//! Replaces brittle per-medium bitrate floors and cliff thresholds with a smooth
//! flight-control-inspired closed loop:
//! - Pure physical-link probe RTT (`PING/PONG`) queue & slope (`dQ/dt`) estimator
//!   (immune to 3-6ms delayed-ACK and pacer self-queueing bias)
//! - 3-zone continuous controller:
//!   1. Clean Acceleration (2nd-order S-curve ramp up to 1000 Mbps, zero app-limited lock)
//!   2. Cruise Deadband (zero acceleration on benign micro-jitter, eliminating stutters)
//!   3. Proportional Brake (smooth -5%..-25% deceleration scaled to queue overshoot & loss)
//! - Dynamic BDP-scaled inflight cap (512 KB..4 MB) and non-throttling pacer headroom.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use solunar_protocol::plugin_abi::{
    CongestionFeedbackV1, CongestionSampleV1, CONGESTION_LEVEL_CONGESTED,
    CONGESTION_LEVEL_ELEVATED, CONGESTION_LEVEL_NORMAL,
};

const MIN_BITRATE_KBPS: u32 = 1_500;
const LAN_FLOOR_BITRATE_KBPS: u32 = 6_000;
/// 1000 Mbps (1 Gbps) ceiling for Wired 1G/2.5G and high-end Wi-Fi 6E/7 links.
const MAX_BITRATE_KBPS: u32 = 1_000_000;
/// Wire pacing ceiling (allows 1000 Mbps video payload + SLNP/UDP headers without self-throttling).
const MAX_PACING_KBPS: u32 = 1_300_000;

/// Real-time physical link regime classifier (`Solunar Pulse v1.7`).
/// Used only for transport mechanics (RTO floor, ACK cadence, FEC, direct-TX bypass),
/// NOT for artificial bitrate caps.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkClass {
    /// `<1.5ms` RTprop, low jitter, `0%` loss (Gigabit / 2.5G wired LAN or loopback).
    Wired,
    /// `<=6ms` RTprop, low median RTT (`<=16ms`), `<0.5%` loss, uncongested
    /// (Strong Wi-Fi 6/6E/7 or Wired Host + Strong Wi-Fi Client).
    WiFiStrong,
    /// `2..25ms` RTprop conservative wireless regime (Weak / congested / jittery Dual-Wi-Fi).
    WiFi,
    /// `>=25ms` RTprop (Metro / Cross-Border / Fiber or Weak WAN).
    Wan,
}

/// Unified BBRv3 + Delay-Gradient Continuous Acceleration/Deceleration state.
pub struct PulseBbrState {
    rtt_window: VecDeque<(Instant, u32)>,
    /// Pure physical-link RTT samples from unpaced, uncoalesced `PKT_HELLO_ACK` / `PKT_PONG`
    /// probes (isolated from pacer queue + delayed-ACK inflation in `PKT_ACK` SACK echoes).
    probe_rtt_window: VecDeque<(Instant, u32)>,
    bw_window: VecDeque<(Instant, u32)>,
    pub rtprop_us: u32,
    pub srtt_us: u32,
    pub rttvar_us: u32,
    /// Pure physical-link baseline RTT (10s min of `probe_rtt_window`).
    pub probe_rtprop_us: u32,
    /// Smoothed pure physical-link RTT (EWMA of `PING/PONG` echoes).
    pub probe_srtt_us: u32,
    /// Smoothed real queueing delay (ms) used by the continuous controller.
    pub queue_ewma_ms: f64,
    /// Smoothed queueing delay gradient `dQ/dt` (ms per host tick).
    pub queue_slope_ms: f64,
    /// 85th-percentile peak delivery rate (used for transport pacing & IDR burst drain).
    pub btlbw_kbps: u32,
    /// Most recent receiver-reported delivery rate.
    pub last_rx_kbps: u32,
    /// 50th-percentile (median) sustained delivery rate.
    pub safe_bw_kbps: u32,
    pub loss_permille: u32,
    /// Live transport-layer primary-lane inflight bytes updated by `PulseEngine`.
    pub live_inflight_bytes: usize,
    /// Optional dynamic inflight cap override from `HostPhaseController` (Solunar-Phase 2.0).
    pub inflight_cap_override_bytes: Option<usize>,
    /// Latest 22-byte `ClientPhaseFeedback` received by the Host via `PKT_PONG`.
    pub latest_client_phase_feedback: Option<[u8; 22]>,
    /// Outgoing 22-byte `ClientPhaseFeedback` queued by the Client for the next `PKT_PONG`.
    pub outgoing_client_phase_feedback: Option<[u8; 22]>,
    pub target_bitrate_kbps: f64,
    /// Soft reference ceiling recorded after real congestion (used only for telemetry
    /// and gentle re-entry, never as a hard permanent lock).
    pub congested_ceiling_kbps: Option<f64>,
    /// Stateful active link regime with asymmetric hysteresis.
    active_class: LinkClass,
    /// Cooldown keeping narrow/congested Wi-Fi in conservative `LinkClass::WiFi` for 20s
    /// after sustained `< 35 Mbps` congestion, preventing `WiFiStrong <-> WiFi` flapping.
    wifi_weak_until: Option<Instant>,
    overuse_streak: u8,
    accel_sec: f64,
    clean_recovery_sec: f64,
    samples_seen: u64,
    last_sample_at: Option<Instant>,
    nack_boost_until: Option<Instant>,
    hold_until: Option<Instant>,
}

impl PulseBbrState {
    pub fn new(initial_bitrate_kbps: u32) -> Self {
        let init = initial_bitrate_kbps.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
        Self {
            rtt_window: VecDeque::with_capacity(64),
            probe_rtt_window: VecDeque::with_capacity(64),
            bw_window: VecDeque::with_capacity(64),
            rtprop_us: 4_000,
            srtt_us: 6_000,
            rttvar_us: 2_000,
            probe_rtprop_us: 4_000,
            probe_srtt_us: 4_000,
            queue_ewma_ms: 0.0,
            queue_slope_ms: 0.0,
            btlbw_kbps: init.clamp(15_000, 45_000),
            last_rx_kbps: init.clamp(15_000, 45_000),
            safe_bw_kbps: init.clamp(12_000, 20_000),
            loss_permille: 0,
            live_inflight_bytes: 0,
            inflight_cap_override_bytes: None,
            latest_client_phase_feedback: None,
            outgoing_client_phase_feedback: None,
            target_bitrate_kbps: init.clamp(MIN_BITRATE_KBPS, 25_000) as f64,
            congested_ceiling_kbps: None,
            active_class: LinkClass::WiFi,
            wifi_weak_until: None,
            overuse_streak: 0,
            accel_sec: 0.0,
            clean_recovery_sec: 0.0,
            samples_seen: 0,
            last_sample_at: None,
            nack_boost_until: None,
            hold_until: None,
        }
    }

    /// Number of pure physical-link PING/PONG probe RTT samples currently in the window.
    pub fn probe_rtt_samples_len(&self) -> usize {
        self.probe_rtt_window.len()
    }

    /// Active link regime (hysteresis-stabilized).
    pub fn link_class(&self) -> LinkClass {
        self.active_class
    }

    /// True for either wireless tier (`WiFiStrong` or conservative `WiFi`).
    pub fn is_wifi(&self) -> bool {
        matches!(self.active_class, LinkClass::WiFiStrong | LinkClass::WiFi)
    }

    /// True when the link is in a weak/constrained wireless regime (conservative `LinkClass::WiFi`
    /// or `WiFiStrong` operating under a recent `congested_ceiling_kbps`).
    /// Strictly false for `Wired`, `Wan`, and clean `WiFiStrong` so strong networks stay untouched.
    pub fn is_weak_wifi_regime(&self) -> bool {
        self.active_class == LinkClass::WiFi
            || (self.active_class == LinkClass::WiFiStrong
                && self.congested_ceiling_kbps.is_some())
    }

    /// True when the active regime benefits from 1024-bit Extended SACK (`Wired`, `WiFiStrong`, or `Wan`).
    pub fn supports_ext_sack(&self) -> bool {
        matches!(
            self.active_class,
            LinkClass::Wired | LinkClass::WiFiStrong | LinkClass::Wan
        )
    }

    /// Recompute `btlbw_kbps` (85th-percentile) and `safe_bw_kbps` (median) from `bw_window`.
    fn recompute_bw_estimates(&mut self, fallback_kbps: u32) {
        if self.bw_window.is_empty() {
            return;
        }
        let mut vals: Vec<u32> = self.bw_window.iter().map(|(_, v)| *v).collect();
        vals.sort_unstable();
        let idx_hi = ((vals.len().saturating_sub(1)) * 85) / 100;
        let est_hi = vals.get(idx_hi).copied().unwrap_or(fallback_kbps);
        self.btlbw_kbps = est_hi.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
        let idx_safe = ((vals.len().saturating_sub(1)) * 50) / 100;
        let est_safe = vals.get(idx_safe).copied().unwrap_or(fallback_kbps);
        self.safe_bw_kbps = est_safe.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
    }

    /// Fast-forget stale valley samples older than `1.5s` once the link is clean.
    pub fn fast_forget_bw_valleys(&mut self, now: Instant) {
        if self.bw_window.len() <= 2 {
            return;
        }
        let cutoff = now - Duration::from_millis(1_500);
        let before = self.bw_window.len();
        while self.bw_window.len() > 2
            && self
                .bw_window
                .front()
                .map(|(t, _)| *t < cutoff)
                .unwrap_or(false)
        {
            self.bw_window.pop_front();
        }
        if self.bw_window.len() < before {
            let fallback = self.last_rx_kbps.max(MIN_BITRATE_KBPS);
            self.recompute_bw_estimates(fallback);
        }
    }

    /// Dynamic max SACK window span (`next_seq - oldest_unacked`):
    /// - `Wired` + ext SACK: `960` pkts (~1.3 MB flight, unlocks 1000 Mbps!).
    /// - `WiFiStrong` + ext SACK: `768` pkts (~1.0 MB flight, unlocks 300-600+ Mbps!).
    /// - `Wan` + ext SACK: `512` pkts (~700 KB flight, unlocks 100-200 Mbps @ 30-50ms fiber WAN!).
    /// - `WiFi` / legacy peer: `240` pkts (256-bit SACK bitmap).
    pub fn max_sack_span(&self, ext_sack_negotiated: bool) -> u32 {
        if !ext_sack_negotiated {
            return 240;
        }
        match self.link_class() {
            LinkClass::Wired => 960,
            LinkClass::WiFiStrong => 768,
            LinkClass::Wan => 512,
            LinkClass::WiFi => 240,
        }
    }

    /// Dynamic ACK coalescing cadence `(max_unacked_pkts, max_delay)`:
    pub fn ack_cadence(&self) -> (u32, Duration) {
        match self.link_class() {
            LinkClass::Wired => (16, Duration::from_millis(2)),
            LinkClass::WiFiStrong => (16, Duration::from_millis(3)),
            LinkClass::WiFi => (16, Duration::from_millis(5)),
            LinkClass::Wan => (16, Duration::from_millis(6)),
        }
    }

    /// Record a surgical NACK event so RLNC 0-RTT FEC activates immediately on real packet loss.
    pub fn on_nack_event(&mut self, now: Instant) {
        self.nack_boost_until = Some(now + Duration::from_secs(3));
    }

    /// Record a pure physical-link RTT sample from an unpaced, uncoalesced
    /// `PKT_HELLO_ACK` or `PKT_PONG` echo (immune to pacer queue & delayed-ACK inflation).
    pub fn on_probe_rtt_us(&mut self, rtt_us: u32, now: Instant) {
        let rtt = rtt_us.clamp(200, 2_000_000);
        if self.probe_rtt_window.is_empty() {
            self.probe_srtt_us = rtt;
            self.probe_rtprop_us = rtt;
        } else {
            // 3/4 old + 1/4 new converges in ~0.8s at 250ms ping cadence while rejecting single blips.
            self.probe_srtt_us = (self.probe_srtt_us * 3 + rtt) / 4;
        }
        self.probe_rtt_window.push_back((now, rtt));
        let cutoff = now - Duration::from_secs(10);
        while self
            .probe_rtt_window
            .front()
            .map(|(t, _)| *t < cutoff)
            .unwrap_or(false)
        {
            self.probe_rtt_window.pop_front();
        }
        self.probe_rtprop_us = self
            .probe_rtt_window
            .iter()
            .map(|(_, v)| *v)
            .min()
            .unwrap_or(rtt);
        self.on_rtt_sample_us(rtt, now);
    }

    /// Update microsecond RTT estimator from a SACK/PONG echo.
    pub fn on_rtt_sample_us(&mut self, rtt_us: u32, now: Instant) {
        let rtt = rtt_us.clamp(200, 2_000_000);
        if self.rtt_window.is_empty() {
            self.srtt_us = rtt;
            self.rttvar_us = rtt / 2;
            self.rtprop_us = rtt;
        } else {
            let diff = self.srtt_us.abs_diff(rtt);
            self.rttvar_us = (self.rttvar_us * 3 + diff) / 4;
            self.srtt_us = (self.srtt_us * 7 + rtt) / 8;
        }
        self.rtt_window.push_back((now, rtt));
        let cutoff = now - Duration::from_secs(10);
        while self
            .rtt_window
            .front()
            .map(|(t, _)| *t < cutoff)
            .unwrap_or(false)
        {
            self.rtt_window.pop_front();
        }
        self.rtprop_us = self
            .rtt_window
            .iter()
            .map(|(_, v)| *v)
            .min()
            .unwrap_or(rtt);
        self.reclassify(now);
    }

    /// Update smoothed delivery rate (`BtlBw`) from receiver-reported `rx_kbps`.
    pub fn on_delivery_rate_kbps(&mut self, rx_kbps: u32, now: Instant) {
        if rx_kbps == 0 {
            return;
        }
        self.last_rx_kbps = rx_kbps.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
        self.bw_window.push_back((now, rx_kbps));
        let cutoff = now - Duration::from_secs(5);
        while self
            .bw_window
            .front()
            .map(|(t, _)| *t < cutoff)
            .unwrap_or(false)
        {
            self.bw_window.pop_front();
        }
        self.recompute_bw_estimates(rx_kbps);
    }

    /// BBRv3 congestion-loss vs random-loss discriminator:
    /// Only back off `btlbw_kbps` when loss is accompanied by real queue growth (`>= 20ms`)
    /// or extreme collapse (`>= 15%`), so random 1–10% WAN/wireless loss never starves throughput!
    pub fn on_loss_update(&mut self, loss_permille: u32) {
        self.loss_permille = (self.loss_permille + loss_permille) / 2;
        let real_q_ms = self.estimated_queue_ms();
        if (loss_permille >= 25 && real_q_ms >= 20.0) || loss_permille >= 150 {
            let cut = ((self.btlbw_kbps as f64) * 0.85).round() as u32;
            self.btlbw_kbps = cut.clamp(10_000, MAX_BITRATE_KBPS);
            for (_, v) in self.bw_window.iter_mut() {
                if *v > self.btlbw_kbps {
                    *v = self.btlbw_kbps;
                }
            }
        }
        self.reclassify(Instant::now());
    }

    /// De-biased real physical queueing delay (ms):
    /// Prefers pure `PING/PONG` probe queue (`probe_srtt - probe_rtprop`), which is
    /// completely immune to 3-6ms delayed-ACK and pacer self-queueing inflation!
    pub fn estimated_queue_ms(&self) -> f64 {
        let ack_bias_us = (self.ack_cadence().1.as_micros() as u32)
            .saturating_add(if self.is_wifi() { 3_000 } else { 1_000 });
        let sack_q_ms = self
            .srtt_us
            .saturating_sub(self.rtprop_us)
            .saturating_sub(ack_bias_us) as f64
            / 1000.0;
        if self.probe_rtt_window.len() >= 3 {
            let probe_q_ms = self
                .probe_srtt_us
                .saturating_sub(self.probe_rtprop_us) as f64
                / 1000.0;
            // Trust pure probe queue; blend SACK queue earlier (+12ms) on weak Wi-Fi to
            // catch micro-bursts before they stall frames, while keeping +25ms on strong links.
            let blend_thresh = if self.is_weak_wifi_regime() { 12.0 } else { 25.0 };
            if sack_q_ms > probe_q_ms + blend_thresh {
                probe_q_ms * 0.5 + sack_q_ms * 0.5
            } else {
                probe_q_ms
            }
        } else {
            sack_q_ms
        }
    }

    /// Adaptive RTO in microseconds: >= 260ms floor on Wi-Fi absorbs 200-250ms macOS AWDL
    /// off-channel scan pauses without triggering spurious TLP/RTO retransmit storms.
    pub fn rto_us(&self) -> u32 {
        let base = self
            .srtt_us
            .saturating_add(self.rttvar_us.saturating_mul(4))
            .max(self.srtt_us.saturating_mul(2));
        let min_rto = if self.is_wifi() { 260_000 } else { 180_000 };
        base.clamp(min_rto, 600_000)
    }

    /// Loss-adaptive RLNC FEC coding parameters `(group_k, parity_m)`:
    pub fn fec_params(&self) -> (u8, u8) {
        let is_lan = self.rtprop_us < 25_000;
        if is_lan {
            if self.loss_permille >= 25 {
                (10, 1)
            } else {
                (12, 0)
            }
        } else {
            let nack_active = self
                .nack_boost_until
                .map(|until| Instant::now() < until)
                .unwrap_or(false);
            if self.loss_permille >= 35 {
                (5, 2)
            } else if self.rtprop_us >= 30_000 || self.loss_permille >= 5 || nack_active {
                (10, 1)
            } else {
                (12, 0)
            }
        }
    }

    /// Whether to duplicate tiny `LANE_INPUT` control packets 2× for min(RTT1, RTT2) responsiveness.
    pub fn should_duplicate_input(&self) -> bool {
        self.loss_permille >= 10 || self.rttvar_us >= 12_000 || self.rtprop_us >= 25_000
    }

    /// Re-evaluate `active_class` using pure physical-link `probe_rtt_window`
    /// with asymmetric hysteresis.
    fn reclassify(&mut self, now: Instant) {
        let win = if self.probe_rtt_window.len() >= 4 {
            &self.probe_rtt_window
        } else {
            &self.rtt_window
        };
        let min_rtt_us = win.iter().map(|(_, r)| *r).min().unwrap_or(self.rtprop_us);

        // 1. WAN check (asymmetric hysteresis: enter >= 25ms, exit < 20ms).
        if self.active_class == LinkClass::Wan {
            if min_rtt_us >= 20_000 {
                return;
            }
        } else if min_rtt_us >= 25_000 {
            self.active_class = LinkClass::Wan;
            return;
        }

        // Wait for warmup samples before promoting above conservative `WiFi`.
        if win.len() < 6 {
            self.active_class = LinkClass::WiFi;
            return;
        }

        let mut rtts: Vec<u32> = win.iter().map(|(_, r)| *r).collect();
        rtts.sort_unstable();
        let len = rtts.len();
        let median_rtt = rtts[len / 2];
        let p85_rtt = rtts[((len - 1) * 85) / 100];
        let p90_rtt = rtts[((len - 1) * 90) / 100];

        // 2. Wired Gigabit / 2.5G LAN:
        let wired_ok = if self.active_class == LinkClass::Wired {
            min_rtt_us < 2_500 && median_rtt < 3_500 && self.loss_permille < 15
        } else {
            min_rtt_us < 1_500
                && median_rtt < 1_800
                && p90_rtt < 2_500
                && self.loss_permille <= 2
        };
        if wired_ok {
            self.active_class = LinkClass::Wired;
            return;
        }

        // 3. Strong Wi-Fi vs Conservative Weak Wi-Fi:
        let real_q_ms = self.estimated_queue_ms();
        if self.btlbw_kbps >= 45_000 && real_q_ms < 12.0 && self.loss_permille == 0 {
            self.wifi_weak_until = None;
        }
        let in_weak_cooldown = self.wifi_weak_until.map(|u| now < u).unwrap_or(false);
        let narrow_ceiling = self
            .congested_ceiling_kbps
            .map(|c| c < 35_000.0)
            .unwrap_or(false);
        if in_weak_cooldown || narrow_ceiling {
            self.active_class = LinkClass::WiFi;
            return;
        }

        let strong_wifi_ok = if self.active_class == LinkClass::WiFiStrong {
            min_rtt_us <= 8_000 && median_rtt <= 18_000 && self.loss_permille < 10
        } else {
            min_rtt_us <= 6_000
                && median_rtt <= 12_000
                && p85_rtt <= 22_000
                && self.loss_permille < 5
        };
        self.active_class = if strong_wifi_ok {
            LinkClass::WiFiStrong
        } else {
            LinkClass::WiFi
        };
    }

    /// True when the hysteresis-stabilized active regime is Wired Gigabit / 2.5G LAN.
    pub fn is_wired_gigabit(&self) -> bool {
        self.active_class == LinkClass::Wired
    }

    /// True when the hysteresis-stabilized active regime is Strong Wi-Fi / Wired+Wi-Fi.
    pub fn is_strong_wifi(&self) -> bool {
        self.active_class == LinkClass::WiFiStrong
    }

    /// True when the link is clean enough to bypass cross-thread pacer overhead
    /// (`Wired` always; or uncongested `WiFiStrong` at >= 250 Mbps target).
    pub fn should_bypass_pacer(&self) -> bool {
        if self.active_class == LinkClass::Wired {
            return true;
        }
        let inflight_cap = self.inflight_cap_bytes().max(1);
        self.active_class == LinkClass::WiFiStrong
            && self.target_bitrate_kbps >= 250_000.0
            && self.queue_ewma_ms < 12.0
            && self.loss_permille == 0
            && self.live_inflight_bytes * 100 < inflight_cap * 50
    }

    /// Dynamic BDP-scaled inflight cap partitioned by LinkClass:
    /// - `Wired` Gigabit / 2.5G LAN: `4 MB` (sustains 1000+ Mbps @ 120Hz!).
    /// - `WiFiStrong`: `2.5 × BDP` using `max(btlbw, target)` bounded to `512 KB..2 MB`
    ///   so 2.5K/4K 120Hz 4:4:4 IDR bursts NEVER stall waiting on SACK!
    /// - `WiFi` (Weak Dual-Wi-Fi): `2.5 × BDP` bounded to `128 KB..512 KB` to prevent bufferbloat.
    /// - `Wan`: `2.5 × BDP` using `max(btlbw, target/2)` bounded to `256 KB..2 MB` so
    ///   stable 30-50ms fiber WAN sustains 100-200+ Mbps cleanly!
    pub fn inflight_cap_bytes(&self) -> usize {
        if let Some(override_bytes) = self.inflight_cap_override_bytes {
            return override_bytes.clamp(64 * 1024, 4 * 1024 * 1024);
        }
        match self.link_class() {
            LinkClass::Wired => 4 * 1024 * 1024,
            LinkClass::WiFiStrong => {
                let target_u32 = self.target_bitrate_kbps.round() as u32;
                let bw_kbps = self.btlbw_kbps.max(target_u32).max(80_000) as u64;
                let bw_bytes_per_sec = bw_kbps * 125;
                let rtt_us = self.rtprop_us.clamp(8_000, 16_000) as u64;
                let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
                ((bdp * 5) / 2).clamp(512 * 1024, 2 * 1024 * 1024) as usize
            }
            LinkClass::WiFi => {
                // Keep >= 256 KB floor so a single 2.5K/4K IDR frame (~130 KB) never self-jams
                // inflight at 100% and triggers false starvation loops on weak Wi-Fi.
                let target_half = (self.target_bitrate_kbps * 0.5).round() as u32;
                let bw_kbps = self.btlbw_kbps.max(target_half).max(24_000) as u64;
                let bw_bytes_per_sec = bw_kbps * 125;
                let rtt_us = self.rtprop_us.clamp(10_000, 18_000) as u64;
                let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
                ((bdp * 5) / 2).clamp(256 * 1024, 768 * 1024) as usize
            }
            LinkClass::Wan => {
                let target_half = (self.target_bitrate_kbps * 0.5).round() as u32;
                let bw_kbps = self.btlbw_kbps.max(target_half).max(20_000) as u64;
                let bw_bytes_per_sec = bw_kbps * 125;
                let rtt_us = self.rtprop_us.max(25_000) as u64;
                let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
                ((bdp * 5) / 2).clamp(256 * 1024, 2 * 1024 * 1024) as usize
            }
        }
    }

    /// Non-throttling pacer rate (kbps) & burst ceiling (bytes):
    /// Pacer smooths weak-link bursts without ever lagging behind `target_bitrate_kbps`
    /// on uncongested links or starving low-rate frames into self-induced queue delay.
    pub fn pacing_params(&self) -> (u32, u32) {
        let real_q_ms = self.queue_ewma_ms;
        let inflight_cap = self.inflight_cap_bytes().max(1);
        let high_bw_saturated =
            self.btlbw_kbps >= 25_000 && self.live_inflight_bytes * 100 >= inflight_cap * 80;
        match self.link_class() {
            LinkClass::Wired => (MAX_PACING_KBPS, 128 * 1024),
            LinkClass::WiFiStrong => {
                let congested = real_q_ms >= 25.0 || self.loss_permille >= 25 || high_bw_saturated;
                let base_bw = self.btlbw_kbps.max(40_000) as f64;
                let gain = if congested { 0.95 } else { 1.30 };
                let mut paced = (base_bw * gain).round() as u32;
                if !congested {
                    let tgt_pace = (self.target_bitrate_kbps * 1.25).round() as u32;
                    paced = paced.max(tgt_pace);
                }
                let floor = if !congested && self.loss_permille < 20 {
                    80_000
                } else {
                    30_000
                };
                (paced.clamp(floor, MAX_PACING_KBPS), 48 * 1024)
            }
            LinkClass::WiFi => {
                let congested = real_q_ms >= 26.0 || self.loss_permille >= 25 || high_bw_saturated;
                let live_q_ms = self.estimated_queue_ms().max(real_q_ms);
                let rising_queue = !congested
                    && self.queue_slope_ms >= 3.5
                    && (live_q_ms >= 8.0 || self.live_inflight_bytes * 100 >= inflight_cap * 60);
                let base_bw = self.btlbw_kbps.max(24_000) as f64;
                let gain = if congested {
                    0.95
                } else if rising_queue {
                    1.08
                } else {
                    1.20
                };
                let mut paced = (base_bw * gain).round() as u32;
                if !congested {
                    let tgt_mul = if rising_queue { 1.08 } else { 1.18 };
                    let tgt_pace = (self.target_bitrate_kbps * tgt_mul).round() as u32;
                    paced = paced.max(tgt_pace);
                }
                let floor = if self.loss_permille < 20 { 24_000 } else { 12_000 };
                let burst = if congested {
                    16 * 1024
                } else if rising_queue {
                    24 * 1024
                } else {
                    32 * 1024
                };
                (paced.clamp(floor, MAX_PACING_KBPS), burst)
            }
            LinkClass::Wan => {
                let congested = real_q_ms >= 24.0 || self.loss_permille >= 40 || high_bw_saturated;
                let base_bw = self.btlbw_kbps.max(10_000) as f64;
                let gain = if congested { 0.90 } else { 1.20 };
                let mut paced = (base_bw * gain).round() as u32;
                if !congested {
                    let tgt_pace = (self.target_bitrate_kbps * 1.18).round() as u32;
                    paced = paced.max(tgt_pace);
                }
                (paced.clamp(10_000, MAX_PACING_KBPS), 24 * 1024)
            }
        }
    }

    /// Host C-ABI v4 congestion sample tick → unified 3-zone continuous controller:
    /// 1. Clean Acceleration (2nd-order S-curve ramp to 1000 Mbps)
    /// 2. Cruise Deadband (hold rock steady on benign micro-jitter)
    /// 3. Proportional Brake (smooth deceleration proportional to queue overshoot & loss)
    pub fn on_host_sample(&mut self, sample: CongestionSampleV1) -> CongestionFeedbackV1 {
        self.samples_seen = self.samples_seen.saturating_add(1);
        let now = Instant::now();

        // Tick-rate-aware `dt_s` so 1 Hz legacy hosts and 4-5 Hz (200-250ms) v0.6.8 hosts
        // produce identical per-second EWMA, slope (ms/s), ramp, and brake dynamics.
        let dt_s = if sample.elapsed_ms > 0 {
            (sample.elapsed_ms as f64 / 1000.0).clamp(0.15, 2.0)
        } else if let Some(prev) = self.last_sample_at {
            let elapsed = now.saturating_duration_since(prev);
            if elapsed >= Duration::from_millis(50) {
                elapsed.as_secs_f64().clamp(0.15, 2.0)
            } else {
                1.0
            }
        } else {
            1.0
        };
        self.last_sample_at = Some(now);

        // Seed RTT estimator from host `TestDelay` only before `PulseEngine` has SACK/PONG samples.
        if sample.rtt_ms > 0 && self.rtt_window.is_empty() {
            self.on_rtt_sample_us(sample.rtt_ms.saturating_mul(1000), now);
        }
        // Preserve `PulseEngine`'s real retransmit `loss_permille` when KCP counters are 0.
        if sample.loss_permille > 0 || sample.acked_bytes > 0 {
            self.loss_permille = (self.loss_permille * 2 + sample.loss_permille) / 3;
        }
        let effective_loss = self.loss_permille.max(sample.loss_permille);

        let link_class = self.link_class();
        let is_lan = link_class != LinkClass::Wan;
        let floor_kbps = if is_lan && effective_loss < 100 {
            LAN_FLOOR_BITRATE_KBPS as f64
        } else {
            MIN_BITRATE_KBPS as f64
        };

        // 1. Compute de-biased real physical queueing delay `raw_q_ms` & slope `dQ/dt` (ms/s).
        let host_q_ms = if sample.min_rtt_ms > 0 {
            sample.rtt_ms.saturating_sub(sample.min_rtt_ms) as f64
        } else {
            sample
                .rtt_ms
                .saturating_sub((self.rtprop_us / 1000).max(1)) as f64
        };
        let raw_q_ms = if self.rtt_window.is_empty() {
            host_q_ms
        } else {
            self.estimated_queue_ms()
        };

        let prev_ewma = self.queue_ewma_ms;
        if self.samples_seen == 1 {
            self.queue_ewma_ms = raw_q_ms;
            self.queue_slope_ms = 0.0;
        } else {
            // Asymmetric time-normalized EWMA: smooth rise (0.35/s) rejects blips, while fast
            // drain (0.65/s) clears stale 200ms blackout history in ~3s once real queue drops!
            let base_alpha = if raw_q_ms < self.queue_ewma_ms { 0.65_f64 } else { 0.35_f64 };
            let alpha = 1.0 - (1.0 - base_alpha).powf(dt_s);
            self.queue_ewma_ms = self.queue_ewma_ms * (1.0 - alpha) + raw_q_ms * alpha;
            let inst_slope = (raw_q_ms - prev_ewma) / dt_s;
            let slope_alpha = 1.0 - (1.0 - 0.40_f64).powf(dt_s);
            self.queue_slope_ms = self.queue_slope_ms * (1.0 - slope_alpha) + inst_slope * slope_alpha;
        }

        // Fast-forget stale Wi-Fi valley samples once the link is clean for >= 5s.
        if raw_q_ms < 8.0 && effective_loss == 0 {
            self.clean_recovery_sec += dt_s;
            if self.clean_recovery_sec >= 5.0 {
                self.fast_forget_bw_valleys(now);
            }
        } else {
            self.clean_recovery_sec = 0.0;
        }

        let in_hold = self.hold_until.map(|u| now < u).unwrap_or(false);
        let is_wifi = matches!(link_class, LinkClass::WiFi | LinkClass::WiFiStrong);

        // Live inflight saturation check.
        let effective_inflight = (sample.inflight_bytes as usize).max(self.live_inflight_bytes);
        let inflight_cap = self.inflight_cap_bytes().max(1);
        let inflight_pct = (effective_inflight * 100) / inflight_cap;
        let inflight_saturated = inflight_pct >= 80;
        let link_saturated = !self.bw_window.is_empty()
            && inflight_saturated
            && (raw_q_ms >= 15.0
                || (sample.current_bitrate_kbps > 10_000
                    && (sample.current_bitrate_kbps as u64) * 100
                        > (self.btlbw_kbps as u64) * 110));

        // Regime-appropriate queueing zone boundaries (de-biased physical queue ms):
        // - `cruise_low_ms`: below this -> Clean Acceleration Zone
        // - `cruise_low_ms .. brake_low_ms`: Cruise Deadband (hold steady, zero stutter!)
        // - `>= brake_low_ms`: Proportional Soft Brake
        // - `>= brake_severe_ms`: Proportional Hard Brake
        let (cruise_low_ms, brake_low_ms, brake_severe_ms) = match link_class {
            LinkClass::Wired => (10.0, 30.0, 120.0),
            LinkClass::WiFiStrong => (9.0, 22.0, 85.0),
            LinkClass::WiFi => (8.0, 20.0, 80.0),
            LinkClass::Wan => (9.0, 24.0, 110.0),
        };

        // macOS AWDL / idle Wi-Fi scan guard: tiny inflight (<35% cap) + <2% loss is NOT congestion.
        let wifi_idle_awdl = is_wifi && effective_loss < 20 && inflight_pct < 35;

        let severe_overload = effective_loss >= 40
            || raw_q_ms >= brake_severe_ms
            || (self.queue_ewma_ms >= brake_severe_ms * 0.80 && self.queue_slope_ms > 5.0);
        let mild_overload = effective_loss >= 15
            || self.queue_ewma_ms >= brake_low_ms
            || (raw_q_ms >= brake_low_ms && self.queue_slope_ms > 3.0)
            || link_saturated;

        let mut braked_severe = false;
        let mut braked_mild = false;

        // Snap-Anchor ("虚高归实"): strip untested virtual headroom (e.g. 1000M target
        // colliding with a real 40-50M weak-Wi-Fi ceiling) when:
        // 1. Pipe is genuinely throughput-saturated (either `inflight_pct >= 80`, SACK-window
        //    ceiling `effective_inflight >= 750 KB`, or deep loaded queue `raw_q >= 45ms` with
        //    `>= 200 KB` flight) AND `btlbw >= 25 Mbps` (never poisoned by app-limited 4-13M),
        // 2. `target_bitrate_kbps` is genuinely virtual air (`> proven_ceiling * 1.8`), AND
        // 3. Overload persisted for >= 2 ticks (immune to 200ms macOS AWDL scans & single IDR bursts).
        let pipe_full = inflight_pct >= 80
            || effective_inflight >= 750 * 1024
            || (raw_q_ms >= 45.0 && effective_inflight >= 200 * 1024);
        let proven_ceiling = (self.btlbw_kbps.max(self.safe_bw_kbps) as f64) * 1.15;
        let can_snap_virtual = !self.bw_window.is_empty()
            && pipe_full
            && self.btlbw_kbps >= 25_000
            && self.target_bitrate_kbps > proven_ceiling * 1.8;

        // If the real queue has already drained (`raw_q_ms < brake_low_ms`) and flight is light,
        // don't keep hammering `target` down on residual decaying EWMA from an earlier spike.
        let already_drained = raw_q_ms < brake_low_ms && inflight_pct < 35 && effective_loss < 15;

        if severe_overload && !already_drained {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.accel_sec = 0.0;
            if wifi_idle_awdl {
                // Idle AWDL scan spike: gentle -8%/s trim, never crash to 6 Mbps!
                let trim = (0.08 * dt_s).clamp(0.02, 0.08);
                self.target_bitrate_kbps = (self.target_bitrate_kbps * (1.0 - trim)).max(15_000.0);
                self.hold_until = Some(now + Duration::from_millis(1_000));
            } else {
                braked_severe = true;
                // Proportional hard brake (-12%..-25%/s); snap virtual air only on sustained load.
                let overshoot = ((raw_q_ms - brake_low_ms) / (brake_severe_ms - brake_low_ms))
                    .clamp(0.0, 1.5);
                let loss_pen = (effective_loss as f64 / 200.0).clamp(0.0, 0.12);
                let base_brake = (0.12 + 0.08 * overshoot + loss_pen).clamp(0.12, 0.25);
                let brake_frac = (base_brake * dt_s).clamp(0.04, 0.25);
                let snap_now = can_snap_virtual && self.overuse_streak >= 2;
                let effective_base = if snap_now {
                    self.target_bitrate_kbps.min(proven_ceiling.max(floor_kbps))
                } else {
                    self.target_bitrate_kbps
                };
                let mut next = effective_base * (1.0 - brake_frac);
                if snap_now {
                    let measured_guide = (self.btlbw_kbps.max(self.safe_bw_kbps) as f64) * 0.95;
                    let floor_step = effective_base * 0.75;
                    next = next.min(measured_guide.max(floor_step));
                }
                let clamped = next.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                self.target_bitrate_kbps = clamped;
                self.congested_ceiling_kbps = Some(clamped);
                if is_wifi && clamped < 35_000.0 {
                    self.wifi_weak_until = Some(now + Duration::from_secs(20));
                }
                self.hold_until = Some(now + Duration::from_millis(2_000));
            }
        } else if mild_overload && !already_drained {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.accel_sec = 0.0;
            // Real loss (>=1.5%) reacts immediately; 0%-loss queue/inflight rise requires 2 ticks
            // so single IDR frames and 200ms AWDL scans never trigger false starvation loops.
            if effective_loss >= 15 || self.overuse_streak >= 2 {
                if wifi_idle_awdl {
                    // Hold steady on idle Wi-Fi micro-jitter (zero stutter!).
                    self.hold_until = Some(now + Duration::from_millis(800));
                } else {
                    braked_mild = true;
                    // Proportional soft brake (-5%..-14%/s); snap virtual air only on sustained load.
                    let overshoot = ((self.queue_ewma_ms - brake_low_ms)
                        / (brake_severe_ms - brake_low_ms))
                        .clamp(0.0, 1.0);
                    let slope_term = (self.queue_slope_ms / 40.0).clamp(0.0, 0.05);
                    let loss_term = if effective_loss >= 15 { 0.04 } else { 0.0 };
                    let base_brake =
                        (0.05 + 0.07 * overshoot + slope_term + loss_term).clamp(0.05, 0.14);
                    let brake_frac = (base_brake * dt_s).clamp(0.02, 0.14);
                    let snap_now = can_snap_virtual && self.overuse_streak >= 2;
                    let effective_base = if snap_now {
                        self.target_bitrate_kbps.min(proven_ceiling.max(floor_kbps))
                    } else {
                        self.target_bitrate_kbps
                    };
                    let mut next = effective_base * (1.0 - brake_frac);
                    if snap_now {
                        let btl_guide = (self.btlbw_kbps as f64) * 0.96;
                        let floor_step = effective_base * 0.86;
                        next = next.min(btl_guide.max(floor_step));
                    }
                    let clamped = next.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                    self.target_bitrate_kbps = clamped;
                    self.congested_ceiling_kbps = Some(clamped);
                    if is_wifi && clamped < 35_000.0 {
                        self.wifi_weak_until = Some(now + Duration::from_secs(20));
                    }
                    self.hold_until = Some(now + Duration::from_millis(1_200));
                }
            }
        } else {
            self.overuse_streak = 0;
            let in_clean_accel_zone = !in_hold
                && raw_q_ms <= cruise_low_ms
                && self.queue_ewma_ms <= cruise_low_ms + 4.0
                && self.queue_slope_ms <= 2.5
                && effective_loss < 5;

            if in_clean_accel_zone {
                self.accel_sec += dt_s;
                // Smooth time-normalized 2nd-order S-curve acceleration:
                // - Soft asymptotic approach near a recent `congested_ceiling_kbps` prevents
                //   periodic sawtooth wall-hitting on weak Wi-Fi.
                // - Brisk clean ramp on uncongested links (crosses 100M in ~4s, 500-1000M in ~8-9s).
                if let Some(ceil) = self.congested_ceiling_kbps {
                    let near_ceiling = self.target_bitrate_kbps >= ceil * 0.85;
                    let allow_probe = !near_ceiling
                        || (raw_q_ms <= cruise_low_ms * 0.75 && inflight_pct < 50);
                    if allow_probe {
                        let (mul_per_sec, add_per_sec) = if near_ceiling {
                            (1.015_f64, 300.0)
                        } else {
                            (1.06_f64, 1_500.0)
                        };
                        let next =
                            self.target_bitrate_kbps * mul_per_sec.powf(dt_s) + add_per_sec * dt_s;
                        self.target_bitrate_kbps = next.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                    }
                    if ((self.btlbw_kbps as f64) >= ceil * 1.15 && raw_q_ms < 8.0)
                        || self.accel_sec >= 30.0
                    {
                        self.congested_ceiling_kbps = None;
                        // Restart from the gentle S-curve phase instead of jumping to 1.65x.
                        self.accel_sec = 0.0;
                    }
                } else {
                    let (mul_per_sec, add_per_sec) = if self.accel_sec <= 1.5 {
                        (1.18_f64, 4_000.0)
                    } else if self.accel_sec <= 3.5 {
                        (1.32_f64, 8_000.0)
                    } else if self.accel_sec <= 5.5 {
                        (1.48_f64, 15_000.0)
                    } else if self.accel_sec <= 7.5 {
                        (1.60_f64, 25_000.0)
                    } else {
                        (1.65_f64, 40_000.0)
                    };
                    let next =
                        self.target_bitrate_kbps * mul_per_sec.powf(dt_s) + add_per_sec * dt_s;
                    self.target_bitrate_kbps = next.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                }
            } else {
                // Cruise Deadband (benign jitter between `cruise_low_ms` and `brake_low_ms`,
                // or brief post-brake hold): acceleration = 0, hold target rock steady!
                self.accel_sec = (self.accel_sec - dt_s).max(0.0);
            }
        }

        // Refresh link regime classification after controller update.
        self.reclassify(now);

        // Predictive early-warning: signal `ELEVATED` BEFORE hitting the queue wall so the
        // host encoder immediately pauses upward ramps and micro-trims without stutter.
        let weak_wifi_regime = self.is_weak_wifi_regime();
        let weak_predictive_damp = weak_wifi_regime
            && !braked_severe
            && !braked_mild
            && !already_drained
            && !wifi_idle_awdl
            && ((self.queue_ewma_ms >= cruise_low_ms + 2.0 && self.queue_slope_ms >= 4.5)
                || (inflight_pct >= 55 && self.queue_slope_ms >= 3.5));
        if weak_predictive_damp {
            self.accel_sec = 0.0;
            // Gentle feedforward pre-damping (-6%..-8%/s) flattens rising weak-Wi-Fi queues
            // before they reach `brake_low_ms`, never over-cutting below proven safe_bw.
            let slope_boost = ((self.queue_slope_ms - 3.5) / 25.0).clamp(0.0, 0.02);
            let damp_rate = (0.06 + slope_boost).clamp(0.06, 0.08);
            let damp_frac = (damp_rate * dt_s).clamp(0.015, 0.06);
            let safe_floor = if !self.bw_window.is_empty() && self.btlbw_kbps >= 20_000 {
                (self.safe_bw_kbps as f64 * 0.90).max(floor_kbps)
            } else {
                floor_kbps
            };
            let damped = (self.target_bitrate_kbps * (1.0 - damp_frac)).max(safe_floor);
            self.target_bitrate_kbps = damped.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
            self.hold_until = Some(now + Duration::from_millis(1_200));
        }

        let target = (self.target_bitrate_kbps.round() as u32)
            .clamp(floor_kbps as u32, MAX_BITRATE_KBPS);

        let predictive_early_warn = weak_predictive_damp
            || (!braked_severe
                && !braked_mild
                && !already_drained
                && ((self.queue_ewma_ms >= cruise_low_ms && self.queue_slope_ms >= 5.0)
                    || (inflight_pct >= 55 && self.queue_slope_ms >= 3.0)));

        let level = if braked_severe {
            CONGESTION_LEVEL_CONGESTED
        } else if braked_mild || predictive_early_warn || sample.current_bitrate_kbps > target {
            CONGESTION_LEVEL_ELEVATED
        } else {
            CONGESTION_LEVEL_NORMAL
        };

        let (pacing_rate_kbps, max_burst_bytes) = self.pacing_params();
        let drop_video_after_ms = match level {
            CONGESTION_LEVEL_CONGESTED => 60,
            CONGESTION_LEVEL_ELEVATED => 85,
            _ => 120,
        };
        CongestionFeedbackV1 {
            target_bitrate_kbps: target,
            pacing_rate_kbps,
            max_burst_bytes,
            drop_video_after_ms,
            congestion_level: level,
        }
    }
}

/// Microsecond-precision token bucket pacer for fresh video fragments only.
pub struct MicroPacer {
    tokens_bytes: f64,
    last_refill: Instant,
}

impl MicroPacer {
    pub fn new() -> Self {
        Self {
            tokens_bytes: 32_768.0,
            last_refill: Instant::now(),
        }
    }

    pub fn delay_for(&mut self, pkt_bytes: usize, rate_kbps: u32, max_burst_bytes: u32) -> Duration {
        if rate_kbps == 0 {
            return Duration::ZERO;
        }
        let now = Instant::now();
        let dt = now.duration_since(self.last_refill).as_secs_f64();
        self.last_refill = now;
        let bytes_per_sec = (rate_kbps as f64) * 125.0;
        let cap = (max_burst_bytes.max(4096)) as f64;
        self.tokens_bytes = (self.tokens_bytes + dt * bytes_per_sec).min(cap);
        let needed = pkt_bytes as f64;
        if self.tokens_bytes >= needed {
            self.tokens_bytes -= needed;
            Duration::ZERO
        } else {
            let deficit = needed - self.tokens_bytes;
            Duration::from_secs_f64((deficit / bytes_per_sec).min(0.0015))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_gigabit_wired_ramps_to_1000_mbps() {
        let mut bbr = PulseBbrState::new(20_000);
        let now = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(800, now + Duration::from_millis(i * 10));
        }
        assert_eq!(bbr.link_class(), LinkClass::Wired);
        assert!(bbr.should_bypass_pacer());
        assert_eq!(bbr.inflight_cap_bytes(), 4 * 1024 * 1024);

        let mut last_target = 20_000u32;
        for i in 0..25 {
            let t = now + Duration::from_millis(i * 200);
            bbr.on_probe_rtt_us(850, t);
            bbr.on_delivery_rate_kbps(last_target.min(300_000), t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 1,
                loss_permille: 0,
                current_bitrate_kbps: last_target,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target >= 950_000,
            "clean gigabit/2.5G wired link should ramp to 1000 Mbps, got {last_target} kbps"
        );
    }

    #[test]
    fn strong_wifi_breaks_60m_lock_and_ignores_delayed_ack_bias() {
        let mut bbr = PulseBbrState::new(18_000);
        let t0 = Instant::now();
        // Real strong Wi-Fi from live log: pure probe RTT = 3.0ms, SACK RTT = 10-12ms
        // (due to 3ms delayed ACK + Wi-Fi A-MPDU), 0% loss, encoder outputting 25-35 Mbps.
        for i in 0..8 {
            let t = t0 + Duration::from_millis(i * 100);
            bbr.on_probe_rtt_us(3_000, t);
            bbr.on_rtt_sample_us(10_500, t + Duration::from_millis(20));
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFiStrong);
        assert!(bbr.inflight_cap_bytes() >= 512 * 1024);

        let mut last_target = 18_000u32;
        for i in 0..25 {
            let t = t0 + Duration::from_millis(1_000 + i * 250);
            bbr.on_probe_rtt_us(3_200, t);
            // Even when SACK RTT occasionally hits 15ms (delayed ACK + A-MPDU),
            // pure probe RTT stays clean (~3.2ms) -> zero false cliff drop!
            bbr.on_rtt_sample_us(if i % 5 == 0 { 15_500 } else { 10_500 }, t);
            bbr.on_delivery_rate_kbps(28_000, t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 11,
                min_rtt_ms: 3,
                loss_permille: 0,
                inflight_bytes: 40_000,
                current_bitrate_kbps: 28_000,
                ..Default::default()
            });
            assert!(
                fb.target_bitrate_kbps >= last_target,
                "clean strong Wi-Fi must never cliff-drop on SACK delayed-ACK jitter (tick {i}: {} -> {})",
                last_target,
                fb.target_bitrate_kbps
            );
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target >= 300_000,
            "uncongested strong Wi-Fi must break 60M deadlock and climb >= 300 Mbps, got {last_target} kbps"
        );
    }

    #[test]
    fn weak_wifi_proportional_brake_settles_without_cliff_drop() {
        let mut bbr = PulseBbrState::new(60_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(3_500, t0 + Duration::from_millis(i * 100));
        }
        bbr.target_bitrate_kbps = 60_000.0;
        // Near-capacity mild overload (real btlbw ~55 Mbps, target 60 Mbps): probe RTT rises to 32ms.
        for i in 0..6 {
            let t = t0 + Duration::from_millis(1_000 + i * 100);
            bbr.on_probe_rtt_us(32_000, t);
            bbr.on_delivery_rate_kbps(55_000, t);
        }
        let inflight = (bbr.inflight_cap_bytes() * 85 / 100) as u32;
        let fb1 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 35,
            min_rtt_ms: 4,
            loss_permille: 0,
            inflight_bytes: inflight,
            current_bitrate_kbps: 60_000,
            ..Default::default()
        });
        let fb2 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 35,
            min_rtt_ms: 4,
            loss_permille: 0,
            inflight_bytes: inflight,
            current_bitrate_kbps: fb1.target_bitrate_kbps,
            ..Default::default()
        });
        // Proportional soft brake: trims smoothly without cliff-dropping straight to 6 Mbps!
        assert!(
            fb2.target_bitrate_kbps < 60_000 && fb2.target_bitrate_kbps >= 45_000,
            "mild near-capacity overload should softly decelerate (not cliff to 6-20M), got {} kbps",
            fb2.target_bitrate_kbps
        );
    }

    #[test]
    fn weak_wifi_snaps_virtual_1000m_headroom_to_real_btlbw_on_saturation() {
        let mut bbr = PulseBbrState::new(25_000);
        let t0 = Instant::now();
        // Weak Wi-Fi idle/app-limited ramp: target reaches 1000 Mbps while encoder only sends ~9 Mbps.
        for i in 0..8 {
            bbr.on_probe_rtt_us(7_000, t0 + Duration::from_millis(i * 100));
        }
        bbr.target_bitrate_kbps = 1_000_000.0;
        // Encoder ramps to ~90 Mbps and hits weak Wi-Fi's real 39 Mbps ceiling:
        // probe RTT spikes to 34ms (pq=27ms) and inflight hits 100% of cap.
        for i in 0..6 {
            let t = t0 + Duration::from_millis(1_000 + i * 100);
            bbr.on_probe_rtt_us(34_000, t);
            bbr.on_delivery_rate_kbps(39_000, t);
        }
        let cap = bbr.inflight_cap_bytes();
        bbr.live_inflight_bytes = cap;
        // Two consecutive saturated ticks confirm real weak-Wi-Fi ceiling (immune to 1-tick AWDL).
        let _fb1 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 53,
            min_rtt_ms: 7,
            loss_permille: 0,
            inflight_bytes: cap as u32,
            current_bitrate_kbps: 90_000,
            ..Default::default()
        });
        let fb2 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 53,
            min_rtt_ms: 7,
            loss_permille: 0,
            inflight_bytes: cap as u32,
            current_bitrate_kbps: 90_000,
            ..Default::default()
        });
        assert!(
            fb2.target_bitrate_kbps <= 45_000 && fb2.target_bitrate_kbps >= 32_000,
            "virtual 1000M headroom must snap within 2 ticks to real ~39M weak-Wi-Fi ceiling (no 33s lag), got {} kbps",
            fb2.target_bitrate_kbps
        );
        assert!(
            fb2.pacing_rate_kbps <= 45_000,
            "pacer must clamp to real btlbw on saturation instead of overspraying 1000M, got {} kbps",
            fb2.pacing_rate_kbps
        );
    }

    #[test]
    fn wifi_awdl_spike_at_low_app_limited_btlbw_never_snaps_to_6m() {
        let mut bbr = PulseBbrState::new(25_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(3_000, t0 + Duration::from_millis(i * 100));
        }
        bbr.target_bitrate_kbps = 129_587.0;
        // Reproduces v1.7.2 weak-Wi-Fi t=7s: idle desktop (btlbw=4 Mbps) hits a 244ms AWDL scan.
        for i in 0..4 {
            let t = t0 + Duration::from_millis(1_000 + i * 50);
            bbr.on_probe_rtt_us(60_000, t);
            bbr.on_delivery_rate_kbps(4_000, t);
        }
        bbr.live_inflight_bytes = 85_000;
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 246,
            min_rtt_ms: 3,
            loss_permille: 0,
            inflight_bytes: 85_000,
            current_bitrate_kbps: 4_000,
            ..Default::default()
        });
        assert!(
            fb.target_bitrate_kbps >= 95_000,
            "app-limited 4 Mbps btlbw during AWDL spike must NEVER snap target down to 6M, got {} kbps",
            fb.target_bitrate_kbps
        );
        assert!(
            fb.pacing_rate_kbps >= 24_000,
            "pacer must never starve down to 12M on low-rate Wi-Fi, got {} kbps",
            fb.pacing_rate_kbps
        );
    }

    #[test]
    fn stable_fiber_wan_ramps_above_100_mbps_and_scales_bdp_window() {
        let mut bbr = PulseBbrState::new(20_000);
        let t0 = Instant::now();
        // Cross-network stable 35ms fiber WAN (0% loss, steady 35-36ms probe RTT).
        for i in 0..8 {
            bbr.on_probe_rtt_us(35_000, t0 + Duration::from_millis(i * 100));
        }
        assert_eq!(bbr.link_class(), LinkClass::Wan);
        assert!(bbr.supports_ext_sack());
        assert_eq!(bbr.max_sack_span(true), 512);

        let mut last_target = 20_000u32;
        for i in 0..16 {
            let t = t0 + Duration::from_millis(1_000 + i * 250);
            bbr.on_probe_rtt_us(36_000, t);
            bbr.on_delivery_rate_kbps(last_target.min(100_000), t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 36,
                min_rtt_ms: 35,
                loss_permille: 0,
                inflight_bytes: 200_000,
                current_bitrate_kbps: last_target.min(100_000),
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target >= 150_000,
            "stable 35ms fiber WAN must ramp freely above 150 Mbps, got {last_target} kbps"
        );
        assert!(
            bbr.inflight_cap_bytes() >= 512 * 1024,
            "high-BDP fiber WAN must expand inflight_cap >= 512 KB, got {}",
            bbr.inflight_cap_bytes()
        );
    }

    #[test]
    fn wifi_idle_awdl_spike_never_crashes_target_to_6m() {
        let mut bbr = PulseBbrState::new(60_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(3_000, t0 + Duration::from_millis(i * 100));
        }
        bbr.target_bitrate_kbps = 60_000.0;
        // Sudden 120ms macOS AWDL scan pause with tiny 1 KB inflight and 0% loss.
        for i in 0..4 {
            bbr.on_probe_rtt_us(120_000, t0 + Duration::from_millis(1_000 + i * 50));
        }
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 120,
            min_rtt_ms: 3,
            loss_permille: 0,
            inflight_bytes: 1_024,
            current_bitrate_kbps: 20_000,
            ..Default::default()
        });
        assert!(
            fb.target_bitrate_kbps >= 50_000,
            "idle AWDL scan with tiny inflight must not crash 60M target, got {} kbps",
            fb.target_bitrate_kbps
        );
    }

    #[test]
    fn cruise_deadband_holds_steady_on_benign_14ms_jitter() {
        let mut bbr = PulseBbrState::new(80_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(3_000, t0 + Duration::from_millis(i * 100));
        }
        bbr.target_bitrate_kbps = 80_000.0;
        // Benign 14ms queue jitter (between 9ms cruise_low and 22ms brake_low), 0% loss.
        for i in 0..6 {
            let t = t0 + Duration::from_millis(1_000 + i * 100);
            bbr.on_probe_rtt_us(17_000, t);
            bbr.on_delivery_rate_kbps(30_000, t);
        }
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 17,
            min_rtt_ms: 3,
            loss_permille: 0,
            inflight_bytes: 60_000,
            current_bitrate_kbps: 30_000,
            ..Default::default()
        });
        assert_eq!(
            fb.target_bitrate_kbps, 80_000,
            "benign 14ms jitter should hold steady in cruise deadband, got {} kbps",
            fb.target_bitrate_kbps
        );
    }

    #[test]
    fn high_frequency_250ms_ticks_match_1hz_ramp_budget() {
        let mut bbr_1hz = PulseBbrState::new(20_000);
        let mut bbr_4hz = PulseBbrState::new(20_000);
        let t0 = Instant::now();
        for i in 0..8 {
            let t = t0 + Duration::from_millis(i * 10);
            bbr_1hz.on_probe_rtt_us(800, t);
            bbr_4hz.on_probe_rtt_us(800, t);
        }
        // Simulate 4 seconds of clean wired ramp: 4 ticks @ 1000ms vs 16 ticks @ 250ms.
        let mut tgt_1hz = 20_000;
        for _ in 0..4 {
            let fb = bbr_1hz.on_host_sample(CongestionSampleV1 {
                rtt_ms: 1,
                min_rtt_ms: 1,
                elapsed_ms: 1000,
                current_bitrate_kbps: tgt_1hz,
                ..Default::default()
            });
            tgt_1hz = fb.target_bitrate_kbps;
        }
        let mut tgt_4hz = 20_000;
        for _ in 0..16 {
            let fb = bbr_4hz.on_host_sample(CongestionSampleV1 {
                rtt_ms: 1,
                min_rtt_ms: 1,
                elapsed_ms: 250,
                current_bitrate_kbps: tgt_4hz,
                ..Default::default()
            });
            tgt_4hz = fb.target_bitrate_kbps;
        }
        let ratio = tgt_4hz as f64 / tgt_1hz as f64;
        assert!(
            (0.70..=1.40).contains(&ratio),
            "4Hz (250ms) ramp ({tgt_4hz} kbps) must stay time-consistent with 1Hz ({tgt_1hz} kbps), ratio={ratio:.2}"
        );
    }

    #[test]
    fn predictive_early_warning_emits_elevated_before_queue_wall() {
        let mut bbr = PulseBbrState::new(80_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(3_000, t0 + Duration::from_millis(i * 50));
        }
        bbr.target_bitrate_kbps = 80_000.0;
        // Baseline clean tick at 3ms probe RTT.
        let fb0 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 3,
            min_rtt_ms: 3,
            elapsed_ms: 250,
            inflight_bytes: 40_000,
            current_bitrate_kbps: 50_000,
            ..Default::default()
        });
        // Queue starts climbing fast (3ms -> 15ms, still well below 22ms brake_low) with 60% inflight.
        for i in 0..4 {
            bbr.on_probe_rtt_us(15_000, t0 + Duration::from_millis(500 + i * 20));
        }
        let inflight = (bbr.inflight_cap_bytes() * 60 / 100) as u32;
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 15,
            min_rtt_ms: 3,
            elapsed_ms: 250,
            inflight_bytes: inflight,
            current_bitrate_kbps: 50_000,
            ..Default::default()
        });
        assert_eq!(
            fb.congestion_level,
            CONGESTION_LEVEL_ELEVATED,
            "rapid queue slope + >=55% inflight must emit predictive ELEVATED before brake_low"
        );
        assert_eq!(
            fb.target_bitrate_kbps, fb0.target_bitrate_kbps,
            "predictive early warning must hold target steady without crashing bitrate"
        );
    }

    #[test]
    fn weak_wifi_predictive_feedforward_pre_damps_before_queue_wall() {
        let mut bbr = PulseBbrState::new(50_000);
        let t0 = Instant::now();
        // Weak Wi-Fi baseline (~9ms RTprop -> LinkClass::WiFi).
        for i in 0..8 {
            let t = t0 + Duration::from_millis(i * 100);
            bbr.on_probe_rtt_us(9_000, t);
            bbr.on_delivery_rate_kbps(42_000, t);
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        assert!(bbr.is_weak_wifi_regime());
        bbr.target_bitrate_kbps = 50_000.0;

        // Clean baseline tick.
        let fb0 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 9,
            min_rtt_ms: 9,
            elapsed_ms: 250,
            inflight_bytes: 40_000,
            current_bitrate_kbps: 42_000,
            ..Default::default()
        });
        // Queue starts climbing (9ms -> 21ms, raw_q=12ms < 20ms brake_low) with 55% inflight.
        for i in 0..4 {
            bbr.on_probe_rtt_us(21_000, t0 + Duration::from_millis(900 + i * 25));
        }
        let inflight = (bbr.inflight_cap_bytes() * 60 / 100) as u32;
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 21,
            min_rtt_ms: 9,
            elapsed_ms: 250,
            inflight_bytes: inflight,
            current_bitrate_kbps: 42_000,
            ..Default::default()
        });
        assert_eq!(
            fb.congestion_level,
            CONGESTION_LEVEL_ELEVATED,
            "weak Wi-Fi rising queue + >=55% inflight must emit predictive ELEVATED"
        );
        assert!(
            fb.target_bitrate_kbps < fb0.target_bitrate_kbps
                && fb.target_bitrate_kbps >= 45_000,
            "weak Wi-Fi predictive feedforward must gently pre-damp target without crashing, got {} -> {}",
            fb0.target_bitrate_kbps,
            fb.target_bitrate_kbps
        );
        assert_eq!(
            fb.max_burst_bytes,
            24 * 1024,
            "weak Wi-Fi rising queue must tighten pacer burst to 24 KB without fragmenting frames"
        );
    }

    #[test]
    fn weak_wifi_soft_ceiling_approach_prevents_sawtooth_overshoot() {
        let mut bbr = PulseBbrState::new(45_000);
        let t0 = Instant::now();
        for i in 0..8 {
            let t = t0 + Duration::from_millis(i * 100);
            bbr.on_probe_rtt_us(8_000, t);
            bbr.on_delivery_rate_kbps(44_000, t);
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        bbr.target_bitrate_kbps = 42_000.0;
        bbr.congested_ceiling_kbps = Some(45_000.0);

        // 4 seconds (16 x 250ms) of clean cruising near the 45 Mbps ceiling.
        let mut last_target = 42_000u32;
        for _ in 0..16 {
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 8,
                min_rtt_ms: 8,
                elapsed_ms: 250,
                inflight_bytes: 30_000,
                current_bitrate_kbps: 40_000,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target > 42_000 && last_target <= 47_500,
            "near-ceiling weak Wi-Fi must probe gently without sawtooth overshoot, got {last_target} kbps"
        );
    }

    #[test]
    fn weak_wifi_sack_burst_blends_at_12ms_while_strong_wifi_stays_25ms() {
        let mut weak = PulseBbrState::new(40_000);
        let mut strong = PulseBbrState::new(80_000);
        let t0 = Instant::now();
        for i in 0..8 {
            let t = t0 + Duration::from_millis(i * 100);
            weak.on_probe_rtt_us(9_000, t);
            strong.on_probe_rtt_us(3_000, t);
        }
        assert_eq!(weak.link_class(), LinkClass::WiFi);
        assert_eq!(strong.link_class(), LinkClass::WiFiStrong);

        // Simulate a +18ms SACK burst between pings (after ack_bias: ~15-16ms > 12ms, < 25ms).
        weak.srtt_us = 35_000;
        weak.rtprop_us = 9_000;
        strong.srtt_us = 27_000;
        strong.rtprop_us = 3_000;

        assert!(
            weak.estimated_queue_ms() >= 8.0,
            "weak Wi-Fi must blend +18ms SACK burst immediately, got {:.1}ms",
            weak.estimated_queue_ms()
        );
        assert!(
            strong.estimated_queue_ms() < 1.0,
            "clean strong Wi-Fi must keep +25ms threshold and ignore benign SACK jitter, got {:.1}ms",
            strong.estimated_queue_ms()
        );
    }
}
