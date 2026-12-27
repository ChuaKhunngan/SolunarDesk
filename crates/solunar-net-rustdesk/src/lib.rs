// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Hot-swappable `libsolunar_net_rustdesk` C-ABI v4 dynamic library plugin.
//!
//! Implements vanilla RustDesk-compatible network behavior as an external Mihomo-style
//! kernel that can be dropped into `<config_dir>/kernels/` and hot-swapped against
//! `libsolunar_net` without recompiling the desktop client:
//! - Standard port 21116 preference (`choose_rendezvous_port`)
//! - Vanilla punch flags (`PUNCH_FLAGS_RUSTDESK_NATIVE = 0`, no spray / UPnP / multi-port)
//! - Vanilla KCP tuning (`direct_input_lane = 0`, respects host CC hint)
//! - Unpaced pass-through congestion feedback (`pacing_rate_kbps = 0`, defers to host VideoQoS)
//! - Full C-ABI v4 datagram data plane with `catch_unwind` guards and split TX/RX pump.

/// Compile-time module version embedded inside `solunar-net-rustdesk`.
pub const MODULE_VERSION: &str = env!("CARGO_PKG_VERSION");

use std::{
    ffi::{c_char, c_void, CStr},
    panic::{catch_unwind, AssertUnwindSafe},
    slice,
    sync::{Arc, Mutex as StdMutex},
    time::Duration,
};

use hbb_common::{
    bytes::{Bytes, BytesMut},
    sodiumoxide::crypto::secretbox::Key,
    tokio::{
        net::UdpSocket,
        runtime::{Builder, Runtime},
        sync::{mpsc, oneshot},
    },
    Stream,
};
use solunar_protocol::{
    plugin_abi::{
        CongestionFeedbackV1, CongestionSampleV1, DatagramSendFn, KcpTuningV1,
        RendezvousPortProbe, SolunarNetPluginV1, ABI_ERR_BUFFER_TOO_SMALL, ABI_ERR_EOF,
        ABI_ERR_FAILED, ABI_ERR_INVALID_ARG, ABI_ERR_TIMEOUT, ABI_OK, CONGESTION_LEVEL_NORMAL,
        PUNCH_FLAGS_RUSTDESK_NATIVE,
    },
    port_hint::{pack_port_hint, unpack_port_hint, PortHint},
    punch::{punch_packet, punch_tid, PUNCH_ACK, PUNCH_PACKET_LEN, PUNCH_PROBE},
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};
use solunar_transport::{input_lane, KcpOptions, KcpStream};

const PLUGIN_NAME: &[u8] = b"solunar-net-rustdesk\0";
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

enum SessionState {
    Pending {
        endpoint: Arc<solunar_transport::kcp_stream::KcpEndpoint>,
        stop_sender: Option<oneshot::Sender<()>>,
    },
    Active(KcpStream),
}

struct PluginSessionHandle {
    state: StdMutex<SessionState>,
    datagram_in: Option<mpsc::UnboundedSender<Bytes>>,
    datagram_out: Option<Arc<StdMutex<Option<DatagramCallback>>>>,
}

impl Drop for PluginSessionHandle {
    fn drop(&mut self) {
        if let Some(sink) = self.datagram_out.take() {
            if let Ok(mut guard) = sink.lock() {
                *guard = None;
            }
        }
        self.datagram_in.take();
    }
}

enum LaneTxCmd {
    Bytes(Bytes),
    Raw(Vec<u8>),
}

struct PluginLaneHandle {
    tx: mpsc::Sender<LaneTxCmd>,
    rx: StdMutex<mpsc::Receiver<Option<Bytes>>>,
}

impl PluginLaneHandle {
    fn spawn(runtime: &Runtime, mut stream: Stream, encrypt_bytes: bool) -> Self {
        let (tx, mut tx_rx) = mpsc::channel::<LaneTxCmd>(256);
        let (rx_tx, rx) = mpsc::channel::<Option<Bytes>>(256);
        runtime.spawn(async move {
            loop {
                hbb_common::tokio::select! {
                    cmd = tx_rx.recv() => match cmd {
                        Some(LaneTxCmd::Bytes(b)) => {
                            let res = if encrypt_bytes {
                                stream.send_raw(b.to_vec()).await
                            } else {
                                stream.send_bytes(b).await
                            };
                            if res.is_err() {
                                let _ = rx_tx.send(None).await;
                                break;
                            }
                        }
                        Some(LaneTxCmd::Raw(v)) => {
                            if stream.send_raw(v).await.is_err() {
                                let _ = rx_tx.send(None).await;
                                break;
                            }
                        }
                        None => break,
                    },
                    pkt = stream.next() => match pkt {
                        Some(Ok(bytes)) => {
                            if rx_tx.send(Some(bytes.freeze())).await.is_err() {
                                break;
                            }
                        }
                        Some(Err(_)) | None => {
                            let _ = rx_tx.send(None).await;
                            break;
                        }
                    },
                }
            }
        });
        Self {
            tx,
            rx: StdMutex::new(rx),
        }
    }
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
        let bytes = unsafe { slice::from_raw_parts(data, len) };
        let tag = if is_ack != 0 { &PUNCH_ACK } else { &PUNCH_PROBE };
        match punch_tid(bytes, tag) {
            Some(tid) => {
                unsafe { *out_tid = tid };
                ABI_OK
            }
            None => ABI_ERR_FAILED,
        }
    })
}

