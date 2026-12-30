// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Strictly Convex End-to-End Perceptual Optimizer (Solunar-Phase 2.0).
//!
//! Solves two coupled strictly convex subproblems on every control tick (< 10 us, zero heap alloc):
//!
//! 1. **Bitrate & Frame-Budget Convex Subproblem** (`R_k in [R_min, R_max]`):
//!    - Feasible upper bound `R_max` unifies user ceiling (up to 1000 Mbps) with SLNP's
//!      real-time BBRv3 envelope & Lyapunov queue-drain guard (ZERO hardcoded 60 Mbps cap!).
//!    - Perceptual R-D demand scales physically with pixel throughput (`W * H * fps^0.65 * bit_depth`)
//!      and live hardware QP feedback so 4K@120Hz HDR / 1080p@480Hz unlocks high bitrates on 2.5GbE
//!      while never wasting bytes past visual losslessness or overloading Wi-Fi.
//!
//! 2. **Pacing Buffer & VSync Phase-Lock Convex Subproblem** (`B_k in [0, B_max]`):
//!    - Latency cost normalized in **absolute human perceptual time** (`16.67 ms`), eliminating
//!      refresh-rate distortion across 60Hz / 120Hz / 240Hz / 480Hz.
//!    - Judder & VSync phase-lock scale proportionally with `T_vsync`.
//!    - Full **VFR vs CFR** awareness: instant Zone-0 wakeup after VFR idle without corrupting
//!      encoder overshoot or VSync phase estimators.

use crate::clock::ClockSyncTracker;
use crate::cvar::OnlineCvarEstimator;
use crate::intent::IntentAndHvsEngine;
use crate::types::{
    FpsMode, FrameObservation, PerceptualWeights, PhaseDecision, PipelineConstraints, ScenePolicy,
};

/// Human absolute latency reference scale (16.67 ms = 1 canonical 60Hz frame).
const HUMAN_LATENCY_REF_US: f32 = 16_667.0;

/// Unified Solunar-Phase 2.0 end-to-end convex controller.
#[derive(Clone, Debug)]
pub struct SolunarPhaseController {
    scene: ScenePolicy,
    constraints: PipelineConstraints,
    clock: ClockSyncTracker,
    /// Online CVaR_95 tail-jitter estimator (window = 64 frames).
    jitter_cvar: OnlineCvarEstimator<64>,
    /// Online encode-time EWMA for physical encoder-budget guard.
    encode_ewma_us: f32,
    /// Online decode+render EWMA for eye-latency estimation.
    decode_render_ewma_us: f32,
    /// Minimum observed physical pipeline latency (encode + net_owd + decode + render).
    min_phys_latency_us: f32,
    /// Continuous intent + HVS masking engine.
    intent_engine: IntentAndHvsEngine,
    /// Previous optimal bitrate (kbps).
    prev_bitrate_kbps: f32,
    /// Previous optimal pacing buffer B_{k-1} (microseconds).
    prev_pacing_buffer_us: f32,
    /// Smoothed VSync phase error for server capture phase-locking (microseconds).
    phase_err_ewma_us: f32,
    /// Smoothed link bandwidth / SLNP envelope estimate (kbps).
    link_bw_ewma_kbps: f32,
    /// Smoothed actual-to-nominal encoder byte overshoot ratio (>= 1.0).
    overshoot_ewma: f32,
    /// Last capture timestamp (for dt computation).
    last_capture_ts_us: Option<u64>,
    /// Number of consecutive active (non-idle) frames since last VFR idle gap.
    vfr_active_streak: u32,
}

impl SolunarPhaseController {
    pub fn new(scene: ScenePolicy, constraints: PipelineConstraints) -> Self {
        // Safe conservative startup (aligned with PulseBbrState::new & VideoQoS::store_bitrate):
        // Never slam 280-800 Mbps on Frame 1 before SLNP confirms the physical link!
        let init_br = (constraints.max_bitrate_kbps as f32)
            .min(25_000.0)
            .clamp(constraints.min_bitrate_kbps as f32, constraints.max_bitrate_kbps as f32);
        Self {
            scene,
            constraints,
            clock: ClockSyncTracker::new(60),
            jitter_cvar: OnlineCvarEstimator::new(0.05),
            encode_ewma_us: 2_500.0,
            decode_render_ewma_us: 2_000.0,
            min_phys_latency_us: 6_000.0,
            intent_engine: IntentAndHvsEngine::default(),
            prev_bitrate_kbps: init_br,
            prev_pacing_buffer_us: 1_000.0,
            phase_err_ewma_us: 0.0,
            link_bw_ewma_kbps: 0.0, // Seed directly from first live SLNP observation
            overshoot_ewma: 1.0,
            last_capture_ts_us: None,
            vfr_active_streak: 0,
        }
    }

