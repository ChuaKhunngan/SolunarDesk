//! BBRv3-inspired explicit `RTprop` + `BtlBw` + Anti-Burst Token Bucket Pacer
//! and Age-of-Information (AoI) Congestion Controller for Solunar Pulse.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use solunar_protocol::plugin_abi::{
    CongestionFeedbackV1, CongestionSampleV1, CONGESTION_LEVEL_CONGESTED,
    CONGESTION_LEVEL_ELEVATED, CONGESTION_LEVEL_NORMAL,
};

const MIN_BITRATE_KBPS: u32 = 1_500;
const LAN_FLOOR_BITRATE_KBPS: u32 = 6_000;
const MAX_BITRATE_KBPS: u32 = 500_000;
/// Wire pacing ceiling (allows 500 Mbps video payload + SLNP/UDP headers without self-throttling).
const MAX_PACING_KBPS: u32 = 850_000;

/// Real-time physical link regime classifier (`Solunar Pulse v1.5`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkClass {
    /// `<1.5ms` RTprop, low jitter, `0%` loss (Gigabit / 2.5G wired LAN or loopback).
    Wired,
    /// `<=6ms` RTprop, low median RTT (`<=16ms`), `<0.5%` loss, uncongested
    /// (Strong Wi-Fi 6/6E or Wired Host + Strong Wi-Fi Client).
    WiFiStrong,
    /// `2..25ms` RTprop conservative wireless regime (Weak / congested / jittery Dual-Wi-Fi).
    WiFi,
    /// `>=25ms` RTprop (Metro / Cross-Border / Weak WAN).
    Wan,
}

/// Windowed min/max filter for BBRv3 `RTprop` (min RTT) and `BtlBw` (max delivery rate).
pub struct PulseBbrState {
    rtt_window: VecDeque<(Instant, u32)>,
    /// Pure physical-link RTT samples from unpaced, uncoalesced `PKT_HELLO_ACK` / `PKT_PONG`
    /// probes (isolated from pacer queue + delayed-ACK inflation in `PKT_ACK` SACK echoes).
    probe_rtt_window: VecDeque<(Instant, u32)>,
    bw_window: VecDeque<(Instant, u32)>,
    pub rtprop_us: u32,
    pub srtt_us: u32,
    pub rttvar_us: u32,
    /// 85th-percentile peak delivery rate (used for transport pacing & IDR burst drain).
    pub btlbw_kbps: u32,
    /// Most recent receiver-reported delivery rate (distinguishes clean ramp from link saturation).
    pub last_rx_kbps: u32,
    /// 50th-percentile (median) sustained delivery rate (rejects both burst spikes and AWDL pause valleys).
    pub safe_bw_kbps: u32,
    pub loss_permille: u32,
    /// Live transport-layer primary-lane inflight bytes updated by `PulseEngine`.
    pub live_inflight_bytes: usize,
    pub target_bitrate_kbps: f64,
    /// Latched real link ceiling when queue growth or loss proves the link is saturated.
    /// `None` while the link is clean & app-limited, allowing smooth climb up to the UI cap.
    pub congested_ceiling_kbps: Option<f64>,
    /// Stateful active link regime with asymmetric hysteresis (prevents per-packet flapping).
    active_class: LinkClass,
    /// Cooldown keeping narrow/congested Wi-Fi in conservative `LinkClass::WiFi` for 30s
    /// after latching a `< 35 Mbps` ceiling, preventing 2-second `WiFiStrong <-> WiFi` sawtooth.
    wifi_weak_until: Option<Instant>,
    overuse_streak: u8,
    clean_streak: u8,
    clean_recovery_ticks: u8,
    samples_seen: u64,
    probe_epoch: Instant,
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
            btlbw_kbps: init.clamp(15_000, 45_000),
            last_rx_kbps: init.clamp(15_000, 45_000),
            safe_bw_kbps: init.clamp(12_000, 20_000),
            loss_permille: 0,
            live_inflight_bytes: 0,
            target_bitrate_kbps: init.clamp(MIN_BITRATE_KBPS, 25_000) as f64,
            congested_ceiling_kbps: None,
            active_class: LinkClass::WiFi,
            wifi_weak_until: None,
            overuse_streak: 0,
            clean_streak: 0,
            clean_recovery_ticks: 0,
            samples_seen: 0,
            probe_epoch: Instant::now(),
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

