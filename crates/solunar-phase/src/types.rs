// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Core data types for Solunar-Phase 2.0 end-to-end convex perceptual control.

/// User-facing high-level scene intent preset (maps to base perceptual weights).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ScenePolicy {
    Office,
    #[default]
    Balanced,
    Editing,
    Gaming,
}

/// Real-time continuous intent simplex: components are non-negative and sum to 1.0.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct IntentSimplex {
    /// Active mouse/keyboard/gamepad manipulation (demands minimal motion-to-photon latency).
    pub interact: f32,
    /// Passive continuous media / video playback (demands zero judder & color fidelity).
    pub media: f32,
    /// Static reading / text / photo inspection (demands maximum sharpness & color stability).
    pub static_view: f32,
}

impl Default for IntentSimplex {
    fn default() -> Self {
        Self {
            interact: 0.5,
            media: 0.0,
            static_view: 0.5,
        }
    }
}

/// Dynamic perceptual weights synthesized from ScenePolicy prior, IntentSimplex, and HVS masking.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PerceptualWeights {
    /// End-to-end motion-to-photon latency weight (w_L).
    pub w_latency: f32,
    /// Frame cadence / inter-frame interval stability weight (w_J).
    pub w_judder: f32,
    /// Spatial sharpness / rate-distortion weight (w_Q).
    pub w_sharpness: f32,
    /// Inter-frame quality smoothness / anti-breathing weight (w_dQ).
    pub w_smooth_q: f32,
    /// Color & tonal fidelity / 10-bit gradient protection weight (w_C).
    pub w_color: f32,
    /// Tail-risk late-frame / VSync-miss CVaR penalty weight (w_tail).
    pub w_tail: f32,
}

/// Real-time input channel observation for the current frame window.
#[derive(Clone, Copy, Debug, Default)]
pub struct InputActivity {
    /// Number of mouse/keyboard/gamepad events observed in this frame window.
    pub event_count: u32,
    /// Normalized pointer/drag/scroll velocity in [0.0, 1.0] (e.g., rapid window drag -> ~1.0).
    pub drag_velocity: f32,
    /// True if gamepad analog/button activity is ongoing.
    pub gamepad_active: bool,
}

/// Frame rate pacing mode (matches `VideoQoS::FpsMode` in SolunarDesk).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum FpsMode {
    /// Variable Frame Rate (desktop idle drops to 1–5 fps, bursts immediately on motion/input).
    #[default]
    Vfr,
    /// Constant Frame Rate (steady 60/120/240/480 Hz capture cadence).
    Cfr,
}

/// Complete per-frame pipeline observation from frame generation to client display.
#[derive(Clone, Copy, Debug)]
pub struct FrameObservation {
    /// Monotonic frame sequence index.
    pub frame_id: u64,
    /// Server monotonic capture timestamp (microseconds).
    pub capture_ts_us: u64,
    /// Client monotonic frame-ready-after-decode timestamp (microseconds).
    pub client_ready_ts_us: u64,
    /// Hardware encode + bitstream lock duration (microseconds).
    pub encode_us: u32,
    /// Host GPU color/scale conversion duration (microseconds).
    pub host_convert_us: u32,
    /// Encoded frame size (bytes).
    pub frame_bytes: u32,
    /// Hardware average QP (0 if backend like Intel oneVPL does not expose it).
    pub frame_qp: u32,
    /// Hardware spatial-temporal complexity SATD/SAD (0 if unavailable).
    pub frame_satd: u32,
    /// True if this frame is an IDR/keyframe.
    pub is_key: bool,
    /// Estimated network propagation + queue RTT (microseconds).
    pub net_rtt_us: u32,
    /// Observed one-way network transit delay (microseconds, relative or clock-synced).
    pub net_owd_us: u32,
    /// SLNP / Pulse live estimated delivery bandwidth `BtlBw` (kbps).
    pub link_bw_kbps: u32,
    /// SLNP / Pulse BBRv3 live congestion-control target envelope (kbps, up to 1,000,000).
    /// When 0, falls back to `link_bw_kbps`.
    pub slnp_target_kbps: u32,
    /// Recent packet loss rate in permille (0..=1000).
    pub loss_permille: u16,
    /// Current estimated transport send queue backlog (microseconds).
    pub net_queue_us: u32,
    /// Client hardware decode duration (microseconds).
    pub decode_us: u32,
    /// Client GPU YUV->BGRA & render submission duration (microseconds).
    pub render_us: u32,
    /// Client display VSync period (microseconds, e.g., 16667 for 60Hz, 8333 for 120Hz, 2083 for 480Hz).
    pub vsync_period_us: u32,
    /// Signed phase error between frame arrival and optimal VSync deadline (microseconds).
    /// Positive means arrived after target margin; negative means arrived early.
    pub vsync_phase_err_us: i32,
    /// Whether the frame missed its scheduled VSync slot.
    pub missed_vsync: bool,
    /// Input activity during this frame window.
    pub input: InputActivity,
}