extern "C" fn abi_runtime_create() -> *mut c_void {
    ffi_catch(std::ptr::null_mut(), || {
        match Builder::new_multi_thread().enable_all().build() {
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
        let opts = KcpOptions::with_congestion_control(cc_enabled != 0);
        let res = runtime.block_on(async {
            let sock = UdpSocket::bind(local).await?;
            sock.connect(peer).await?;
            KcpStream::connect_with_options(Arc::new(sock), Duration::from_millis(timeout_ms), opts)
                .await
        });
        match res {
            Ok((kcp, stream)) => {
                let session = PluginSessionHandle {
                    state: StdMutex::new(SessionState::Active(kcp)),
                    datagram_in: None,
                    datagram_out: None,
                };
                let lane = PluginLaneHandle::spawn(runtime, stream, false);
                unsafe {
                    *out_session = Box::into_raw(Box::new(session)) as *mut c_void;
                    *out_primary_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(_) => ABI_ERR_FAILED,
        }
    })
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
            Ok((kcp, stream)) => {
                let session = PluginSessionHandle {
                    state: StdMutex::new(SessionState::Active(kcp)),
                    datagram_in: None,
                    datagram_out: None,
                };
                let lane = PluginLaneHandle::spawn(runtime, stream, false);
                unsafe {
                    *out_session = Box::into_raw(Box::new(session)) as *mut c_void;
                    *out_primary_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(_) => ABI_ERR_FAILED,
        }
    })
}

extern "C" fn abi_transport_create(
    rt: *mut c_void,
    cc_enabled: u8,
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
        let opts = KcpOptions::with_congestion_control(cc_enabled != 0);
        let init_pkt = if init_len > 0 {
            Some(BytesMut::from(unsafe {
                slice::from_raw_parts(init_packet, init_len)
            }))
        } else {
            None
        };
        let sink_guard = Arc::new(StdMutex::new(Some(DatagramCallback {
            ctx: host_ctx,
            send_fn: send_datagram,
        })));
        let sink_for_tx = sink_guard.clone();
        let res = runtime.block_on(KcpStream::create_datagram_endpoint(
            init_pkt,
            opts,
            move |pkt: &[u8]| {
                sink_for_tx
                    .lock()
                    .ok()
                    .and_then(|g| g.as_ref().map(|cb| cb.send(pkt)))
                    .unwrap_or(false)
            },
        ));
        match res {
            Ok((endpoint, stop_sender, rx_tx)) => {
                let session = PluginSessionHandle {
                    state: StdMutex::new(SessionState::Pending {
                        endpoint,
                        stop_sender: Some(stop_sender),
                    }),
                    datagram_in: Some(rx_tx),
                    datagram_out: Some(sink_guard),
                };
                unsafe {
                    *out_session = Box::into_raw(Box::new(session)) as *mut c_void;
                }
                ABI_OK
            }
            Err(_) => {
                if let Ok(mut g) = sink_guard.lock() {
                    *g = None;
                }
                ABI_ERR_FAILED
            }
        }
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
        let handle = unsafe { &*(session as *const PluginSessionHandle) };
        let (endpoint, stop_sender) = {
            let Ok(mut guard) = handle.state.lock() else {
                return ABI_ERR_FAILED;
            };
            match &mut *guard {
                SessionState::Pending {
                    endpoint,
                    stop_sender,
                } => {
                    let Some(stop) = stop_sender.take() else {
                        return ABI_ERR_INVALID_ARG;
                    };
                    (endpoint.clone(), stop)
                }
                SessionState::Active(_) => return ABI_ERR_INVALID_ARG,
            }
        };
        let res = runtime.block_on(KcpStream::complete_datagram_handshake(
            endpoint,
            stop_sender,
            is_server != 0,
            Duration::from_millis(timeout_ms),
        ));
        match res {
            Ok((kcp, stream)) => {
                if let Ok(mut guard) = handle.state.lock() {
                    *guard = SessionState::Active(kcp);
                }
                let lane = PluginLaneHandle::spawn(runtime, stream, false);
                unsafe {
                    *out_primary_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(_) => ABI_ERR_TIMEOUT,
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
        let handle = unsafe { &*(session as *const PluginSessionHandle) };
        let Some(tx) = handle.datagram_in.as_ref() else {
            return ABI_ERR_INVALID_ARG;
        };
        let bytes = if len == 0 {
            Bytes::new()
        } else {
            Bytes::copy_from_slice(unsafe { slice::from_raw_parts(data, len) })
        };
        if tx.send(bytes).is_ok() {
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
        let key_bytes = unsafe { slice::from_raw_parts(key_32, 32) };
        let Some(key) = Key::from_slice(key_bytes) else {
            return ABI_ERR_INVALID_ARG;
        };
        let runtime = unsafe { &*(rt as *const Runtime) };
        let handle = unsafe { &*(session as *const PluginSessionHandle) };
        let sibling = {
            let Ok(guard) = handle.state.lock() else {
                return ABI_ERR_FAILED;
            };
            match &*guard {
                SessionState::Active(kcp) => kcp.sibling(),
                SessionState::Pending { .. } => return ABI_ERR_INVALID_ARG,
            }
        };
        match runtime.block_on(input_lane::open(sibling, key, dial != 0)) {
            Ok(stream) => {
                let lane = PluginLaneHandle::spawn(runtime, stream, true);
                unsafe {
                    *out_lane = Box::into_raw(Box::new(lane)) as *mut c_void;
                }
                ABI_OK
            }
            Err(_) => ABI_ERR_FAILED,
        }
    })
}

extern "C" fn abi_kcp_peer_silent_ms(session: *mut c_void) -> i64 {
    ffi_catch(-1, || {
        if session.is_null() {
            return -1;
        }
        let handle = unsafe { &*(session as *const PluginSessionHandle) };
        let Ok(guard) = handle.state.lock() else {
            return -1;
        };
        match &*guard {
            SessionState::Active(kcp) => kcp
                .peer_silent_for()
                .map(|d| d.as_millis() as i64)
                .unwrap_or(-1),
            SessionState::Pending { .. } => -1,
        }
    })
}

extern "C" fn abi_kcp_session_destroy(session: *mut c_void) {
    ffi_catch((), || {
        if !session.is_null() {
            unsafe {
                drop(Box::from_raw(session as *mut PluginSessionHandle));
            }
        }
    });
}

extern "C" fn abi_lane_send_bytes(
    rt: *mut c_void,
    lane: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || lane.is_null() || (data.is_null() && len > 0) {
            return ABI_ERR_INVALID_ARG;
        }
        let runtime = unsafe { &*(rt as *const Runtime) };
        let handle = unsafe { &*(lane as *const PluginLaneHandle) };
        let payload = if len == 0 {
            Bytes::new()
        } else {
            Bytes::copy_from_slice(unsafe { slice::from_raw_parts(data, len) })
        };
        match runtime.block_on(handle.tx.send(LaneTxCmd::Bytes(payload))) {
            Ok(()) => ABI_OK,
            Err(_) => ABI_ERR_EOF,
        }
    })
}

extern "C" fn abi_lane_send_raw(
    rt: *mut c_void,
    lane: *mut c_void,
    data: *const u8,
    len: usize,
) -> i32 {
    ffi_catch(ABI_ERR_FAILED, || {
        if rt.is_null() || lane.is_null() || (data.is_null() && len > 0) {
            return ABI_ERR_INVALID_ARG;
        }
        let runtime = unsafe { &*(rt as *const Runtime) };
        let handle = unsafe { &*(lane as *const PluginLaneHandle) };
        let payload = if len == 0 {
            Vec::new()
        } else {
            unsafe { slice::from_raw_parts(data, len) }.to_vec()
        };
        match runtime.block_on(handle.tx.send(LaneTxCmd::Raw(payload))) {
            Ok(()) => ABI_OK,
            Err(_) => ABI_ERR_EOF,
        }
    })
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
        let handle = unsafe { &*(lane as *const PluginLaneHandle) };
        let Ok(mut rx) = handle.rx.lock() else {
            return ABI_ERR_FAILED;
        };
        let res = runtime.block_on(async {
            hbb_common::tokio::time::timeout(Duration::from_millis(timeout_ms), rx.recv()).await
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
                drop(Box::from_raw(lane as *mut PluginLaneHandle));
            }
        }
    });
}