    pub fn set_scene(&mut self, scene: ScenePolicy) {
        self.scene = scene;
    }

    pub fn set_constraints(&mut self, constraints: PipelineConstraints) {
        self.constraints = constraints;
    }

    /// Process one observed frame and return the globally optimal convex control decision.
    pub fn step(&mut self, obs: &FrameObservation) -> PhaseDecision {
        // Support 30Hz (33.3ms) all the way up to 540Hz (1.85ms) panels.
        let vsync_us = obs.vsync_period_us.clamp(1_800, 33_333) as f32;
        let nominal_period_s = (1.0 / self.constraints.target_fps.max(15.0)).clamp(0.0018, 0.05);
        let raw_dt_s = match self.last_capture_ts_us {
            Some(prev) if obs.capture_ts_us > prev => (obs.capture_ts_us - prev) as f32 * 1e-6,
            _ => nominal_period_s,
        };
        let dt_s = raw_dt_s.clamp(0.0015, 0.50);
        self.last_capture_ts_us = Some(obs.capture_ts_us);

        // VFR Zone-0 Idle Wakeup detection (mirrors real desktop VFR capture behavior):
        // When screen was static/idle (> max(4*T_vsync, 65ms)), collapse pacing cushion to 0
        // for instant first-frame wakeup and freeze phase/overshoot estimators on the gap frame.
        let vfr_idle_thresh_s = (vsync_us * 4.0 * 1e-6).max(0.065);
        let is_vfr_idle_gap =
            self.constraints.fps_mode == FpsMode::Vfr && raw_dt_s > vfr_idle_thresh_s;
        if is_vfr_idle_gap {
            self.prev_pacing_buffer_us = 0.0;
            self.phase_err_ewma_us = 0.0;
            self.vfr_active_streak = 0;
        } else {
            self.vfr_active_streak = self.vfr_active_streak.saturating_add(1);
        }

        // 1. Update physical telemetry filters (never try to force hardware below physics).
        let enc_total_us = (obs.encode_us + obs.host_convert_us) as f32;
        let dec_ren_us = (obs.decode_us + obs.render_us) as f32;
        self.encode_ewma_us = self.encode_ewma_us * 0.85 + enc_total_us * 0.15;
        self.decode_render_ewma_us = self.decode_render_ewma_us * 0.85 + dec_ren_us * 0.15;

        let raw_phys = enc_total_us + obs.net_owd_us as f32 + dec_ren_us;
        if raw_phys < self.min_phys_latency_us || self.min_phys_latency_us <= 0.0 {
            self.min_phys_latency_us = raw_phys;
        } else {
            self.min_phys_latency_us = self.min_phys_latency_us * 0.995 + raw_phys * 0.005;
        }

        // Unify SLNP BBRv3 target envelope with live delivery rate (no hardcoded 60M cap!).
        // When SLNP provides `slnp_target_kbps`, honor its real-time congestion-control envelope
        // while staying grounded against sudden physical `link_bw_kbps` drops.
        let slnp_env = if obs.slnp_target_kbps > 0 {
            obs.slnp_target_kbps.min(obs.link_bw_kbps.saturating_mul(115) / 100)
        } else {
            obs.link_bw_kbps
        };
        let live_bw = slnp_env.max(self.constraints.min_bitrate_kbps) as f32;
        if self.link_bw_ewma_kbps <= 0.0 {
            self.link_bw_ewma_kbps = live_bw;
        } else {
            // Time-normalized EWMA so 60Hz and 480Hz track bandwidth at the same wall-clock speed.
            let bw_base_alpha = if live_bw < self.link_bw_ewma_kbps { 0.85_f32 } else { 0.45_f32 };
            let bw_alpha = 1.0 - (1.0 - bw_base_alpha).powf((dt_s * 6.0).clamp(0.05, 1.5));
            self.link_bw_ewma_kbps += (live_bw - self.link_bw_ewma_kbps) * bw_alpha;
        }

        // 2. Clock-synced excess jitter -> Online CVaR tail estimator.
        let clock_excess_us = self.clock.update(obs.capture_ts_us, obs.client_ready_ts_us) as f32;
        let direct_excess_us = (raw_phys - self.min_phys_latency_us).max(0.0);
        let jitter_sample_us = clock_excess_us.max(direct_excess_us).min(120_000.0);
        let (_var_us, cvar_us) = self.jitter_cvar.push(jitter_sample_us);

        // 3. Continuous intent simplex + HVS visual masking + 4-axis perceptual weights.
        let (intent, hvs_mask, weights) = self.intent_engine.update(
            obs,
            &self.constraints,
            self.scene,
            dt_s,
            self.prev_bitrate_kbps as u32,
        );

        // 4. Physical encoder frame-rate feasibility (never ask hardware to beat physics).
        //    Only engage FPS throttling when sustained encode time exceeds 88% of frame budget
        //    (e.g., 4K120 GPU contention or software fallback), keeping full refresh otherwise.
        let max_hw_fps = if self.encode_ewma_us > 1_200.0 {
            (880_000.0 / self.encode_ewma_us)
                .clamp(self.constraints.min_fps, self.constraints.target_fps)
        } else {
            self.constraints.target_fps
        };
        let target_fps = self.constraints.target_fps.min(max_hw_fps).max(self.constraints.min_fps);
        let frame_period_s = 1.0 / target_fps;

        // 5. Track real encoder byte overshoot ratio (`actual_bytes / nominal_bytes`) ONLY on
        //    active continuous frames (never corrupt overshoot on VFR idle gap frames!).
        if !is_vfr_idle_gap && !obs.is_key {
            let nominal_bytes =
                ((self.prev_bitrate_kbps.max(2_000.0)) * 125.0 * frame_period_s).max(1_000.0);
            let raw_overshoot = (obs.frame_bytes as f32 / nominal_bytes).clamp(0.85, 2.2);
            let os_alpha = if raw_overshoot > self.overshoot_ewma { 0.18 } else { 0.05 };
            self.overshoot_ewma = (self.overshoot_ewma * (1.0 - os_alpha)
                + raw_overshoot * os_alpha)
                .clamp(1.0, 1.80);
        }

        // 6. Solve Strictly Convex Subproblem #1: Optimal Bitrate R_k*.
        let complexity = IntentAndHvsEngine::normalized_complexity(
            obs,
            &self.constraints,
            self.prev_bitrate_kbps as u32,
        );
        let opt_bitrate_kbps = self.solve_bitrate_convex(
            obs,
            &weights,
            complexity,
            hvs_mask,
            frame_period_s,
            dt_s,
        );
        self.prev_bitrate_kbps = opt_bitrate_kbps;

        // 7. Solve Strictly Convex Subproblem #2: Optimal Pacing Buffer B_k* (with VFR & Hz invariance).
        let opt_buffer_us = if is_vfr_idle_gap {
            0.0
        } else {
            self.solve_pacing_buffer_convex(
                obs,
                &weights,
                cvar_us,
                vsync_us,
                dt_s,
                intent.interact,
                hvs_mask,
            )
        };
        self.prev_pacing_buffer_us = opt_buffer_us;

        // 8. VSync Phase-Lock Controller (damped outlier-rejecting PLL):
        //    Locks `client_ready + pacing_buffer` onto the safe pre-VSync window without chasing
        //    transient AWDL / Wi-Fi jitter spikes (which would otherwise yank phase off-lock!).
        let is_transient_spike = jitter_sample_us > (vsync_us * 0.35).max(3_500.0) || obs.missed_vsync;
        let capture_phase_shift_us = if is_vfr_idle_gap
            || is_transient_spike
            || (self.constraints.fps_mode == FpsMode::Vfr && self.vfr_active_streak < 4)
        {
            0
        } else {
            let phase_err = obs.vsync_phase_err_us as f32;
            self.phase_err_ewma_us = self.phase_err_ewma_us * 0.88 + phase_err * 0.12;
            let deadband = (vsync_us * 0.06).clamp(80.0, 450.0);
            let max_nudge = (vsync_us * 0.10).min(1_200.0);
            if self.phase_err_ewma_us.abs() < deadband {
                0
            } else {
                (-self.phase_err_ewma_us * 0.18).clamp(-max_nudge, max_nudge) as i32
            }
        };

        // 9. Derive VBV window, per-frame byte ceiling, QP band, and decoder display delay
        //    directly from the convex optimum.
        let (vbv_window_ms, max_frame_bytes, min_qp, max_qp) = self.derive_codec_controls(
            opt_bitrate_kbps,
            target_fps,
            &weights,
            hvs_mask,
            intent.media,
            is_vfr_idle_gap,
        );

        let max_display_delay = if intent.interact > 0.25 || opt_buffer_us < vsync_us * 1.5 {
            0
        } else {
            1
        };

        let d_eye_persistence_us = 0.5 * vsync_us;
        let est_eye_latency_us = (self.min_phys_latency_us
            + obs.net_queue_us as f32
            + opt_buffer_us
            + d_eye_persistence_us) as u32;

        PhaseDecision {
            target_bitrate_kbps: opt_bitrate_kbps.round() as u32,
            target_fps,
            vbv_window_ms,
            max_frame_bytes,
            min_qp,
            max_qp,
            pacing_buffer_us: opt_buffer_us.round() as u32,
            max_display_delay,
            capture_phase_shift_us,
            intent,
            hvs_masking: hvs_mask,
            weights,
            cvar_jitter_us: cvar_us.round() as u32,
            est_eye_latency_us,
        }
    }

