// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! **Solunar Pulse** (`solunar-pulse`) — pure-Rust next-generation remote desktop
//! transport kernel exported over SolunarDesk C-ABI v4 (Mihomo hot-swappable plugin).
//!
//! Zero KCP, zero TCP, zero C/libclang dependencies:
//! - `SLNP` v1 dual-lane zero-HoL UDP protocol (`LANE_PRIMARY` + `LANE_INPUT` AES-256-GCM)
//! - Sliding-Window RLNC FEC over GF(256) (0-RTT loss recovery)
//! - BBRv3 explicit `RTprop` + `BtlBw` + Anti-Burst microsecond pacer + bounded BDP inflight cap
//! - 2× redundant input duplication on jittery/lossy links

/// Compile-time module version embedded inside `solunar-pulse`.
pub const MODULE_VERSION: &str = env!("CARGO_PKG_VERSION");

pub mod bbr;
pub mod crypto;
pub mod engine;
pub mod gf256;
pub mod protocol;

use std::{
    ffi::{c_char, c_void, CStr},
    panic::{catch_unwind, AssertUnwindSafe},
    slice,
    sync::{Arc, Mutex as StdMutex},
    time::Duration,
};

use bytes::Bytes;
use solunar_protocol::{
    plugin_abi::{
        with_tcp_fallback_delay_ms, CongestionFeedbackV1, CongestionSampleV1, DatagramSendFn,
        KcpTuningV1, RendezvousPortProbe, SolunarNetPluginV1, ABI_ERR_BUFFER_TOO_SMALL, ABI_ERR_EOF,
        ABI_ERR_FAILED, ABI_ERR_INVALID_ARG, ABI_ERR_TIMEOUT, ABI_OK, PUNCH_FLAGS_SOLUNAR_DEFAULT,
    },
    port_hint::{pack_port_hint, unpack_port_hint, PortHint},
    punch::{punch_packet, punch_tid, PUNCH_ACK, PUNCH_PACKET_LEN, PUNCH_PROBE},
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};
use tokio::{
    net::UdpSocket,
    runtime::{Builder, Runtime},
    sync::oneshot,
};

use crate::{
    bbr::PulseBbrState,
    engine::{EngineCmd, PulseLaneHandle, PulseSession},
};

const PLUGIN_NAME: &[u8] = b"solunar-pulse\0";
const PLUGIN_VERSION: &[u8] = concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes();

#[inline]
fn ffi_catch<T, F: FnOnce() -> T>(default: T, f: F) -> T {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(default)
}

struct DatagramCallback {
    ctx: *mut c_void,
    send_fn: DatagramSendFn,
}

unsafe impl Send for DatagramCallback {}
unsafe impl Sync for DatagramCallback {}

impl DatagramCallback {
    #[inline]
    fn send(&self, data: &[u8]) -> bool {
        (self.send_fn)(self.ctx, data.as_ptr(), data.len()) == ABI_OK
    }
}

struct PulseSessionHandle {
    session: PulseSession,
    datagram_out: Option<Arc<StdMutex<Option<DatagramCallback>>>>,
}

impl Drop for PulseSessionHandle {
    fn drop(&mut self) {
        let _ = self.session.cmd_tx.send(EngineCmd::Shutdown);
        if let Some(sink) = self.datagram_out.take() {
            if let Ok(mut guard) = sink.lock() {
                *guard = None;
            }
        }
    }
}

/// Shared BBR state across the plugin's congestion controller & active session.
fn shared_bbr() -> &'static Arc<StdMutex<PulseBbrState>> {
    static BBR: std::sync::OnceLock<Arc<StdMutex<PulseBbrState>>> = std::sync::OnceLock::new();
    BBR.get_or_init(|| Arc::new(StdMutex::new(PulseBbrState::new(25_000))))
}

/// Queues the Client's latest 22-byte `ClientPhaseFeedback` (4Hz) for piggybacking
/// onto the next outgoing SLNP `PKT_PONG` packet (0 extra UDP packets).
pub fn set_outgoing_client_phase_feedback(fb22: [u8; 22]) {
    if let Ok(mut bbr) = shared_bbr().lock() {
        bbr.outgoing_client_phase_feedback = Some(fb22);
    }
}

