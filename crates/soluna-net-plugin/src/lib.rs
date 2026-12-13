//! Hot-swappable `libsoluna_net` dynamic library plugin.
//!
//! Build independently without touching the desktop app or Flutter UI:
//!   cargo build -p soluna-net-plugin --release

use std::{
    ffi::{c_char, c_void, CStr},
    slice,
    sync::Arc,
    time::Duration,
};

use hbb_common::{
    bytes::Bytes,
    sodiumoxide::crypto::secretbox::Key,
    tokio::{
        net::UdpSocket,
        runtime::{Builder, Runtime},
    },
    Stream,
};
use soluna_protocol::{
    plugin_abi::{
        CongestionFeedbackV1, CongestionSampleV1, KcpTuningV1, RendezvousPortProbe,
        SolunaNetPluginV1, ABI_ERR_BUFFER_TOO_SMALL, ABI_ERR_EOF, ABI_ERR_FAILED,
        ABI_ERR_INVALID_ARG, ABI_ERR_TIMEOUT, ABI_OK, PUNCH_FLAGS_SOLUNAR_DEFAULT,
    },
    port_hint::{pack_port_hint, unpack_port_hint, PortHint},
    punch::{punch_packet, punch_tid, PUNCH_ACK, PUNCH_PACKET_LEN, PUNCH_PROBE},
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};
use soluna_transport::{input_lane, KcpOptions, KcpStream, SolunaCongestionController};

const PLUGIN_NAME: &[u8] = b"soluna-net-default\0";
const PLUGIN_VERSION: &[u8] = concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes();

extern "C" fn abi_pack_port_hint(hint: PortHint) -> i32 {
    pack_port_hint(hint)
}

extern "C" fn abi_unpack_port_hint(raw: i32) -> PortHint {
    unpack_port_hint(raw)
}

extern "C" fn abi_make_punch_packet(is_ack: u8, tid: u64, out_buf: *mut u8) -> i32 {
    if out_buf.is_null() {
        return ABI_ERR_INVALID_ARG;
    }
    let tag = if is_ack != 0 { &PUNCH_ACK } else { &PUNCH_PROBE };
    let pkt = punch_packet(tag, tid);
    unsafe {
        std::ptr::copy_nonoverlapping(pkt.as_ptr(), out_buf, PUNCH_PACKET_LEN);
    }
    ABI_OK
}

extern "C" fn abi_parse_punch_tid(
    is_ack: u8,
    data: *const u8,
    len: usize,
    out_tid: *mut u64,
) -> i32 {
    if data.is_null() || out_tid.is_null() {
        return ABI_ERR_INVALID_ARG;
    }
    let bytes = unsafe { slice::from_raw_parts(data, len) };
    let tag = if is_ack != 0 { &PUNCH_ACK } else { &PUNCH_PROBE };
    match punch_tid(bytes, tag) {
        Some(tid) => {
            unsafe { *out_tid = tid };
            ABI_OK
        }
        None => ABI_ERR_FAILED,
    }
}

extern "C" fn abi_runtime_create() -> *mut c_void {
    match Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => Box::into_raw(Box::new(rt)) as *mut c_void,
        Err(_) => std::ptr::null_mut(),
    }
}

