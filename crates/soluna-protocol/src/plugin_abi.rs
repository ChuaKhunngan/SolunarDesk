//! Stable C-ABI v1 for hot-swappable `libsoluna_net` transport plugins.
//!
//! Both the plugin (`crates/soluna-net-plugin`) and the host loader
//! (`soluna_transport::plugin_loader`) compile against this exact table so
//! symbol layouts and protocol versions are guaranteed to match.

use core::ffi::{c_char, c_void};

use crate::port_hint::PortHint;

/// Exported entry symbol name inside `libsoluna_net.{dylib,so,dll}`.
pub const PLUGIN_ENTRY_SYMBOL: &str = "soluna_net_plugin_v1";

/// Return codes for C-ABI calls.
pub const ABI_OK: i32 = 0;
pub const ABI_ERR_INVALID_ARG: i32 = -1;
pub const ABI_ERR_FAILED: i32 = -2;
pub const ABI_ERR_TIMEOUT: i32 = -3;
pub const ABI_ERR_EOF: i32 = -4;
pub const ABI_ERR_BUFFER_TOO_SMALL: i32 = -5;

/// Function table returned by `soluna_net_plugin_v1()`.
#[repr(C)]
pub struct SolunaNetPluginV1 {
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
}

pub type PluginEntryFn = unsafe extern "C" fn() -> *const SolunaNetPluginV1;

// `SolunaNetPluginV1` only holds immutable static C strings and function pointers.
unsafe impl Sync for SolunaNetPluginV1 {}
