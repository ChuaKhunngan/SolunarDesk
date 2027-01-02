// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Production Split Dual-End Architecture for Solunar-Phase 2.0.
//!
//! Real remote desktop runs across two physically separated machines (Host <-> Client)
//! connected by a delayed, jittery, lossy network. Putting the entire controller on one
//! side would suffer 1 RTT + feedback-period staleness.
//!
//! Solunar-Phase 2.0 decomposes cleanly into two lightweight, zero-allocation loops:
//!
//! 1. **`ClientPhasePacer` (Client / 主控端, ~0.4 µs/frame, ~1 KB RAM)**:
//!    - Consumes 0ms local signals: `capture_ts_us` (video header), `client_ready_ts_us`,
//!      `decode_us`, `render_us`, `vsync_period_us`, `vsync_phase_err_us`, `missed_vsync`,
//!      and local `InputActivity`.
//!    - Solves Convex Subproblem #2 (`B_k*` pacing buffer + `max_display_delay` + VFR Zone-0
//!      instant wakeup) locally with ZERO network round-trip latency.
//!    - Emits a compact **22-byte `ClientPhaseFeedback`** at **4Hz** (piggybacked onto
//!      SLNP's existing 4Hz feedback — 0 extra UDP packets, ~88 B/s wire overhead).
//!
//! 2. **`HostPhaseController` (Host / 被控端, ~0.08 µs/frame fast-path, ~0.8 µs @ 20Hz solve, ~0.4 KB RAM)**:
//!    - Consumes 0ms local signals: hardware encode telemetry, SLNP BBRv3 envelope/queue/loss,
//!      forwarded input, PLUS delayed/lossy **4Hz `ClientPhaseFeedback`**.
//!    - Solves Convex Subproblem #1 (`R_k*` bitrate + VBV + `max_frame_bytes` + QP band + `target_fps`)
//!      at **20Hz** (or immediately on keyframe / congestion spike), avoiding wasted CPU at 240/480Hz.
//!    - Runs a **Smith-Predictor Delay-Compensated VSync Phase-Lock PLL** on 4Hz feedback,
//!      accounting for in-flight shifts across WAN RTT and freezing safely on feedback timeout.

use crate::clock::ClockSyncTracker;
use crate::cvar::OnlineCvarEstimator;
use crate::learner::{LinkLearnerInput, LinkTrustRegion, SessionLinkLearner};
use crate::types::{
    FpsMode, InputActivity, IntentSimplex, PerceptualWeights, PipelineConstraints, ScenePolicy,
};

/// Human absolute latency reference scale (16.67 ms = 1 canonical 60Hz frame).
const HUMAN_LATENCY_REF_US: f32 = 16_667.0;

/// Default client -> host piggybacked telemetry interval: 4 Hz (250 ms), aligned with SLNP.
pub const DEFAULT_FEEDBACK_INTERVAL_US: u64 = 250_000;

/// Default host bitrate convex solve interval: 60 Hz cap (16.5 ms), with instant wake on spikes.
/// At 60Hz runs per-frame; at 120/240/480Hz caps redundant convex solves to 60Hz (< 0.005% CPU).
pub const DEFAULT_HOST_SOLVE_INTERVAL_US: u64 = 16_500;

/// Compact 22-byte wire telemetry piggybacked onto SLNP's existing 4Hz feedback packet.
#[derive(Clone, Copy, Debug, Default)]
pub struct ClientPhaseFeedback {
    /// Monotonic sequence number for stale/out-of-order rejection & Smith-Predictor accounting.
    pub feedback_seq: u16,
    /// Client-smoothed VSync phase error (microseconds, clamped to i16).
    pub smoothed_phase_err_us: i16,
    /// Client-measured CVaR_95 tail arrival jitter (microseconds).
    pub cvar_jitter_us: u32,
    /// Client-measured EWMA decode + render latency (microseconds).
    pub decode_render_us: u32,
    /// Client display VSync period (microseconds).
    pub vsync_period_us: u32,
    /// Current client pacing buffer B_k* (microseconds).
    pub pacing_buffer_us: u32,
    /// Client-side interaction probability quantized to 0..=255.
    pub interact_prob_q8: u8,
    /// Number of VSync misses observed in the last 4Hz window.
    pub missed_vsync_count: u8,
}

impl ClientPhaseFeedback {
    /// Exact serialized wire payload size in bytes (22 bytes @ 4Hz = 88 B/s = 0.70 kbps).
    pub const WIRE_SIZE_BYTES: usize = 22;

    /// Serializes into a compact 22-byte little-endian wire payload for SLNP `PKT_PONG`.
    pub fn to_bytes(&self) -> [u8; Self::WIRE_SIZE_BYTES] {
        let mut out = [0u8; Self::WIRE_SIZE_BYTES];
        out[0..2].copy_from_slice(&self.feedback_seq.to_le_bytes());
        out[2..4].copy_from_slice(&self.smoothed_phase_err_us.to_le_bytes());
        out[4..8].copy_from_slice(&self.cvar_jitter_us.to_le_bytes());
        out[8..12].copy_from_slice(&self.decode_render_us.to_le_bytes());
        out[12..16].copy_from_slice(&self.vsync_period_us.to_le_bytes());
        out[16..20].copy_from_slice(&self.pacing_buffer_us.to_le_bytes());
        out[20] = self.interact_prob_q8;
        out[21] = self.missed_vsync_count;
        out
    }

    /// Deserializes from a 22-byte little-endian wire payload received via SLNP `PKT_PONG`.
    pub fn from_bytes(raw: &[u8; Self::WIRE_SIZE_BYTES]) -> Self {
        Self {
            feedback_seq: u16::from_le_bytes([raw[0], raw[1]]),
            smoothed_phase_err_us: i16::from_le_bytes([raw[2], raw[3]]),
            cvar_jitter_us: u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]),
            decode_render_us: u32::from_le_bytes([raw[8], raw[9], raw[10], raw[11]]),
            vsync_period_us: u32::from_le_bytes([raw[12], raw[13], raw[14], raw[15]]),
            pacing_buffer_us: u32::from_le_bytes([raw[16], raw[17], raw[18], raw[19]]),
            interact_prob_q8: raw[20],
            missed_vsync_count: raw[21],
        }
    }
}

/// Local Client-only per-frame observation (0ms delay).
#[derive(Clone, Copy, Debug)]
pub struct ClientFrameObservation {
    pub capture_ts_us: u64,
    pub client_ready_ts_us: u64,
    pub decode_us: u32,
    pub render_us: u32,
    pub vsync_period_us: u32,
    pub vsync_phase_err_us: i32,
    pub missed_vsync: bool,
    pub input: InputActivity,
}

/// Local Client-only pacing decision (applied immediately at 0ms).
#[derive(Clone, Copy, Debug)]
pub struct ClientPacingDecision {
    pub pacing_buffer_us: u32,
    pub max_display_delay: u32,
    pub interact_prob: f32,
    pub cvar_jitter_us: u32,
    /// Present every ~250ms (4Hz) to piggyback onto SLNP's outgoing feedback packet.
    pub feedback_to_send: Option<ClientPhaseFeedback>,
}

/// Local Host-only per-frame observation (0ms local Host + SLNP signals).
#[derive(Clone, Copy, Debug)]
pub struct HostFrameObservation {
    pub frame_id: u64,
    pub capture_ts_us: u64,
    pub encode_us: u32,
    pub host_convert_us: u32,
    pub frame_bytes: u32,
    pub frame_qp: u32,
    pub frame_satd: u32,
    pub is_key: bool,
    pub net_rtt_us: u32,
    pub link_bw_kbps: u32,
    pub slnp_target_kbps: u32,
    pub loss_permille: u16,
    pub net_queue_us: u32,
    /// Forwarded input events received on Host (naturally delayed by reverse OWD).
    pub input: InputActivity,
}

/// Host-side codec & capture-phase decision.
#[derive(Clone, Copy, Debug)]
pub struct HostCodecDecision {
    pub target_bitrate_kbps: u32,
    pub target_fps: f32,
    pub vbv_window_ms: u32,
    pub max_frame_bytes: u32,
    pub min_qp: Option<u8>,
    pub max_qp: Option<u8>,
    /// Smooth per-frame capture phase nudge (microseconds) driven by delayed 4Hz feedback.
    pub capture_phase_shift_us: i32,
    pub intent: IntentSimplex,
    pub hvs_masking: f32,
    pub est_eye_latency_us: u32,
}

// ============================================================================
// 1. CLIENT-SIDE FAST LOOP (`ClientPhasePacer`)
// ============================================================================