/// Vanilla RustDesk strategy: always prefer standard rendezvous port 21116 when reachable.
extern "C" fn abi_choose_rendezvous_port(probes: *const RendezvousPortProbe, len: usize) -> u16 {
    ffi_catch(0, || {
        if probes.is_null() || len == 0 {
            return 0;
        }
        let slice = unsafe { slice::from_raw_parts(probes, len) };
        if let Some(p) = slice
            .iter()
            .find(|p| p.port == 21116 && (p.udp_ok != 0 || p.tcp_ok != 0))
        {
            return p.port;
        }
        slice
            .iter()
            .find(|p| p.tcp_ok != 0 || p.udp_ok != 0)
            .map_or(0, |p| p.port)
    })
}

/// Vanilla RustDesk strategy: disable dedicated sibling input lane, honor host CC hint.
extern "C" fn abi_kcp_tuning(congestion_control_hint: u8) -> KcpTuningV1 {
    ffi_catch(
        KcpTuningV1 {
            congestion_control: 0,
            direct_input_lane: 0,
            relay_fallback_delay_ms: 0,
        },
        || KcpTuningV1 {
            congestion_control: u8::from(congestion_control_hint != 0),
            direct_input_lane: 0,
            relay_fallback_delay_ms: 0,
        },
    )
}