extern "C" fn abi_runtime_destroy(rt: *mut c_void) {
    if !rt.is_null() {
        unsafe {
            drop(Box::from_raw(rt as *mut Runtime));
        }
    }
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

extern "C" fn abi_kcp_connect(
    rt: *mut c_void,
    local_addr: *const c_char,
    peer_addr: *const c_char,
    timeout_ms: u64,
    cc_enabled: u8,
    out_session: *mut *mut c_void,
    out_primary_lane: *mut *mut c_void,
) -> i32 {
    if rt.is_null() || out_session.is_null() || out_primary_lane.is_null() {
        return ABI_ERR_INVALID_ARG;
    }
    let (Some(local), Some(peer)) = (unsafe { cstr_to_str(local_addr) }, unsafe {
        cstr_to_str(peer_addr)
    }) else {
        return ABI_ERR_INVALID_ARG;
    };
    let runtime = unsafe { &*(rt as *const Runtime) };
    let opts = KcpOptions::with_congestion_control(cc_enabled != 0);
    let res = runtime.block_on(async {
        let sock = UdpSocket::bind(local).await?;
        sock.connect(peer).await?;
        KcpStream::connect_with_options(Arc::new(sock), Duration::from_millis(timeout_ms), opts)
            .await
    });
    match res {
        Ok((session, stream)) => {
            unsafe {
                *out_session = Box::into_raw(Box::new(session)) as *mut c_void;
                *out_primary_lane = Box::into_raw(Box::new(stream)) as *mut c_void;
            }
            ABI_OK
        }
        Err(_) => ABI_ERR_FAILED,
    }
}

extern "C" fn abi_kcp_accept(
    rt: *mut c_void,
    local_addr: *const c_char,
    peer_addr: *const c_char,
    timeout_ms: u64,
    cc_enabled: u8,
    out_session: *mut *mut c_void,
    out_primary_lane: *mut *mut c_void,
) -> i32 {
    if rt.is_null() || out_session.is_null() || out_primary_lane.is_null() {
        return ABI_ERR_INVALID_ARG;
    }
    let (Some(local), Some(peer)) = (unsafe { cstr_to_str(local_addr) }, unsafe {
        cstr_to_str(peer_addr)
    }) else {
        return ABI_ERR_INVALID_ARG;
    };
    let runtime = unsafe { &*(rt as *const Runtime) };
    let opts = KcpOptions::with_congestion_control(cc_enabled != 0);
    let res = runtime.block_on(async {
        let sock = UdpSocket::bind(local).await?;
        sock.connect(peer).await?;
        KcpStream::accept_with_options(
            Arc::new(sock),
            Duration::from_millis(timeout_ms),
            None,
            opts,
        )
        .await
    });
    match res {
        Ok((session, stream)) => {
            unsafe {
                *out_session = Box::into_raw(Box::new(session)) as *mut c_void;
                *out_primary_lane = Box::into_raw(Box::new(stream)) as *mut c_void;
            }
            ABI_OK
        }
        Err(_) => ABI_ERR_FAILED,
    }
}

extern "C" fn abi_kcp_open_input_lane(
    rt: *mut c_void,
    session: *mut c_void,
    key_32: *const u8,
    dial: u8,
    out_lane: *mut *mut c_void,
) -> i32 {
    if rt.is_null() || session.is_null() || key_32.is_null() || out_lane.is_null() {
        return ABI_ERR_INVALID_ARG;
    }
    let key_bytes = unsafe { slice::from_raw_parts(key_32, 32) };
    let Some(key) = Key::from_slice(key_bytes) else {
        return ABI_ERR_INVALID_ARG;
    };
    let runtime = unsafe { &*(rt as *const Runtime) };
    let kcp = unsafe { &*(session as *const KcpStream) };
    let sibling = kcp.sibling();
    match runtime.block_on(input_lane::open(sibling, key, dial != 0)) {
        Ok(stream) => {
            unsafe {
                *out_lane = Box::into_raw(Box::new(stream)) as *mut c_void;
            }
            ABI_OK
        }
        Err(_) => ABI_ERR_FAILED,
    }
}

extern "C" fn abi_kcp_peer_silent_ms(session: *mut c_void) -> i64 {
    if session.is_null() {
        return -1;
    }
    let kcp = unsafe { &*(session as *const KcpStream) };
    kcp.peer_silent_for()
        .map(|d| d.as_millis() as i64)
        .unwrap_or(-1)
}

extern "C" fn abi_kcp_session_destroy(session: *mut c_void) {
    if !session.is_null() {
        unsafe {
            drop(Box::from_raw(session as *mut KcpStream));
        }
    }
}

extern "C" fn abi_lane_send_bytes(
    rt: *mut c_void,
    lane: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    if rt.is_null() || lane.is_null() || (data.is_null() && len > 0) {
        return ABI_ERR_INVALID_ARG;
    }
    let runtime = unsafe { &*(rt as *const Runtime) };
    let stream = unsafe { &mut *(lane as *mut Stream) };
    let payload = if len == 0 {
        Bytes::new()
    } else {
        Bytes::copy_from_slice(unsafe { slice::from_raw_parts(data, len) })
    };
    match runtime.block_on(stream.send_bytes(payload)) {
        Ok(()) => ABI_OK,
        Err(_) => ABI_ERR_FAILED,
    }
}

extern "C" fn abi_lane_send_raw(
    rt: *mut c_void,
    lane: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    if rt.is_null() || lane.is_null() || (data.is_null() && len > 0) {
        return ABI_ERR_INVALID_ARG;
    }
    let runtime = unsafe { &*(rt as *const Runtime) };
    let stream = unsafe { &mut *(lane as *mut Stream) };
    let payload = if len == 0 {
        Vec::new()
    } else {
        unsafe { slice::from_raw_parts(data, len) }.to_vec()
    };
    match runtime.block_on(stream.send_raw(payload)) {
        Ok(()) => ABI_OK,
        Err(_) => ABI_ERR_FAILED,
    }
}

extern "C" fn abi_lane_recv(
    rt: *mut c_void,
    lane: *mut c_void,
    timeout_ms: u64,
    out_buf: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    if rt.is_null() || lane.is_null() || out_buf.is_null() || out_len.is_null() {
        return ABI_ERR_INVALID_ARG;
    }
    let runtime = unsafe { &*(rt as *const Runtime) };
    let stream = unsafe { &mut *(lane as *mut Stream) };
    match runtime.block_on(stream.next_timeout(timeout_ms)) {
        Some(Ok(bytes)) => {
            unsafe { *out_len = bytes.len() };
            if bytes.len() > cap {
                return ABI_ERR_BUFFER_TOO_SMALL;
            }
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len());
            }
            ABI_OK
        }
        Some(Err(_)) => ABI_ERR_EOF,
        None => ABI_ERR_TIMEOUT,
    }
}