    /// True when the active regime benefits from 1024-bit Extended SACK (`Wired` or `WiFiStrong`).
    pub fn supports_ext_sack(&self) -> bool {
        matches!(self.active_class, LinkClass::Wired | LinkClass::WiFiStrong)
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

    /// Fast-forget stale valley samples older than `1.5s` once the link has been clean
    /// (`queue < 10ms` and `0%` loss) for `>= 1.0s`, so Wi-Fi dips recover in ~1s instead of 5s.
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
    /// - `Wired` + extended 1024-bit SACK negotiated: `960` pkts (~1.3 MB flight, unlocks 500+ Mbps!).
    /// - `WiFiStrong` + extended 1024-bit SACK negotiated: `512` pkts (~700 KB flight, unlocks 80-200+ Mbps!).
    /// - `WiFi` / `Wan` / v0.6.0 peer: `240` pkts (256-bit SACK bitmap).
    pub fn max_sack_span(&self, ext_sack_negotiated: bool) -> u32 {
        if !ext_sack_negotiated {
            return 240;
        }
        match self.link_class() {
            LinkClass::Wired => 960,
            LinkClass::WiFiStrong => 512,
            LinkClass::WiFi | LinkClass::Wan => 240,
        }
    }

    /// Dynamic ACK coalescing cadence `(max_unacked_pkts, max_delay)`:
    /// - `Wired`: `(16 pkts, 2ms)` for rapid window advance at 500+ Mbps.
    /// - `WiFiStrong`: `(16 pkts, 3ms)` cuts delayed-ACK RTT inflation on clean strong Wi-Fi.
    /// - `WiFi`: `(16 pkts, 5ms)` A-MPDU friendly while keeping bounded weak Wi-Fi inflight fed.
    /// - `Wan`: `(16 pkts, 6ms)` responsive cross-border feedback.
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
    /// Uses 75th-percentile (instead of raw max) to reject Wi-Fi AWDL burst-dump spikes!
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
    /// Only back off `btlbw_kbps` when loss is accompanied by real queue growth (`srtt > rtprop + 25ms`)
    /// or extreme collapse (`>= 15%`), so random 1–10% WAN/wireless loss never starves throughput!
    pub fn on_loss_update(&mut self, loss_permille: u32) {
        self.loss_permille = (self.loss_permille + loss_permille) / 2;
        let queue_us = self.srtt_us.saturating_sub(self.rtprop_us);
        if (loss_permille >= 25 && queue_us >= 25_000) || loss_permille >= 150 {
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

    /// Adaptive RTO in microseconds: >= 260ms floor on Wi-Fi absorbs 200-250ms macOS AWDL
    /// off-channel scan pauses without triggering spurious TLP/RTO retransmit storms
    /// (real drops on Wi-Fi are already recovered in 3-8ms by surgical PKT_NACK + SACK
    /// fast-retransmit); Wired/WAN keep the 180ms floor.
    pub fn rto_us(&self) -> u32 {
        let base = self
            .srtt_us
            .saturating_add(self.rttvar_us.saturating_mul(4))
            .max(self.srtt_us.saturating_mul(2));
        let min_rto = if self.is_wifi() {
            260_000
        } else {
            180_000
        };
        base.clamp(min_rto, 600_000)
    }

    /// Loss-adaptive RLNC FEC coding parameters `(group_k, parity_m)`:
    /// - LAN/Wi-Fi (`rtprop < 25ms`): 1-RTT surgical NACK recovers drops in 3–8ms (< 1 frame),
    ///   so keep `M=0` unless sustained loss >= 2.5% to avoid wasting half-duplex Wi-Fi airtime!
    /// - WAN (`rtprop >= 25ms`) or sustained heavy loss: proactive `K=10, M=1` (0-RTT single-drop fix)
    /// - Heavy WAN loss (`>= 3.5%`): `K=5, M=2` (recovers 2 simultaneous drops at 0-RTT)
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
    /// (falling back to `rtt_window` when no probes have arrived yet, e.g. unit tests)
    /// with asymmetric hysteresis and weak-Wi-Fi cooldown to prevent regime flapping.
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

        // 2. Wired Gigabit / 2.5G LAN (pure probe RTT + asymmetric hysteresis):
        // - Enter: min < 1.5ms, median < 1.8ms, P90 < 2.5ms, loss <= 0.2%.
        // - Stay:  min < 2.5ms, median < 3.5ms, loss < 1.5% (immune to OS blips & micro-burst retx).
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

        // 3. Strong Wi-Fi / Wired+Wi-Fi vs Conservative Weak Wi-Fi:
        let queue_ms = self.srtt_us.saturating_sub(self.rtprop_us) / 1000;
        // Clear weak-Wi-Fi cooldown early only when clean measured bandwidth proves >= 45 Mbps.
        if self.btlbw_kbps >= 45_000 && queue_ms < 12 && self.loss_permille == 0 {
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

        // - Enter WiFiStrong: min <= 6ms, median <= 12ms, P85 <= 22ms, loss < 0.5%.
        // - Stay WiFiStrong:  min <= 8ms, median <= 18ms, loss < 1.0% (absorbs 1-in-20 AWDL spike).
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

    /// True BBRv3 bounded inflight cap partitioned by physical LinkClass:
    /// - `Wired` Gigabit / 2.5G LAN (`rtprop < 1.5ms`, 0% loss): `2 MB` to sustain 500+ Mbps @ 120Hz.
    /// - `WiFiStrong` (Strong Wi-Fi / Wired+Wi-Fi): `2.5 × BDP` bounded to `256 KB..1 MB`,
    ///   giving 120Hz 4:4:4 IDR/motion frames breathing room without bufferbloat.
    /// - `WiFi` (Weak / congested Dual-Wi-Fi): `2.25 × BDP` bounded to `80 KB..320 KB` so half-duplex
    ///   weak Wi-Fi sustains full physical throughput while capping router queueing at ~15-20ms.
    /// - `Wan`: `2.5 × BDP` bounded to `64 KB..512 KB`.
    pub fn inflight_cap_bytes(&self) -> usize {
        match self.link_class() {
            LinkClass::Wired => 2 * 1024 * 1024,
            LinkClass::WiFiStrong => {
                let bw_bytes_per_sec = (self.btlbw_kbps.max(40_000) as u64) * 125;
                let rtt_us = self.rtprop_us.clamp(8_000, 14_000) as u64;
                let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
                ((bdp * 5) / 2).clamp(256 * 1024, 1024 * 1024) as usize
            }
            LinkClass::WiFi => {
                let bw_bytes_per_sec = (self.btlbw_kbps.max(10_000) as u64) * 125;
                let rtt_us = self.rtprop_us.clamp(10_000, 18_000) as u64;
                let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
                ((bdp * 9) / 4).clamp(80 * 1024, 320 * 1024) as usize
            }
            LinkClass::Wan => {
                let bw_bytes_per_sec = (self.btlbw_kbps.max(10_000) as u64) * 125;
                let rtt_us = self.rtprop_us.max(25_000) as u64;
                let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
                ((bdp * 5) / 2).clamp(64 * 1024, 512 * 1024) as usize
            }
        }
    }

    /// True BBRv3 `ProbeBW` pacing rate (kbps) & burst ceiling (bytes):
    /// - `Wired`: 850 Mbps wire headroom (zero self-throttling at 500 Mbps!).
    /// - `WiFiStrong`: 40 Mbps clean floor, 24 KB burst, 1.25× cruise / 1.38× probe so strong
    ///   Wi-Fi / Wired+Wi-Fi feeds 2.5K 120Hz 4:4:4 IDR bursts effortlessly.
    /// - `WiFi` (Weak Dual-Wi-Fi): 22 Mbps clean floor, 16 KB burst, 1.18× cruise / 1.30× probe.
    /// - `Wan`: 1.20× probe / 1.10× cruise / 0.85× drain.
    pub fn pacing_params(&self) -> (u32, u32) {
        match self.link_class() {
            LinkClass::Wired => (MAX_PACING_KBPS, 64 * 1024),
            LinkClass::WiFiStrong => {
                if self.bw_window.is_empty() {
                    return (60_000, 24 * 1024);
                }
                let queue_us = self.srtt_us.saturating_sub(self.rtprop_us);
                let cycle_ms = self.probe_epoch.elapsed().as_millis() % 1_000;
                let base_bw = self.btlbw_kbps.max(25_000) as f64;
                let gain = if queue_us >= 35_000 || self.loss_permille >= 25 {
                    0.90
                } else if cycle_ms < 200 && queue_us < 18_000 && self.loss_permille < 5 {
                    1.38
                } else {
                    1.25
                };
                let mut paced = (base_bw * gain).round() as u32;
                // Never let clean WiFiStrong pacing lag below target_bitrate_kbps (prevents
                // pacer/encoder inversion when app-limited target climbs ahead of measured btlbw).
                if queue_us < 25_000 && self.loss_permille < 5 {
                    let tgt_pace = (self.target_bitrate_kbps * 1.15).round() as u32;
                    paced = paced.max(tgt_pace);
                }
                let floor = if self.loss_permille < 20 { 50_000 } else { 20_000 };
                (paced.clamp(floor, MAX_PACING_KBPS), 24 * 1024)
            }
            LinkClass::WiFi => {
                if self.bw_window.is_empty() {
                    return (35_000, 16 * 1024);
                }
                let queue_us = self.srtt_us.saturating_sub(self.rtprop_us);
                let cycle_ms = self.probe_epoch.elapsed().as_millis() % 1_000;
                let weak_or_jittery = self.congested_ceiling_kbps.is_some()
                    || self.rttvar_us >= 8_000
                    || self.loss_permille >= 5;
                let base_bw = self.btlbw_kbps.max(10_000) as f64;
                let gain = if queue_us >= 35_000 || self.loss_permille >= 25 {
                    0.90
                } else if cycle_ms < 200 && queue_us < 18_000 && self.loss_permille < 5 {
                    if weak_or_jittery { 1.22 } else { 1.30 }
                } else if weak_or_jittery {
                    1.12
                } else {
                    1.18
                };
                let paced = (base_bw * gain).round() as u32;
                // Keep >= 22 Mbps pacing floor on Wi-Fi unless real packet loss >= 2% so
                // transient AWDL/jitter spikes never choke IDR/motion frames down to 10 Mbps.
                let floor = if self.loss_permille < 20 { 22_000 } else { 12_000 };
                (paced.clamp(floor, MAX_PACING_KBPS), 16 * 1024)
            }
            LinkClass::Wan => {
                if self.bw_window.is_empty() {
                    return (25_000, 12 * 1024);
                }
                let measured = (self.btlbw_kbps as f64).max(6_000.0);
                let queue_us = self.srtt_us.saturating_sub(self.rtprop_us);
                let cycle_ms = self.probe_epoch.elapsed().as_millis() % 1_000;
                let gain = if queue_us >= 35_000 || self.loss_permille >= 150 {
                    0.85
                } else if cycle_ms < 250 && queue_us < 20_000 {
                    1.20
                } else {
                    1.10
                };
                let paced = (measured * gain).round() as u32;
                (paced.clamp(6_000, MAX_PACING_KBPS), 12 * 1024)
            }
        }
    }

    /// Host C-ABI v4 congestion sample tick → emits AoI feedback for the encoder.
    pub fn on_host_sample(&mut self, sample: CongestionSampleV1) -> CongestionFeedbackV1 {
        self.samples_seen = self.samples_seen.saturating_add(1);
        let now = Instant::now();
        // Only feed host `TestDelay` ms into the µs RTT estimator before `PulseEngine`
        // has direct SACK/PONG samples so a 10ms host clamp never corrupts `srtt_us`/`rttvar_us`.
        if sample.rtt_ms > 0 && self.rtt_window.is_empty() {
            self.on_rtt_sample_us(sample.rtt_ms.saturating_mul(1000), now);
        }
        // Preserve `PulseEngine`'s real retransmit `loss_permille` when KCP stats are inactive
        // (`acked_bytes == 0 && loss_permille == 0`), avoiding 1/3 dilution every host tick.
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

        let engine_q_ms = self.srtt_us.saturating_sub(self.rtprop_us) / 1000;
        let host_q_ms = if sample.min_rtt_ms > 0 {
            sample.rtt_ms.saturating_sub(sample.min_rtt_ms)
        } else {
            sample
                .rtt_ms
                .saturating_sub((self.rtprop_us / 1000).max(1))
        };
        // Trust live microsecond SACK/PONG RTT from `PulseEngine` whenever available;
        // never let stale 1Hz application-layer `TestDelay` (`host_q_ms`) override it.
        let queue_delay_ms = if self.rtt_window.is_empty() {
            host_q_ms
        } else {
            engine_q_ms
        };

        // 1-second fast-forget of stale Wi-Fi valley samples once the link is clean.
        if queue_delay_ms < 10 && effective_loss == 0 {
            self.clean_recovery_ticks = self.clean_recovery_ticks.saturating_add(1);
            if self.clean_recovery_ticks >= 5 {
                self.fast_forget_bw_valleys(now);
            }
        } else {
            self.clean_recovery_ticks = 0;
        }

        let in_hold = self.hold_until.map(|u| now < u).unwrap_or(false);

        // Measured delivery ceiling is ONLY meaningful when the link actually shows
        // queue growth or packet loss (otherwise the sender is app-limited by the encoder
        // and `safe_bw_kbps` merely reflects our own previous cap!).
        let measured_safe_kbps = if !self.bw_window.is_empty() {
            ((self.safe_bw_kbps as f64) * 0.90).clamp(floor_kbps, MAX_BITRATE_KBPS as f64)
        } else {
            20_000.0
        };

        // Pacer / link-saturation detector using live `PulseEngine` inflight bytes
        // (even when host C-ABI passes `inflight_bytes: 0`).
        let effective_inflight = (sample.inflight_bytes as usize).max(self.live_inflight_bytes);
        let inflight_cap = self.inflight_cap_bytes().max(1);
        let inflight_saturated = effective_inflight * 100 >= inflight_cap * 75;
        let link_saturated = !self.bw_window.is_empty()
            && inflight_saturated
            && (queue_delay_ms >= 20
                || (sample.current_bitrate_kbps > 10_000
                    && (sample.current_bitrate_kbps as u64) * 100
                        > (self.btlbw_kbps as u64) * 105));

        // Regime-specific congestion thresholds:
        // - `WiFi`: mild at 28ms queue, severe at 100ms (absorbs normal 12-20ms half-duplex
        //   A-MPDU queueing while still clamping before 35-40ms bufferbloat).
        // - `Wired`: mild at 40ms, severe at 150ms.
        // - `Wan`: mild at 25ms, severe at 150ms.
        let is_wifi = matches!(link_class, LinkClass::WiFi | LinkClass::WiFiStrong);
        let (mild_queue_ms, severe_queue_ms) = match link_class {
            LinkClass::WiFiStrong => (30, 110),
            LinkClass::WiFi => (28, 100),
            LinkClass::Wired => (40, 150),
            LinkClass::Wan => (25, 150),
        };
        // On VFR desktop streams, an idle screen sends ~1.5-5 Mbps; a macOS AWDL scan
        // can spike RTT to 100-160ms with 0% loss while inflight is tiny. Do NOT mistake
        // an idle AWDL pause for a 6 Mbps physical link ceiling!
        let wifi_idle_awdl = is_wifi
            && effective_loss < 20
            && effective_inflight * 100 < inflight_cap * 50;
        if effective_loss >= 40 || queue_delay_ms >= severe_queue_ms {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            let cap = if wifi_idle_awdl {
                (self.target_bitrate_kbps * 0.88).max(12_000.0)
            } else {
                measured_safe_kbps.min(self.target_bitrate_kbps * 0.80)
            };
            let clamped = cap.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
            self.congested_ceiling_kbps = Some(clamped);
            if is_wifi && clamped < 35_000.0 && !wifi_idle_awdl {
                self.wifi_weak_until = Some(now + Duration::from_secs(30));
            }
            self.target_bitrate_kbps = clamped;
            self.hold_until = Some(now + Duration::from_millis(if wifi_idle_awdl { 1_500 } else { 3_500 }));
        } else if effective_loss >= 20 || queue_delay_ms >= mild_queue_ms || link_saturated {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            // Real packet loss (>=2%) reacts immediately; 0%-loss queue jitter or
            // pacer saturation requires 2 consecutive ticks.
            if effective_loss >= 20 || self.overuse_streak >= 2 {
                let mild_floor = if wifi_idle_awdl {
                    12_000.0
                } else {
                    measured_safe_kbps.max((self.btlbw_kbps as f64) * 0.82)
                };
                let cap = if effective_loss >= 20 {
                    measured_safe_kbps.min(self.target_bitrate_kbps * 0.88)
                } else if link_saturated {
                    mild_floor
                        .min((self.btlbw_kbps as f64) * 0.90)
                        .min(self.target_bitrate_kbps * 0.92)
                } else {
                    mild_floor.min(self.target_bitrate_kbps * 0.90)
                };
                let clamped = cap.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                self.congested_ceiling_kbps = Some(clamped);
                if is_wifi && clamped < 35_000.0 && !wifi_idle_awdl {
                    self.wifi_weak_until = Some(now + Duration::from_secs(30));
                }
                self.target_bitrate_kbps = clamped;
                self.hold_until = Some(now + Duration::from_millis(2_000));
            }
        } else {
            self.overuse_streak = 0;
            self.clean_streak = self.clean_streak.saturating_add(1);
            if in_hold {
                if let Some(ceil) = self.congested_ceiling_kbps {
                    if self.target_bitrate_kbps > ceil {
                        self.target_bitrate_kbps =
                            (self.target_bitrate_kbps * 0.90).max(ceil);
                    }
                }
            } else if self.clean_streak >= 2 && queue_delay_ms < 18 && effective_loss < 5 {
                let next = if self.congested_ceiling_kbps.is_some() {
                    // Gentle re-probe after hold expires so weak Wi-Fi never leaps past
                    // its real ceiling and slams the 80 KB inflight cap again.
                    self.target_bitrate_kbps * 1.04 + 500.0
                } else if link_class == LinkClass::Wired {
                    // Uncongested wired gigabit ramp (+14%/tick -> 25M to 500M in ~4s).
                    self.target_bitrate_kbps * 1.14 + 2_000.0
                } else if link_class == LinkClass::WiFiStrong {
                    // Clean Strong Wi-Fi / Wired+Wi-Fi ramp (+14%/tick + 2.5M).
                    self.target_bitrate_kbps * 1.14 + 2_500.0
                } else {
                    // Clean Weak Wi-Fi / WAN ramp (+10%/tick + 1.2M).
                    self.target_bitrate_kbps * 1.10 + 1_200.0
                };
                self.target_bitrate_kbps = next.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                if self.clean_streak >= 8 {
                    self.congested_ceiling_kbps = None;
                }
            }
        }

        // Refresh regime classification immediately after ceiling/cooldown updates.
        self.reclassify(now);
        let link_class = self.link_class();
        let is_wifi = matches!(link_class, LinkClass::WiFi | LinkClass::WiFiStrong);

        // On Wi-Fi, cap probe headroom against filtered `btlbw_kbps` (never raw `last_rx_kbps`
        // bursts) so competing traffic never overshoots and a manual 500M slider never blind-ramps:
        // - Pipe-loaded (`inflight >= 55%` or `queue >= 15ms`): tight `1.02–1.05 × btlbw_kbps`.
        // - App-limited on `WiFiStrong`: `1.45 × btlbw_kbps` with a `25 Mbps` clean idle floor,
        //   breaking the NVENC 83% × 1.12 = 0.93 < 1.0 self-locking deadlock at 15 Mbps while
        //   keeping static scenes cleanly bounded.
        // - App-limited on conservative `WiFi`: `1.12 × btlbw_kbps` with a `15 Mbps` clean floor.
        if is_wifi && !self.bw_window.is_empty() {
            let inflight_loaded = if link_class == LinkClass::WiFiStrong {
                // On clean strong Wi-Fi (q < 12ms, 0% loss), do not let a single large
                // 120Hz 4:4:4 frame crossing 55% chop target in half; require >= 75%
                // inflight with queue/loss confirmation, or >= 85% inflight.
                (effective_inflight * 100 >= inflight_cap * 75
                    && (queue_delay_ms >= 12 || effective_loss > 0))
                    || effective_inflight * 100 >= inflight_cap * 85
            } else {
                effective_inflight * 100 >= inflight_cap * 55
            };
            let pipe_loaded = inflight_loaded || (queue_delay_ms >= 15 && !wifi_idle_awdl);
            let base_headroom = if pipe_loaded {
                let factor = if queue_delay_ms >= 15 { 1.02 } else { 1.05 };
                let cap = (self.btlbw_kbps as f64) * factor;
                let cap = if inflight_loaded && queue_delay_ms >= 20 {
                    cap.min((self.safe_bw_kbps as f64) * 1.05)
                } else {
                    cap
                };
                cap.max(floor_kbps)
            } else if link_class == LinkClass::WiFiStrong {
                let clean_idle_floor = if self.congested_ceiling_kbps.is_none()
                    && queue_delay_ms < 12
                    && effective_loss == 0
                {
                    60_000.0
                } else {
                    floor_kbps
                };
                ((self.btlbw_kbps as f64) * 2.0).max(clean_idle_floor)
            } else {
                let clean_idle_floor = if self.congested_ceiling_kbps.is_none()
                    && queue_delay_ms < 10
                    && effective_loss == 0
                {
                    15_000.0
                } else {
                    floor_kbps
                };
                ((self.btlbw_kbps as f64) * 1.12).max(clean_idle_floor)
            };
            let probe_headroom = if in_hold {
                self.congested_ceiling_kbps.unwrap_or(base_headroom)
            } else if let Some(ceil) = self.congested_ceiling_kbps {
                base_headroom.min(ceil * 1.08)
            } else {
                base_headroom
            };
            if self.target_bitrate_kbps > probe_headroom {
                self.target_bitrate_kbps = probe_headroom.clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
            }
        }

        let ceiling = if in_hold {
            self.congested_ceiling_kbps.unwrap_or(MAX_BITRATE_KBPS as f64)
        } else {
            MAX_BITRATE_KBPS as f64
        };
        let target = (self.target_bitrate_kbps.round() as u32)
            .clamp(floor_kbps as u32, ceiling as u32);

        // CRITICAL: `video_qos.rs` enforces `target_bitrate_kbps` whenever `level >= ELEVATED`
        // and `target < current_bitrate`. Zero deadband ensures the encoder stays locked at
        // `target` instead of sawtooth-ramping back up toward a 500 Mbps UI slider!
        let level = if effective_loss >= 40 || queue_delay_ms >= severe_queue_ms {
            CONGESTION_LEVEL_CONGESTED
        } else if effective_loss >= 15
            || queue_delay_ms >= mild_queue_ms
            || link_saturated
            || sample.current_bitrate_kbps > target
        {
            CONGESTION_LEVEL_ELEVATED
        } else {
            CONGESTION_LEVEL_NORMAL
        };

        let (pacing_rate_kbps, max_burst_bytes) = self.pacing_params();
        // Tight AoI frame deadline: drop stale frames BEFORE NaCl encryption!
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
            // Do NOT zero `tokens_bytes` when the caller defers sending!
            let deficit = needed - self.tokens_bytes;
            Duration::from_secs_f64((deficit / bytes_per_sec).min(0.0015))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_gigabit_link_ramps_to_500_mbps() {
        let mut bbr = PulseBbrState::new(20_000);
        let now = Instant::now();
        for i in 0..8 {
            bbr.on_rtt_sample_us(1_000, now + Duration::from_millis(i * 10));
        }
        assert_eq!(bbr.link_class(), LinkClass::Wired);
        // Simulate an app-limited sender whose measured delivery matches its current target
        // on a zero-loss, 1ms wired LAN link.
        let mut last_target = 20_000u32;
        for i in 0..35 {
            let t = now + Duration::from_millis(i * 200);
            bbr.on_delivery_rate_kbps(last_target, t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 1,
                loss_permille: 0,
                current_bitrate_kbps: last_target,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target >= 450_000,
            "clean gigabit link should ramp toward 500 Mbps, got {last_target} kbps"
        );
    }

    #[test]
    fn saturated_wifi_latches_safe_cruise_ceiling() {
        let mut bbr = PulseBbrState::new(20_000);
        let now = Instant::now();
        bbr.on_rtt_sample_us(3_000, now);
        bbr.on_delivery_rate_kbps(18_000, now);
        // Trigger real Wi-Fi queue growth (+40ms) and packet loss (2%).
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 43,
            loss_permille: 20,
            current_bitrate_kbps: 22_000,
            ..Default::default()
        });
        assert!(
            fb.target_bitrate_kbps <= 18_000,
            "congested Wi-Fi should latch below 18 Mbps, got {} kbps",
            fb.target_bitrate_kbps
        );
        // During the 5s hold window, target stays latched smoothly.
        let fb2 = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 4,
            loss_permille: 0,
            current_bitrate_kbps: 15_000,
            ..Default::default()
        });
        assert!(
            fb2.target_bitrate_kbps <= 18_000,
            "during Safe Cruise hold, target should stay latched, got {} kbps",
            fb2.target_bitrate_kbps
        );
    }

    #[test]
    fn link_limited_wifi_clamps_below_btlbw_without_loss() {
        let mut bbr = PulseBbrState::new(25_000);
        let now = Instant::now();
        bbr.on_rtt_sample_us(3_500, now);
        // Dual-Wi-Fi link saturates at 50 Mbps with 0% loss and low RTT (pacer-bounded).
        let mut last_target = 25_000u32;
        for i in 0..25 {
            let t = now + Duration::from_millis(i * 200);
            bbr.on_delivery_rate_kbps(last_target.min(50_000), t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 12,
                loss_permille: 0,
                inflight_bytes: bbr.inflight_cap_bytes() as u32,
                current_bitrate_kbps: last_target,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            (35_000..=65_000).contains(&last_target),
            "link-limited 50 Mbps Wi-Fi should cruise near 40-55 Mbps without runaway, got {last_target} kbps"
        );
    }

    #[test]
    fn link_class_and_bw_window_fast_forget() {
        let mut bbr = PulseBbrState::new(25_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_rtt_sample_us(500, t0 + Duration::from_millis(i * 10));
        }
        assert_eq!(bbr.link_class(), LinkClass::Wired);
        assert_eq!(bbr.max_sack_span(true), 960);
        assert_eq!(bbr.max_sack_span(false), 240);
        assert_eq!(bbr.ack_cadence(), (16, Duration::from_millis(2)));

        // Wi-Fi regime + valley dip then clean recovery fast-forget (<1.5s)
        let mut wifi = PulseBbrState::new(25_000);
        wifi.on_rtt_sample_us(4_000, t0);
        assert_eq!(wifi.link_class(), LinkClass::WiFi);
        assert_eq!(wifi.ack_cadence(), (16, Duration::from_millis(5)));
        for i in 0..4 {
            wifi.on_delivery_rate_kbps(9_000, t0 + Duration::from_millis(i * 100));
        }
        let t_recover = t0 + Duration::from_millis(2_000);
        for i in 0..3 {
            wifi.on_delivery_rate_kbps(42_000, t_recover + Duration::from_millis(i * 100));
        }
        wifi.fast_forget_bw_valleys(t_recover + Duration::from_millis(300));
        assert!(
            wifi.safe_bw_kbps >= 40_000,
            "fast_forget should prune stale 9M valleys, got {} kbps",
            wifi.safe_bw_kbps
        );

        let mut wan = PulseBbrState::new(25_000);
        wan.on_rtt_sample_us(45_000, t0);
        assert_eq!(wan.link_class(), LinkClass::Wan);
        assert_eq!(wan.ack_cadence(), (16, Duration::from_millis(6)));
    }

    #[test]
    fn wifi_app_limited_manual_500m_does_not_blind_ramp() {
        let mut bbr = PulseBbrState::new(500_000);
        let t0 = Instant::now();
        bbr.on_rtt_sample_us(3_500, t0);
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        // App-limited 15 Mbps scene on Wi-Fi even with a 500 Mbps UI slider:
        // target must remain headroom-bounded (<= 26 Mbps) and never blind-ramp to 500 Mbps.
        let mut last_target = 25_000u32;
        for i in 0..40 {
            let t = t0 + Duration::from_millis(i * 200);
            bbr.on_delivery_rate_kbps(15_000, t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 6,
                min_rtt_ms: 4,
                loss_permille: 0,
                current_bitrate_kbps: 15_000,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target <= 26_000,
            "app-limited 15M Wi-Fi with 500M cap must not blind-ramp, got {last_target} kbps"
        );
    }

    #[test]
    fn wifi_competing_traffic_does_not_overshoot_btlbw() {
        let mut bbr = PulseBbrState::new(60_000);
        let t0 = Instant::now();
        bbr.on_rtt_sample_us(3_500, t0);
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        // Simulate competing traffic cutting shared Dual-Wi-Fi delivery to 22 Mbps while
        // the encoder keeps inflight at 80% of cap (low wire queue ~18ms, 0% loss).
        let mut last_target = 25_000u32;
        for i in 0..25 {
            let t = t0 + Duration::from_millis(i * 200);
            bbr.on_delivery_rate_kbps(22_000, t);
            let inflight = (bbr.inflight_cap_bytes() * 80 / 100) as u32;
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 21,
                min_rtt_ms: 4,
                loss_permille: 0,
                inflight_bytes: inflight,
                current_bitrate_kbps: last_target,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target <= 23_500,
            "pipe-loaded 22M shared Wi-Fi must not overshoot to 33-45M, got {last_target} kbps"
        );
    }

    #[test]
    fn weak_wifi_after_hold_does_not_bounce_to_20m() {
        let mut bbr = PulseBbrState::new(60_000);
        let t0 = Instant::now();
        bbr.on_rtt_sample_us(4_000, t0);
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        // Weak Dual-Wi-Fi with ~12M btlbw / ~10M safe_bw experiences congestion,
        // latches a ceiling, and then drains inflight below 55% after hold expires.
        for i in 0..6 {
            let t = t0 + Duration::from_millis(i * 200);
            bbr.on_delivery_rate_kbps(11_500, t);
        }
        let fb_cong = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 45,
            min_rtt_ms: 4,
            loss_permille: 25,
            inflight_bytes: bbr.inflight_cap_bytes() as u32,
            current_bitrate_kbps: 18_000,
            ..Default::default()
        });
        assert!(fb_cong.target_bitrate_kbps <= 12_000);
        // Simulate hold expiring with low inflight (< 55%): must NOT snap back to 20M!
        bbr.hold_until = None;
        for _ in 0..4 {
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 10,
                min_rtt_ms: 4,
                loss_permille: 0,
                inflight_bytes: (bbr.inflight_cap_bytes() * 30 / 100) as u32,
                current_bitrate_kbps: fb_cong.target_bitrate_kbps,
                ..Default::default()
            });
            assert!(
                fb.target_bitrate_kbps <= 14_500,
                "post-hold weak 12M Wi-Fi must not bounce to 20M, got {} kbps",
                fb.target_bitrate_kbps
            );
        }
    }

