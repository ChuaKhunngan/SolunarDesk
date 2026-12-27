// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

use serde_derive::{Deserialize, Serialize};

/// Module identity & contract version for **Solunar Phase** (`solunar-phase`) —
/// the end-to-end frame-to-eye phase & experience engine uniting capture, native
/// hardware codecs (NVENC 12.1 / CUVID, AMD AMF v1.5.3, Intel oneVPL v2.18.0,
/// VideoToolbox), SLNP transport, and display pacing.
///
/// v1.0.0 pairs the baseline Adaptive Frame Pacer (AFP) with this vendor-agnostic
/// runtime codec control & telemetry contract, laying the foundation for next-gen
/// end-to-end frame-to-eye convex optimization.
pub const SOLUNAR_PHASE_NAME: &str = "solunar-phase";
pub const SOLUNAR_PHASE_VERSION: &str = "2.0.0";

/// Runtime encoder control parameters reserved for upper-layer closed-loop
/// controllers (adaptive frame pacing + SLNP).
///
/// All fields are optional/incremental so a controller can atomically adjust
/// any subset (e.g., bitrate + VBV window + frame byte ceiling + QP bounds +
/// immediate IDR) in a single hardware reconfiguration call without stalling
/// the GPU pipeline.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EncoderControlParams {
    /// Target bitrate in kbps (`Some(>0)` updates; `None` keeps current).
    pub kbitrate: Option<i32>,
    /// Target framerate in fps (`Some(>0)` updates; `None` keeps current).
    pub framerate: Option<i32>,
    /// VBV buffer duration in milliseconds:
    /// - `Some(ms)` with `ms > 0`: explicit VBV window (e.g., 16 ms for ~1 frame at 60 fps)
    /// - `Some(0)`: automatic low-latency window (~1.5 frames)
    /// - `None`: keep current setting
    pub vbv_window_ms: Option<i32>,
    /// Optional per-frame / VBV size ceiling in bytes:
    /// - `Some(Some(bytes))`: enable cap
    /// - `Some(None)`: clear cap
    /// - `None`: keep current setting
    pub max_frame_bytes: Option<Option<u32>>,
    /// Optional minimum QP floor (0..=51):
    /// - `Some(Some(qp))`: enable floor
    /// - `Some(None)`: disable floor
    /// - `None`: keep current setting
    pub min_qp: Option<Option<u8>>,
    /// Optional maximum QP ceiling (1..=51):
    /// - `Some(Some(qp))`: enable ceiling
    /// - `Some(None)`: disable ceiling
    /// - `None`: keep current setting
    pub max_qp: Option<Option<u8>>,
    /// Force the next encoded frame to be an IDR keyframe with inline SPS/PPS.
    pub force_idr: bool,
}

/// Hardware encoder telemetry snapshot for closed-loop pacing / SLNP feedback.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EncoderTelemetry {
    pub frames_encoded: u64,
    pub idr_count: u64,
    pub reconfig_count: u64,
    /// Hardware encode + bitstream lock time for the most recent frame (microseconds).
    pub last_encode_us: u32,
    /// GPU color/scale conversion time for the most recent frame (microseconds).
    pub last_convert_us: u32,
    /// Exponential moving average of `last_encode_us` (microseconds).
    pub avg_encode_us: u32,
    pub last_frame_bytes: u32,
    /// Average QP reported by hardware (`NV_ENC_LOCK_BITSTREAM::frameAvgQP`).
    pub last_frame_qp: u32,
    /// Spatial complexity / SATD reported by hardware (`NV_ENC_LOCK_BITSTREAM::frameSatd`).
    pub last_frame_satd: u32,
    pub last_frame_is_key: bool,
    pub current_bitrate_kbps: i32,
    pub current_framerate: i32,
    pub current_vbv_bits: u32,
    pub current_max_frame_bytes: u32,
    pub current_min_qp: Option<u8>,
    pub current_max_qp: Option<u8>,
}

/// Runtime decoder control parameters reserved for upper-layer pacing / SLNP.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecoderControlParams {
    /// Maximum display delay in frames (`0` = zero-latency immediate display; `0..=8`).
    pub max_display_delay: Option<u32>,
    /// Flush any buffered frames in the hardware decoder.
    pub flush: bool,
}

/// Hardware decoder telemetry snapshot for closed-loop pacing / SLNP feedback.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecoderTelemetry {
    pub frames_decoded: u64,
    pub reconfig_count: u64,
    pub error_count: u64,
    /// Hardware parse + decode + surface map time for the most recent frame (microseconds).
    pub last_decode_us: u32,
    /// GPU YUV->BGRA + D3D11 interop copy time for the most recent frame (microseconds).
    pub last_convert_us: u32,
    /// Exponential moving average of total decode + convert time (microseconds).
    pub avg_decode_us: u32,
    pub width: i32,
    pub height: i32,
    /// Bit depth (`8` or `10`).
    pub bit_depth: i32,
    /// Chroma format (`1` = 4:2:0, `3` = 4:4:4).
    pub chroma_format: i32,
    /// True if BT.2020 + SMPTE ST 2084 PQ (HDR10).
    pub is_hdr10: bool,
    pub dpb_surfaces: i32,
    pub max_display_delay: u32,
    /// True if zero-copy direct CUDA-D3D11 interop onto the output ring is active.
    pub direct_interop: bool,
}