    /// Strictly convex 1D minimization for target bitrate `R in [r_min, r_max]` via
    /// golden-section search. Scales cleanly from 2 Mbps WAN to 1000 Mbps 2.5GbE LAN
    /// and across 1080p60..4K120..1080p480 with ZERO hardcoded 60 Mbps cap.
    fn solve_bitrate_convex(
        &self,
        obs: &FrameObservation,
        w: &PerceptualWeights,
        complexity: f32,
        hvs_mask: f32,
        frame_period_s: f32,
        dt_s: f32,
    ) -> f32 {
        let r_min = self.constraints.min_bitrate_kbps as f32;
        // Lyapunov Queue-Stability Feasibility Bound (unified with SLNP BBRv3):
        // Distinguish between:
        //   - Physical link capacity (`phys_bw = obs.link_bw_kbps`)
        //   - SLNP congestion ceiling (`self.link_bw_ewma_kbps`)
        //   - User's quality ceiling (`constraints.max_bitrate_kbps`)
        // On a clean zero-queue, zero-loss link with physical slack (e.g. 2.5GbE LAN with 800M cap),
        // NEVER mistake the user's 800M slider ceiling for a physical congestion wall!
        let loss_frac = (obs.loss_permille as f32 / 1000.0).clamp(0.0, 0.25);
        let q_cur_ms = obs.net_queue_us as f32 * 1e-3;
        let phys_bw = obs.link_bw_kbps.max(self.constraints.min_bitrate_kbps) as f32;
        let is_clean_uncongested = q_cur_ms < 4.0 && loss_frac < 0.002;
        let has_phys_slack = is_clean_uncongested && phys_bw >= (self.constraints.max_bitrate_kbps as f32) * 1.05;

        // Only apply 2.5ms deadband on links with physical slack; on constrained Wi-Fi/WAN,
        // drain standing queue immediately so VBR bursts never oscillate across the VSync cliff.
        let q_deadband = if has_phys_slack { 2.5 } else { 0.5 };
        let drain_frac = ((q_cur_ms - q_deadband).max(0.0) / 18.0).clamp(0.0, 0.45);

        let base_headroom = if has_phys_slack {
            1.00
        } else if self.link_bw_ewma_kbps >= 400_000.0 && is_clean_uncongested {
            0.94
        } else {
            // Wireless / constrained links reserve ~14% VBR breathing room (aligned with VideoQoS).
            0.86
        };
        let wire_headroom = (base_headroom - 1.1 * loss_frac - drain_frac).clamp(0.38, 1.00);
        let os_weight = if has_phys_slack {
            0.0
        } else if self.link_bw_ewma_kbps >= 400_000.0 && is_clean_uncongested {
            0.15
        } else {
            (0.55 + (q_cur_ms / 12.0).clamp(0.0, 0.45)).clamp(0.55, 1.0)
        };
        let eff_overshoot = 1.0 + (self.overshoot_ewma - 1.0) * os_weight;
        let safe_link_cap = ((self.link_bw_ewma_kbps * wire_headroom) / eff_overshoot)
            .max(r_min);
        let r_max = (self.constraints.max_bitrate_kbps as f32)
            .min(safe_link_cap)
            .max(r_min);

        if (r_max - r_min) < 1.0 {
            return r_min;
        }

        // Physical congestion wall for the utilization barrier uses actual physical bandwidth
        // when uncongested so an 800M user cap on 2.5GbE (1200M+) incurs ZERO false congestion penalty.
        let congestion_wall = if is_clean_uncongested {
            safe_link_cap.max(phys_bw * 0.96)
        } else {
            safe_link_cap
        }
        .max(1_000.0);

        // Resolution + Framerate + Bit-depth physical bpp scaling (1080p60 -> 4K120 -> 1080p480):
        let px_scale = ((self.constraints.width as f32 * self.constraints.height as f32)
            / (1920.0 * 1080.0))
            .clamp(0.5, 6.0);
        let fps_scale = (self.constraints.target_fps / 60.0).powf(0.65).clamp(0.5, 4.5);
        let bit_scale = if self.constraints.is_10bit { 1.25 } else { 1.0 };
        let base_color_floor = 18_000.0 * px_scale * fps_scale * bit_scale;

        // Live QP demand multiplier:
        // On a clean link with physical slack, keep full quality pull up to user's ceiling
        // (e.g. 800M / 1000M); on constrained links, scale dynamically with live QP.
        let qp_demand = if has_phys_slack {
            2.2
        } else if obs.frame_qp > 0 {
            if obs.frame_qp <= 15 {
                0.80
            } else {
                1.0 + ((obs.frame_qp as f32 - 16.0) / 10.0).clamp(0.0, 3.0)
            }
        } else {
            1.25
        };

        // On clean uncongested links with physical slack (e.g. 2.5GbE LAN + 800M cap),
        // let quality floor reach r_max naturally so the encoder gets the full user-requested ceiling!
        let r_color_floor = if has_phys_slack {
            r_max
        } else if self.constraints.max_bitrate_kbps >= 200_000 && is_clean_uncongested {
            base_color_floor.max(r_max * 0.88).clamp(r_min, r_max)
        } else {
            base_color_floor.clamp(r_min, r_max)
        };
        let r_ref = r_color_floor.max(12_000.0);

        let rd_scale = r_ref
            * (0.60 + 1.40 * complexity)
            * qp_demand
            * (1.0 - 0.25 * hvs_mask);
        let r_prev = self.prev_bitrate_kbps.clamp(r_min, r_max);
        let w_queue = w.w_latency + 0.65 * w.w_tail;
        let dt_scale = (dt_s / 0.016_667).clamp(0.15, 2.0);
        let w_smooth_eff = w.w_smooth_q * dt_scale;

        let eval = |r: f32| -> f32 {
            // 1. Rate-distortion sharpness loss: strictly convex in r > 0.
            let l_rd = w.w_sharpness * (rd_scale / r);

            // 2. Inter-frame quality smoothness (anti-breathing): strictly convex quadratic.
            let dr = (r - r_prev) / r_ref;
            let l_smooth = w_smooth_eff * dr * dr;

            // 3. Queue-buildup & utilization barrier (against physical congestion wall).
            let excess_rate = (r - congestion_wall * 0.92).max(0.0);
            let pred_q_ms = q_cur_ms + (excess_rate / congestion_wall) * (frame_period_s * 1_000.0) * 6.0;
            let util = (r / congestion_wall).clamp(0.0, 1.5);
            let util_excess = (util - 0.92).max(0.0);
            let l_lat = w_queue * (0.015 * pred_q_ms * pred_q_ms + 9.0 * util_excess * util_excess);

            // 4. Color & 10-bit tonal fidelity hinge-squared penalty below r_color_floor.
            let color_deficit = ((r_color_floor - r) / r_color_floor).max(0.0);
            let l_color = w.w_color * 4.5 * color_deficit * color_deficit;

            l_rd + l_smooth + l_lat + l_color
        };

        const INV_PHI: f32 = 0.618_033_99;
        let mut a = r_min;
        let mut b = r_max;
        let mut c = b - INV_PHI * (b - a);
        let mut d = a + INV_PHI * (b - a);
        let mut fc = eval(c);
        let mut fd = eval(d);
        for _ in 0..24 {
            if fc < fd {
                b = d;
                d = c;
                fd = fc;
                c = b - INV_PHI * (b - a);
                fc = eval(c);
            } else {
                a = c;
                c = d;
                fc = fd;
                d = a + INV_PHI * (b - a);
                fd = eval(d);
            }
        }
        0.5 * (a + b)
    }

