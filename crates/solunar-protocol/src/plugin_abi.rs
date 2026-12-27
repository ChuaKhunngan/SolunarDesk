// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Stable C-ABI v1 for hot-swappable `libsolunar_net` transport plugins.
//!
//! Both the plugin (`crates/solunar-net-plugin`) and the host loader
//! (`solunar_transport::plugin_loader`) compile against this exact table so
//! symbol layouts and protocol versions are guaranteed to match.

use core::ffi::{c_char, c_void};

use crate::port_hint::PortHint;

/// Exported entry symbol name inside `libsolunar_net.{dylib,so,dll}`.
pub const PLUGIN_ENTRY_SYMBOL: &str = "solunar_net_plugin_v1";
/// Backwards-compatible legacy entry symbol for pre-rename `soluna_*` plugins.
pub const LEGACY_PLUGIN_ENTRY_SYMBOL: &str = "soluna_net_plugin_v1";

/// Return codes for C-ABI calls.
pub const ABI_OK: i32 = 0;
pub const ABI_ERR_INVALID_ARG: i32 = -1;
pub const ABI_ERR_FAILED: i32 = -2;
pub const ABI_ERR_TIMEOUT: i32 = -3;
pub const ABI_ERR_EOF: i32 = -4;
pub const ABI_ERR_BUFFER_TOO_SMALL: i32 = -5;

/// Bitflags controlling runtime P2P punch & transport strategy.
pub const PUNCH_FLAG_MULTI_PORT_PROBE: u32 = 1 << 0;
pub const PUNCH_FLAG_GATEWAY_MAPPING: u32 = 1 << 1;
pub const PUNCH_FLAG_SPRAY_CANDIDATES: u32 = 1 << 2;
pub const PUNCH_FLAG_DIRECT_INPUT_LANE: u32 = 1 << 3;
pub const PUNCH_FLAG_TURBO_KCP: u32 = 1 << 4;
/// Give UDP/KCP a short head start over TCP punch (e.g. on Wi-Fi LAN) so sessions
/// use KCP pacing + independent input lane instead of single-stream TCP HoL blocking.
pub const PUNCH_FLAG_PREFER_UDP: u32 = 1 << 5;

/// Upper 16 bits of `punch_strategy_flags()` optionally encode an explicit
/// `tcp_punch_fallback_delay_ms` (`u16`, 0 = use default when `PUNCH_FLAG_PREFER_UDP` is set).
/// This keeps ABI v4 binary compatibility while letting any external kernel tune
/// the exact head start given to UDP+KCP punching before firing the pure-TCP fallback.
pub const PUNCH_TCP_FALLBACK_DELAY_SHIFT: u32 = 16;
pub const DEFAULT_SOLUNAR_TCP_FALLBACK_DELAY_MS: u64 = 1200;

/// Pack a custom pure-TCP punch fallback delay (in ms) into `punch_strategy_flags()`.
pub const fn with_tcp_fallback_delay_ms(flags: u32, delay_ms: u16) -> u32 {
    (flags & 0x0000_FFFF) | ((delay_ms as u32) << PUNCH_TCP_FALLBACK_DELAY_SHIFT)
}

/// Decode the kernel's pure-TCP punch fallback delay in milliseconds.
///
/// - If bits 16..31 are non-zero, returns that exact value in ms.
/// - Otherwise, if `PUNCH_FLAG_PREFER_UDP` is set, returns `DEFAULT_SOLUNAR_TCP_FALLBACK_DELAY_MS` (1200ms).
/// - Otherwise (e.g. `rustdesk-native`), returns 0 (parallel TCP race immediately).
pub const fn punch_tcp_fallback_delay_ms(flags: u32) -> u64 {
    let explicit = (flags >> PUNCH_TCP_FALLBACK_DELAY_SHIFT) as u64;
    if explicit > 0 {
        explicit
    } else if (flags & PUNCH_FLAG_PREFER_UDP) != 0 {
        DEFAULT_SOLUNAR_TCP_FALLBACK_DELAY_MS
    } else {
        0
    }
}

/// Default aggressive Solunar P2P strategy flags.
pub const PUNCH_FLAGS_SOLUNAR_DEFAULT: u32 = PUNCH_FLAG_MULTI_PORT_PROBE
    | PUNCH_FLAG_GATEWAY_MAPPING
    | PUNCH_FLAG_SPRAY_CANDIDATES
    | PUNCH_FLAG_DIRECT_INPUT_LANE
    | PUNCH_FLAG_TURBO_KCP
    | PUNCH_FLAG_PREFER_UDP;

