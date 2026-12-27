// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Comprehensive 3-Way End-to-End Pipeline Simulator (Solunar-Phase 2.0).
//!
//! Runs long steady-state simulations (45–60s per scenario, excluding the first 10s cold-start
//! ramp from steady-state metrics) across 13 scenarios spanning:
//! - Clean zero-interference 2.5GbE LAN (800M / 1000M ceilings — must hit full 800M!)
//! - Realistic non-ideal everyday Wi-Fi 6 / Wi-Fi 6E + AWDL + GPU spikes + competing traffic
//! - Cross-city Fiber WAN + BBR probe oscillations + burst loss
//! - 1080p / 1440p / 4K, 60 / 120 / 240 / 480 Hz, CFR vs VFR, Intel oneVPL telemetry fallback
//!
//! Compares three real architectures head-to-head:
//! 1. `SLNP + AFP-OFF`: Real SLNP BBRv3 (4Hz) + 0-buffer VSync mailbox.
//! 2. `SLNP + AFP-ON` (v0.6.12): Real SLNP BBRv3 (4Hz) + faithful port of `solunar_win_pacer.cpp`.
//! 3. `Solunar-Phase 2.0`: Unified End-to-End Perceptual Convex Optimizer.

use std::collections::VecDeque;

use crate::split::{
    ClientFrameObservation, ClientPhaseFeedback, ClientPhasePacer, HostFrameObservation,
    HostPhaseController,
};
use crate::types::{FpsMode, InputActivity, PipelineConstraints, ScenePolicy};

/// Warmup window excluded from steady-state metrics so S-curve ramp never pollutes results.
const WARMUP_S: f32 = 10.0;

#[derive(Clone, Debug)]
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_1DD1)
    }
    fn next_f32(&mut self) -> f32 {
        (self.next_u64() >> 40) as f32 / ((1u64 << 24) as f32)
    }
    fn normal(&mut self, mean: f32, std_dev: f32) -> f32 {
        let u1 = self.next_f32().max(1e-6);
        let u2 = self.next_f32();
        let z = (-2.0 * u1.ln()).sqrt() * (std::f32::consts::TAU * u2).cos();
        mean + z * std_dev
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ControlMode {
    SlnpAfpOff,
    SlnpAfpOn,
    SolunarPhase2,
}

impl ControlMode {
    pub fn label(self) -> &'static str {
        match self {
            Self::SlnpAfpOff => "SLNP+AFP-OFF",
            Self::SlnpAfpOn => "SLNP+AFP-ON ",
            Self::SolunarPhase2 => "Phase 2.0   ",
        }
    }
}

/// 13 scenarios covering clean zero-interference 800M/1000M LAN -> everyday Wi-Fi/WAN.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SimScenario {
    /// Clean 2.5GbE LAN (zero interference), 4K@120Hz HDR, user sets **800M cap** (60s).
    P4kF120Lan800mClean,
    /// Clean 2.5GbE LAN (zero interference), 1080p@480Hz eSports, user sets **800M cap** (45s).
    P1080F480Lan800mClean,
    /// 2.5GbE LAN + intermittent GPU load encode spikes, 4K@120Hz HDR, **1000M cap** (60s).
    P4kF120Lan1000mGpu,
    /// 1080p@60Hz CFR, Wi-Fi 6 + AWDL + competing traffic, 60M cap, Browser -> Movie -> Scrub (60s).
    P1080F60CfrWifiMixed,
    /// 1080p@60Hz VFR, Wi-Fi 6 + AWDL, 60M cap, desktop reading (idle 2fps) <-> burst scroll/type (60s).
    P1080F60VfrWifiOffice,
    /// 1080p@120Hz CFR, Mac VideoToolbox async jitter + AWDL + ProMotion 120Hz, 80M cap (60s).
    P1080F120CfrMacVtWifi,
    /// 1080p@120Hz CFR, Wi-Fi 6 + AWDL, 100M cap, Gaming extreme continuous input + flicks (60s).
    P1080F120CfrWifiGaming,
    /// 1080p@240Hz CFR, Wi-Fi 6E (220M link) + AWDL, user sets **800M cap**, eSports (45s).
    P1080F240CfrWifi6e800m,
    /// 4K@60Hz 10-bit HDR CFR, Wi-Fi 6 (110M link) + AWDL, user sets **800M cap**, Mixed (60s).
    P4kF60CfrWifi800mMixed,
    /// 4K@60Hz 10-bit VFR, Wi-Fi 6 (110M link), 150M cap, Editing/Coding idle <-> 4K pan (60s).
    P4kF60VfrWifiEdit,
    /// 4K@120Hz 10-bit HDR CFR, Wi-Fi 6E (280M link) + GPU spikes + AWDL, **800M cap** (60s).
    P4kF120CfrWifi6e800m,
    /// 1440p@60Hz CFR, Cross-city Fiber WAN (35M / 24ms RTT + BBR probe osc + 0.6% loss) (60s).
    P1440F60CfrWan35m,
    /// 1080p@60Hz CFR, Intel oneVPL (`qp=0, satd=0`) telemetry degradation on Wi-Fi 6 (60s).
    P1080F60CfrOneVplWifi,
}