/// Takes the latest 22-byte `ClientPhaseFeedback` received by the Host via SLNP `PKT_PONG`,
/// returning `None` if no fresh feedback has arrived since the last drain.
pub fn take_latest_client_phase_feedback() -> Option<[u8; 22]> {
    shared_bbr()
        .lock()
        .ok()
        .and_then(|mut bbr| bbr.latest_client_phase_feedback.take())
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

extern "C" fn abi_pack_port_hint(hint: PortHint) -> i32 {
    ffi_catch(0, || pack_port_hint(hint))
}

extern "C" fn abi_unpack_port_hint(raw: i32) -> PortHint {
    ffi_catch(PortHint::default(), || unpack_port_hint(raw))
}

extern "C" fn abi_make_punch_packet(is_ack: u8, tid: u64, out_buf: *mut u8) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if out_buf.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let tag = if is_ack != 0 { &PUNCH_ACK } else { &PUNCH_PROBE };
        let pkt = punch_packet(tag, tid);
        unsafe {
            std::ptr::copy_nonoverlapping(pkt.as_ptr(), out_buf, PUNCH_PACKET_LEN);
        }
        ABI_OK
    })
}

extern "C" fn abi_parse_punch_tid(
    is_ack: u8,
    data: *const u8,
    len: usize,
    out_tid: *mut u64,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if data.is_null() || out_tid.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let slice = unsafe { slice::from_raw_parts(data, len) };
        let tag = if is_ack != 0 { &PUNCH_ACK } else { &PUNCH_PROBE };
        match punch_tid(slice, tag) {
            Some(tid) => {
                unsafe { *out_tid = tid };
                ABI_OK
            }
            None => ABI_ERR_FAILED,
        }
    })
}

#[cfg(windows)]
#[link(name = "winmm")]
extern "system" {
    fn timeBeginPeriod(uPeriod: u32) -> u32;
}

extern "C" fn abi_runtime_create() -> *mut c_void {
    ffi_catch(std::ptr::null_mut(), || {
        #[cfg(windows)]
        unsafe {
            // Enable 1ms OS timer resolution on Windows (default is 15.625ms = 64Hz!).
            let _ = timeBeginPeriod(1);
        }
        match Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("solunar-pulse")
            .build()
        {
            Ok(rt) => Box::into_raw(Box::new(rt)) as *mut c_void,
            Err(_) => std::ptr::null_mut(),
        }
    })
}

extern "C" fn abi_runtime_destroy(rt: *mut c_void) {
    ffi_catch((), || {
        if !rt.is_null() {
            unsafe {
                drop(Box::from_raw(rt as *mut Runtime));
            }
        }
    });
}

fn spawn_udp_session(
    runtime: &Runtime,
    local: &str,
    peer: &str,
    is_server: bool,
    timeout_ms: u64,
) -> Result<(PulseSessionHandle, PulseLaneHandle), i32> {
    let sock = runtime
        .block_on(async {
            let s = UdpSocket::bind(local).await?;
            s.connect(peer).await?;
            Ok::<_, std::io::Error>(Arc::new(s))
        })
        .map_err(|_| ABI_ERR_FAILED)?;

    let sock_tx = sock.clone();
    let session = PulseSession::spawn(runtime, None, shared_bbr().clone(), move |pkt: &[u8]| {
        sock_tx.try_send(pkt).is_ok()
    });

    let dg_in = session.datagram_in.clone();
    let sock_rx = sock;
    runtime.spawn(async move {
        let mut buf = vec![0u8; 4096];
        while let Ok(n) = sock_rx.recv(&mut buf).await {
            if dg_in.send(Bytes::copy_from_slice(&buf[..n])).is_err() {
                break;
            }
        }
    });

    let (tx, rx) = oneshot::channel();
    if session
        .cmd_tx
        .send(EngineCmd::Handshake {
            is_server,
            reply: tx,
        })
        .is_err()
    {
        return Err(ABI_ERR_FAILED);
    }
    let lane = runtime
        .block_on(async { tokio::time::timeout(Duration::from_millis(timeout_ms), rx).await })
        .map_err(|_| ABI_ERR_TIMEOUT)?
        .map_err(|_| ABI_ERR_FAILED)?
        .map_err(|_| ABI_ERR_FAILED)?;

    Ok((
        PulseSessionHandle {
            session,
            datagram_out: None,
        },
        lane,
    ))
}