/// Physical & user-configured hard bounds that the optimizer MUST NEVER violate.
#[derive(Clone, Copy, Debug)]
pub struct PipelineConstraints {
    /// Minimum allowed video bitrate (kbps).
    pub min_bitrate_kbps: u32,
    /// Maximum user/profile allowed video bitrate (kbps, e.g. up to 800_000..1_000_000).
    pub max_bitrate_kbps: u32,
    /// Target nominal frame rate (fps, e.g. 60.0, 120.0, 240.0, 480.0).
    pub target_fps: f32,
    /// Minimum safe frame rate floor (fps).
    pub min_fps: f32,
    /// VFR vs CFR capture/streaming mode.
    pub fps_mode: FpsMode,
    /// Maximum allowed pacing buffer cushion (microseconds).
    pub max_pacing_buffer_us: u32,
    /// Video frame width in pixels (used to normalize SATD/complexity & bpp).
    pub width: u32,
    /// Video frame height in pixels.
    pub height: u32,
    /// Whether the pipeline is carrying 10-bit color (P010 / HDR10 / 10-bit SDR).
    pub is_10bit: bool,
}

impl Default for PipelineConstraints {
    fn default() -> Self {
        Self {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 80_000,
            target_fps: 60.0,
            min_fps: 24.0,
            fps_mode: FpsMode::Cfr,
            max_pacing_buffer_us: 45_000, // 45ms hard ceiling even in pure cinema mode
            width: 2560,
            height: 1600,
            is_10bit: true,
        }
    }
}

/// Unified control decision emitted by Solunar-Phase 2.0 on every control tick.
/// Directly maps to `EncoderControlParams` (SLNP) and `DecoderControlParams` + Pacer (AFP).
#[derive(Clone, Copy, Debug)]
pub struct PhaseDecision {
    /// Optimal target encoder bitrate (kbps).
    pub target_bitrate_kbps: u32,
    /// Optimal effective target frame rate (fps), respecting hardware encode physics.
    pub target_fps: f32,
    /// Optimal VBV buffer window (ms) for `EncoderControlParams::vbv_window_ms`.
    pub vbv_window_ms: u32,
    /// Optimal per-frame byte ceiling (bytes) for `EncoderControlParams::max_frame_bytes`.
    pub max_frame_bytes: u32,
    /// Optimal min QP bound (prevents wasting bits on static frames).
    pub min_qp: Option<u8>,
    /// Optimal max QP bound (protects sharpness & 10-bit color gradients; relaxes slightly under HVS masking).
    pub max_qp: Option<u8>,
    /// Optimal client pacing buffer cushion B_k* (microseconds, slew-rate limited).
    pub pacing_buffer_us: u32,
    /// Optimal hardware decoder display delay (`DecoderControlParams::max_display_delay`, 0..=4).
    pub max_display_delay: u32,
    /// Recommended server-side capture phase nudge (microseconds) to phase-lock onto client VSync.
    pub capture_phase_shift_us: i32,
    /// Current continuous intent simplex.
    pub intent: IntentSimplex,
    /// Current HVS motion/scene-cut spatial masking factor M_k in [0.0, 1.0].
    pub hvs_masking: f32,
    /// Synthesized perceptual weights used for this solve.
    pub weights: PerceptualWeights,
    /// Current CVaR tail jitter estimate (microseconds).
    pub cvar_jitter_us: u32,
    /// Estimated total motion-to-photon-to-eye latency (microseconds).
    pub est_eye_latency_us: u32,
}