impl SimScenario {
    pub fn all() -> &'static [SimScenario] {
        &[
            Self::P4kF120Lan800mClean,
            Self::P1080F480Lan800mClean,
            Self::P4kF120Lan1000mGpu,
            Self::P1080F60CfrWifiMixed,
            Self::P1080F60VfrWifiOffice,
            Self::P1080F120CfrMacVtWifi,
            Self::P1080F120CfrWifiGaming,
            Self::P1080F240CfrWifi6e800m,
            Self::P4kF60CfrWifi800mMixed,
            Self::P4kF60VfrWifiEdit,
            Self::P4kF120CfrWifi6e800m,
            Self::P1440F60CfrWan35m,
            Self::P1080F60CfrOneVplWifi,
        ]
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::P4kF120Lan800mClean => "4k120_lan_800M_clean",
            Self::P1080F480Lan800mClean => "1080p480_lan_800M_cln",
            Self::P4kF120Lan1000mGpu => "4k120_lan_1000M_gpu",
            Self::P1080F60CfrWifiMixed => "1080p60_cfr_wifi_mix",
            Self::P1080F60VfrWifiOffice => "1080p60_vfr_wifi_off",
            Self::P1080F120CfrMacVtWifi => "1080p120_cfr_mac_vt",
            Self::P1080F120CfrWifiGaming => "1080p120_cfr_game",
            Self::P1080F240CfrWifi6e800m => "1080p240_w6e_800M",
            Self::P4kF60CfrWifi800mMixed => "4k60_cfr_wifi_800M",
            Self::P4kF60VfrWifiEdit => "4k60_vfr_wifi_edit",
            Self::P4kF120CfrWifi6e800m => "4k120_w6e_800M_gpu",
            Self::P1440F60CfrWan35m => "1440p60_wan_35M_24ms",
            Self::P1080F60CfrOneVplWifi => "1080p60_onevpl_wifi",
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct SimMetrics {
    pub steady_frames: usize,
    pub interact_p50_ms: f32,
    pub interact_p95_ms: f32,
    pub interact_miss_pct: f32,
    pub media_p50_ms: f32,
    pub media_miss_pct: f32,
    pub steady_bitrate_mbps: f32,
    pub peak_bitrate_mbps: f32,
    pub avg_qp: f32,
    pub max_queue_ms: f32,
}

#[derive(Clone, Debug)]
struct LegacyAfpState {
    last_arrival_s: f64,
    ema_interval: f64,
    jitter_envelope: f64,
    current_buffer_us: f32,
}

impl LegacyAfpState {
    fn new(period_s: f64) -> Self {
        Self {
            last_arrival_s: 0.0,
            ema_interval: period_s,
            jitter_envelope: 0.001,
            current_buffer_us: (period_s * 0.5 * 1e6) as f32,
        }
    }

    fn update(&mut self, arrival_s: f64, period_s: f64, is_vfr: bool) -> f32 {
        let dt = if self.last_arrival_s > 0.0 {
            arrival_s - self.last_arrival_s
        } else {
            period_s
        };
        self.last_arrival_s = arrival_s;

        let vfr_idle_thresh = (period_s * 4.0).max(0.075);
        if is_vfr && dt > vfr_idle_thresh {
            self.jitter_envelope = (self.jitter_envelope * 0.5).max(0.0005);
            self.current_buffer_us = 0.0;
            return 0.0;
        }

        if dt >= 0.0002 && dt <= 0.5 {
            self.ema_interval = self.ema_interval * 0.85 + dt * 0.15;
            let dev = (dt - self.ema_interval).abs();
            if dev > self.jitter_envelope {
                self.jitter_envelope = self.jitter_envelope * 0.70 + dev * 0.30;
            } else {
                self.jitter_envelope = self.jitter_envelope * 0.96 + dev * 0.04;
            }
        }

        let base_cadence = self.ema_interval.max(period_s);
        let j = self.jitter_envelope;
        let cushion_frames = if j >= 0.022 || j >= base_cadence * 2.2 {
            5.0
        } else if j >= 0.015 || j >= base_cadence * 1.5 {
            3.75
        } else if j >= 0.010 || j >= base_cadence * 1.0 {
            2.75
        } else if j >= 0.006 || j >= base_cadence * 0.65 {
            1.75
        } else if j >= 0.003 || j >= base_cadence * 0.30 {
            1.0
        } else {
            0.5
        };
        let target_us = (cushion_frames * base_cadence * 1e6).min(120_000.0) as f32;
        self.current_buffer_us = self.current_buffer_us * 0.88 + target_us * 0.12;
        self.current_buffer_us
    }
}

#[derive(Clone, Debug)]
struct SlnpBbrSim {
    target_kbps: f32,
    accel_sec: f32,
    overuse_streak: u8,
    last_tick_us: u64,
}

impl SlnpBbrSim {
    fn new(user_cap_kbps: u32) -> Self {
        Self {
            target_kbps: (user_cap_kbps.min(30_000).max(8_000)) as f32,
            accel_sec: 0.0,
            overuse_streak: 0,
            last_tick_us: 0,
        }
    }

