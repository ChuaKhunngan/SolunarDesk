// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Delay-gradient + packet-loss congestion controller and sender pacer for SolunarDesk.
//!
//! Designed for low-latency interactive remote desktop streaming:
//! - Detects queueing delay buildup (bufferbloat) via OWD/RTT gradient *before* packet loss.
//! - Applies fast multiplicative backoff on congestion/loss and smooth ramp-up when clean.
//! - Emits real-time `target_bitrate_kbps`, `pacing_rate_kbps`, `max_burst_bytes`, and
//!   adaptive `drop_video_after_ms` so stale video frames are dropped while the dedicated
//!   encrypted input sibling lane stays completely unblocked.

use std::time::{Duration, Instant};

use solunar_protocol::plugin_abi::{
    CongestionFeedbackV1, CongestionSampleV1, CONGESTION_LEVEL_CONGESTED,
    CONGESTION_LEVEL_ELEVATED, CONGESTION_LEVEL_NORMAL,
};

const MIN_BITRATE_KBPS: u32 = 400;
const MAX_BITRATE_KBPS: u32 = 500_000;
const DEFAULT_INITIAL_BITRATE_KBPS: u32 = 6_000;

/// Delay-gradient + loss bandwidth estimator inspired by WebRTC GCC / Moonlight streaming.
#[derive(Debug, Clone)]
pub struct SolunarCongestionController {
    target_bitrate_kbps: f64,
    min_rtt_ms: f64,
    prev_rtt_ms: Option<f64>,
    ewma_gradient_ms: f64,
    clean_streak: u32,
    overuse_streak: u32,
    samples_seen: u64,
    last_feedback: CongestionFeedbackV1,
}