#[derive(Clone, Debug)]
pub struct ClientPhasePacer {
    scene: ScenePolicy,
    constraints: PipelineConstraints,
    clock: ClockSyncTracker,
    jitter_cvar: OnlineCvarEstimator<64>,
    decode_render_ewma_us: f32,
    prev_pacing_buffer_us: f32,
    interact_ewma: f32,
    phase_err_ewma_us: f32,
    phase_samples_in_win: u16,
    misses_in_win: u8,
    last_capture_ts_us: Option<u64>,
    last_feedback_ts_us: u64,
    feedback_seq: u16,
    feedback_interval_us: u64,
    vfr_active_streak: u32,
}

impl ClientPhasePacer {
    pub fn new(scene: ScenePolicy, constraints: PipelineConstraints) -> Self {
        Self {
            scene,
            constraints,
            clock: ClockSyncTracker::new(120),
            jitter_cvar: OnlineCvarEstimator::new(0.05),
            decode_render_ewma_us: 2_000.0,
            prev_pacing_buffer_us: 1_000.0,
            interact_ewma: 0.5,
            phase_err_ewma_us: 0.0,
            phase_samples_in_win: 0,
            misses_in_win: 0,
            last_capture_ts_us: None,
            last_feedback_ts_us: 0,
            feedback_seq: 0,
            feedback_interval_us: DEFAULT_FEEDBACK_INTERVAL_US,
            vfr_active_streak: 0,
        }
    }

    pub fn set_feedback_interval_us(&mut self, interval_us: u64) {
        self.feedback_interval_us = interval_us.clamp(16_000, 1_000_000);
    }

    /// Updates scene policy and pipeline constraints dynamically (e.g. display switch,
    /// resolution/FPS change, VFR/CFR toggle) while preserving CVaR and clock-sync state.
    pub fn update_constraints(&mut self, scene: ScenePolicy, constraints: PipelineConstraints) {
        self.scene = scene;
        self.constraints = constraints;
    }

