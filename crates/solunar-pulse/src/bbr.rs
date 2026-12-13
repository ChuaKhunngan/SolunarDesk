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

/// Windowed min/max filter for BBRv3 `RTprop` (min RTT) and `BtlBw` (max delivery rate).
pub struct PulseBbrState {
    rtt_window: VecDeque<(Instant, u32)>,
    bw_window: VecDeque<(Instant, u32)>,
    pub rtprop_us: u32,
    pub srtt_us: u32,
    pub rttvar_us: u32,
    /// 85th-percentile peak delivery rate (used for transport pacing & IDR burst drain).
    pub btlbw_kbps: u32,
    /// 30th-percentile sustained delivery floor (used for jitter-free video encoder ceiling!).
    pub safe_bw_kbps: u32,
    pub loss_permille: u32,
    pub target_bitrate_kbps: f64,
    overuse_streak: u8,
    clean_streak: u8,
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
            bw_window: VecDeque::with_capacity(64),
            rtprop_us: 4_000,
            srtt_us: 6_000,
            rttvar_us: 2_000,
            btlbw_kbps: init.clamp(15_000, 45_000),
            safe_bw_kbps: init.clamp(12_000, 20_000),
            loss_permille: 0,
            target_bitrate_kbps: init.clamp(MIN_BITRATE_KBPS, 18_000) as f64,
            overuse_streak: 0,
            clean_streak: 0,
            samples_seen: 0,
            probe_epoch: Instant::now(),
            nack_boost_until: None,
            hold_until: None,
        }
    }

    /// Record a surgical NACK event so RLNC 0-RTT FEC activates immediately on real packet loss.
    pub fn on_nack_event(&mut self, now: Instant) {
        self.nack_boost_until = Some(now + Duration::from_secs(3));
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
    }

    /// Update smoothed delivery rate (`BtlBw`) from receiver-reported `rx_kbps`.
    /// Uses 75th-percentile (instead of raw max) to reject Wi-Fi AWDL burst-dump spikes!
    pub fn on_delivery_rate_kbps(&mut self, rx_kbps: u32, now: Instant) {
        if rx_kbps == 0 {
            return;
        }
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
        let mut vals: Vec<u32> = self.bw_window.iter().map(|(_, v)| *v).collect();
        vals.sort_unstable();
        // 85th percentile: peak transport pacing rate (rejects single burst-dump outliers).
        let idx_hi = ((vals.len().saturating_sub(1)) * 85) / 100;
        let est_hi = vals.get(idx_hi).copied().unwrap_or(rx_kbps);
        self.btlbw_kbps = est_hi.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
        // 30th percentile: sustained safe floor for video encoder (never chases Wi-Fi peaks!).
        let idx_safe = ((vals.len().saturating_sub(1)) * 30) / 100;
        let est_safe = vals.get(idx_safe).copied().unwrap_or(rx_kbps);
        self.safe_bw_kbps = est_safe.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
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
    }

    /// Adaptive RTO in microseconds: >= 130ms floor absorbs macOS AWDL 100ms Wi-Fi pauses
    /// without triggering spurious retransmit storms, and >= 2× SRTT prevents false RTOs on WAN.
    pub fn rto_us(&self) -> u32 {
        let base = self
            .srtt_us
            .saturating_add(self.rttvar_us.saturating_mul(4))
            .max(self.srtt_us.saturating_mul(2));
        base.clamp(130_000, 600_000)
    }

    /// Loss-adaptive RLNC FEC coding parameters `(group_k, parity_m)`:
    /// - Clean 0%-loss LAN/Wi-Fi (`rtprop < 30ms`, `loss < 0.5%`, no NACK): `M=0` (ZERO wasted airtime!)
    /// - WAN (`rtprop >= 30ms`) or mild loss (`0.5%..3.5%`) or active NACK: proactive `K=10, M=1` (0-RTT single-drop fix)
    /// - Heavy WAN loss (`>= 3.5%`): `K=5, M=2` (recovers 2 simultaneous drops at 0-RTT)
    pub fn fec_params(&self) -> (u8, u8) {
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

    /// Whether to duplicate tiny `LANE_INPUT` control packets 2× for min(RTT1, RTT2) responsiveness.
    pub fn should_duplicate_input(&self) -> bool {
        self.loss_permille >= 10 || self.rttvar_us >= 12_000 || self.rtprop_us >= 25_000
    }

    /// True BBRv3 bounded inflight cap (`3 × BDP` with 64 KB floor, 300 KB cap):
    /// prevents 13× BDP bufferbloat on 16 Mbps MCS-1 Wi-Fi while keeping 40-60 Mbps LAN/AWDL at 120 fps!
    pub fn inflight_cap_bytes(&self) -> usize {
        let bw_bytes_per_sec = (self.btlbw_kbps.max(12_000) as u64) * 125;
        let rtt_us = self.rtprop_us.max(10_000) as u64;
        let bdp = (bw_bytes_per_sec * rtt_us) / 1_000_000;
        (bdp * 3).clamp(64 * 1024, 300 * 1024) as usize
    }

    /// True BBRv3 `ProbeBW` pacing rate (kbps) & burst ceiling (bytes):
    /// - Never forces a hardcoded 52 Mbps floor onto a 16 Mbps Wi-Fi link!
    /// - Probes up 1.40× for 250ms every 1.0s whenever queueing is low (`queue_us < 25ms`),
    ///   even on 1–10% random-loss WAN so BtlBw never gets trapped below link capacity.
    /// - Drains at 0.88× whenever real queueing delay >= 35ms (or extreme >= 15% collapse).
    pub fn pacing_params(&self) -> (u32, u32) {
        if self.bw_window.is_empty() {
            return (65_000, 16 * 1024);
        }
        let measured = (self.btlbw_kbps as f64).max(8_000.0);
        let queue_us = self.srtt_us.saturating_sub(self.rtprop_us);
        let cycle_ms = self.probe_epoch.elapsed().as_millis() % 1_000;
        let gain = if queue_us >= 35_000 || self.loss_permille >= 150 {
            0.88
        } else if cycle_ms < 250 && queue_us < 25_000 {
            1.40
        } else {
            1.22
        };
        let paced = (measured * gain).round() as u32;
        let floor = if self.rtprop_us <= 25_000 { 6_000 } else { 8_000 };
        (paced.clamp(floor, MAX_BITRATE_KBPS), 16 * 1024)
    }

    /// Host C-ABI v4 congestion sample tick → emits AoI feedback for the encoder.
    pub fn on_host_sample(&mut self, sample: CongestionSampleV1) -> CongestionFeedbackV1 {
        self.samples_seen = self.samples_seen.saturating_add(1);
        let now = Instant::now();
        if sample.rtt_ms > 0 {
            self.on_rtt_sample_us(sample.rtt_ms.saturating_mul(1000), now);
        }
        if sample.loss_permille > 0 || self.loss_permille > 0 {
            self.loss_permille = (self.loss_permille * 2 + sample.loss_permille) / 3;
        }

        let is_lan = self.rtprop_us <= 25_000;
        let floor_kbps = if is_lan && sample.loss_permille < 100 {
            LAN_FLOOR_BITRATE_KBPS as f64
        } else {
            MIN_BITRATE_KBPS as f64
        };

        // "Safe Cruise" Optimal Bitrate Ceiling:
        // The UI Max Bitrate slider (e.g. 200 Mbps) is ONLY a user ceiling — the kernel must
        // autonomously hold the encoder at the link's sustained sweet spot (30th-percentile
        // safe floor × 0.82) so fluctuating Wi-Fi NEVER causes sawtooth overshoot stutters!
        let safe_cap_kbps = if self.bw_window.len() >= 3 {
            ((self.safe_bw_kbps as f64) * 0.82).clamp(floor_kbps, MAX_BITRATE_KBPS as f64)
        } else if !self.bw_window.is_empty() {
            ((self.safe_bw_kbps as f64) * 0.78).clamp(floor_kbps, 22_000.0)
        } else {
            // Gentle startup before first SACK delivery sample (never slam 200M on frame 1!).
            18_000.0
        };

        let queue_delay_ms = sample
            .rtt_ms
            .saturating_sub((self.rtprop_us / 1000).max(1));

        let in_hold = self.hold_until.map(|u| now < u).unwrap_or(false);

        // Update smooth internal `target_bitrate_kbps` (fast drop on queue/loss, cautious climb).
        if sample.loss_permille >= 40 || queue_delay_ms >= 150 {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            self.target_bitrate_kbps = (self.target_bitrate_kbps * 0.80)
                .clamp(floor_kbps, safe_cap_kbps);
            self.hold_until = Some(now + Duration::from_secs(3));
        } else if sample.loss_permille >= 15 || queue_delay_ms >= 35 {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            self.target_bitrate_kbps = (self.target_bitrate_kbps * 0.90)
                .clamp(floor_kbps, safe_cap_kbps);
            self.hold_until = Some(now + Duration::from_secs(2));
        } else {
            self.overuse_streak = 0;
            self.clean_streak = self.clean_streak.saturating_add(1);
            if self.target_bitrate_kbps > safe_cap_kbps {
                // Smoothly pull down to the new safe floor if Wi-Fi RSSI dipped.
                self.target_bitrate_kbps = (self.target_bitrate_kbps * 0.85).max(safe_cap_kbps);
            } else if !in_hold && self.clean_streak >= 3 {
                // Cautious +4% climb per tick (max ~20%/s) toward `safe_cap_kbps` when rock-clean.
                self.target_bitrate_kbps = (self.target_bitrate_kbps * 1.04 + 200.0)
                    .clamp(floor_kbps, safe_cap_kbps);
            }
        }

        let target = (self.target_bitrate_kbps.round() as u32)
            .clamp(floor_kbps as u32, safe_cap_kbps as u32);

        // CRITICAL: `video_qos.rs` enforces `target_bitrate_kbps` whenever `level >= ELEVATED`
        // and `target < current_bitrate`. Zero deadband ensures the encoder stays locked at
        // `target` instead of sawtooth-ramping back up toward a 200 Mbps UI slider!
        let level = if sample.loss_permille >= 40 || queue_delay_ms >= 150 {
            CONGESTION_LEVEL_CONGESTED
        } else if sample.loss_permille >= 15
            || queue_delay_ms >= 35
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