impl SolunarCongestionController {
    pub fn new(initial_bitrate_kbps: u32) -> Self {
        let init = if initial_bitrate_kbps == 0 {
            DEFAULT_INITIAL_BITRATE_KBPS
        } else {
            initial_bitrate_kbps.clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS)
        };
        let last_feedback = Self::build_feedback(init as f64, CONGESTION_LEVEL_NORMAL);
        Self {
            target_bitrate_kbps: init as f64,
            min_rtt_ms: 0.0,
            prev_rtt_ms: None,
            ewma_gradient_ms: 0.0,
            clean_streak: 0,
            overuse_streak: 0,
            samples_seen: 0,
            last_feedback,
        }
    }

    pub fn last_feedback(&self) -> CongestionFeedbackV1 {
        self.last_feedback
    }

    pub fn on_sample(&mut self, sample: CongestionSampleV1) -> CongestionFeedbackV1 {
        self.samples_seen = self.samples_seen.saturating_add(1);

        // Adopt encoder's current bitrate as starting anchor on the first sample if unset.
        if self.samples_seen == 1 && sample.current_bitrate_kbps >= MIN_BITRATE_KBPS {
            self.target_bitrate_kbps = (sample.current_bitrate_kbps as f64)
                .clamp(MIN_BITRATE_KBPS as f64, MAX_BITRATE_KBPS as f64);
        }

        let rtt = (sample.rtt_ms.max(1)) as f64;
        if sample.min_rtt_ms > 0 {
            self.min_rtt_ms = sample.min_rtt_ms as f64;
        } else if self.min_rtt_ms <= 0.0 || rtt < self.min_rtt_ms {
            self.min_rtt_ms = rtt;
        } else {
            // Very slow upward drift so route changes eventually update baseline min-RTT.
            self.min_rtt_ms = self.min_rtt_ms * 0.995 + rtt * 0.005;
        }

        let raw_gradient = if sample.owd_gradient_ms != 0 {
            sample.owd_gradient_ms as f64
        } else if let Some(prev) = self.prev_rtt_ms {
            rtt - prev
        } else {
            0.0
        };
        self.prev_rtt_ms = Some(rtt);
        self.ewma_gradient_ms = self.ewma_gradient_ms * 0.65 + raw_gradient * 0.35;

        let queue_delay_ms = (rtt - self.min_rtt_ms).max(0.0);
        let loss = sample.loss_permille;

        // Classify link state with hysteresis to filter single-sample Wi-Fi / macOS AWDL spikes:
        // - Immediate Congested: heavy packet loss (>= 5%) OR extreme queueing (>= 220ms).
        // - Confirmed Congested: 2+ consecutive high-queue samples (>= 80ms or rising gradient).
        // - Single high-queue sample without loss is downgraded to Elevated (no bitrate cliff).
        let severe_delay = queue_delay_ms >= 80.0
            || (self.ewma_gradient_ms >= 18.0 && queue_delay_ms >= 30.0);
        let moderate_delay = queue_delay_ms >= 35.0
            || (self.ewma_gradient_ms >= 10.0 && queue_delay_ms >= 18.0);

        let level = if loss >= 50 || queue_delay_ms >= 220.0 {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            CONGESTION_LEVEL_CONGESTED
        } else if severe_delay {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            if self.overuse_streak >= 2 {
                CONGESTION_LEVEL_CONGESTED
            } else {
                CONGESTION_LEVEL_ELEVATED
            }
        } else if loss >= 20 || moderate_delay {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.clean_streak = 0;
            CONGESTION_LEVEL_ELEVATED
        } else {
            self.overuse_streak = 0;
            self.clean_streak = self.clean_streak.saturating_add(1);
            CONGESTION_LEVEL_NORMAL
        };

        let floor_kbps = if self.min_rtt_ms > 0.0 && self.min_rtt_ms <= 15.0 && loss < 100 {
            4_000.0
        } else {
            MIN_BITRATE_KBPS as f64
        };

        match level {
            CONGESTION_LEVEL_CONGESTED => {
                // Fast multiplicative decrease to drain router/host queue immediately.
                let factor = if loss >= 80 || queue_delay_ms >= 220.0 {
                    0.70
                } else {
                    0.82
                };
                self.target_bitrate_kbps = (self.target_bitrate_kbps * factor)
                    .clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
            }
            CONGESTION_LEVEL_ELEVATED => {
                // Gentle backoff after 2 consecutive elevated ticks to avoid oscillation.
                if self.overuse_streak >= 2 || loss >= 20 {
                    self.target_bitrate_kbps = (self.target_bitrate_kbps * 0.92)
                        .clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                }
            }
            _ => {
                // Clean link: if the user raised the encoder bitrate cap on a healthy link,
                // follow it upward immediately; otherwise ramp up smoothly.
                if loss < 10 {
                    if sample.current_bitrate_kbps as f64 > self.target_bitrate_kbps {
                        self.target_bitrate_kbps = (sample.current_bitrate_kbps as f64)
                            .clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                    }
                    let is_lan = self.min_rtt_ms > 0.0 && self.min_rtt_ms <= 15.0;
                    let (mult, additive) = if is_lan && self.clean_streak >= 2 {
                        (1.20, 1_000.0)
                    } else if self.clean_streak >= 3 {
                        (1.08, 200.0)
                    } else {
                        (1.04, 100.0)
                    };
                    self.target_bitrate_kbps =
                        (self.target_bitrate_kbps * mult + additive)
                            .clamp(floor_kbps, MAX_BITRATE_KBPS as f64);
                }
            }
        }

        let fb = Self::build_feedback(self.target_bitrate_kbps, level);
        self.last_feedback = fb;
        fb
    }

    fn build_feedback(target_kbps: f64, level: u8) -> CongestionFeedbackV1 {
        let target = (target_kbps.round() as u32).clamp(MIN_BITRATE_KBPS, MAX_BITRATE_KBPS);
        // Pace generously above target bitrate to smooth micro-bursts without ever starving KCP.
        let pacing_mult = match level {
            CONGESTION_LEVEL_CONGESTED => 1.25,
            CONGESTION_LEVEL_ELEVATED => 1.35,
            _ => 1.50,
        };
        let pacing_rate_kbps = ((target as f64) * pacing_mult).round() as u32;
        let (max_burst_bytes, drop_video_after_ms) = match level {
            CONGESTION_LEVEL_CONGESTED => (16 * 1024, 90),
            CONGESTION_LEVEL_ELEVATED => (32 * 1024, 130),
            _ => (64 * 1024, 180),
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

/// Lightweight token-bucket pacer for smoothing KCP/UDP video packet bursts.
/// Small packets (control/ACK/input <= 160 bytes) bypass pacing completely.
#[derive(Debug)]
pub struct TokenBucketPacer {
    tokens_bytes: f64,
    last_refill: Instant,
}

impl TokenBucketPacer {
    pub fn new() -> Self {
        Self {
            tokens_bytes: 16.0 * 1024.0,
            last_refill: Instant::now(),
        }
    }

    /// Returns how long the caller should wait before sending `packet_bytes` at
    /// `pacing_rate_kbps` (0 disables pacing) with `max_burst_bytes`.
    pub fn delay_for(
        &mut self,
        packet_bytes: usize,
        pacing_rate_kbps: u32,
        max_burst_bytes: u32,
    ) -> Duration {
        // Never delay small ACK / keepalive / input packets or when pacing is disabled.
        if pacing_rate_kbps == 0 || packet_bytes <= 160 {
            return Duration::ZERO;
        }
        let now = Instant::now();
        let elapsed_secs = now.saturating_duration_since(self.last_refill).as_secs_f64();
        self.last_refill = now;

        let bytes_per_sec = (pacing_rate_kbps as f64) * 1000.0 / 8.0;
        let burst = (max_burst_bytes.max(1500)) as f64;
        self.tokens_bytes = (self.tokens_bytes + elapsed_secs * bytes_per_sec).min(burst);

        let cost = packet_bytes as f64;
        if self.tokens_bytes >= cost {
            self.tokens_bytes -= cost;
            return Duration::ZERO;
        }
        let deficit = cost - self.tokens_bytes;
        self.tokens_bytes = 0.0;
        // Cap individual packet sleep to 20ms so KCP timers remain responsive.
        let wait_secs = (deficit / bytes_per_sec).min(0.020);
        Duration::from_secs_f64(wait_secs)
    }
}

impl Default for TokenBucketPacer {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ramps_up_on_clean_low_delay_link() {
        let mut cc = SolunarCongestionController::new(4_000);
        let mut fb = cc.last_feedback();
        for _ in 0..8 {
            fb = cc.on_sample(CongestionSampleV1 {
                rtt_ms: 15,
                min_rtt_ms: 14,
                owd_gradient_ms: 0,
                loss_permille: 0,
                ..Default::default()
            });
        }
        assert_eq!(fb.congestion_level, CONGESTION_LEVEL_NORMAL);
        assert!(fb.target_bitrate_kbps > 6_000);
        assert!(fb.pacing_rate_kbps > fb.target_bitrate_kbps);
        assert_eq!(fb.drop_video_after_ms, 180);
    }

    #[test]
    fn backs_off_on_bufferbloat_delay_gradient_before_loss() {
        let mut cc = SolunarCongestionController::new(12_000);
        cc.on_sample(CongestionSampleV1 {
            rtt_ms: 20,
            min_rtt_ms: 20,
            ..Default::default()
        });
        let mut fb = cc.last_feedback();
        // Queue builds up with 0% packet loss (pure bufferbloat)
        for rtt in [50, 85, 130, 175] {
            fb = cc.on_sample(CongestionSampleV1 {
                rtt_ms: rtt,
                min_rtt_ms: 20,
                owd_gradient_ms: 35,
                loss_permille: 0,
                ..Default::default()
            });
        }
        assert_eq!(fb.congestion_level, CONGESTION_LEVEL_CONGESTED);
        assert!(fb.target_bitrate_kbps < 9_000);
        assert_eq!(fb.drop_video_after_ms, 90);
        assert_eq!(fb.max_burst_bytes, 16 * 1024);
    }

    #[test]
    fn ignores_single_wifi_awdl_spike_without_bitrate_cliff() {
        let mut cc = SolunarCongestionController::new(25_000);
        cc.on_sample(CongestionSampleV1 {
            rtt_ms: 8,
            min_rtt_ms: 8,
            loss_permille: 0,
            ..Default::default()
        });
        let before = cc.last_feedback().target_bitrate_kbps;
        // Single transient 100ms Wi-Fi/AWDL jitter spike with 0% loss
        let fb_spike = cc.on_sample(CongestionSampleV1 {
            rtt_ms: 108,
            min_rtt_ms: 8,
            owd_gradient_ms: 100,
            loss_permille: 0,
            ..Default::default()
        });
        assert_eq!(fb_spike.congestion_level, CONGESTION_LEVEL_ELEVATED);
        assert_eq!(
            fb_spike.target_bitrate_kbps, before,
            "single Wi-Fi spike must not cause an immediate bitrate cliff"
        );
    }

    #[test]
    fn backs_off_on_packet_loss_and_recovers() {
        let mut cc = SolunarCongestionController::new(10_000);
        let fb_loss = cc.on_sample(CongestionSampleV1 {
            rtt_ms: 30,
            min_rtt_ms: 25,
            loss_permille: 85,
            ..Default::default()
        });
        assert_eq!(fb_loss.congestion_level, CONGESTION_LEVEL_CONGESTED);
        assert!(fb_loss.target_bitrate_kbps <= 7_200);

        let mut fb_rec = fb_loss;
        for _ in 0..10 {
            fb_rec = cc.on_sample(CongestionSampleV1 {
                rtt_ms: 26,
                min_rtt_ms: 25,
                loss_permille: 0,
                ..Default::default()
            });
        }
        assert_eq!(fb_rec.congestion_level, CONGESTION_LEVEL_NORMAL);
        assert!(fb_rec.target_bitrate_kbps > fb_loss.target_bitrate_kbps);
    }

    #[test]
    fn pacer_skips_small_control_packets_and_paces_large_bursts() {
        let mut pacer = TokenBucketPacer::new();
        assert_eq!(pacer.delay_for(64, 4_000, 4096), Duration::ZERO);
        // Drain burst tokens with large video packets at 4 Mbps (~500 KB/s)
        let mut paced = false;
        for _ in 0..20 {
            if pacer.delay_for(1200, 4_000, 4096) > Duration::ZERO {
                paced = true;
                break;
            }
        }
        assert!(paced, "expected pacer to throttle sustained burst");
    }
}