extern "C" fn abi_kcp_connect(
    rt: *mut c_void,
    local_addr: *const c_char,
    peer_addr: *const c_char,
    timeout_ms: u64,
    _cc_enabled: u8,
    out_session: *mut *mut c_void,
    out_primary_lane: *mut *mut c_void,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || out_session.is_null() || out_primary_lane.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let (Some(local), Some(peer)) = (unsafe { cstr_to_str(local_addr) }, unsafe {
            cstr_to_str(peer_addr)
        }) else {
            return ABI_ERR_INVALID_ARG;
        };
        let runtime = unsafe { &*(rt as *const Runtime) };
        match spawn_udp_session(runtime, local, peer, false, timeout_ms) {
            Ok((sess, lane)) => {
                unsafe {
                    *out_session = Box::into_raw(Box::new(sess)) as *mut c_void;
                    *out_primary_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(code) => code,
        }
    })
}

extern "C" fn abi_kcp_accept(
    rt: *mut c_void,
    local_addr: *const c_char,
    peer_addr: *const c_char,
    timeout_ms: u64,
    _cc_enabled: u8,
    out_session: *mut *mut c_void,
    out_primary_lane: *mut *mut c_void,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || out_session.is_null() || out_primary_lane.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let (Some(local), Some(peer)) = (unsafe { cstr_to_str(local_addr) }, unsafe {
            cstr_to_str(peer_addr)
        }) else {
            return ABI_ERR_INVALID_ARG;
        };
        let runtime = unsafe { &*(rt as *const Runtime) };
        match spawn_udp_session(runtime, local, peer, true, timeout_ms) {
            Ok((sess, lane)) => {
                unsafe {
                    *out_session = Box::into_raw(Box::new(sess)) as *mut c_void;
                    *out_primary_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(code) => code,
        }
    })
}

extern "C" fn abi_transport_create(
    rt: *mut c_void,
    _cc_enabled: u8,
    host_ctx: *mut c_void,
    send_datagram: DatagramSendFn,
    init_packet: *const u8,
    init_len: usize,
    out_session: *mut *mut c_void,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || out_session.is_null() || (init_packet.is_null() && init_len > 0) {
            return ABI_ERR_INVALID_ARG;
        }
        let runtime = unsafe { &*(rt as *const Runtime) };
        let init_pkt = if init_len > 0 {
            Some(Bytes::copy_from_slice(unsafe {
                slice::from_raw_parts(init_packet, init_len)
            }))
        } else {
            None
        };
        let sink_guard = Arc::new(StdMutex::new(Some(DatagramCallback {
            ctx: host_ctx,
            send_fn: send_datagram,
        })));
        let sink_tx = sink_guard.clone();
        let session = PulseSession::spawn(runtime, init_pkt, shared_bbr().clone(), move |pkt: &[u8]| {
            sink_tx
                .lock()
                .ok()
                .and_then(|g| g.as_ref().map(|cb| cb.send(pkt)))
                .unwrap_or(false)
        });
        let handle = PulseSessionHandle {
            session,
            datagram_out: Some(sink_guard),
        };
        unsafe {
            *out_session = Box::into_raw(Box::new(handle)) as *mut c_void;
        }
        ABI_OK
    })
}