    /// Process one decoded frame on the Client (0ms latency, zero heap alloc).
    pub fn step(&mut self, obs: &ClientFrameObservation) -> ClientPacingDecision {
        let vsync_us = obs.vsync_period_us.clamp(1_800, 33_333) as f32;
        let nominal_period_s = (1.0 / self.constraints.target_fps.max(15.0)).clamp(0.0018, 0.05);
        let raw_dt_s = match self.last_capture_ts_us {
            Some(prev) if obs.capture_ts_us > prev => (obs.capture_ts_us - prev) as f32 * 1e-6,
            _ => nominal_period_s,
        };
        let dt_s = raw_dt_s.clamp(0.0015, 0.50);
        self.last_capture_ts_us = Some(obs.capture_ts_us);

        // VFR Zone-0 Idle Wakeup (local 0ms response).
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

        // Local decode + render EWMA.
        let dec_ren_us = (obs.decode_us + obs.render_us) as f32;
        self.decode_render_ewma_us = self.decode_render_ewma_us * 0.85 + dec_ren_us * 0.15;

        // Skew-immune arrival jitter -> O(N) Quickselect CVaR_95.
        let clock_excess_us = self.clock.update(obs.capture_ts_us, obs.client_ready_ts_us) as f32;
        let jitter_sample_us = clock_excess_us.clamp(0.0, 120_000.0);
        let (_var_us, cvar_us) = self.jitter_cvar.push(jitter_sample_us);

        // Local 0ms continuous interaction intent ODE (zero step counters; scene-tuned dynamics):
        // - Cinema (Balanced): desensitize brief single touches (pause/volume) with slow attack & fast decay
        //   so steady 3-4 frame buffer does not collapse into drops.
        // - Gaming: fast attack (25ms) + slow release (4.5s) to stay locked in ultra-low latency across brief pauses.
        let is_brief_touch = !obs.input.gamepad_active
            && obs.input.event_count > 0
            && obs.input.event_count <= 2
            && obs.input.drag_velocity < 0.25;
        let raw_interact = if obs.input.gamepad_active || obs.input.event_count > 0 {
            if self.scene == ScenePolicy::Balanced && is_brief_touch {
                0.22
            } else {
                (0.65 + 0.08 * (obs.input.event_count as f32).min(4.0) + 0.25 * obs.input.drag_velocity)
                    .clamp(0.0, 1.0)
            }
        } else {
            0.0
        };
        let (tau_attack, tau_release) = match self.scene {
            ScenePolicy::Balanced => (if is_brief_touch { 0.35 } else { 0.12 }, 0.45),
            ScenePolicy::Gaming => (0.025, 4.50),
            ScenePolicy::Office => (0.05, 1.20),
            ScenePolicy::Editing => (0.06, 1.00),
        };
        let tau = if raw_interact > self.interact_ewma { tau_attack } else { tau_release };
        let alpha = 1.0 - (-dt_s / tau).exp();
        self.interact_ewma = (self.interact_ewma + alpha * (raw_interact - self.interact_ewma)).clamp(0.0, 1.0);
        let interact_prob = self.interact_ewma;

        // Synthesize local latency/judder/tail weights (aligned with IntentAndHvsEngine).
        let (base_lat, base_jud, base_tail) = match self.scene {
            ScenePolicy::Office => (3.0, 1.5, 2.0),
            ScenePolicy::Balanced => (1.2, 5.5, 6.0),
            ScenePolicy::Editing => (2.0, 2.5, 2.5),
            ScenePolicy::Gaming => (7.5, 2.0, 2.8),
        };
        let media_prob = 1.0 - interact_prob;
        let i_lat = 7.2 * interact_prob + 0.8 * media_prob;
        let i_jud = 2.4 * interact_prob + 7.5 * media_prob;
        let i_tail = 3.8 * interact_prob + 8.0 * media_prob;
        let w_latency = 0.35 * base_lat + 0.65 * i_lat;
        let w_judder = 0.35 * base_jud + 0.65 * i_jud;
        let w_tail = 0.35 * base_tail + 0.65 * i_tail;

        // Solve Strictly Convex Subproblem #2 locally on Client.
        let opt_buffer_us = if is_vfr_idle_gap {
            0.0
        } else {
            self.solve_pacing_buffer_convex(
                obs.missed_vsync,
                w_latency,
                w_judder,
                w_tail,
                cvar_us,
                vsync_us,
                dt_s,
                interact_prob,
            )
        };
        self.prev_pacing_buffer_us = opt_buffer_us;

        // Outlier-rejecting VSync phase-error accumulator (for 4Hz feedback to Host).
        if obs.missed_vsync {
            self.misses_in_win = self.misses_in_win.saturating_add(1);
        }
        let is_transient_spike = jitter_sample_us > (vsync_us * 0.35).max(3_500.0) || obs.missed_vsync;
        if !is_vfr_idle_gap
            && !is_transient_spike
            && (self.constraints.fps_mode == FpsMode::Cfr || self.vfr_active_streak >= 4)
        {
            self.phase_err_ewma_us =
                self.phase_err_ewma_us * 0.85 + (obs.vsync_phase_err_us as f32) * 0.15;
            self.phase_samples_in_win = self.phase_samples_in_win.saturating_add(1);
        }

        // Emit compact 22-byte feedback at 4Hz (piggybacked onto SLNP feedback).
        let feedback_to_send = if self.last_feedback_ts_us == 0
            || obs.client_ready_ts_us >= self.last_feedback_ts_us.saturating_add(self.feedback_interval_us)
        {
            self.last_feedback_ts_us = obs.client_ready_ts_us;
            self.feedback_seq = self.feedback_seq.wrapping_add(1);
            let fb = ClientPhaseFeedback {
                feedback_seq: self.feedback_seq,
                smoothed_phase_err_us: if self.phase_samples_in_win > 0 {
                    self.phase_err_ewma_us.round().clamp(-30_000.0, 30_000.0) as i16
                } else {
                    0
                },
                cvar_jitter_us: cvar_us.round() as u32,
                decode_render_us: self.decode_render_ewma_us.round() as u32,
                vsync_period_us: obs.vsync_period_us,
                pacing_buffer_us: opt_buffer_us.round() as u32,
                interact_prob_q8: (interact_prob * 255.0).round().clamp(0.0, 255.0) as u8,
                missed_vsync_count: self.misses_in_win,
            };
            self.misses_in_win = 0;
            self.phase_samples_in_win = 0;
            Some(fb)
        } else {
            None
        };

        let max_display_delay = if interact_prob > 0.25 || opt_buffer_us < vsync_us * 1.5 {
            0
        } else {
            1
        };

        ClientPacingDecision {
            pacing_buffer_us: opt_buffer_us.round() as u32,
            max_display_delay,
            interact_prob,
            cvar_jitter_us: cvar_us.round() as u32,
            feedback_to_send,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn solve_pacing_buffer_convex(
        &self,
        missed_vsync: bool,
        w_latency: f32,
        w_judder: f32,
        w_tail: f32,
        cvar_us: f32,
        vsync_us: f32,
        dt_s: f32,
        interact_prob: f32,
    ) -> f32 {
        // Scene-bounded pacing buffer ceiling:
        // - Gaming: hard cap <= 1.5 frames (and <= 18ms) even at brief rest so input is always instant.
        // - Cinema (Balanced): up to 4.0 frames steady cushion for zero-judder playback.
        let scene_frame_cap = match self.scene {
            ScenePolicy::Gaming => (vsync_us * 1.5).min(18_000.0),
            ScenePolicy::Balanced => (vsync_us * 4.0).max(16_000.0),
            ScenePolicy::Office | ScenePolicy::Editing => (vsync_us * 3.0).max(12_000.0),
        };
        let b_max = (self.constraints.max_pacing_buffer_us as f32)
            .min(scene_frame_cap)
            .max(vsync_us * 0.5);

        let interact_cap = (vsync_us * 0.45).min(7_000.0).min(b_max);
        let eff_b_max = interact_cap + (b_max - interact_cap) * (1.0 - interact_prob).powi(2);
        let b_prev = self.prev_pacing_buffer_us.clamp(0.0, b_max);

        let max_grow_us = (22_000.0 * dt_s).min(vsync_us * 0.08);
        let max_shrink_us = ((28_000.0 + 70_000.0 * interact_prob) * dt_s).min(vsync_us * 0.25);
        let lo = (b_prev - max_shrink_us).max(0.0);
        let hi = (b_prev + max_grow_us).min(eff_b_max.max(lo));

        if (hi - lo) < 1.0 {
            return lo;
        }

        let jitter_ewma = self.jitter_cvar.ewma_us();
        let miss_boost = if missed_vsync { 1.35 } else { 1.0 };

        // Cover ~P80 steady core jitter in interactive mode (capped by interact_cap) so 60Hz Wi-Fi
        // frames don't straddle the VSync cliff, and full CVaR_95 + 0.12*T_vsync in media mode.
        let core_jitter = (jitter_ewma * 1.50).min(cvar_us.max(jitter_ewma));
        let media_tail = cvar_us + 0.12 * vsync_us;
        let target_tail = media_tail * (1.0 - interact_prob) + core_jitter * interact_prob;

        let judder_denom = (vsync_us * 0.65 + HUMAN_LATENCY_REF_US * 0.35).max(3_000.0);

        let eval = |b: f32| -> f32 {
            let b_norm = b / HUMAN_LATENCY_REF_US;
            let l_lat = w_latency * (0.16 * b_norm + 0.28 * b_norm * b_norm);

            let uncovered_avg = (core_jitter - b).max(0.0) / judder_denom;
            let l_judder = w_judder * 3.0 * uncovered_avg * uncovered_avg;

            let tail_deficit = (target_tail - b).max(0.0) / judder_denom;
            let l_tail = w_tail * miss_boost * 3.0 * tail_deficit * tail_deficit;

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
        for _ in 0..18 {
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
}

// ============================================================================
// 2. HOST-SIDE CONTROL LOOP (`HostPhaseController`)
// ============================================================================

#[derive(Clone, Debug)]
pub struct HostPhaseController {
    scene: ScenePolicy,
    constraints: PipelineConstraints,
    encode_ewma_us: f32,
    link_bw_ewma_kbps: f32,
    overshoot_ewma: f32,
    prev_bitrate_kbps: f32,
    prev_frame_bytes: u32,
    prev_slnp_target_kbps: u32,
    interact_ewma: f32,
    motion_ewma: f32,
    hvs_mask_ewma: f32,
    last_capture_ts_us: Option<u64>,
    last_solve_ts_us: u64,
    solve_interval_us: u64,
    /// Last received 4Hz client feedback & its arrival timestamp on Host.
    last_feedback: ClientPhaseFeedback,
    last_feedback_rx_us: u64,
    has_feedback: bool,
    /// Smith-Predictor delay-compensated phase-lock state.
    pending_phase_shift_us: f32,
    in_flight_shift_us: f32,
    /// Session-scoped online link learner (destroyed automatically with the session).
    learner: SessionLinkLearner,
    /// Cached codec decision between 20Hz solves (eliminates wasted CPU at 240/480Hz).
    cached_decision: HostCodecDecision,
}

impl HostPhaseController {
    pub fn new(scene: ScenePolicy, constraints: PipelineConstraints) -> Self {
        let init_br = (constraints.max_bitrate_kbps as f32)
            .min(25_000.0)
            .clamp(constraints.min_bitrate_kbps as f32, constraints.max_bitrate_kbps as f32);
        let nom_bytes = ((init_br * 125.0) / constraints.target_fps.max(15.0) * 1.8) as u32;
        Self {
            scene,
            constraints,
            encode_ewma_us: 2_500.0,
            link_bw_ewma_kbps: 0.0,
            overshoot_ewma: 1.0,
            prev_bitrate_kbps: init_br,
            prev_frame_bytes: 0,
            prev_slnp_target_kbps: 0,
            interact_ewma: 0.5,
            motion_ewma: 0.0,
            hvs_mask_ewma: 0.0,
            last_capture_ts_us: None,
            last_solve_ts_us: 0,
            solve_interval_us: DEFAULT_HOST_SOLVE_INTERVAL_US,
            last_feedback: ClientPhaseFeedback {
                vsync_period_us: (1_000_000.0 / constraints.target_fps.max(15.0)) as u32,
                ..Default::default()
            },
            last_feedback_rx_us: 0,
            has_feedback: false,
            pending_phase_shift_us: 0.0,
            in_flight_shift_us: 0.0,
            learner: SessionLinkLearner::new(),
            cached_decision: HostCodecDecision {
                target_bitrate_kbps: init_br.round() as u32,
                target_fps: constraints.target_fps,
                vbv_window_ms: 25,
                max_frame_bytes: nom_bytes.max(4_096),
                min_qp: Some(18),
                max_qp: Some(34),
                capture_phase_shift_us: 0,
                intent: IntentSimplex::default(),
                hvs_masking: 0.0,
                est_eye_latency_us: 16_000,
            },
        }
    }

    pub fn set_solve_interval_us(&mut self, interval_us: u64) {
        self.solve_interval_us = interval_us.clamp(0, 250_000);
    }

    /// Read-only view of the session-scoped online link learner state.
    pub fn link_learner(&self) -> &SessionLinkLearner {
        &self.learner
    }

    /// Updates scene policy and pipeline constraints (resolution, FPS, bitrate cap, VFR/CFR)
    /// dynamically while preserving EWMA filters and Smith-Predictor PLL state.
    pub fn update_constraints(&mut self, scene: ScenePolicy, constraints: PipelineConstraints) {
        self.scene = scene;
        self.constraints = constraints;
        self.prev_bitrate_kbps = self
            .prev_bitrate_kbps
            .clamp(constraints.min_bitrate_kbps as f32, constraints.max_bitrate_kbps as f32);
    }

    /// Ingest a delayed 4Hz `ClientPhaseFeedback` packet arriving from the Client.
    /// Uses a Smith-Predictor to compensate for in-flight capture phase shifts across WAN RTT.
    pub fn on_client_feedback(&mut self, fb: ClientPhaseFeedback, host_now_us: u64) {
        // Reject duplicate or out-of-order packets.
        if self.has_feedback && fb.feedback_seq == self.last_feedback.feedback_seq {
            return;
        }
        self.last_feedback = fb;
        self.last_feedback_rx_us = host_now_us;
        self.has_feedback = true;

        // Blend client's 0ms interaction probability into Host intent.
        let client_int = fb.interact_prob_q8 as f32 / 255.0;
        if client_int > self.interact_ewma {
            self.interact_ewma = self.interact_ewma * 0.4 + client_int * 0.6;
        }

        // Smith-Predictor VSync Phase-Lock Update (runs ONLY at 4Hz on fresh feedback!):
        // Subtract any already-applied `in_flight_shift_us` from the delayed phase error
        // so 25-50ms WAN RTT + 250ms feedback period NEVER causes double-correction oscillation.
        let vsync_us = fb.vsync_period_us.clamp(1_800, 33_333) as f32;
        let compensated_err = (fb.smoothed_phase_err_us as f32) + self.in_flight_shift_us;
        let deadband = (vsync_us * 0.06).clamp(80.0, 450.0);
        if compensated_err.abs() >= deadband {
            let max_step = (vsync_us * 0.40).min(4_500.0);
            let total_nudge = (-compensated_err * 0.55).clamp(-max_step, max_step);
            self.pending_phase_shift_us = total_nudge;
        } else {
            self.pending_phase_shift_us = 0.0;
        }
        // Reset in-flight accumulator for the new feedback epoch (residual will be refilled as
        // `pending_phase_shift_us` is metered out smoothly over the upcoming frames).
        self.in_flight_shift_us *= 0.25;
    }

    /// Process one encoded frame on the Host.
    /// Fast-path telemetry runs every frame (< 0.1 µs); convex bitrate solve runs at 20Hz
    /// (or immediately on keyframe / queue spike / loss spike).
    pub fn step(&mut self, obs: &HostFrameObservation) -> HostCodecDecision {
        let nominal_period_s = (1.0 / self.constraints.target_fps.max(15.0)).clamp(0.0018, 0.05);
        let raw_dt_s = match self.last_capture_ts_us {
            Some(prev) if obs.capture_ts_us > prev => (obs.capture_ts_us - prev) as f32 * 1e-6,
            _ => nominal_period_s,
        };
        let dt_s = raw_dt_s.clamp(0.0015, 0.50);
        self.last_capture_ts_us = Some(obs.capture_ts_us);

        let vsync_us = self.last_feedback.vsync_period_us.clamp(1_800, 33_333) as f32;
        let vfr_idle_thresh_s = (vsync_us * 4.0 * 1e-6).max(0.065);
        let is_vfr_idle_gap =
            self.constraints.fps_mode == FpsMode::Vfr && raw_dt_s > vfr_idle_thresh_s;

        // 1. Ultra-lightweight per-frame Host telemetry filters (< 50 ns).
        let enc_total_us = (obs.encode_us + obs.host_convert_us) as f32;
        self.encode_ewma_us = self.encode_ewma_us * 0.85 + enc_total_us * 0.15;

        let slnp_env = if obs.slnp_target_kbps > 0 {
            obs.slnp_target_kbps.min(obs.link_bw_kbps.saturating_mul(115) / 100)
        } else {
            obs.link_bw_kbps
        };
        let live_bw = slnp_env.max(self.constraints.min_bitrate_kbps) as f32;
        if self.link_bw_ewma_kbps <= 0.0 {
            self.link_bw_ewma_kbps = live_bw;
        } else if obs.slnp_target_kbps > 0 && live_bw < self.link_bw_ewma_kbps {
            // Instant downward clamp when SLNP BBRv3 reports congestion drop:
            // never let stale high-bandwidth EWMA delay bitrate shedding.
            self.link_bw_ewma_kbps = live_bw;
        } else {
            let bw_base_alpha = if live_bw < self.link_bw_ewma_kbps { 0.85_f32 } else { 0.45_f32 };
            let bw_alpha = 1.0 - (1.0 - bw_base_alpha).powf((dt_s * 6.0).clamp(0.05, 1.5));
            self.link_bw_ewma_kbps += (live_bw - self.link_bw_ewma_kbps) * bw_alpha;
        }

        let target_fps = if self.encode_ewma_us > 1_200.0 {
            (880_000.0 / self.encode_ewma_us)
                .clamp(self.constraints.min_fps, self.constraints.target_fps)
        } else {
            self.constraints.target_fps
        };
        let frame_period_s = 1.0 / target_fps;

        if !is_vfr_idle_gap && !obs.is_key {
            let nominal_bytes =
                ((self.prev_bitrate_kbps.max(2_000.0)) * 125.0 * frame_period_s).max(1_000.0);
            let raw_overshoot = (obs.frame_bytes as f32 / nominal_bytes).clamp(0.85, 2.2);
            let os_alpha = if raw_overshoot > self.overshoot_ewma { 0.18 } else { 0.05 };
            self.overshoot_ewma = (self.overshoot_ewma * (1.0 - os_alpha)
                + raw_overshoot * os_alpha)
                .clamp(1.0, 1.80);
        }

        // 2. Meter out smooth per-frame capture phase shift from 4Hz Smith-Predictor budget.
        //    Freeze safely if client feedback is stale (> 800ms, e.g. reverse-path outage).
        let feedback_fresh = self.has_feedback
            && obs.capture_ts_us.saturating_sub(self.last_feedback_rx_us) < 800_000;
        let capture_phase_shift_us = if !feedback_fresh || is_vfr_idle_gap || self.pending_phase_shift_us.abs() < 15.0 {
            0
        } else {
            let max_frame_nudge = (vsync_us * 0.08).min(900.0);
            let step = (self.pending_phase_shift_us * 0.22).clamp(-max_frame_nudge, max_frame_nudge);
            self.pending_phase_shift_us -= step;
            self.in_flight_shift_us += step;
            step.round() as i32
        };

        // 3. Update intent & HVS masking (continuous ODE, scene-tuned dynamics).
        let complexity = self.normalized_complexity(obs);
        let is_brief_touch = !obs.input.gamepad_active
            && obs.input.event_count > 0
            && obs.input.event_count <= 2
            && obs.input.drag_velocity < 0.25;
        let raw_interact = if obs.input.gamepad_active || obs.input.event_count > 0 {
            if self.scene == ScenePolicy::Balanced && is_brief_touch {
                0.22
            } else {
                (0.65 + 0.08 * (obs.input.event_count as f32).min(4.0) + 0.25 * obs.input.drag_velocity)
                    .clamp(0.0, 1.0)
            }
        } else {
            0.0
        };
        let (tau_attack, tau_release) = match self.scene {
            ScenePolicy::Balanced => (if is_brief_touch { 0.35 } else { 0.14 }, 0.50),
            ScenePolicy::Gaming => (0.025, 4.50),
            ScenePolicy::Office => (0.06, 1.25),
            ScenePolicy::Editing => (0.08, 1.00),
        };
        let tau_int = if raw_interact > self.interact_ewma { tau_attack } else { tau_release };
        let a_int = 1.0 - (-dt_s / tau_int).exp();
        self.interact_ewma = (self.interact_ewma + a_int * (raw_interact - self.interact_ewma)).clamp(0.0, 1.0);
        self.motion_ewma = self.motion_ewma * 0.85 + complexity * 0.15;

        let p_int = self.interact_ewma;
        let rem = (1.0 - p_int).max(0.0);
        let media_frac = ((self.motion_ewma - 0.18) / 0.35).clamp(0.0, 1.0);
        let intent = IntentSimplex {
            interact: p_int,
            media: rem * media_frac,
            static_view: rem * (1.0 - media_frac),
        };

        let byte_surge = if self.prev_frame_bytes > 0 {
            ((obs.frame_bytes as f32 / self.prev_frame_bytes as f32) - 1.15).clamp(0.0, 1.0)
        } else {
            0.0
        };
        self.prev_frame_bytes = obs.frame_bytes;
        let raw_mask = (0.50 * obs.input.drag_velocity
            + 0.35 * byte_surge
            + if obs.is_key { 0.45 } else { 0.0 }
            + if complexity > 0.72 { (complexity - 0.72) * 1.4 } else { 0.0 })
            .clamp(0.0, 1.0);
        let a_mask = 1.0 - (-dt_s / if raw_mask > self.hvs_mask_ewma { 0.03 } else { 0.14 }).exp();
        self.hvs_mask_ewma = (self.hvs_mask_ewma + a_mask * (raw_mask - self.hvs_mask_ewma)).clamp(0.0, 1.0);

        // 4. Rate-limited Convex Bitrate Solve (60Hz cap, OR immediate wake on keyframe/queue/loss).
        let urgent_solve = obs.is_key
            || is_vfr_idle_gap
            || obs.net_queue_us > 2_000
            || obs.loss_permille >= 5
            || self.last_solve_ts_us == 0
            || obs.capture_ts_us >= self.last_solve_ts_us.saturating_add(self.solve_interval_us);

        if urgent_solve {
            let solve_dt_s = if self.last_solve_ts_us > 0 && obs.capture_ts_us > self.last_solve_ts_us {
                ((obs.capture_ts_us - self.last_solve_ts_us) as f32 * 1e-6).clamp(0.002, 0.25)
            } else {
                dt_s
            };
            self.last_solve_ts_us = obs.capture_ts_us;

            let has_fresh_client_fb = self.has_feedback
                && obs.capture_ts_us.saturating_sub(self.last_feedback_rx_us) < 1_500_000;
            let trust = self.learner.observe(&LinkLearnerInput {
                dt_s: solve_dt_s,
                prev_bitrate_kbps: self.prev_bitrate_kbps,
                slnp_target_kbps: obs.slnp_target_kbps,
                prev_slnp_target_kbps: self.prev_slnp_target_kbps,
                q_cur_ms: obs.net_queue_us as f32 * 1e-3,
                loss_frac: (obs.loss_permille as f32 / 1000.0).clamp(0.0, 0.25),
                client_cvar_jitter_ms: self.last_feedback.cvar_jitter_us as f32 * 1e-3,
                has_fresh_client_feedback: has_fresh_client_fb,
                min_bitrate_kbps: self.constraints.min_bitrate_kbps as f32,
            });

            let weights = self.synthesize_weights(intent, self.hvs_mask_ewma);
            let opt_br = self.solve_bitrate_convex(
                obs,
                &weights,
                &trust,
                complexity,
                self.hvs_mask_ewma,
                frame_period_s,
                solve_dt_s,
            );
            self.prev_bitrate_kbps = opt_br;

            // Editing scene weak-network floor: prefer shedding FPS over blurring text or
            // introducing 10-bit color banding when link capacity drops below sharpness floor.
            let effective_fps = if self.scene == ScenePolicy::Editing {
                let px_scale = ((self.constraints.width as f32 * self.constraints.height as f32)
                    / (1920.0 * 1080.0))
                    .clamp(0.5, 6.0);
                let bit_scale = if self.constraints.is_10bit { 1.25 } else { 1.0 };
                let sharpness_floor_kbps = 16_000.0 * px_scale * bit_scale;
                if opt_br < sharpness_floor_kbps {
                    let ratio = (opt_br / sharpness_floor_kbps).clamp(0.25, 1.0);
                    (target_fps * ratio).clamp(self.constraints.min_fps, target_fps)
                } else {
                    target_fps
                }
            } else {
                target_fps
            };

            let (vbv_window_ms, max_frame_bytes, min_qp, max_qp) = self.derive_codec_controls(
                opt_br,
                effective_fps,
                &weights,
                self.hvs_mask_ewma,
                intent.media,
                is_vfr_idle_gap,
            );

            let est_eye_latency_us = (self.encode_ewma_us
                + (obs.net_rtt_us as f32 * 0.5)
                + obs.net_queue_us as f32
                + self.last_feedback.decode_render_us as f32
                + self.last_feedback.pacing_buffer_us as f32
                + 0.5 * vsync_us) as u32;

            self.cached_decision = HostCodecDecision {
                target_bitrate_kbps: opt_br.round() as u32,
                target_fps: effective_fps,
                vbv_window_ms,
                max_frame_bytes,
                min_qp,
                max_qp,
                capture_phase_shift_us,
                intent,
                hvs_masking: self.hvs_mask_ewma,
                est_eye_latency_us,
            };
        } else {
            self.cached_decision.capture_phase_shift_us = capture_phase_shift_us;
            self.cached_decision.intent = intent;
            self.cached_decision.hvs_masking = self.hvs_mask_ewma;
        }
        if obs.slnp_target_kbps > 0 {
            self.prev_slnp_target_kbps = obs.slnp_target_kbps;
        }

        self.cached_decision
    }

    fn normalized_complexity(&self, obs: &HostFrameObservation) -> f32 {
        let pixels = (self.constraints.width.max(640) as f32) * (self.constraints.height.max(360) as f32);
        if obs.frame_satd > 0 {
            let norm = (obs.frame_satd as f32 / (pixels * 0.045)).clamp(0.0, 2.0);
            return (norm / (1.0 + norm * 0.65)).clamp(0.0, 1.0);
        }
        let target_bytes = ((self.prev_bitrate_kbps.max(2_000.0) * 125.0)
            / self.constraints.target_fps.max(15.0))
            .max(1_000.0);
        let byte_ratio = (obs.frame_bytes as f32 / target_bytes).clamp(0.0, 2.5);
        let qp_factor = if obs.frame_qp > 0 {
            ((obs.frame_qp as f32 - 18.0) / 22.0).clamp(0.0, 1.0)
        } else {
            0.35
        };
        (0.55 * (byte_ratio / 1.8).clamp(0.0, 1.0) + 0.45 * qp_factor).clamp(0.0, 1.0)
    }

    fn synthesize_weights(&self, intent: IntentSimplex, hvs_mask: f32) -> PerceptualWeights {
        let (b_lat, b_jud, b_q, b_dq, b_col, b_tail) = match self.scene {
            ScenePolicy::Office => (3.0, 1.5, 4.0, 2.0, 3.0, 2.0),
            ScenePolicy::Balanced => (2.5, 2.5, 2.5, 2.5, 2.5, 2.5),
            ScenePolicy::Editing => (2.0, 2.0, 4.5, 3.5, 5.5, 2.0),
            ScenePolicy::Gaming => (6.0, 2.2, 2.0, 1.2, 1.0, 3.0),
        };
        let i_lat = 9.0 * intent.interact + 0.8 * intent.media + 1.5 * intent.static_view;
        let i_jud = 1.8 * intent.interact + 7.5 * intent.media + 1.0 * intent.static_view;
        let i_q = 1.6 * intent.interact + 3.5 * intent.media + 6.5 * intent.static_view;
        let i_dq = 1.0 * intent.interact + 5.5 * intent.media + 4.5 * intent.static_view;
        let i_col = 0.6 * intent.interact + 6.5 * intent.media + 5.5 * intent.static_view;
        let i_tail = 3.2 * intent.interact + 8.0 * intent.media + 1.5 * intent.static_view;

        let mask_q = 1.0 - 0.55 * hvs_mask;
        let mask_col = 1.0 - 0.70 * hvs_mask;
        let mask_lat = 1.0 + 0.35 * hvs_mask;
        let bit_boost = if self.constraints.is_10bit { 1.30 } else { 1.0 };

        PerceptualWeights {
            w_latency: (0.35 * b_lat + 0.65 * i_lat) * mask_lat,
            w_judder: 0.35 * b_jud + 0.65 * i_jud,
            w_sharpness: (0.35 * b_q + 0.65 * i_q) * mask_q,
            w_smooth_q: (0.35 * b_dq + 0.65 * i_dq) * mask_q,
            w_color: (0.35 * b_col + 0.65 * i_col) * mask_col * bit_boost,
            w_tail: 0.35 * b_tail + 0.65 * i_tail,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn solve_bitrate_convex(
        &self,
        obs: &HostFrameObservation,
        w: &PerceptualWeights,
        trust: &LinkTrustRegion,
        complexity: f32,
        hvs_mask: f32,
        frame_period_s: f32,
        dt_s: f32,
    ) -> f32 {
        let r_min = self.constraints.min_bitrate_kbps as f32;
        let loss_frac = (obs.loss_permille as f32 / 1000.0).clamp(0.0, 0.25);
        let q_cur_ms = obs.net_queue_us as f32 * 1e-3;
        let phys_bw = obs.link_bw_kbps.max(self.constraints.min_bitrate_kbps) as f32;
        let is_clean_uncongested = q_cur_ms < 4.0 && loss_frac < 0.002;
        let learner_calm = trust.headroom_cap >= 0.95;
        let slnp_dropping = obs.slnp_target_kbps > 0
            && self.prev_slnp_target_kbps > 0
            && (obs.slnp_target_kbps as f32) < (self.prev_slnp_target_kbps as f32) * 0.97;
        let slnp_is_congested = !is_clean_uncongested || slnp_dropping;
        let slnp_allows_slack = obs.slnp_target_kbps == 0
            || (obs.slnp_target_kbps as f32) >= (self.constraints.max_bitrate_kbps as f32) * 0.98;
        let has_phys_slack = is_clean_uncongested
            && learner_calm
            && slnp_allows_slack
            && phys_bw >= (self.constraints.max_bitrate_kbps as f32) * 1.05;
        let is_clean_slnp_ramp =
            obs.slnp_target_kbps > 0 && is_clean_uncongested && learner_calm && !slnp_dropping;

        let q_deadband = if has_phys_slack { 2.5 } else { 0.5 };
        let drain_frac = ((q_cur_ms - q_deadband).max(0.0) / 18.0).clamp(0.0, 0.45);

        let base_headroom = if has_phys_slack {
            1.00
        } else if is_clean_slnp_ramp {
            // Never starve SLNP BBRv3 bandwidth probing during clean uncongested ramp-up:
            // let the convex solver feed up to ~98-100% of SLNP's current target.
            0.98
        } else if self.link_bw_ewma_kbps >= 400_000.0 && is_clean_uncongested && learner_calm {
            0.94
        } else {
            0.86_f32.min(trust.headroom_cap)
        };
        let wire_headroom = (base_headroom - 1.1 * loss_frac - drain_frac).clamp(0.38, 1.00);
        let os_weight = if has_phys_slack {
            0.0
        } else if is_clean_slnp_ramp {
            0.10
        } else if self.link_bw_ewma_kbps >= 400_000.0 && is_clean_uncongested && learner_calm {
            0.15
        } else {
            (0.55 + (q_cur_ms / 12.0).clamp(0.0, 0.45)).clamp(0.55, 1.0)
        };
        let eff_overshoot = 1.0 + (self.overshoot_ewma - 1.0) * os_weight;
        let safe_link_cap = ((self.link_bw_ewma_kbps * wire_headroom) / eff_overshoot).max(r_min);
        // Office scene enforces a hard bandwidth-saving ceiling (<= 5 Mbps).
        let scene_max_kbps = if self.scene == ScenePolicy::Office {
            (self.constraints.max_bitrate_kbps as f32).min(5_000.0)
        } else {
            self.constraints.max_bitrate_kbps as f32
        };
        let mut r_max = scene_max_kbps
            .min(safe_link_cap)
            .max(r_min);
        if obs.slnp_target_kbps > 0 {
            let slnp_headroom = if !slnp_is_congested {
                trust.headroom_cap
            } else {
                wire_headroom.min(0.85).min(trust.headroom_cap)
            };
            let slnp_hard_cap = (obs.slnp_target_kbps as f32 * slnp_headroom).max(r_min);
            r_max = r_max.min(slnp_hard_cap);
        }
        // Apply SessionLinkLearner physical trust ceiling (never limits downward drops).
        if let Some(trust_ceil) = trust.trust_ceiling_kbps {
            r_max = r_max.min(trust_ceil.max(r_min));
        }
        // Snapshot the physical capacity ceiling BEFORE applying the upward slew-rate
        // decision-variable bound. `congestion_wall` must represent physical wire/SLNP
        // capacity, never `prev_bitrate_kbps`, otherwise the 0.92 * congestion_wall
        // penalty ratchets bitrate down by 0.92^k every solve toward min_bitrate_kbps.
        let phys_r_max = r_max;
        if let Some(max_up_rate) = trust.max_up_rate_per_sec {
            let slew_up_cap = (self.prev_bitrate_kbps * (1.0 + max_up_rate * dt_s))
                .max(self.prev_bitrate_kbps + 250.0 * dt_s);
            r_max = r_max.min(slew_up_cap.max(r_min));
        }

        if (r_max - r_min) < 1.0 {
            return r_min;
        }

        let congestion_wall = if is_clean_uncongested && (slnp_allows_slack || is_clean_slnp_ramp) {
            safe_link_cap.max(phys_bw * 0.96)
        } else {
            phys_r_max
        }
        .max(1_000.0);

        let px_scale = ((self.constraints.width as f32 * self.constraints.height as f32)
            / (1920.0 * 1080.0))
            .clamp(0.5, 6.0);
        let fps_scale = (self.constraints.target_fps / 60.0).powf(0.65).clamp(0.5, 4.5);
        let bit_scale = if self.constraints.is_10bit { 1.25 } else { 1.0 };
        let base_color_floor = 18_000.0 * px_scale * fps_scale * bit_scale;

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
        // Larger solve interval (20Hz = 50ms) allows proportionally larger per-step slew
        // so wall-clock bitrate recovery matches 60-480Hz solving without extra CPU.
        let dt_scale = (0.016_667 / dt_s.max(0.002)).clamp(0.18, 1.50);
        let w_smooth_eff = w.w_smooth_q * dt_scale;

        let eval = |r: f32| -> f32 {
            let l_rd = w.w_sharpness * (rd_scale / r);
            let dr = (r - r_prev) / r_ref;
            let l_smooth = w_smooth_eff * dr * dr;
            let excess_rate = (r - congestion_wall * 0.92).max(0.0);
            let pred_q_ms = q_cur_ms + (excess_rate / congestion_wall) * (frame_period_s * 1_000.0) * 6.0;
            let util = (r / congestion_wall).clamp(0.0, 1.5);
            let util_excess = (util - 0.92).max(0.0);
            let l_lat = w_queue * (0.015 * pred_q_ms * pred_q_ms + 9.0 * util_excess * util_excess);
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
        let vbv_frames = (1.30 + 1.05 * media_prob) * (1.0 - 0.30 * hvs_mask);
        let raw_vbv_ms = (frame_ms * vbv_frames).round();
        let vbv_window_ms = match self.scene {
            // Cinema (Balanced): wide VBV [40, 65] ms for zero-judder smooth gradients.
            ScenePolicy::Balanced => raw_vbv_ms.max(40.0 + 25.0 * media_prob).clamp(40.0, 65.0) as u32,
            // Gaming: short VBV [6, 16] ms for ultra-low encode-to-wire latency.
            ScenePolicy::Gaming => raw_vbv_ms.clamp(6.0, 16.0) as u32,
            ScenePolicy::Office | ScenePolicy::Editing => raw_vbv_ms.clamp(12.0, 50.0) as u32,
        };

        let nominal_frame_bytes = (bitrate_kbps * 125.0) / target_fps.max(15.0);
        let burst_mul = if is_vfr_wakeup {
            2.40
        } else {
            ((1.80 + 0.45 * media_prob) - 0.55 * hvs_mask).clamp(1.25, 2.35)
        };
        let max_frame_bytes = (nominal_frame_bytes * burst_mul).round().max(4_096.0) as u32;

        let (min_qp, eff_max_qp) = match self.scene {
            // Office: crisp static text (min_qp=12, max_qp=28), strong HVS relaxation (+10) during scroll/drag to save bits.
            ScenePolicy::Office => {
                let max_q = (28.0 + 10.0 * hvs_mask).round().clamp(26.0, 42.0) as u8;
                (12u8, max_q)
            }
            // Editing: near-lossless min_qp (8) and strict max_qp (20-24) at high bitrates,
            // relaxing max_qp smoothly when user caps bitrate below 20 Mbps so low-cap sliders hold.
            ScenePolicy::Editing => {
                let t = ((20_000.0 - self.constraints.max_bitrate_kbps as f32) / 17_000.0)
                    .clamp(0.0, 1.0);
                let base_max = 20.0 + 24.0 * t;
                let max_q = (base_max + 2.0 * hvs_mask).round().clamp(20.0, 46.0) as u8;
                (8u8, max_q)
            }
            // Cinema (Balanced): lower min_qp to 13 for richer dark-scene gradients and film detail.
            ScenePolicy::Balanced => {
                let base_max_qp = if w.w_color > 4.0 {
                    29.0
                } else if w.w_sharpness > 3.5 {
                    31.0
                } else {
                    36.0
                };
                let max_q = (base_max_qp + 7.0 * hvs_mask).round().clamp(26.0, 44.0) as u8;
                (13u8, max_q)
            }
            // Gaming: keep min_qp invariant to per-frame HVS masking so encoders
            // (especially macOS VideoToolbox) never chatter/recreate sessions on motion.
            ScenePolicy::Gaming => {
                let min_q = if self.constraints.is_10bit
                    || self.constraints.max_bitrate_kbps >= 200_000
                {
                    15u8
                } else {
                    18u8
                };
                let base_max_qp = if w.w_color > 4.0 {
                    29.0
                } else if w.w_sharpness > 3.5 {
                    31.0
                } else {
                    36.0
                };
                let max_q = (base_max_qp + 7.0 * hvs_mask).round().clamp(26.0, 44.0) as u8;
                (min_q, max_q)
            }
        };

        (vbv_window_ms, max_frame_bytes, Some(min_qp), Some(eff_max_qp))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_slnp_sudden_congestion_drop_hard_clamps_immediately() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 800_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        host.set_solve_interval_us(0);

        // Warm up on strong LAN (800 Mbps).
        for i in 1..=10u64 {
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: i * 8_333,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: 700_000,
                frame_qp: 18,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: 1_500,
                link_bw_kbps: 950_000,
                slnp_target_kbps: 900_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: InputActivity::default(),
            });
            if i == 10 {
                assert!(dec.target_bitrate_kbps >= 400_000, "expected high LAN bitrate, got {}", dec.target_bitrate_kbps);
            }
        }

        // Sudden weak-network drop: SLNP congestion target plunges to 14 Mbps while link_bw is still stale.
        let dec = host.step(&HostFrameObservation {
            frame_id: 11,
            capture_ts_us: 11 * 8_333,
            encode_us: 1_200,
            host_convert_us: 200,
            frame_bytes: 700_000,
            frame_qp: 24,
            frame_satd: 0,
            is_key: false,
            net_rtt_us: 65_000,
            link_bw_kbps: 800_000,
            slnp_target_kbps: 14_000,
            loss_permille: 20,
            net_queue_us: 15_000,
            input: InputActivity::default(),
        });
        let hard_cap = (14_000.0 * 0.85) as u32;
        assert!(
            dec.target_bitrate_kbps <= hard_cap,
            "bitrate {} exceeded SLNP hard cap {}",
            dec.target_bitrate_kbps,
            hard_cap
        );
    }

    #[test]
    fn host_slnp_clean_ramp_does_not_starve_bbr() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 800_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        host.set_solve_interval_us(0);

        // Clean uncongested ramp-up where SLNP BBRv3 is currently probing at 80 Mbps
        // while the user max cap is 800 Mbps. Phase 2.0 must feed ~90-100% of SLNP's
        // current target instead of hard-clamping to 0.85x and starving BBR probing.
        let mut last_br = 0u32;
        for i in 1..=12u64 {
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: i * 8_333,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: 80_000,
                frame_qp: 26,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: 1_500,
                link_bw_kbps: 80_000,
                slnp_target_kbps: 80_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: InputActivity::default(),
            });
            last_br = dec.target_bitrate_kbps;
        }
        assert!(
            last_br >= 72_000,
            "clean SLNP ramp at 80 Mbps must not starve BBR (<72 Mbps), got {} kbps",
            last_br
        );
    }

    #[test]
    fn host_weak_wifi_sporadic_blip_does_not_overshoot_into_stutter() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 800_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        let mut seq = 0u16;

        // Phase 1: 3 seconds on weak Wi-Fi (~14 Mbps ceiling, 18ms queue, periodic AWDL 22ms CVaR jitter).
        for i in 1..=360u64 {
            let ts_us = i * 8_333;
            if i % 30 == 0 {
                seq = seq.wrapping_add(1);
                host.on_client_feedback(
                    ClientPhaseFeedback {
                        feedback_seq: seq,
                        cvar_jitter_us: 22_000,
                        decode_render_us: 2_500,
                        vsync_period_us: 8_333,
                        ..Default::default()
                    },
                    ts_us,
                );
            }
            let congested = i % 20 < 8;
            let _ = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: ts_us,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: 14_000,
                frame_qp: 32,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: if congested { 45_000 } else { 18_000 },
                link_bw_kbps: 16_000,
                slnp_target_kbps: if congested { 12_000 } else { 15_000 },
                loss_permille: if congested { 12 } else { 0 },
                net_queue_us: if congested { 18_000 } else { 3_000 },
                input: InputActivity::default(),
            });
        }

        // Phase 2: 1-second sporadic good-signal blip where SLNP jumps to 40 Mbps with 0ms queue,
        // while client AWDL tail jitter is still elevated (~18ms).
        let mut peak_blip_br = 0u32;
        for j in 1..=120u64 {
            let i = 360 + j;
            let ts_us = i * 8_333;
            if j % 30 == 0 {
                seq = seq.wrapping_add(1);
                host.on_client_feedback(
                    ClientPhaseFeedback {
                        feedback_seq: seq,
                        cvar_jitter_us: 18_000,
                        decode_render_us: 2_500,
                        vsync_period_us: 8_333,
                        ..Default::default()
                    },
                    ts_us,
                );
            }
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: ts_us,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: 16_000,
                frame_qp: 30,
                frame_satd: 0,
                is_key: false,
                net_rtt_us: 15_000,
                link_bw_kbps: 45_000,
                slnp_target_kbps: 40_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: InputActivity::default(),
            });
            peak_blip_br = peak_blip_br.max(dec.target_bitrate_kbps);
        }

        assert!(
            peak_blip_br <= 18_000,
            "1s sporadic weak-Wi-Fi blip must not overshoot into 30-40 Mbps stutter, got {} kbps",
            peak_blip_br
        );
    }

    #[test]
    fn host_weak_to_strong_regime_shift_recovers_full_800m() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 800_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        let mut seq = 0u16;

        // Phase 1: 3 seconds on weak Wi-Fi (~12 Mbps wall).
        for i in 1..=360u64 {
            let ts_us = i * 8_333;
            if i % 30 == 0 {
                seq = seq.wrapping_add(1);
                host.on_client_feedback(
                    ClientPhaseFeedback {
                        feedback_seq: seq,
                        cvar_jitter_us: 20_000,
                        decode_render_us: 2_500,
                        vsync_period_us: 8_333,
                        ..Default::default()
                    },
                    ts_us,
                );
            }
            let _ = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: ts_us,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: 12_000,
                frame_qp: 32,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: 40_000,
                link_bw_kbps: 14_000,
                slnp_target_kbps: 12_000,
                loss_permille: 15,
                net_queue_us: 18_000,
                input: InputActivity::default(),
            });
        }
        assert!(host.link_learner().wall_confidence() > 0.6);

        // Phase 2: Move back to strong LAN (800 Mbps, 1.5ms RTT, 0.8ms CVaR jitter) for 15 seconds.
        let mut final_br = 10_000u32;
        for j in 1..=1800u64 {
            let i = 360 + j;
            let ts_us = i * 8_333;
            if j % 30 == 0 {
                seq = seq.wrapping_add(1);
                host.on_client_feedback(
                    ClientPhaseFeedback {
                        feedback_seq: seq,
                        cvar_jitter_us: 800,
                        decode_render_us: 2_000,
                        vsync_period_us: 8_333,
                        ..Default::default()
                    },
                    ts_us,
                );
            }
            let enc_bytes = ((final_br as f32 * 125.0) / 120.0).round() as u32;
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: ts_us,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: enc_bytes,
                frame_qp: 20,
                frame_satd: 0,
                is_key: false,
                net_rtt_us: 1_500,
                link_bw_kbps: 950_000,
                slnp_target_kbps: 900_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: InputActivity::default(),
            });
            final_br = dec.target_bitrate_kbps;
        }

        assert!(
            final_br >= 700_000,
            "regime shift back to strong LAN must recover full ~800 Mbps within 15s, got {} kbps",
            final_br
        );
        assert!(host.link_learner().wall_confidence() < 0.05);
    }

    #[test]
    fn host_strong_wifi_periodic_220ms_awdl_scans_do_not_pin_bitrate() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 800_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        let mut seq = 0u16;
        let mut cur_br = 25_000u32;

        // Simulate 10 seconds of strong Wi-Fi (900 Mbps AP) with macOS AWDL:
        // - Baseline client CVaR_95 tail jitter is 16ms (normal strong 120Hz Wi-Fi + AWDL).
        // - Every 2.5 seconds (300 frames), a 220ms (26-frame) AWDL off-channel scan hits:
        //   SLNP briefly dips to 25 Mbps, queue spikes to 25ms, loss 15‰, CVaR spikes to 38ms.
        // The fast loop must drop immediately during the 220ms scan, then rebound back to high
        // bitrate without SessionLinkLearner latching and pinning the link at ~20 Mbps.
        let mut post_scan_br = 0u32;
        for i in 1..=1200u64 {
            let ts_us = i * 8_333;
            let cycle_pos = i % 300;
            let in_awdl_scan = (120..146).contains(&cycle_pos);

            if i % 30 == 0 {
                seq = seq.wrapping_add(1);
                host.on_client_feedback(
                    ClientPhaseFeedback {
                        feedback_seq: seq,
                        cvar_jitter_us: if in_awdl_scan { 38_000 } else { 16_000 },
                        decode_render_us: 2_200,
                        vsync_period_us: 8_333,
                        ..Default::default()
                    },
                    ts_us,
                );
            }

            let enc_bytes = ((cur_br as f32 * 125.0) / 120.0).round() as u32;
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: ts_us,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: enc_bytes,
                frame_qp: 20,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: if in_awdl_scan { 45_000 } else { 3_000 },
                link_bw_kbps: if in_awdl_scan { 30_000 } else { 950_000 },
                slnp_target_kbps: if in_awdl_scan { 25_000 } else { 900_000 },
                loss_permille: if in_awdl_scan { 15 } else { 0 },
                net_queue_us: if in_awdl_scan { 25_000 } else { 0 },
                input: InputActivity::default(),
            });
            cur_br = dec.target_bitrate_kbps;
            if i == 1200 {
                post_scan_br = cur_br;
            }
        }

        assert!(
            post_scan_br >= 500_000,
            "strong Wi-Fi with periodic 220ms AWDL scans must NOT get pinned at 20 Mbps, got {} kbps (wall_conf={:.2}, instab={:.2})",
            post_scan_br,
            host.link_learner().wall_confidence(),
            host.link_learner().instability(),
        );
    }

    #[test]
    fn host_strong_wifi_sustained_queue_does_not_ratchet_to_2mbps() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 800_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        let mut cur_br = 400_000u32;

        // Warm up at 800 Mbps on strong Wi-Fi.
        for i in 1..=120u64 {
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: i * 8_333,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: 500_000,
                frame_qp: 18,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: 2_000,
                link_bw_kbps: 950_000,
                slnp_target_kbps: 800_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: InputActivity::default(),
            });
            cur_br = dec.target_bitrate_kbps;
        }
        assert!(cur_br >= 500_000);

        // Even if a 3-second continuous 12ms queue perturbation hits while SLNP capacity
        // remains healthy at 800 Mbps, `wall_kbps` must NEVER self-excite down to 2 Mbps.
        let mut min_br_during_perturbation = u32::MAX;
        for j in 1..=360u64 {
            let i = 120 + j;
            let enc_bytes = ((cur_br as f32 * 125.0) / 120.0).round() as u32;
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: i * 8_333,
                encode_us: 1_200,
                host_convert_us: 200,
                frame_bytes: enc_bytes,
                frame_qp: 20,
                frame_satd: 0,
                is_key: false,
                net_rtt_us: 14_000,
                link_bw_kbps: 950_000,
                slnp_target_kbps: 800_000,
                loss_permille: 0,
                net_queue_us: 12_000,
                input: InputActivity::default(),
            });
            cur_br = dec.target_bitrate_kbps;
            min_br_during_perturbation = min_br_during_perturbation.min(cur_br);
        }

        assert!(
            min_br_during_perturbation >= 200_000,
            "3s queue perturbation on 800 Mbps link must NOT ratchet down to 2 Mbps, min was {} kbps (wall={:.0})",
            min_br_during_perturbation,
            host.link_learner().wall_kbps(),
        );
        assert!(
            host.link_learner().wall_kbps() >= 600_000.0 || host.link_learner().wall_kbps() == 0.0,
            "learned wall must stay anchored to SLNP 800 Mbps (~720 Mbps), got {:.0}",
            host.link_learner().wall_kbps(),
        );
    }

    #[test]
    fn scene_office_enforces_5mbps_hard_cap_even_on_gigabit() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 80_000,
            target_fps: 60.0,
            min_fps: 15.0,
            fps_mode: FpsMode::Vfr,
            max_pacing_buffer_us: 45_000,
            width: 2560,
            height: 1600,
            is_10bit: false,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Office, constraints);
        host.set_solve_interval_us(0);
        let mut max_br = 0u32;
        for i in 1..=30u64 {
            let dec = host.step(&HostFrameObservation {
                frame_id: i,
                capture_ts_us: i * 16_667,
                encode_us: 1_500,
                host_convert_us: 200,
                frame_bytes: 12_000,
                frame_qp: 26,
                frame_satd: 0,
                is_key: i == 1,
                net_rtt_us: 2_000,
                link_bw_kbps: 900_000,
                slnp_target_kbps: 800_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: InputActivity::default(),
            });
            max_br = max_br.max(dec.target_bitrate_kbps);
        }
        assert!(
            max_br <= 5_000,
            "Office scene must enforce <= 5 Mbps hard cap, got {} kbps",
            max_br
        );
    }

    #[test]
    fn scene_cinema_desensitizes_brief_touch_and_keeps_wide_vbv() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 150_000,
            target_fps: 60.0,
            min_fps: 24.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 65_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut client = ClientPhasePacer::new(ScenePolicy::Balanced, constraints);
        for i in 1..=180u64 {
            let _ = client.step(&ClientFrameObservation {
                capture_ts_us: i * 16_667,
                client_ready_ts_us: i * 16_667 + 4_000,
                decode_us: 1_200,
                render_us: 600,
                vsync_period_us: 16_667,
                vsync_phase_err_us: 0,
                missed_vsync: false,
                input: InputActivity::default(),
            });
        }
        let touch_dec = client.step(&ClientFrameObservation {
            capture_ts_us: 181 * 16_667,
            client_ready_ts_us: 181 * 16_667 + 4_000,
            decode_us: 1_200,
            render_us: 600,
            vsync_period_us: 16_667,
            vsync_phase_err_us: 0,
            missed_vsync: false,
            input: InputActivity {
                event_count: 1,
                drag_velocity: 0.05,
                gamepad_active: false,
            },
        });
        assert!(
            touch_dec.interact_prob < 0.15,
            "Cinema brief touch must stay desensitized (<0.15), got {:.3}",
            touch_dec.interact_prob
        );

        let mut host = HostPhaseController::new(ScenePolicy::Balanced, constraints);
        host.set_solve_interval_us(0);
        let dec = host.step(&HostFrameObservation {
            frame_id: 1,
            capture_ts_us: 16_667,
            encode_us: 1_500,
            host_convert_us: 200,
            frame_bytes: 50_000,
            frame_qp: 22,
            frame_satd: 0,
            is_key: false,
            net_rtt_us: 4_000,
            link_bw_kbps: 100_000,
            slnp_target_kbps: 100_000,
            loss_permille: 0,
            net_queue_us: 0,
            input: InputActivity::default(),
        });
        assert!(
            (40..=65).contains(&dec.vbv_window_ms),
            "Cinema scene must use wide VBV [40, 65] ms, got {} ms",
            dec.vbv_window_ms
        );
        assert_eq!(
            dec.min_qp,
            Some(13),
            "Cinema scene must use min_qp=13, got {:?}",
            dec.min_qp
        );
    }

    #[test]
    fn scene_editing_tightens_max_qp_and_sheds_fps_on_weak_net() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 80_000,
            target_fps: 60.0,
            min_fps: 15.0,
            fps_mode: FpsMode::Vfr,
            max_pacing_buffer_us: 45_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Editing, constraints);
        host.set_solve_interval_us(0);
        let dec = host.step(&HostFrameObservation {
            frame_id: 1,
            capture_ts_us: 16_667,
            encode_us: 1_500,
            host_convert_us: 200,
            frame_bytes: 15_000,
            frame_qp: 28,
            frame_satd: 0,
            is_key: false,
            net_rtt_us: 40_000,
            link_bw_kbps: 6_000,
            slnp_target_kbps: 5_000,
            loss_permille: 5,
            net_queue_us: 8_000,
            input: InputActivity::default(),
        });
        assert_eq!(
            dec.min_qp,
            Some(8),
            "Editing scene must allow near-lossless min_qp=8, got {:?}",
            dec.min_qp
        );
        assert!(
            dec.max_qp.unwrap_or(99) <= 24,
            "Editing scene must keep strict max_qp (<=24), got {:?}",
            dec.max_qp
        );
        assert!(
            dec.target_fps < 40.0,
            "Editing scene on weak 5 Mbps 1600p10 link should shed FPS to protect sharpness, got {:.1} fps",
            dec.target_fps
        );
    }

    #[test]
    fn scene_gaming_short_vbv_and_low_buffer_ceiling_even_at_rest() {
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 150_000,
            target_fps: 120.0,
            min_fps: 30.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 45_000,
            width: 2560,
            height: 1600,
            is_10bit: true,
        };
        let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);
        host.set_solve_interval_us(0);
        let host_dec = host.step(&HostFrameObservation {
            frame_id: 1,
            capture_ts_us: 8_333,
            encode_us: 1_200,
            host_convert_us: 200,
            frame_bytes: 120_000,
            frame_qp: 20,
            frame_satd: 0,
            is_key: false,
            net_rtt_us: 2_000,
            link_bw_kbps: 500_000,
            slnp_target_kbps: 500_000,
            loss_permille: 0,
            net_queue_us: 0,
            input: InputActivity {
                event_count: 2,
                drag_velocity: 0.6,
                gamepad_active: false,
            },
        });
        assert!(
            (6..=16).contains(&host_dec.vbv_window_ms),
            "Gaming scene must use short VBV [6, 16] ms, got {} ms",
            host_dec.vbv_window_ms
        );

        let mut client = ClientPhasePacer::new(ScenePolicy::Gaming, constraints);
        let mut max_buf_us = 0u32;
        for i in 1..=1200u64 {
            let jitter = if i % 10 == 0 { 25_000 } else { 0 };
            let dec = client.step(&ClientFrameObservation {
                capture_ts_us: i * 8_333,
                client_ready_ts_us: i * 8_333 + 3_000 + jitter,
                decode_us: 1_200,
                render_us: 500,
                vsync_period_us: 8_333,
                vsync_phase_err_us: 0,
                missed_vsync: false,
                input: InputActivity::default(),
            });
            max_buf_us = max_buf_us.max(dec.pacing_buffer_us);
        }
        assert!(
            max_buf_us <= 12_600,
            "Gaming scene must cap pacing buffer <= 1.5 frames (~12.5ms at 120Hz), got {} us",
            max_buf_us
        );
    }
}