/// Vanilla RustDesk compatibility strategy flags (no multi-port probe / spray / gateway mapping).
pub const PUNCH_FLAGS_RUSTDESK_NATIVE: u32 = 0;

/// Single rendezvous port probe outcome passed across the C-ABI boundary.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RendezvousPortProbe {
    pub port: u16,
    pub udp_ok: u8,
    pub tcp_ok: u8,
}

/// Runtime KCP & sibling-lane tuning profile returned across the C-ABI boundary.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KcpTuningV1 {
    /// 1 = enable KCP congestion control (`nc=0`), 0 = turbo (`nc=1`).
    pub congestion_control: u8,
    /// 1 = open dedicated encrypted input sibling lane when supported.
    pub direct_input_lane: u8,
    /// Preferred relay fallback delay in milliseconds (0 = host default).
    pub relay_fallback_delay_ms: u32,
}

/// Congestion severity levels reported by a plugin congestion controller.
pub const CONGESTION_LEVEL_NORMAL: u8 = 0;
pub const CONGESTION_LEVEL_ELEVATED: u8 = 1;
pub const CONGESTION_LEVEL_CONGESTED: u8 = 2;

/// Network telemetry sample fed into the pluggable congestion controller (ABI v3).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CongestionSampleV1 {
    /// Latest measured RTT / delay sample in milliseconds.
    pub rtt_ms: u32,
    /// Baseline minimum RTT observed on this link in milliseconds (0 if unknown).
    pub min_rtt_ms: u32,
    /// Estimated queueing delay gradient in milliseconds (positive = queue growing).
    pub owd_gradient_ms: i32,
    /// Packet loss ratio in permille (0..=1000, e.g. 25 = 2.5% loss).
    pub loss_permille: u32,
    /// Estimated bytes currently in flight (0 if unknown).
    pub inflight_bytes: u32,
    /// Bytes acknowledged during the sample window (0 if unknown).
    pub acked_bytes: u32,
    /// Sample window duration in milliseconds.
    pub elapsed_ms: u32,
    /// Current encoder/session bitrate in kbps (0 if unknown).
    pub current_bitrate_kbps: u32,
}

/// Real-time transport & encoder feedback returned by the plugin congestion controller (ABI v3).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CongestionFeedbackV1 {
    /// Recommended encoder target bitrate in kbps.
    pub target_bitrate_kbps: u32,
    /// Recommended sender pacing rate in kbps (typically ~1.25x target bitrate; 0 = unpaced).
    pub pacing_rate_kbps: u32,
    /// Maximum burst size allowed by the sender pacer in bytes.
    pub max_burst_bytes: u32,
    /// Adaptive video frame drop deadline in milliseconds (0 = host default).
    pub drop_video_after_ms: u32,
    /// Congestion state: `CONGESTION_LEVEL_NORMAL` (0), `ELEVATED` (1), `CONGESTED` (2).
    pub congestion_level: u8,
}

impl Default for CongestionFeedbackV1 {
    fn default() -> Self {
        Self {
            target_bitrate_kbps: 8_000,
            pacing_rate_kbps: 10_000,
            max_burst_bytes: 16 * 1024,
            drop_video_after_ms: 180,
            congestion_level: CONGESTION_LEVEL_NORMAL,
        }
    }
}

/// Callback invoked by an attached transport plugin to emit an outbound datagram
/// over the host's NAT-punched UDP socket (or virtual link).
///
/// Must be non-blocking and return `ABI_OK` (0) on success.
pub type DatagramSendFn = extern "C" fn(ctx: *mut c_void, data: *const u8, len: usize) -> i32;

/// Function table returned by `solunar_net_plugin_v1()`.
#[repr(C)]
pub struct SolunarNetPluginV1 {
    pub abi_version: u32,
    pub protocol_version: u32,
    pub plugin_name: *const c_char,
    pub plugin_version: *const c_char,