extern "C" fn abi_session_handshake(
    rt: *mut c_void,
    session: *mut c_void,
    is_server: u8,
    timeout_ms: u64,
    out_primary_lane: *mut *mut c_void,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || session.is_null() || out_primary_lane.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let runtime = unsafe { &*(rt as *const Runtime) };
        let handle = unsafe { &*(session as *const PulseSessionHandle) };
        let (tx, rx) = oneshot::channel();
        if handle
            .session
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: is_server != 0,
                reply: tx,
            })
            .is_err()
        {
            return ABI_ERR_FAILED;
        }
        match runtime.block_on(async { tokio::time::timeout(Duration::from_millis(timeout_ms), rx).await }) {
            Ok(Ok(Ok(lane))) => {
                unsafe {
                    *out_primary_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(_) => ABI_ERR_TIMEOUT,
            _ => ABI_ERR_FAILED,
        }
    })
}

extern "C" fn abi_session_feed_datagram(
    session: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if session.is_null() || (data.is_null() && len > 0) {
            return ABI_ERR_INVALID_ARG;
        }
        let handle = unsafe { &*(session as *const PulseSessionHandle) };
        let bytes = if len == 0 {
            Bytes::new()
        } else {
            Bytes::copy_from_slice(unsafe { slice::from_raw_parts(data, len) })
        };
        if handle.session.datagram_in.send(bytes).is_ok() {
            ABI_OK
        } else {
            ABI_ERR_EOF
        }
    })
}

extern "C" fn abi_kcp_open_input_lane(
    rt: *mut c_void,
    session: *mut c_void,
    key_32: *const u8,
    dial: u8,
    out_lane: *mut *mut c_void,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || session.is_null() || key_32.is_null() || out_lane.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let mut key = [0u8; 32];
        key.copy_from_slice(unsafe { slice::from_raw_parts(key_32, 32) });
        let runtime = unsafe { &*(rt as *const Runtime) };
        let handle = unsafe { &*(session as *const PulseSessionHandle) };
        let (tx, rx) = oneshot::channel();
        let is_audio = (dial & 0x80) != 0;
        let is_dial = (dial & 0x01) != 0;
        let cmd = if is_audio {
            EngineCmd::OpenAudioLane {
                key_32: key,
                dial: is_dial,
                reply: tx,
            }
        } else {
            EngineCmd::OpenInputLane {
                key_32: key,
                dial: is_dial,
                reply: tx,
            }
        };
        if handle.session.cmd_tx.send(cmd).is_err() {
            return ABI_ERR_FAILED;
        }
        match runtime.block_on(async { tokio::time::timeout(Duration::from_secs(5), rx).await }) {
            Ok(Ok(Ok(lane))) => {
                unsafe {
                    *out_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            _ => ABI_ERR_FAILED,
        }
    })
}

extern "C" fn abi_kcp_peer_silent_ms(session: *mut c_void) -> i64 {
    ffi_catch(-1, || {
        if session.is_null() {
            return -1;
        }
        let handle = unsafe { &*(session as *const PulseSessionHandle) };
        handle.session.peer_silent_ms()
    })
}

extern "C" fn abi_kcp_session_destroy(session: *mut c_void) {
    ffi_catch((), || {
        if !session.is_null() {
            unsafe {
                drop(Box::from_raw(session as *mut PulseSessionHandle));
            }
        }
    });
}

extern "C" fn abi_lane_send_bytes(
    _rt: *mut c_void,
    lane: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if lane.is_null() || (data.is_null() && len > 0) {
            return ABI_ERR_INVALID_ARG;
        }
        let handle = unsafe { &*(lane as *const PulseLaneHandle) };
        let bytes = if len == 0 {
            Bytes::new()
        } else {
            Bytes::copy_from_slice(unsafe { slice::from_raw_parts(data, len) })
        };
        if handle.send(bytes) {
            ABI_OK
        } else {
            ABI_ERR_EOF
        }
    })
}

extern "C" fn abi_lane_send_raw(
    rt: *mut c_void,
    lane: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    abi_lane_send_bytes(rt, lane, data, len)
}