extern "C" fn abi_lane_destroy(lane: *mut c_void) {
    if !lane.is_null() {
        unsafe {
            drop(Box::from_raw(lane as *mut Stream));
        }
    }
}

extern "C" fn abi_choose_rendezvous_port(probes: *const RendezvousPortProbe, len: usize) -> u16 {
    if probes.is_null() || len == 0 {
        return 0;
    }
    let slice = unsafe { slice::from_raw_parts(probes, len) };
    if let Some(p) = slice.iter().find(|p| p.udp_ok != 0 && p.tcp_ok != 0) {
        return p.port;
    }
    if let Some(p) = slice.iter().find(|p| p.tcp_ok != 0) {
        return p.port;
    }
    slice.iter().find(|p| p.udp_ok != 0).map_or(0, |p| p.port)
}

extern "C" fn abi_kcp_tuning(congestion_control_hint: u8) -> KcpTuningV1 {
    KcpTuningV1 {
        congestion_control: u8::from(congestion_control_hint != 0),
        direct_input_lane: 1,
        relay_fallback_delay_ms: 0,
    }
}

extern "C" fn abi_punch_strategy_flags() -> u32 {
    PUNCH_FLAGS_SOLUNAR_DEFAULT
}

extern "C" fn abi_cc_create(initial_bitrate_kbps: u32) -> *mut c_void {
    Box::into_raw(Box::new(SolunaCongestionController::new(
        initial_bitrate_kbps,
    ))) as *mut c_void
}

extern "C" fn abi_cc_on_sample(
    cc: *mut c_void,
    sample: CongestionSampleV1,
) -> CongestionFeedbackV1 {
    if cc.is_null() {
        return CongestionFeedbackV1::default();
    }
    let controller = unsafe { &mut *(cc as *mut SolunaCongestionController) };
    controller.on_sample(sample)
}

extern "C" fn abi_cc_destroy(cc: *mut c_void) {
    if !cc.is_null() {
        unsafe {
            drop(Box::from_raw(cc as *mut SolunaCongestionController));
        }
    }
}