    // Pure paired protocol codecs
    pub pack_port_hint: extern "C" fn(hint: PortHint) -> i32,
    pub unpack_port_hint: extern "C" fn(raw: i32) -> PortHint,
    pub make_punch_packet: extern "C" fn(is_ack: u8, tid: u64, out_buf: *mut u8) -> i32,
    pub parse_punch_tid:
        extern "C" fn(is_ack: u8, data: *const u8, len: usize, out_tid: *mut u64) -> i32,

    // Plugin-owned async runtime lifecycle
    pub runtime_create: extern "C" fn() -> *mut c_void,
    pub runtime_destroy: extern "C" fn(rt: *mut c_void),

    // KCP session & dedicated encrypted input sibling lane
    pub kcp_connect: extern "C" fn(
        rt: *mut c_void,
        local_addr: *const c_char,
        peer_addr: *const c_char,
        timeout_ms: u64,
        cc_enabled: u8,
        out_session: *mut *mut c_void,
        out_primary_lane: *mut *mut c_void,
    ) -> i32,
    pub kcp_accept: extern "C" fn(
        rt: *mut c_void,
        local_addr: *const c_char,
        peer_addr: *const c_char,
        timeout_ms: u64,
        cc_enabled: u8,
        out_session: *mut *mut c_void,
        out_primary_lane: *mut *mut c_void,
    ) -> i32,
    pub kcp_open_input_lane: extern "C" fn(
        rt: *mut c_void,
        session: *mut c_void,
        key_32: *const u8,
        dial: u8,
        out_lane: *mut *mut c_void,
    ) -> i32,
    pub kcp_peer_silent_ms: extern "C" fn(session: *mut c_void) -> i64,
    pub kcp_session_destroy: extern "C" fn(session: *mut c_void),

    // Lane I/O (video primary lane or encrypted input sibling lane)
    pub lane_send_bytes:
        extern "C" fn(rt: *mut c_void, lane: *mut c_void, data: *const u8, len: usize) -> i32,
    pub lane_send_raw:
        extern "C" fn(rt: *mut c_void, lane: *mut c_void, data: *const u8, len: usize) -> i32,
    pub lane_recv: extern "C" fn(
        rt: *mut c_void,
        lane: *mut c_void,
        timeout_ms: u64,
        out_buf: *mut u8,
        cap: usize,
        out_len: *mut usize,
    ) -> i32,
    pub lane_destroy: extern "C" fn(lane: *mut c_void),

    // Pluggable runtime network strategy hooks (ABI v2)
    pub choose_rendezvous_port:
        extern "C" fn(probes: *const RendezvousPortProbe, len: usize) -> u16,
    pub kcp_tuning: extern "C" fn(congestion_control_hint: u8) -> KcpTuningV1,
    pub punch_strategy_flags: extern "C" fn() -> u32,

    // Pluggable stateful congestion control & pacing hooks (ABI v3)
    pub cc_create: extern "C" fn(initial_bitrate_kbps: u32) -> *mut c_void,
    pub cc_on_sample:
        extern "C" fn(cc: *mut c_void, sample: CongestionSampleV1) -> CongestionFeedbackV1,
    pub cc_destroy: extern "C" fn(cc: *mut c_void),

    // Mihomo-style full data-plane transport attachment over host-owned datagrams (ABI v4).
    // Preserves host NAT-punched UDP sockets without duplicating OS FDs across FFI:
    // 1. Host calls `transport_create` (non-blocking) to get `out_session`.
    // 2. Host starts feeding inbound UDP datagrams via `session_feed_datagram`.
    // 3. Host calls `session_handshake` to complete connect/accept and get `out_primary_lane`.
    pub transport_create: extern "C" fn(
        rt: *mut c_void,
        cc_enabled: u8,
        host_ctx: *mut c_void,
        send_datagram: DatagramSendFn,
        init_packet: *const u8,
        init_len: usize,
        out_session: *mut *mut c_void,
    ) -> i32,
    pub session_handshake: extern "C" fn(
        rt: *mut c_void,
        session: *mut c_void,
        is_server: u8,
        timeout_ms: u64,
        out_primary_lane: *mut *mut c_void,
    ) -> i32,
    pub session_feed_datagram: extern "C" fn(
        session: *mut c_void,
        data: *const u8,
        len: usize,
    ) -> i32,
}

pub type PluginEntryFn = unsafe extern "C" fn() -> *const SolunarNetPluginV1;

// `SolunarNetPluginV1` only holds immutable static C strings and function pointers.
unsafe impl Sync for SolunarNetPluginV1 {}