extern "C" fn abi_lane_recv(
    rt: *mut c_void,
    lane: *mut c_void,
    timeout_ms: u64,
    out_buf: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || lane.is_null() || out_buf.is_null() || out_len.is_null() {
            return ABI_ERR_INVALID_ARG;
        }
        let runtime = unsafe { &*(rt as *const Runtime) };
        let handle = unsafe { &*(lane as *const PulseLaneHandle) };
        let Ok(mut rx) = handle.rx.lock() else {
            return ABI_ERR_FAILED;
        };
        let res = runtime.block_on(async {
            tokio::time::timeout(Duration::from_millis(timeout_ms), rx.recv()).await
        });
        match res {
            Ok(Some(Some(bytes))) => {
                unsafe { *out_len = bytes.len() };
                if bytes.len() > cap {
                    return ABI_ERR_BUFFER_TOO_SMALL;
                }
                unsafe {
                    std::ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len());
                }
                ABI_OK
            }
            Ok(Some(None)) | Ok(None) => ABI_ERR_EOF,
            Err(_) => ABI_ERR_TIMEOUT,
        }
    })
}

extern "C" fn abi_lane_destroy(lane: *mut c_void) {
    ffi_catch((), || {
        if !lane.is_null() {
            unsafe {
                drop(Box::from_raw(lane as *mut PulseLaneHandle));
            }
        }
    });
}

extern "C" fn abi_choose_rendezvous_port(probes: *const RendezvousPortProbe, len: usize) -> u16 {
    ffi_catch(0, || {
        if probes.is_null() || len == 0 {
            return 0;
        }
        let slice = unsafe { slice::from_raw_parts(probes, len) };
        if let Some(p) = slice.iter().find(|p| p.port == 443 && p.udp_ok != 0 && p.tcp_ok != 0) {
            return p.port;
        }
        if let Some(p) = slice.iter().find(|p| p.udp_ok != 0 && p.tcp_ok != 0) {
            return p.port;
        }
        if let Some(p) = slice.iter().find(|p| p.tcp_ok != 0) {
            return p.port;
        }
        slice.iter().find(|p| p.udp_ok != 0).map_or(0, |p| p.port)
    })
}

extern "C" fn abi_kcp_tuning(_congestion_control_hint: u8) -> KcpTuningV1 {
    KcpTuningV1 {
        congestion_control: 0,
        direct_input_lane: 1,
        relay_fallback_delay_ms: 0,
    }
}

extern "C" fn abi_punch_strategy_flags() -> u32 {
    // Give UDP+SLNP punch 2800ms before firing pure-TCP fallback (UDP+NAT probe takes ~1.9s),
    // guaranteeing 100% Direct Solunar Pulse win rate on LAN without TCP stealing the race.
    with_tcp_fallback_delay_ms(PUNCH_FLAGS_SOLUNAR_DEFAULT, 2800)
}

extern "C" fn abi_cc_create(initial_bitrate_kbps: u32) -> *mut c_void {
    ffi_catch(std::ptr::null_mut(), || {
        if let Ok(mut bbr) = shared_bbr().lock() {
            *bbr = PulseBbrState::new(initial_bitrate_kbps.max(15_000));
        }
        Box::into_raw(Box::new(shared_bbr().clone())) as *mut c_void
    })
}

extern "C" fn abi_cc_on_sample(
    cc: *mut c_void,
    sample: CongestionSampleV1,
) -> CongestionFeedbackV1 {
    ffi_catch(CongestionFeedbackV1::default(), || {
        if cc.is_null() {
            return CongestionFeedbackV1::default();
        }
        let bbr = unsafe { &*(cc as *const Arc<StdMutex<PulseBbrState>>) };
        match bbr.lock() {
            Ok(mut state) => state.on_host_sample(sample),
            Err(_) => CongestionFeedbackV1::default(),
        }
    })
}

extern "C" fn abi_cc_destroy(cc: *mut c_void) {
    ffi_catch((), || {
        if !cc.is_null() {
            unsafe {
                drop(Box::from_raw(cc as *mut Arc<StdMutex<PulseBbrState>>));
            }
        }
    });
}

static PLUGIN_V1: SolunarNetPluginV1 = SolunarNetPluginV1 {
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
    transport_create: abi_transport_create,
    session_handshake: abi_session_handshake,
    session_feed_datagram: abi_session_feed_datagram,
};

#[no_mangle]
pub unsafe extern "C" fn solunar_net_plugin_v1() -> *const SolunarNetPluginV1 {
    &PLUGIN_V1
}