    fn tick(
        &mut self,
        now_us: u64,
        q_ms: f32,
        loss_permille: u16,
        delivered_bw_kbps: f32,
        user_cap_kbps: u32,
    ) -> u32 {
        if now_us < self.last_tick_us + 250_000 {
            return (self.target_kbps as u32).min(user_cap_kbps);
        }
        let dt_s = ((now_us - self.last_tick_us) as f32 * 1e-6).clamp(0.20, 1.0);
        self.last_tick_us = now_us;

        if q_ms >= 22.0 || loss_permille >= 15 {
            self.overuse_streak = self.overuse_streak.saturating_add(1);
            self.accel_sec = 0.0;
            if self.overuse_streak >= 2 && self.target_kbps > delivered_bw_kbps * 1.45 {
                self.target_kbps = (delivered_bw_kbps * 0.96).max(3_000.0);
            } else {
                let brake = if q_ms >= 50.0 { 0.85 } else { 0.92 };
                self.target_kbps = (self.target_kbps * brake).max(3_000.0);
            }
        } else if q_ms <= 9.0 && loss_permille < 5 {
            self.overuse_streak = 0;
            self.accel_sec += dt_s;
            let (mul, add) = if self.accel_sec <= 2.0 {
                (1.22_f32, 6_000.0)
            } else if self.accel_sec <= 5.0 {
                (1.42_f32, 18_000.0)
            } else {
                (1.62_f32, 40_000.0)
            };
            self.target_kbps =
                (self.target_kbps * mul.powf(dt_s) + add * dt_s).min(1_000_000.0);
        } else {
            self.overuse_streak = 0;
            self.accel_sec = (self.accel_sec - dt_s).max(0.0);
        }
        (self.target_kbps.round() as u32).clamp(2_000, user_cap_kbps)
    }
}

fn percentile(sorted: &[f32], p: f32) -> f32 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f32 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

struct ScenarioConfig {
    scene: ScenePolicy,
    constraints: PipelineConstraints,
    duration_s: f32,
    base_bw_kbps: f32,
    base_owd_us: f32,
    base_enc_us: f32,
    base_dec_us: f32,
    is_clean_lan: bool,
    has_awdl: bool,
    has_mac_vt_jitter: bool,
    has_gpu_spikes: bool,
    is_onevpl: bool,
    is_wan: bool,
    is_gaming: bool,
}

fn scenario_config(sc: SimScenario) -> ScenarioConfig {
    match sc {
        SimScenario::P4kF120Lan800mClean => ScenarioConfig {
            scene: ScenePolicy::Editing,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 20_000,
                max_bitrate_kbps: 800_000,
                target_fps: 120.0,
                min_fps: 60.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 18_000,
                width: 3840,
                height: 2160,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 2_000_000.0, // Clean 2.5GbE LAN
            base_owd_us: 450.0,
            base_enc_us: 2_200.0,
            base_dec_us: 1_800.0,
            is_clean_lan: true,
            has_awdl: false,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P1080F480Lan800mClean => ScenarioConfig {
            scene: ScenePolicy::Gaming,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 15_000,
                max_bitrate_kbps: 800_000,
                target_fps: 480.0,
                min_fps: 240.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 5_000,
                width: 1920,
                height: 1080,
                is_10bit: false,
            },
            duration_s: 45.0,
            base_bw_kbps: 2_000_000.0, // Clean 2.5GbE LAN
            base_owd_us: 400.0,
            base_enc_us: 950.0,
            base_dec_us: 650.0,
            is_clean_lan: true,
            has_awdl: false,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: true,
        },
        SimScenario::P4kF120Lan1000mGpu => ScenarioConfig {
            scene: ScenePolicy::Editing,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 20_000,
                max_bitrate_kbps: 1_000_000,
                target_fps: 120.0,
                min_fps: 60.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 20_000,
                width: 3840,
                height: 2160,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 2_000_000.0,
            base_owd_us: 550.0,
            base_enc_us: 2_500.0,
            base_dec_us: 2_000.0,
            is_clean_lan: false,
            has_awdl: false,
            has_mac_vt_jitter: false,
            has_gpu_spikes: true,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P1080F60CfrWifiMixed => ScenarioConfig {
            scene: ScenePolicy::Balanced,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 3_000,
                max_bitrate_kbps: 60_000,
                target_fps: 60.0,
                min_fps: 30.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 36_000,
                width: 1920,
                height: 1080,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 70_000.0,
            base_owd_us: 4_500.0,
            base_enc_us: 2_800.0,
            base_dec_us: 2_200.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P1080F60VfrWifiOffice => ScenarioConfig {
            scene: ScenePolicy::Office,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 3_000,
                max_bitrate_kbps: 60_000,
                target_fps: 60.0,
                min_fps: 15.0,
                fps_mode: FpsMode::Vfr,
                max_pacing_buffer_us: 30_000,
                width: 1920,
                height: 1080,
                is_10bit: false,
            },
            duration_s: 60.0,
            base_bw_kbps: 65_000.0,
            base_owd_us: 4_800.0,
            base_enc_us: 2_600.0,
            base_dec_us: 2_000.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P1080F120CfrMacVtWifi => ScenarioConfig {
            scene: ScenePolicy::Balanced,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 4_000,
                max_bitrate_kbps: 80_000,
                target_fps: 120.0,
                min_fps: 60.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 26_000,
                width: 1920,
                height: 1080,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 85_000.0,
            base_owd_us: 4_000.0,
            base_enc_us: 3_200.0,
            base_dec_us: 2_200.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: true,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P1080F120CfrWifiGaming => ScenarioConfig {
            scene: ScenePolicy::Gaming,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 6_000,
                max_bitrate_kbps: 100_000,
                target_fps: 120.0,
                min_fps: 60.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 16_000,
                width: 1920,
                height: 1080,
                is_10bit: false,
            },
            duration_s: 60.0,
            base_bw_kbps: 90_000.0,
            base_owd_us: 3_800.0,
            base_enc_us: 2_200.0,
            base_dec_us: 1_800.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: true,
        },
        SimScenario::P1080F240CfrWifi6e800m => ScenarioConfig {
            scene: ScenePolicy::Gaming,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 10_000,
                max_bitrate_kbps: 800_000,
                target_fps: 240.0,
                min_fps: 120.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 10_000,
                width: 1920,
                height: 1080,
                is_10bit: false,
            },
            duration_s: 45.0,
            base_bw_kbps: 220_000.0,
            base_owd_us: 2_400.0,
            base_enc_us: 1_600.0,
            base_dec_us: 1_200.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: true,
        },
        SimScenario::P4kF60CfrWifi800mMixed => ScenarioConfig {
            scene: ScenePolicy::Balanced,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 8_000,
                max_bitrate_kbps: 800_000,
                target_fps: 60.0,
                min_fps: 30.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 40_000,
                width: 3840,
                height: 2160,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 110_000.0,
            base_owd_us: 4_500.0,
            base_enc_us: 4_200.0,
            base_dec_us: 3_100.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P4kF60VfrWifiEdit => ScenarioConfig {
            scene: ScenePolicy::Editing,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 8_000,
                max_bitrate_kbps: 150_000,
                target_fps: 60.0,
                min_fps: 15.0,
                fps_mode: FpsMode::Vfr,
                max_pacing_buffer_us: 36_000,
                width: 3840,
                height: 2160,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 110_000.0,
            base_owd_us: 4_200.0,
            base_enc_us: 4_000.0,
            base_dec_us: 3_000.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: false,
            is_gaming: false,
        },
        SimScenario::P4kF120CfrWifi6e800m => ScenarioConfig {
            scene: ScenePolicy::Gaming,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 15_000,
                max_bitrate_kbps: 800_000,
                target_fps: 120.0,
                min_fps: 60.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 18_000,
                width: 3840,
                height: 2160,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 280_000.0,
            base_owd_us: 2_800.0,
            base_enc_us: 2_800.0,
            base_dec_us: 2_200.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: true,
            is_onevpl: false,
            is_wan: false,
            is_gaming: true,
        },
        SimScenario::P1440F60CfrWan35m => ScenarioConfig {
            scene: ScenePolicy::Balanced,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 3_000,
                max_bitrate_kbps: 60_000,
                target_fps: 60.0,
                min_fps: 30.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 40_000,
                width: 2560,
                height: 1440,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 35_000.0,
            base_owd_us: 12_000.0,
            base_enc_us: 2_900.0,
            base_dec_us: 2_300.0,
            is_clean_lan: false,
            has_awdl: false,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: false,
            is_wan: true,
            is_gaming: false,
        },
        SimScenario::P1080F60CfrOneVplWifi => ScenarioConfig {
            scene: ScenePolicy::Balanced,
            constraints: PipelineConstraints {
                min_bitrate_kbps: 3_000,
                max_bitrate_kbps: 60_000,
                target_fps: 60.0,
                min_fps: 30.0,
                fps_mode: FpsMode::Cfr,
                max_pacing_buffer_us: 36_000,
                width: 1920,
                height: 1080,
                is_10bit: true,
            },
            duration_s: 60.0,
            base_bw_kbps: 70_000.0,
            base_owd_us: 4_500.0,
            base_enc_us: 3_100.0,
            base_dec_us: 2_400.0,
            is_clean_lan: false,
            has_awdl: true,
            has_mac_vt_jitter: false,
            has_gpu_spikes: false,
            is_onevpl: true,
            is_wan: false,
            is_gaming: false,
        },
    }
}

pub fn run_simulation(scenario: SimScenario, mode: ControlMode, seed: u64) -> SimMetrics {
    let mut rng = Rng::new(seed ^ ((scenario as u64 + 1).wrapping_mul(0x9E37_79B9_7F4A_7C15)));
    let cfg = scenario_config(scenario);
    let vsync_us = (1_000_000.0 / cfg.constraints.target_fps).round() as u64;
    let vsync_s = vsync_us as f64 * 1e-6;
    let total_ticks = (cfg.duration_s * cfg.constraints.target_fps).round() as usize;

    let mut host_ctrl = HostPhaseController::new(cfg.scene, cfg.constraints);
    let mut client_pacer = ClientPhasePacer::new(cfg.scene, cfg.constraints);
    let mut bbr = SlnpBbrSim::new(cfg.constraints.max_bitrate_kbps);
    let mut legacy_afp = LegacyAfpState::new(vsync_s);

    // Realistic reverse-path delay queues (Client -> Host) with propagation, jitter, AWDL & loss:
    // - `fb_in_flight`: 22-byte 4Hz ClientPhaseFeedback packets arriving at Host after reverse OWD
    // - `input_in_flight`: forwarded user input arriving at Host after reverse OWD
    let mut fb_in_flight: VecDeque<(u64, ClientPhaseFeedback)> = VecDeque::with_capacity(8);
    let mut input_in_flight: VecDeque<(u64, InputActivity)> = VecDeque::with_capacity(32);
    let mut host_latest_input = InputActivity::default();

    // Randomize realistic everyday events well inside the steady-state window (> 10s).
    let awdl_phase_s = rng.next_f32() * 1.9;
    let dip1_start_s = 16.0 + rng.next_f32() * 12.0;
    let dip2_start_s = 36.0 + rng.next_f32() * 12.0;
    let dip_dur_s = 2.5 + rng.next_f32() * 2.0;
    let scrub_start_s = 34.0 + rng.next_f32() * 8.0;
    let clock_offset_us: i64 = 1_200_000_000 + (rng.next_u64() % 4_000_000) as i64;
    let clock_drift_ppm: f64 = 18.0 + (rng.next_f32() as f64 - 0.5) * 20.0;

    let mut cur_bitrate_kbps: f32 = cfg.constraints.max_bitrate_kbps.min(30_000).max(8_000) as f32;
    let mut cur_max_frame_bytes: u32 = ((cur_bitrate_kbps * 125.0) / cfg.constraints.target_fps * 2.2) as u32;
    let mut cur_pacing_buf_us: f32 = if mode == ControlMode::SlnpAfpOff { 0.0 } else { (vsync_us / 3) as f32 };
    let mut capture_phase_us: i64 = (rng.next_f32() * vsync_us as f32 * 0.75) as i64;

    let mut wire_queue_bytes: f32 = 0.0;
    let mut in_burst_loss = false;
    let mut prev_display_vsync: Option<u64> = None;
    let mut last_sent_tick: usize = 0;
    let mut pacer_base_offset_us: f64 = 0.0;
    let mut pacer_base_init = false;

    let mut interact_lats: Vec<f32> = Vec::with_capacity(total_ticks);
    let mut media_lats: Vec<f32> = Vec::with_capacity(total_ticks);
    let mut steady_brs_mbps: Vec<f32> = Vec::with_capacity(total_ticks);
    let mut interact_misses = 0usize;
    let mut media_misses = 0usize;
    let mut qp_sum = 0.0f64;
    let mut max_queue_ms = 0.0f32;
    let mut frames_sent = 0usize;
    let mut steady_frames = 0usize;

    let px_scale = ((cfg.constraints.width as f32 * cfg.constraints.height as f32)
        / (1920.0 * 1080.0))
        .clamp(0.5, 6.0);
    let fps_scale = (cfg.constraints.target_fps / 60.0).powf(0.65).clamp(0.5, 4.5);
    let bit_scale = if cfg.constraints.is_10bit { 1.25 } else { 1.0 };

    for tick in 0..total_ticks {
        let t_s = tick as f32 / cfg.constraints.target_fps;
        let in_steady = t_s >= WARMUP_S;

        // Workload regime (realistic multi-second segments, NOT artificial frantic flickering):
        let (is_interacting, is_media, is_vfr_idle, input, scene_complex, is_scene_cut) =
            if cfg.constraints.fps_mode == FpsMode::Vfr {
                // VFR desktop rhythm: 4.5s reading idle (2 fps) <-> 3.5s active scroll/typing/edit.
                let cycle = t_s % 8.0;
                if cycle < 4.5 {
                    let emit = tick == 0 || (tick - last_sent_tick) >= (cfg.constraints.target_fps * 0.5) as usize;
                    (false, false, !emit, InputActivity::default(), 0.12, false)
                } else {
                    let flick = cycle < 5.2;
                    let inp = InputActivity {
                        event_count: if flick { 7 } else { 3 },
                        drag_velocity: if flick { 0.85 } else { 0.35 },
                        gamepad_active: false,
                    };
                    (true, false, false, inp, if flick { 0.78 } else { 0.42 }, flick && (tick % 18 == 0))
                }
            } else if cfg.is_gaming {
                let flick = (t_s * 0.9).sin().abs() > 0.80;
                let inp = InputActivity {
                    event_count: if flick { 10 } else { 5 },
                    drag_velocity: if flick { 0.95 } else { 0.55 },
                    gamepad_active: true,
                };
                (true, false, false, inp, if flick { 0.88 } else { 0.65 }, flick && (tick % 45 == 0))
            } else if t_s < 14.0 || (t_s >= scrub_start_s && t_s < scrub_start_s + 4.5) {
                // Interactive browser/timeline scrub segments (including inside steady-state window!).
                let inp = InputActivity {
                    event_count: 6,
                    drag_velocity: 0.72,
                    gamepad_active: false,
                };
                (true, false, false, inp, 0.58, tick % 60 == 0)
            } else {
                let cut = (tick % 180 == 0) && tick > 180;
                let complex = if cut { 0.92 } else { 0.58 + 0.22 * (t_s * 0.5).sin().abs() };
                (false, true, false, InputActivity::default(), complex, cut)
            };

        if is_vfr_idle {
            let drain_bytes = (cfg.base_bw_kbps * 125.0) * (vsync_s as f32);
            wire_queue_bytes = (wire_queue_bytes - drain_bytes).max(0.0);
            continue;
        }
        let ticks_since_last = (tick - last_sent_tick).max(1);
        last_sent_tick = tick;
        let dt_wall_s = (ticks_since_last as f32) / cfg.constraints.target_fps;
        frames_sent += 1;

        let capture_ts_us = ((tick as i64) * (vsync_us as i64) + capture_phase_us).max(0) as u64;

        // 1. Hardware encode time.
        let enc_std = if cfg.is_clean_lan { cfg.base_enc_us * 0.04 } else { cfg.base_enc_us * 0.10 };
        let mut enc_us = rng.normal(cfg.base_enc_us, enc_std).max(400.0);
        if cfg.has_mac_vt_jitter {
            enc_us += if rng.next_f32() < 0.08 { 2_200.0 + rng.next_f32() * 1_400.0 } else { 0.0 };
        }
        if cfg.has_gpu_spikes && rng.next_f32() < 0.05 {
            enc_us += 2_200.0 + rng.next_f32() * 1_500.0;
        }
        let host_convert_us = 360.0 + rng.next_f32() * 100.0;

        // 2. Encoder bitstream size & real VBR/scene-cut overshoot.
        let nom_bytes = (cur_bitrate_kbps * 125.0) / cfg.constraints.target_fps;
        let vbr_mul = if is_scene_cut {
            1.70 + rng.next_f32() * 0.40
        } else {
            0.88 + 0.46 * scene_complex + rng.normal(0.0, 0.06)
        };
        let raw_bytes = (nom_bytes * vbr_mul.clamp(0.45, 2.30)).max(1_500.0);
        let frame_bytes = if mode == ControlMode::SolunarPhase2 {
            raw_bytes.min(cur_max_frame_bytes as f32).max(1_500.0)
        } else {
            raw_bytes
        };

        // Physical QP model scaled by resolution * fps^0.65 * bit_depth * complexity.
        let ref_bytes = (14_000.0 * px_scale * fps_scale * bit_scale * 125.0)
            / cfg.constraints.target_fps;
        let bpp_ratio = (frame_bytes / (ref_bytes * (0.45 + 0.90 * scene_complex))).max(0.06);
        let true_qp = (24.0 - 5.5 * bpp_ratio.ln()).clamp(12.0, 44.0);
        let obs_qp = if cfg.is_onevpl { 0 } else { true_qp.round() as u32 };
        let obs_satd = if cfg.is_onevpl {
            0
        } else {
            (scene_complex * 95_000.0 * px_scale) as u32
        };

        // 3. Network link (clean 2.5GbE LAN vs everyday Wi-Fi 6/6E vs Fiber WAN).
        let in_dip = !cfg.is_clean_lan
            && ((t_s >= dip1_start_s && t_s < dip1_start_s + dip_dur_s)
                || (t_s >= dip2_start_s && t_s < dip2_start_s + dip_dur_s));
        let dip_factor = if in_dip {
            if cfg.base_bw_kbps >= 500_000.0 { 0.90 } else { 0.70 }
        } else {
            1.0
        };
        let bbr_probe_osc_us = if cfg.is_wan { 1_800.0 * (t_s * 1.1).sin().abs() } else { 0.0 };
        let bw_jitter = if cfg.is_clean_lan { 0.98 + 0.04 * rng.next_f32() } else { 0.93 + 0.14 * rng.next_f32() };
        let inst_bw_kbps = (cfg.base_bw_kbps * dip_factor * bw_jitter).max(8_000.0);

        let awdl_us = if cfg.has_awdl {
            let cyc = (t_s + awdl_phase_s) % 2.1;
            if cyc < 0.055 { 8_500.0 + rng.next_f32() * 6_000.0 } else { 0.0 }
        } else {
            0.0
        };

        let p_enter = if cfg.is_clean_lan {
            0.0
        } else if cfg.is_wan {
            0.004
        } else if cfg.has_awdl {
            0.003
        } else {
            0.0001
        };
        in_burst_loss = if p_enter == 0.0 {
            false
        } else if in_burst_loss {
            rng.next_f32() < 0.30
        } else {
            rng.next_f32() < p_enter
        };
        let loss_permille: u16 = if in_burst_loss { 18 } else { 0 };
        let rtx_us = if in_burst_loss { cfg.base_owd_us * 1.4 } else { 0.0 };

        let drain_bytes = (inst_bw_kbps * 125.0) * dt_wall_s;
        // Standing backlog before transmitting this frame (pure congestion queue, excluding
        // single-frame wire serialization time, matching `PulseBbrState::estimated_queue_ms`).
        let standing_backlog_bytes = (wire_queue_bytes - drain_bytes).max(0.0);
        wire_queue_bytes = standing_backlog_bytes + frame_bytes;
        let max_q_bytes = (inst_bw_kbps * 125.0 * 0.25).max(128_000.0);
        wire_queue_bytes = wire_queue_bytes.min(max_q_bytes);

        let serialization_us = (frame_bytes / (inst_bw_kbps * 125.0)) * 1_000_000.0;
        let queue_us = (standing_backlog_bytes / (inst_bw_kbps * 125.0)) * 1_000_000.0;
        if in_steady {
            max_queue_ms = max_queue_ms.max(queue_us * 1e-3);
        }

        let jitter_std = if cfg.is_clean_lan {
            60.0
        } else if cfg.base_bw_kbps >= 500_000.0 {
            160.0
        } else if cfg.is_wan {
            1_300.0
        } else {
            950.0
        };
        let net_owd_us = (cfg.base_owd_us
            + rng.normal(0.0, jitter_std).max(0.0)
            + awdl_us
            + bbr_probe_osc_us
            + serialization_us
            + queue_us
            + rtx_us)
            .max(250.0);

        let dec_std = if cfg.is_clean_lan { cfg.base_dec_us * 0.04 } else { cfg.base_dec_us * 0.08 };
        let dec_us = rng.normal(cfg.base_dec_us, dec_std).max(300.0);
        let ren_us = 420.0 + rng.next_f32() * 140.0;
        let phys_lat_us = enc_us + host_convert_us + net_owd_us + dec_us + ren_us;

        let drift_us = ((capture_ts_us as f64) * clock_drift_ppm * 1e-6) as i64;
        let client_ready_ts_us = ((capture_ts_us as i64)
            + (phys_lat_us as i64)
            + clock_offset_us
            + drift_us)
            .max(1) as u64;

        // 4. Client playout-deadline pacer & VSync quantization.
        // Track the smooth physical arrival floor (capture -> client_ready) so early frames
        // wait in the pacing cushion and absorb arrival/AWDL/serialization jitter.
        let raw_offset_us = (client_ready_ts_us as i64) - (capture_ts_us as i64);
        if !pacer_base_init {
            pacer_base_offset_us = raw_offset_us as f64;
            pacer_base_init = true;
        } else if (raw_offset_us as f64) < pacer_base_offset_us {
            pacer_base_offset_us = pacer_base_offset_us * 0.85 + (raw_offset_us as f64) * 0.15;
        } else {
            pacer_base_offset_us = pacer_base_offset_us * 0.999 + (raw_offset_us as f64) * 0.001;
        }
        let target_present_us = if mode == ControlMode::SlnpAfpOff || cur_pacing_buf_us <= 1.0 {
            client_ready_ts_us
        } else {
            let scheduled_us = ((capture_ts_us as f64) + pacer_base_offset_us + (cur_pacing_buf_us as f64))
                .round()
                .max(1.0) as u64;
            client_ready_ts_us.max(scheduled_us)
        };
        let latched_vsync = ((target_present_us + vsync_us - 1) / vsync_us) * vsync_us;
        let vsync_wait_us = latched_vsync.saturating_sub(client_ready_ts_us);

        let mut missed_vsync = false;
        if let Some(prev_v) = prev_display_vsync {
            let expected_gap = vsync_us * (ticks_since_last as u64);
            let actual_gap = latched_vsync.saturating_sub(prev_v);
            if ticks_since_last <= 2 && (actual_gap > expected_gap + vsync_us / 2 || actual_gap == 0) {
                missed_vsync = true;
            }
        }
        prev_display_vsync = Some(latched_vsync);

        let phase_in_slot = (target_present_us % vsync_us) as i32;
        let target_slot = (vsync_us as f32 * 0.72) as i32;
        let mut phase_err = phase_in_slot - target_slot;
        let half_v = (vsync_us / 2) as i32;
        if phase_err > half_v {
            phase_err -= vsync_us as i32;
        } else if phase_err < -half_v {
            phase_err += vsync_us as i32;
        }

        // Record ONLY steady-state metrics (t >= 10s, completely free of cold-start ramp!).
        if in_steady {
            steady_frames += 1;
            let eye_lat_ms = (phys_lat_us + vsync_wait_us as f32 + 0.5 * vsync_us as f32) * 1e-3;
            if is_interacting {
                interact_lats.push(eye_lat_ms);
                if missed_vsync {
                    interact_misses += 1;
                }
            } else if is_media {
                media_lats.push(eye_lat_ms);
                if missed_vsync {
                    media_misses += 1;
                }
            }
            steady_brs_mbps.push(cur_bitrate_kbps * 1e-3);
            qp_sum += true_qp as f64;
        }

        // 5. Run SLNP BBRv3 tick.
        let slnp_target = bbr.tick(
            capture_ts_us,
            queue_us * 1e-3,
            loss_permille,
            inst_bw_kbps,
            cfg.constraints.max_bitrate_kbps,
        );

        // 6. Execute chosen controller.
        match mode {
            ControlMode::SlnpAfpOff => {
                cur_bitrate_kbps = slnp_target as f32;
                cur_pacing_buf_us = 0.0;
            }
            ControlMode::SlnpAfpOn => {
                cur_bitrate_kbps = slnp_target as f32;
                cur_pacing_buf_us = legacy_afp.update(
                    client_ready_ts_us as f64 * 1e-6,
                    vsync_s,
                    cfg.constraints.fps_mode == FpsMode::Vfr,
                );
            }
            ControlMode::SolunarPhase2 => {
                // --- A. CLIENT SIDE (0ms local delay: local VSync, decode, jitter & input) ---
                let c_obs = ClientFrameObservation {
                    capture_ts_us,
                    client_ready_ts_us,
                    decode_us: dec_us.round() as u32,
                    render_us: ren_us.round() as u32,
                    vsync_period_us: vsync_us as u32,
                    vsync_phase_err_us: phase_err,
                    missed_vsync,
                    input,
                };
                let c_dec = client_pacer.step(&c_obs);
                cur_pacing_buf_us = c_dec.pacing_buffer_us as f32;

                // Model realistic reverse-path (Client -> Host) latency, jitter, AWDL & packet loss.
                let rev_owd_us = (cfg.base_owd_us
                    + rng.normal(0.0, jitter_std * 0.6).max(0.0)
                    + awdl_us * 0.5
                    + bbr_probe_osc_us * 0.4)
                    .max(200.0) as u64;
                let host_arrival_ts_us = capture_ts_us.saturating_add(rev_owd_us);

                // Forward input channel arrives at Host after reverse OWD.
                input_in_flight.push_back((host_arrival_ts_us, input));
                while let Some(&(ts, _)) = input_in_flight.front() {
                    if ts <= capture_ts_us {
                        if let Some((_, inp)) = input_in_flight.pop_front() {
                            host_latest_input = inp;
                        }
                    } else {
                        break;
                    }
                }

                // 4Hz 22-byte ClientPhaseFeedback piggybacked on SLNP feedback (subject to reverse loss!).
                if let Some(fb) = c_dec.feedback_to_send {
                    let rev_drop = !cfg.is_clean_lan && (in_burst_loss && rng.next_f32() < 0.35);
                    if !rev_drop {
                        // Feedback travels reverse_owd_us after frame arrived at client.
                        let fb_host_rx_us = capture_ts_us
                            .saturating_add(phys_lat_us as u64)
                            .saturating_add(rev_owd_us);
                        fb_in_flight.push_back((fb_host_rx_us, fb));
                    }
                }
                while let Some(&(ts, _)) = fb_in_flight.front() {
                    if ts <= capture_ts_us {
                        if let Some((_, fb)) = fb_in_flight.pop_front() {
                            host_ctrl.on_client_feedback(fb, capture_ts_us);
                        }
                    } else {
                        break;
                    }
                }

                // --- B. HOST SIDE (0ms local encode + SLNP, 20Hz solve, 4Hz delayed client feedback) ---
                let h_obs = HostFrameObservation {
                    frame_id: frames_sent as u64,
                    capture_ts_us,
                    encode_us: enc_us.round() as u32,
                    host_convert_us: host_convert_us.round() as u32,
                    frame_bytes: frame_bytes.round() as u32,
                    frame_qp: obs_qp,
                    frame_satd: obs_satd,
                    is_key: is_scene_cut,
                    net_rtt_us: ((net_owd_us as u64) + rev_owd_us) as u32,
                    link_bw_kbps: inst_bw_kbps.round() as u32,
                    slnp_target_kbps: slnp_target,
                    loss_permille,
                    net_queue_us: queue_us.round() as u32,
                    input: host_latest_input,
                };
                let h_dec = host_ctrl.step(&h_obs);
                cur_bitrate_kbps = h_dec.target_bitrate_kbps as f32;
                cur_max_frame_bytes = h_dec.max_frame_bytes;
                capture_phase_us += h_dec.capture_phase_shift_us as i64;
            }
        }
    }

    interact_lats.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    media_lats.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    steady_brs_mbps.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));

    let n_int = interact_lats.len().max(1) as f32;
    let n_med = media_lats.len().max(1) as f32;
    let n_steady = steady_frames.max(1) as f64;
    let avg_br = if steady_brs_mbps.is_empty() {
        0.0
    } else {
        (steady_brs_mbps.iter().map(|&v| v as f64).sum::<f64>() / steady_brs_mbps.len() as f64) as f32
    };

    SimMetrics {
        steady_frames,
        interact_p50_ms: percentile(&interact_lats, 0.50),
        interact_p95_ms: percentile(&interact_lats, 0.95),
        interact_miss_pct: if interact_lats.is_empty() { 0.0 } else { (interact_misses as f32 / n_int) * 100.0 },
        media_p50_ms: percentile(&media_lats, 0.50),
        media_miss_pct: if media_lats.is_empty() { 0.0 } else { (media_misses as f32 / n_med) * 100.0 },
        steady_bitrate_mbps: avg_br,
        peak_bitrate_mbps: percentile(&steady_brs_mbps, 0.95),
        avg_qp: (qp_sum / n_steady) as f32,
        max_queue_ms,
    }
}

pub fn run_monte_carlo(scenario: SimScenario, mode: ControlMode, seeds: usize) -> SimMetrics {
    let n = seeds.max(1);
    let mut acc = SimMetrics::default();
    for s in 0..n {
        let m = run_simulation(scenario, mode, 0xA5A5_1337 + (s as u64) * 7919);
        acc.steady_frames += m.steady_frames;
        acc.interact_p50_ms += m.interact_p50_ms;
        acc.interact_p95_ms += m.interact_p95_ms;
        acc.interact_miss_pct += m.interact_miss_pct;
        acc.media_p50_ms += m.media_p50_ms;
        acc.media_miss_pct += m.media_miss_pct;
        acc.steady_bitrate_mbps += m.steady_bitrate_mbps;
        acc.peak_bitrate_mbps += m.peak_bitrate_mbps;
        acc.avg_qp += m.avg_qp;
        acc.max_queue_ms += m.max_queue_ms;
    }
    let nf = n as f32;
    SimMetrics {
        steady_frames: acc.steady_frames / n,
        interact_p50_ms: acc.interact_p50_ms / nf,
        interact_p95_ms: acc.interact_p95_ms / nf,
        interact_miss_pct: acc.interact_miss_pct / nf,
        media_p50_ms: acc.media_p50_ms / nf,
        media_miss_pct: acc.media_miss_pct / nf,
        steady_bitrate_mbps: acc.steady_bitrate_mbps / nf,
        peak_bitrate_mbps: acc.peak_bitrate_mbps / nf,
        avg_qp: acc.avg_qp / nf,
        max_queue_ms: acc.max_queue_ms / nf,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phase2_reaches_full_800m_cap_on_clean_lan() {
        let m4k = run_monte_carlo(SimScenario::P4kF120Lan800mClean, ControlMode::SolunarPhase2, 3);
        assert!(
            m4k.steady_bitrate_mbps >= 760.0,
            "Clean 2.5GbE 4K120 with 800M cap must reach full ~800 Mbps steady-state, got {:.1} Mbps",
            m4k.steady_bitrate_mbps
        );
        assert!(m4k.max_queue_ms < 2.0, "Clean LAN queue must stay near zero, got {:.2}ms", m4k.max_queue_ms);

        let m480 = run_monte_carlo(SimScenario::P1080F480Lan800mClean, ControlMode::SolunarPhase2, 3);
        assert!(
            m480.steady_bitrate_mbps >= 750.0,
            "Clean 2.5GbE 480Hz with 800M cap must reach full ~800 Mbps steady-state, got {:.1} Mbps",
            m480.steady_bitrate_mbps
        );
        assert!(m480.interact_miss_pct < 1.0, "Clean 480Hz miss should be < 1%, got {:.2}%", m480.interact_miss_pct);
    }

    #[test]
    fn phase2_contains_800m_cap_on_110m_wifi_without_queue_bloat() {
        let off = run_monte_carlo(SimScenario::P4kF60CfrWifi800mMixed, ControlMode::SlnpAfpOff, 4);
        let p2 = run_monte_carlo(SimScenario::P4kF60CfrWifi800mMixed, ControlMode::SolunarPhase2, 4);
        assert!(
            p2.max_queue_ms < off.max_queue_ms,
            "Phase 2.0 ({:.1}ms) should contain queue below SLNP-Only ({:.1}ms)",
            p2.max_queue_ms, off.max_queue_ms
        );
        assert!(
            p2.media_miss_pct < off.media_miss_pct * 0.50,
            "Phase 2.0 media miss ({:.2}%) should beat AFP-OFF ({:.2}%)",
            p2.media_miss_pct, off.media_miss_pct
        );
    }

    #[test]
    fn phase2_beats_legacy_afp_on_vfr_office() {
        let p2_vfr = run_monte_carlo(SimScenario::P1080F60VfrWifiOffice, ControlMode::SolunarPhase2, 4);
        let afp_vfr = run_monte_carlo(SimScenario::P1080F60VfrWifiOffice, ControlMode::SlnpAfpOn, 4);
        assert!(
            p2_vfr.interact_p50_ms < afp_vfr.interact_p50_ms,
            "VFR Office Phase 2.0 P50 ({:.2}ms) should beat legacy AFP-ON ({:.2}ms)",
            p2_vfr.interact_p50_ms, afp_vfr.interact_p50_ms
        );
    }
}