    /// Strictly convex 1D minimization for client pacing buffer `B_k in [0, B_max]`,
    /// normalized in **absolute human perceptual time** for latency and **VSync period**
    /// for cadence judder so 60Hz, 120Hz, 240Hz, and 480Hz all behave physically consistently.
    fn solve_pacing_buffer_convex(
        &self,
        obs: &FrameObservation,
        w: &PerceptualWeights,
        cvar_us: f32,
        vsync_us: f32,
        dt_s: f32,
        interact_prob: f32,
        hvs_mask: f32,
    ) -> f32 {
        // Max pacing buffer scales reasonably with panel cadence (never absurdly large at 480Hz,
        // yet enough to absorb Wi-Fi/AWDL jitter during passive movie playback at 60/120Hz).
        let b_max = (self.constraints.max_pacing_buffer_us as f32)
            .min((vsync_us * 3.0).max(12_000.0))
            .max(vsync_us * 0.5);

        // Hard interactive cushion ceiling:
        // Under continuous active input (Gaming / eSports / intense coding), NEVER pad buffer
        // for rare tail outliers — cap at `min(0.45 * T_vsync, 7.0 ms)` (so 480Hz<=0.94ms,
        // 240Hz<=1.88ms, 120Hz<=3.75ms, 60Hz<=7.0ms — enough to absorb 60Hz Wi-Fi serialization
        // swing without ever feeling sluggish). Relaxes smoothly to `b_max` in passive media mode.
        let interact_cap = (vsync_us * 0.45).min(7_000.0).min(b_max);
        let eff_b_max = interact_cap + (b_max - interact_cap) * (1.0 - interact_prob).powi(2);
        let b_prev = self.prev_pacing_buffer_us.clamp(0.0, b_max);

        // Time-normalized asymmetric slew-rate limits (wall-clock consistent from 60Hz to 480Hz):
        // - Grow into media mode: <= ~22 ms/sec (imperceptible, zero visible frame repeat).
        // - Shrink on user input: <= ~75 ms/sec (snappy catchup within ~200ms).
        let max_grow_us = ((22_000.0 + 15_000.0 * hvs_mask) * dt_s).min(vsync_us * 0.08);
        let max_shrink_us = ((28_000.0 + 70_000.0 * interact_prob) * dt_s).min(vsync_us * 0.25);
        let lo = (b_prev - max_shrink_us).max(0.0);
        let hi = (b_prev + max_grow_us).min(eff_b_max.max(lo));

        if (hi - lo) < 1.0 {
            return lo;
        }

        let jitter_ewma = self.jitter_cvar.ewma_us();
        let miss_boost = if obs.missed_vsync { 1.35 } else { 1.0 };

        // Intent-adaptive tail target:
        // - Passive media (interact -> 0): guard full CVaR_95 + 0.12*T_vsync VSync cliff margin.
        // - Active input (interact -> 1): guard only steady core jitter (never chase rare outliers).
        let core_jitter = jitter_ewma * 1.15;
        let media_tail = cvar_us + 0.12 * vsync_us;
        let target_tail = media_tail * (1.0 - interact_prob) + core_jitter * interact_prob;

        // Perceptual hitch scale: missing a VSync at 60Hz (16.7ms) is more jarring than at 480Hz
        // (2.08ms), while at 480Hz motion-clarity still benefits from absorbing micro-jitter.
        let judder_denom = (vsync_us * 0.65 + HUMAN_LATENCY_REF_US * 0.35).max(3_000.0);

        let eval = |b: f32| -> f32 {
            // 1. Absolute human motion-to-photon-to-eye latency cost of pacing buffer `b`
            //    (strictly convex, refresh-rate invariant, and decoupled from base physical RTT).
            let b_norm = b / HUMAN_LATENCY_REF_US;
            let l_lat = w.w_latency * (0.26 * b_norm + 0.35 * b_norm * b_norm);

            // 2. Judder / cadence variance cost (hinge-squared in uncovered core jitter).
            let uncovered_avg = (core_jitter - b).max(0.0) / judder_denom;
            let l_judder = w.w_judder * 2.4 * uncovered_avg * uncovered_avg;

            // 3. Intent-adaptive tail-risk VSync-cliff penalty (strictly convex in b).
            let tail_deficit = (target_tail - b).max(0.0) / judder_denom;
            let l_tail = w.w_tail * miss_boost * 3.0 * tail_deficit * tail_deficit;

            // 4. Slew smoothness regularization (prevents micro-hunting on noisy frames).
            let db = (b - b_prev) / judder_denom;
            let l_slew = 1.5 * db * db;

            l_lat + l_judder + l_tail + l_slew
        };

        const INV_PHI: f32 = 0.618_033_99;
        let mut a = lo;
        let mut b = hi;
        let mut c = b - INV_PHI * (b - a);
        let mut d = a + INV_PHI * (b - a);
        let mut fc = eval(c);
        let mut fd = eval(d);
        for _ in 0..20 {
            if fc < fd {
                b = d;
                d = c;
                fd = fc;
                c = b - INV_PHI * (b - a);
                fc = eval(c);
            } else {
                a = c;
                c = d;
                fc = fd;
                d = a + INV_PHI * (b - a);
                fd = eval(d);
            }
        }
        0.5 * (a + b)
    }