static PLUGIN_V1: SolunaNetPluginV1 = SolunaNetPluginV1 {
    abi_version: NET_PLUGIN_ABI_VERSION,
    protocol_version: TRANSPORT_PROTOCOL_VERSION,
    plugin_name: PLUGIN_NAME.as_ptr() as *const c_char,
    plugin_version: PLUGIN_VERSION.as_ptr() as *const c_char,
    pack_port_hint: abi_pack_port_hint,
    unpack_port_hint: abi_unpack_port_hint,
    make_punch_packet: abi_make_punch_packet,
    parse_punch_tid: abi_parse_punch_tid,
    runtime_create: abi_runtime_create,
    runtime_destroy: abi_runtime_destroy,
    kcp_connect: abi_kcp_connect,
    kcp_accept: abi_kcp_accept,
    kcp_open_input_lane: abi_kcp_open_input_lane,
    kcp_peer_silent_ms: abi_kcp_peer_silent_ms,
    kcp_session_destroy: abi_kcp_session_destroy,
    lane_send_bytes: abi_lane_send_bytes,
    lane_send_raw: abi_lane_send_raw,
    lane_recv: abi_lane_recv,
    lane_destroy: abi_lane_destroy,
    choose_rendezvous_port: abi_choose_rendezvous_port,
    kcp_tuning: abi_kcp_tuning,
    punch_strategy_flags: abi_punch_strategy_flags,
    cc_create: abi_cc_create,
    cc_on_sample: abi_cc_on_sample,
    cc_destroy: abi_cc_destroy,
};

#[no_mangle]
pub unsafe extern "C" fn soluna_net_plugin_v1() -> *const SolunaNetPluginV1 {
    &PLUGIN_V1
}

#[no_mangle]
pub extern "C" fn soluna_choose_rendezvous_port(
    probes: *const RendezvousPortProbe,
    len: usize,
) -> u16 {
    abi_choose_rendezvous_port(probes, len)
}

#[no_mangle]
pub extern "C" fn soluna_kcp_tuning(congestion_control_hint: u8) -> KcpTuningV1 {
    abi_kcp_tuning(congestion_control_hint)
}

#[no_mangle]
pub extern "C" fn soluna_punch_strategy_flags() -> u32 {
    abi_punch_strategy_flags()
}

#[no_mangle]
pub extern "C" fn soluna_cc_create(initial_bitrate_kbps: u32) -> *mut c_void {
    abi_cc_create(initial_bitrate_kbps)
}

#[no_mangle]
pub extern "C" fn soluna_cc_on_sample(
    cc: *mut c_void,
    sample: CongestionSampleV1,
) -> CongestionFeedbackV1 {
    abi_cc_on_sample(cc, sample)
}

#[no_mangle]
pub extern "C" fn soluna_cc_destroy(cc: *mut c_void) {
    abi_cc_destroy(cc)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plugin_vtable_matches_abi_and_strategy_hooks() {
        let vt = unsafe { &*soluna_net_plugin_v1() };
        assert_eq!(vt.abi_version, NET_PLUGIN_ABI_VERSION);
        assert_eq!(vt.protocol_version, TRANSPORT_PROTOCOL_VERSION);

        let probes = [
            RendezvousPortProbe {
                port: 21116,
                udp_ok: 0,
                tcp_ok: 1,
            },
            RendezvousPortProbe {
                port: 31116,
                udp_ok: 1,
                tcp_ok: 1,
            },
        ];
        assert_eq!(
            (vt.choose_rendezvous_port)(probes.as_ptr(), probes.len()),
            31116
        );
        assert_eq!(
            soluna_choose_rendezvous_port(probes.as_ptr(), probes.len()),
            31116
        );

        let tuning = (vt.kcp_tuning)(0);
        assert_eq!(tuning.congestion_control, 0);
        assert_eq!(tuning.direct_input_lane, 1);

        let flags = (vt.punch_strategy_flags)();
        assert_eq!(flags, PUNCH_FLAGS_SOLUNAR_DEFAULT);

        let cc = (vt.cc_create)(8_000);
        assert!(!cc.is_null());
        let fb = (vt.cc_on_sample)(
            cc,
            CongestionSampleV1 {
                rtt_ms: 140,
                min_rtt_ms: 20,
                owd_gradient_ms: 40,
                loss_permille: 60,
                ..Default::default()
            },
        );
        assert_eq!(fb.congestion_level, soluna_protocol::plugin_abi::CONGESTION_LEVEL_CONGESTED);
        assert!(fb.target_bitrate_kbps < 8_000);
        assert!(fb.drop_video_after_ms <= 100);
        (vt.cc_destroy)(cc);
    }
}