    #[test]
    fn wifi_idle_awdl_pause_does_not_crash_target_to_idle_safe_bw() {
        let mut bbr = PulseBbrState::new(23_000);
        let t0 = Instant::now();
        bbr.on_rtt_sample_us(3_500, t0);
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        // Wi-Fi RTO floor must absorb 200-250ms macOS AWDL off-channel scans.
        assert!(
            bbr.rto_us() >= 260_000,
            "Wi-Fi RTO floor should be >= 260ms, got {} us",
            bbr.rto_us()
        );

        // Wired link keeps the 180ms RTO floor untouched.
        let mut wired = PulseBbrState::new(25_000);
        for i in 0..8 {
            wired.on_rtt_sample_us(800, t0 + Duration::from_millis(i * 10));
        }
        assert_eq!(wired.link_class(), LinkClass::Wired);
        assert_eq!(wired.rto_us(), 180_000);

        // Reproduce VFR idle/low-motion window (safe_bw=2.9M, btlbw=16.5M) hitting a
        // transient macOS AWDL pause (q=25ms, 0% loss, tiny inflight=256B).
        for i in 0..4 {
            bbr.on_delivery_rate_kbps(2_900, t0 + Duration::from_millis(i * 100));
        }
        for i in 4..6 {
            bbr.on_delivery_rate_kbps(16_500, t0 + Duration::from_millis(i * 100));
        }
        assert!(bbr.btlbw_kbps >= 16_000);
        assert!(bbr.safe_bw_kbps <= 3_500);
        bbr.srtt_us = 28_500; // queue_delay_ms = 25ms
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 28,
            min_rtt_ms: 4,
            loss_permille: 0,
            inflight_bytes: 256,
            current_bitrate_kbps: 23_000,
            ..Default::default()
        });
        assert!(
            fb.target_bitrate_kbps >= 15_000,
            "low-inflight AWDL pause must not crash target to idle safe_bw, got {} kbps",
            fb.target_bitrate_kbps
        );
    }

    #[test]
    fn strong_wifi_auto_detects_breaks_15m_deadlock_and_downgrades_on_congestion() {
        let mut bbr = PulseBbrState::new(15_000);
        let t0 = Instant::now();
        // 10 clean Strong Wi-Fi / Wired+Wi-Fi RTT samples (3.3-9ms, 0% loss).
        for i in 0..10 {
            let rtt_us = if i % 3 == 0 { 3_300 } else { 8_500 };
            bbr.on_rtt_sample_us(rtt_us, t0 + Duration::from_millis(i * 100));
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFiStrong);
        assert_eq!(bbr.max_sack_span(true), 512);
        assert_eq!(bbr.ack_cadence(), (16, Duration::from_millis(3)));
        assert!(bbr.rto_us() >= 260_000);

        // Single transient macOS AWDL spike must not flap WiFiStrong back to weak WiFi.
        bbr.on_rtt_sample_us(140_000, t0 + Duration::from_millis(1_050));
        assert_eq!(bbr.link_class(), LinkClass::WiFiStrong);
        // Next normal RTT brings srtt/q back down.
        for i in 0..6 {
            bbr.on_rtt_sample_us(8_000, t0 + Duration::from_millis(1_150 + i * 100));
        }

        // Simulate NVENC producing ~83% of target_bitrate_kbps (the exact 15 Mbps deadlock).
        let mut last_target = 15_000u32;
        for i in 0..20 {
            let t = t0 + Duration::from_millis(2_000 + i * 200);
            let enc_out = (last_target * 83) / 100;
            bbr.on_delivery_rate_kbps(enc_out, t);
            let fb = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 8,
                min_rtt_ms: 3,
                loss_permille: 0,
                inflight_bytes: 20_000,
                current_bitrate_kbps: last_target,
                ..Default::default()
            });
            last_target = fb.target_bitrate_kbps;
        }
        assert!(
            last_target >= 60_000,
            "WiFiStrong must break the 15 Mbps NVENC 83% deadlock and climb >= 60 Mbps, got {last_target} kbps"
        );

        // Sustained congestion on a narrow link (< 30 Mbps ceiling) must auto-downgrade to WiFi.
        let t_cong = t0 + Duration::from_secs(10);
        for i in 0..6 {
            bbr.on_delivery_rate_kbps(18_000, t_cong + Duration::from_millis(i * 100));
        }
        let _ = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 55,
            min_rtt_ms: 4,
            loss_permille: 25,
            inflight_bytes: bbr.inflight_cap_bytes() as u32,
            current_bitrate_kbps: 25_000,
            ..Default::default()
        });
        assert_eq!(
            bbr.link_class(),
            LinkClass::WiFi,
            "congested ceiling < 30 Mbps must auto-downgrade WiFiStrong to conservative WiFi"
        );
    }

    #[test]
    fn wifi_strong_transient_frame_burst_does_not_chop_target() {
        let mut bbr = PulseBbrState::new(140_000);
        let t0 = Instant::now();
        for i in 0..10 {
            let rtt_us = if i % 3 == 0 { 2_100 } else { 7_500 };
            bbr.on_rtt_sample_us(rtt_us, t0 + Duration::from_millis(i * 100));
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFiStrong);
        assert!(bbr.inflight_cap_bytes() >= 256 * 1024);
        for i in 0..6 {
            bbr.on_delivery_rate_kbps(70_000, t0 + Duration::from_millis(1_000 + i * 100));
        }
        bbr.target_bitrate_kbps = 135_000.0;
        // A single 120Hz 4:4:4 frame at ~65% inflight with clean q=6ms, 0% loss must NOT chop target.
        let burst_inflight = (bbr.inflight_cap_bytes() * 65 / 100) as u32;
        let fb = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 8,
            min_rtt_ms: 2,
            loss_permille: 0,
            inflight_bytes: burst_inflight,
            current_bitrate_kbps: 135_000,
            ..Default::default()
        });
        assert!(
            fb.target_bitrate_kbps >= 130_000,
            "clean WiFiStrong 65% frame burst must not chop target to 1.05x btlbw, got {} kbps",
            fb.target_bitrate_kbps
        );
        // Real pipe load (>= 85% inflight) must still clamp tightly to protect frame rate.
        let heavy_inflight = (bbr.inflight_cap_bytes() * 88 / 100) as u32;
        let fb_heavy = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 8,
            min_rtt_ms: 2,
            loss_permille: 0,
            inflight_bytes: heavy_inflight,
            current_bitrate_kbps: 135_000,
            ..Default::default()
        });
        assert!(
            fb_heavy.target_bitrate_kbps <= 75_000,
            "heavy >=85% inflight on WiFiStrong must still clamp, got {} kbps",
            fb_heavy.target_bitrate_kbps
        );
    }

    #[test]
    fn wired_gigabit_tolerates_single_scheduler_blip_under_8ms() {
        let mut bbr = PulseBbrState::new(25_000);
        let t0 = Instant::now();
        for i in 0..19 {
            bbr.on_rtt_sample_us(800, t0 + Duration::from_millis(i * 100));
        }
        // One 3.5ms OS scheduling blip must not evict a real dual-wired gigabit link.
        bbr.on_rtt_sample_us(3_500, t0 + Duration::from_millis(2_000));
        assert_eq!(bbr.link_class(), LinkClass::Wired);

        // Strong Wi-Fi (rtprop 2.0ms) must never enter Wired even with 0% loss.
        let mut wifi = PulseBbrState::new(25_000);
        for i in 0..12 {
            wifi.on_rtt_sample_us(2_000, t0 + Duration::from_millis(i * 100));
        }
        assert_eq!(wifi.link_class(), LinkClass::WiFiStrong);
    }

    #[test]
    fn wired_lan_not_evicted_by_sack_delayed_ack_or_single_retrans() {
        let mut bbr = PulseBbrState::new(25_000);
        let t0 = Instant::now();
        // Pure PING/PONG probes measure 0.6ms physical wired LAN RTT,
        // while data-path SACK RTTs include 4-7ms pacer + delayed-ACK inflation.
        for i in 0..8 {
            let t = t0 + Duration::from_millis(i * 100);
            bbr.on_probe_rtt_us(600, t);
            bbr.on_rtt_sample_us(5_500, t + Duration::from_millis(10));
            bbr.on_rtt_sample_us(6_800, t + Duration::from_millis(20));
        }
        assert_eq!(bbr.link_class(), LinkClass::Wired);
        // Rare 0.2% UDP micro-burst retransmit must not kick Wired out into WiFiStrong.
        bbr.on_loss_update(4);
        assert_eq!(bbr.link_class(), LinkClass::Wired);
    }

    #[test]
    fn weak_wifi_cooldown_prevents_2s_sawtooth_bounce_into_wifi_strong() {
        let mut bbr = PulseBbrState::new(25_000);
        let t0 = Instant::now();
        for i in 0..8 {
            bbr.on_probe_rtt_us(4_000, t0 + Duration::from_millis(i * 100));
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFiStrong);
        // Weak Wi-Fi hits congestion around 22 Mbps -> latches narrow ceiling + 30s cooldown.
        for i in 0..6 {
            bbr.on_delivery_rate_kbps(22_000, t0 + Duration::from_millis(900 + i * 100));
        }
        let _ = bbr.on_host_sample(CongestionSampleV1 {
            rtt_ms: 48,
            min_rtt_ms: 4,
            loss_permille: 25,
            inflight_bytes: bbr.inflight_cap_bytes() as u32,
            current_bitrate_kbps: 32_000,
            ..Default::default()
        });
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        // Even after hold expires and 10 clean ticks clear `congested_ceiling_kbps`,
        // cooldown keeps narrow Wi-Fi from bouncing straight back into `WiFiStrong`!
        bbr.hold_until = None;
        bbr.loss_permille = 0;
        bbr.srtt_us = 6_000;
        for _ in 0..10 {
            let _ = bbr.on_host_sample(CongestionSampleV1 {
                rtt_ms: 6,
                min_rtt_ms: 4,
                loss_permille: 0,
                inflight_bytes: 20_000,
                current_bitrate_kbps: 20_000,
                ..Default::default()
            });
        }
        assert_eq!(bbr.link_class(), LinkClass::WiFi);
        // Once clean measured bandwidth genuinely proves >= 45 Mbps, cooldown clears -> WiFiStrong.
        let t_rec = t0 + Duration::from_secs(6);
        for i in 0..6 {
            bbr.on_delivery_rate_kbps(52_000, t_rec + Duration::from_millis(i * 100));
        }
        bbr.on_probe_rtt_us(4_000, t_rec + Duration::from_millis(700));
        assert_eq!(bbr.link_class(), LinkClass::WiFiStrong);
    }
}