/// Vanilla RustDesk strategy: no multi-port probe, UPnP mapping, spray, or direct input lane.
extern "C" fn abi_punch_strategy_flags() -> u32 {
    ffi_catch(PUNCH_FLAGS_RUSTDESK_NATIVE, || PUNCH_FLAGS_RUSTDESK_NATIVE)
}

/// Vanilla pass-through congestion handle: disables Solunar pacing & bitrate overrides
/// so the host runs pure vanilla RustDesk `VideoQoS`.
extern "C" fn abi_cc_create(_initial_bitrate_kbps: u32) -> *mut c_void {
    ffi_catch(std::ptr::null_mut(), || Box::into_raw(Box::new(0u8)) as *mut c_void)
}

extern "C" fn abi_cc_on_sample(
    _cc: *mut c_void,
    _sample: CongestionSampleV1,
) -> CongestionFeedbackV1 {
    ffi_catch(
        CongestionFeedbackV1 {
            target_bitrate_kbps: 0,
            pacing_rate_kbps: 0,
            max_burst_bytes: 0,
            drop_video_after_ms: 0,
            congestion_level: CONGESTION_LEVEL_NORMAL,
        },
        || CongestionFeedbackV1 {
            target_bitrate_kbps: 0,
            pacing_rate_kbps: 0,
            max_burst_bytes: 0,
            drop_video_after_ms: 0,
            congestion_level: CONGESTION_LEVEL_NORMAL,
        },
    )
}

extern "C" fn abi_cc_destroy(cc: *mut c_void) {
    ffi_catch((), || {
        if !cc.is_null() {
            unsafe {
                drop(Box::from_raw(cc as *mut u8));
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rustdesk_native_plugin_exports_vanilla_strategy_and_abi_v4() {
        let vt = unsafe { &*solunar_net_plugin_v1() };
        assert_eq!(vt.abi_version, NET_PLUGIN_ABI_VERSION);
        assert_eq!(vt.protocol_version, TRANSPORT_PROTOCOL_VERSION);
        assert_eq!((vt.punch_strategy_flags)(), PUNCH_FLAGS_RUSTDESK_NATIVE);

        let tuning = (vt.kcp_tuning)(0);
        assert_eq!(tuning.direct_input_lane, 0);
        assert_eq!(tuning.congestion_control, 0);

        let probes = [
            RendezvousPortProbe {
                port: 31116,
                udp_ok: 1,
                tcp_ok: 1,
            },
            RendezvousPortProbe {
                port: 21116,
                udp_ok: 0,
                tcp_ok: 1,
            },
        ];
        assert_eq!(
            (vt.choose_rendezvous_port)(probes.as_ptr(), probes.len()),
            21116
        );

        let cc = (vt.cc_create)(8_000);
        assert!(!cc.is_null());
        let fb = (vt.cc_on_sample)(cc, CongestionSampleV1::default());
        assert_eq!(fb.pacing_rate_kbps, 0);
        assert_eq!(fb.target_bitrate_kbps, 0);
        assert_eq!(fb.congestion_level, CONGESTION_LEVEL_NORMAL);
        (vt.cc_destroy)(cc);
    }
}