    /// Map convex optimum `(R_k*, w, M_k)` into concrete SLNP `EncoderControlParams`.
    fn derive_codec_controls(
        &self,
        bitrate_kbps: f32,
        target_fps: f32,
        w: &PerceptualWeights,
        hvs_mask: f32,
        media_prob: f32,
        is_vfr_wakeup: bool,
    ) -> (u32, u32, Option<u8>, Option<u8>) {
        let frame_ms = 1_000.0 / target_fps.max(15.0);
        // VBV window: scales smoothly with frame period (down to 6ms at 240/480Hz).
        let vbv_frames = (1.30 + 1.05 * media_prob) * (1.0 - 0.30 * hvs_mask);
        let vbv_window_ms = (frame_ms * vbv_frames).round().clamp(6.0, 65.0) as u32;

        // Per-frame byte ceiling:
        // - Under VFR idle wakeup, allow a clean 2.4x wakeup frame so first scroll/window frame is crisp.
        // - Under HVS motion masking, tighten burst factor to ~1.35x so violent pans never jam Wi-Fi.
        let nominal_frame_bytes = (bitrate_kbps * 125.0) / target_fps.max(15.0);
        let burst_mul = if is_vfr_wakeup {
            2.40
        } else {
            ((1.80 + 0.45 * media_prob) - 0.55 * hvs_mask).clamp(1.25, 2.35)
        };
        let max_frame_bytes = (nominal_frame_bytes * burst_mul).round().max(4_096.0) as u32;

        // QP bounds (keep min_qp invariant to per-frame HVS masking to avoid encoder chatter):
        let min_qp = if self.constraints.is_10bit || self.constraints.max_bitrate_kbps >= 200_000 {
            15
        } else {
            18
        };
        let base_max_qp = if w.w_color > 4.0 {
            29.0
        } else if w.w_sharpness > 3.5 {
            31.0
        } else {
            36.0
        };
        let eff_max_qp = (base_max_qp + 7.0 * hvs_mask).round().clamp(26.0, 44.0) as u8;

        (vbv_window_ms, max_frame_bytes, Some(min_qp), Some(eff_max_qp))
    }
}
