// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Runtime `dlopen` loader for hot-swappable `libsolunar_net.{dylib,so,dll}` plugins.
//!
//! Resolution order for [`LoadedNetPlugin::load_default`]:
//! 1. `SOLUNAR_NET_PLUGIN` environment variable (explicit override)
//! 2. Platform library filename next to the current executable

use std::{
    ffi::{c_void, CStr, CString},
    fs::File,
    io::Read,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
};

use dlopen::raw::Library;
use hbb_common::{
    anyhow::anyhow,
    bail,
    bytes::Bytes,
    bytes_codec::BytesCodec,
    config,
    futures::{SinkExt, StreamExt},
    tcp::{DynTcpStream, FramedStream},
    tokio::{self, sync::mpsc},
    tokio_util, ResultType, Stream,
};
use sha2::{Digest, Sha256};
use solunar_protocol::{
    plugin_abi::{
        CongestionFeedbackV1, CongestionSampleV1, DatagramSendFn, KcpTuningV1, PluginEntryFn,
        RendezvousPortProbe, SolunarNetPluginV1, ABI_ERR_BUFFER_TOO_SMALL, ABI_ERR_EOF,
        ABI_ERR_TIMEOUT, ABI_OK, LEGACY_PLUGIN_ENTRY_SYMBOL, PLUGIN_ENTRY_SYMBOL,
    },
    port_hint::PortHint,
    punch::PUNCH_PACKET_LEN,
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};

pub const PLUGIN_ENV_VAR: &str = "SOLUNAR_NET_PLUGIN";
/// Optional expected lowercase/uppercase hex SHA-256 digest (optional `sha256:` prefix)
/// enforced before `dlopen` loads any external transport plugin.
pub const PLUGIN_SHA256_ENV_VAR: &str = "SOLUNAR_NET_PLUGIN_SHA256";

/// Compute the lowercase hex SHA-256 digest of a file on disk.
pub fn compute_file_sha256(path: &Path) -> ResultType<String> {
    let mut file = File::open(path)
        .map_err(|e| anyhow!("Failed to open transport plugin {} for SHA-256: {e}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(digest.len() * 2);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{:02x}", b);
    }
    Ok(hex)
}

fn verify_optional_sha256(actual_hex: &str, expected_raw: Option<&str>) -> ResultType<()> {
    let Some(raw) = expected_raw else {
        return Ok(());
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    let normalized = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed)
        .trim()
        .to_ascii_lowercase();
    if normalized != actual_hex {
        bail!(
            "Transport plugin SHA-256 mismatch: expected {}, got {}",
            normalized,
            actual_hex
        );
    }
    Ok(())
}

pub fn default_plugin_filename() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "libsolunar_net.dylib"
    }
    #[cfg(target_os = "windows")]
    {
        "solunar_net.dll"
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        "libsolunar_net.so"
    }
}

/// Safe wrapper over a dynamically loaded or statically embedded `libsolunar_net` kernel.
pub struct LoadedNetPlugin {
    _lib: Option<Arc<Library>>,
    vtable: &'static SolunarNetPluginV1,
    path: PathBuf,
    name: String,
    version: String,
    sha256: String,
}

unsafe impl Send for LoadedNetPlugin {}
unsafe impl Sync for LoadedNetPlugin {}

impl LoadedNetPlugin {
    /// Load from `SOLUNAR_NET_PLUGIN` or from the executable's directory.
    pub fn load_default() -> ResultType<Self> {
        if let Ok(path) = std::env::var(PLUGIN_ENV_VAR) {
            if !path.trim().is_empty() {
                return Self::load(Path::new(&path));
            }
        }
        let exe = std::env::current_exe()?;
        let dir = exe
            .parent()
            .ok_or_else(|| anyhow!("Cannot determine executable directory"))?;
        Self::load(&dir.join(default_plugin_filename()))
    }

    /// Dynamically open `path`, resolve `solunar_net_plugin_v1`, and verify both
    /// ABI version and paired transport protocol version.
    ///
    /// Computes the plugin's SHA-256 digest before `dlopen`; if `SOLUNAR_NET_PLUGIN_SHA256`
    /// is set in the environment, refuses to load any binary whose digest does not match.
    pub fn load(path: &Path) -> ResultType<Self> {
        let sha256 = compute_file_sha256(path)?;
        let expected_sha256 = std::env::var(PLUGIN_SHA256_ENV_VAR).ok();
        verify_optional_sha256(&sha256, expected_sha256.as_deref())?;

        let lib = Library::open(path)
            .map_err(|e| anyhow!("Failed to load transport plugin {}: {e}", path.display()))?;
        let entry: PluginEntryFn = unsafe {
            lib.symbol(PLUGIN_ENTRY_SYMBOL)
                .or_else(|_| lib.symbol(LEGACY_PLUGIN_ENTRY_SYMBOL))
        }
        .map_err(|e| {
            anyhow!(
                "Transport plugin {} missing symbol `{PLUGIN_ENTRY_SYMBOL}`: {e}",
                path.display()
            )
        })?;
        let ptr = unsafe { entry() };
        if ptr.is_null() {
            bail!(
                "Transport plugin {} returned null vtable",
                path.display()
            );
        }
        let vtable: &'static SolunarNetPluginV1 = unsafe { &*ptr };
        if vtable.abi_version != NET_PLUGIN_ABI_VERSION {
            bail!(
                "Transport plugin ABI mismatch: host expects v{}, plugin provides v{}",
                NET_PLUGIN_ABI_VERSION,
                vtable.abi_version
            );
        }
        if vtable.protocol_version != TRANSPORT_PROTOCOL_VERSION {
            bail!(
                "Transport plugin protocol mismatch: host expects v{}, plugin provides v{}",
                TRANSPORT_PROTOCOL_VERSION,
                vtable.protocol_version
            );
        }
        let name = unsafe { CStr::from_ptr(vtable.plugin_name) }
            .to_string_lossy()
            .into_owned();
        let version = unsafe { CStr::from_ptr(vtable.plugin_version) }
            .to_string_lossy()
            .into_owned();
        Ok(Self {
            _lib: Some(Arc::new(lib)),
            vtable,
            path: path.to_path_buf(),
            name,
            version,
            sha256,
        })
    }

    /// Wrap a statically linked built-in kernel (e.g. `solunar-pulse`) through the exact same
    /// C-ABI v4 vtable without `dlopen`.
    pub fn from_builtin(vtable_ptr: *const SolunarNetPluginV1) -> ResultType<Self> {
        if vtable_ptr.is_null() {
            bail!("Built-in transport kernel returned null vtable");
        }
        let vtable: &'static SolunarNetPluginV1 = unsafe { &*vtable_ptr };
        if vtable.abi_version != NET_PLUGIN_ABI_VERSION {
            bail!(
                "Built-in transport kernel ABI mismatch: host expects v{}, kernel provides v{}",
                NET_PLUGIN_ABI_VERSION,
                vtable.abi_version
            );
        }
        let name = unsafe { CStr::from_ptr(vtable.plugin_name) }
            .to_string_lossy()
            .into_owned();
        let version = unsafe { CStr::from_ptr(vtable.plugin_version) }
            .to_string_lossy()
            .into_owned();
        Ok(Self {
            _lib: None,
            vtable,
            path: PathBuf::new(),
            name,
            version,
            sha256: String::new(),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn sha256(&self) -> &str {
        &self.sha256
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn version(&self) -> &str {
        &self.version
    }

    pub fn abi_version(&self) -> u32 {
        self.vtable.abi_version
    }

    pub fn protocol_version(&self) -> u32 {
        self.vtable.protocol_version
    }

    /// Ask the plugin to choose the preferred rendezvous port from probe outcomes.
    pub fn choose_rendezvous_port(&self, probes: &[RendezvousPortProbe]) -> Option<u16> {
        let port = (self.vtable.choose_rendezvous_port)(probes.as_ptr(), probes.len());
        (port > 0).then_some(port)
    }

    /// Query the plugin's runtime KCP & dedicated input lane tuning profile.
    pub fn kcp_tuning(&self, congestion_control_hint: bool) -> KcpTuningV1 {
        (self.vtable.kcp_tuning)(u8::from(congestion_control_hint))
    }

    /// Query the plugin's P2P punch strategy bitflags (`PUNCH_FLAG_*`).
    pub fn punch_strategy_flags(&self) -> u32 {
        (self.vtable.punch_strategy_flags)()
    }

    pub fn pack_port_hint(&self, hint: PortHint) -> i32 {
        (self.vtable.pack_port_hint)(hint)
    }

    pub fn unpack_port_hint(&self, raw: i32) -> PortHint {
        (self.vtable.unpack_port_hint)(raw)
    }

    pub fn make_punch_packet(&self, is_ack: bool, tid: u64) -> ResultType<[u8; PUNCH_PACKET_LEN]> {
        let mut buf = [0u8; PUNCH_PACKET_LEN];
        let rc = (self.vtable.make_punch_packet)(u8::from(is_ack), tid, buf.as_mut_ptr());
        if rc != ABI_OK {
            bail!("plugin make_punch_packet failed with code {rc}");
        }
        Ok(buf)
    }

    pub fn parse_punch_tid(&self, is_ack: bool, data: &[u8]) -> Option<u64> {
        let mut tid = 0u64;
        let rc = (self.vtable.parse_punch_tid)(
            u8::from(is_ack),
            data.as_ptr(),
            data.len(),
            &mut tid,
        );
        (rc == ABI_OK).then_some(tid)
    }

    pub fn create_runtime(&self) -> ResultType<PluginRuntime> {
        let ptr = (self.vtable.runtime_create)();
        if ptr.is_null() {
            bail!("plugin runtime_create failed");
        }
        Ok(PluginRuntime {
            _lib: self._lib.clone(),
            vtable: self.vtable,
            ptr,
        })
    }

    /// Create a stateful congestion controller owned by the loaded plugin (ABI v3).
    pub fn create_congestion_controller(
        &self,
        initial_bitrate_kbps: u32,
    ) -> ResultType<PluginCongestionController> {
        let ptr = (self.vtable.cc_create)(initial_bitrate_kbps);
        if ptr.is_null() {
            bail!("plugin cc_create failed");
        }
        Ok(PluginCongestionController {
            _lib: self._lib.clone(),
            vtable: self.vtable,
            ptr,
        })
    }
}

pub struct PluginCongestionController {
    _lib: Option<Arc<Library>>,
    vtable: &'static SolunarNetPluginV1,
    ptr: *mut c_void,
}

unsafe impl Send for PluginCongestionController {}

impl PluginCongestionController {
    pub fn on_sample(&mut self, sample: CongestionSampleV1) -> CongestionFeedbackV1 {
        (self.vtable.cc_on_sample)(self.ptr, sample)
    }
}

impl Drop for PluginCongestionController {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            (self.vtable.cc_destroy)(self.ptr);
            self.ptr = std::ptr::null_mut();
        }
    }
}

pub struct PluginRuntime {
    _lib: Option<Arc<Library>>,
    vtable: &'static SolunarNetPluginV1,
    ptr: *mut c_void,
}

// SAFETY: PluginRuntime wraps a `tokio::runtime::Runtime` which is thread-safe (`Send + Sync`).
unsafe impl Send for PluginRuntime {}
unsafe impl Sync for PluginRuntime {}

impl PluginRuntime {
    /// Create a Mihomo-style attached transport session over host-owned UDP datagrams
    /// (ABI v4 step 1). Returns immediately with `(session, outbound_datagram_rx)` so the
    /// host can begin pumping UDP TX/RX before calling [`PluginRuntime::session_handshake`].
    pub fn transport_create_datagram(
        &self,
        cc_enabled: bool,
        init_packet: Option<&[u8]>,
    ) -> ResultType<(PluginKcpSession, mpsc::UnboundedReceiver<Bytes>)> {
        extern "C" fn host_send_datagram(ctx: *mut c_void, data: *const u8, len: usize) -> i32 {
            if ctx.is_null() || (data.is_null() && len > 0) {
                return solunar_protocol::plugin_abi::ABI_ERR_INVALID_ARG;
            }
            let tx = unsafe { &*(ctx as *const mpsc::UnboundedSender<Bytes>) };
            let bytes = if len == 0 {
                Bytes::new()
            } else {
                Bytes::copy_from_slice(unsafe { std::slice::from_raw_parts(data, len) })
            };
            if tx.send(bytes).is_ok() {
                ABI_OK
            } else {
                ABI_ERR_EOF
            }
        }

        fn drop_sender_ctx(ctx: *mut c_void) {
            if !ctx.is_null() {
                unsafe {
                    drop(Box::from_raw(ctx as *mut mpsc::UnboundedSender<Bytes>));
                }
            }
        }

        let (tx, rx) = mpsc::unbounded_channel::<Bytes>();
        let ctx_ptr = Box::into_raw(Box::new(tx)) as *mut c_void;
        let (init_ptr, init_len) = match init_packet {
            Some(p) if !p.is_empty() => (p.as_ptr(), p.len()),
            _ => (std::ptr::null(), 0),
        };
        let mut session = std::ptr::null_mut();
        let rc = (self.vtable.transport_create)(
            self.ptr,
            u8::from(cc_enabled),
            ctx_ptr,
            host_send_datagram as DatagramSendFn,
            init_ptr,
            init_len,
            &mut session,
        );
        if rc != ABI_OK || session.is_null() {
            drop_sender_ctx(ctx_ptr);
            bail!("plugin transport_create failed with code {rc}");
        }
        Ok((
            PluginKcpSession {
                _lib: self._lib.clone(),
                vtable: self.vtable,
                ptr: session,
                host_ctx: Some(ctx_ptr),
                drop_host_ctx: Some(drop_sender_ctx),
            },
            rx,
        ))
    }

    /// Complete the connect/accept handshake on an attached datagram session (ABI v4 step 2).
    pub fn session_handshake(
        &self,
        session: &PluginKcpSession,
        is_server: bool,
        timeout_ms: u64,
    ) -> ResultType<PluginLane> {
        let mut lane = std::ptr::null_mut();
        let rc = (self.vtable.session_handshake)(
            self.ptr,
            session.ptr,
            u8::from(is_server),
            timeout_ms,
            &mut lane,
        );
        if rc != ABI_OK || lane.is_null() {
            bail!("plugin session_handshake failed with code {rc}");
        }
        Ok(PluginLane::from_raw(self._lib.clone(), self.vtable, lane))
    }

    pub fn kcp_connect(
        &self,
        local_addr: &str,
        peer_addr: &str,
        timeout_ms: u64,
        cc_enabled: bool,
    ) -> ResultType<(PluginKcpSession, PluginLane)> {
        let local = CString::new(local_addr)?;
        let peer = CString::new(peer_addr)?;
        let mut session = std::ptr::null_mut();
        let mut lane = std::ptr::null_mut();
        let rc = (self.vtable.kcp_connect)(
            self.ptr,
            local.as_ptr(),
            peer.as_ptr(),
            timeout_ms,
            u8::from(cc_enabled),
            &mut session,
            &mut lane,
        );
        if rc != ABI_OK {
            bail!("plugin kcp_connect failed with code {rc}");
        }
        Ok((
            PluginKcpSession {
                _lib: self._lib.clone(),
                vtable: self.vtable,
                ptr: session,
                host_ctx: None,
                drop_host_ctx: None,
            },
            PluginLane::from_raw(self._lib.clone(), self.vtable, lane),
        ))
    }

    pub fn kcp_accept(
        &self,
        local_addr: &str,
        peer_addr: &str,
        timeout_ms: u64,
        cc_enabled: bool,
    ) -> ResultType<(PluginKcpSession, PluginLane)> {
        let local = CString::new(local_addr)?;
        let peer = CString::new(peer_addr)?;
        let mut session = std::ptr::null_mut();
        let mut lane = std::ptr::null_mut();
        let rc = (self.vtable.kcp_accept)(
            self.ptr,
            local.as_ptr(),
            peer.as_ptr(),
            timeout_ms,
            u8::from(cc_enabled),
            &mut session,
            &mut lane,
        );
        if rc != ABI_OK {
            bail!("plugin kcp_accept failed with code {rc}");
        }
        Ok((
            PluginKcpSession {
                _lib: self._lib.clone(),
                vtable: self.vtable,
                ptr: session,
                host_ctx: None,
                drop_host_ctx: None,
            },
            PluginLane::from_raw(self._lib.clone(), self.vtable, lane),
        ))
    }

    pub fn open_input_lane(
        &self,
        session: &PluginKcpSession,
        key: &[u8; 32],
        dial: bool,
    ) -> ResultType<PluginLane> {
        let mut lane = std::ptr::null_mut();
        let rc = (self.vtable.kcp_open_input_lane)(
            self.ptr,
            session.ptr,
            key.as_ptr(),
            u8::from(dial),
            &mut lane,
        );
        if rc != ABI_OK {
            bail!("plugin kcp_open_input_lane failed with code {rc}");
        }
        Ok(PluginLane::from_raw(self._lib.clone(), self.vtable, lane))
    }

    /// Open dedicated Priority-1 encrypted `LANE_AUDIO` (`0x80 | dial`) over C-ABI v4.
    /// Returns `Err` cleanly on older v0.6.0 peers or plugins that do not negotiate audio lane.
    pub fn open_audio_lane(
        &self,
        session: &PluginKcpSession,
        key: &[u8; 32],
        dial: bool,
    ) -> ResultType<PluginLane> {
        let mut lane = std::ptr::null_mut();
        let rc = (self.vtable.kcp_open_input_lane)(
            self.ptr,
            session.ptr,
            key.as_ptr(),
            0x80 | u8::from(dial),
            &mut lane,
        );
        if rc != ABI_OK {
            bail!("plugin open_audio_lane unavailable (code {rc})");
        }
        Ok(PluginLane::from_raw(self._lib.clone(), self.vtable, lane))
    }

    pub fn send_bytes(&self, lane: &PluginLane, data: &[u8]) -> ResultType<()> {
        self.send_bytes_raw_ptr(lane.raw.ptr, data)
    }

    pub fn send_bytes_tx(&self, lane: &PluginLaneTx, data: &[u8]) -> ResultType<()> {
        self.send_bytes_raw_ptr(lane.raw.ptr, data)
    }

    fn send_bytes_raw_ptr(&self, lane_ptr: *mut c_void, data: &[u8]) -> ResultType<()> {
        let rc = (self.vtable.lane_send_bytes)(self.ptr, lane_ptr, data.as_ptr(), data.len());
        if rc != ABI_OK {
            bail!("plugin lane_send_bytes failed with code {rc}");
        }
        Ok(())
    }

    pub fn send_raw(&self, lane: &PluginLane, data: &[u8]) -> ResultType<()> {
        let rc = (self.vtable.lane_send_raw)(self.ptr, lane.raw.ptr, data.as_ptr(), data.len());
        if rc != ABI_OK {
            bail!("plugin lane_send_raw failed with code {rc}");
        }
        Ok(())
    }

    pub fn recv(&self, lane: &mut PluginLane, timeout_ms: u64, max_len: usize) -> ResultType<Vec<u8>> {
        self.recv_raw_ptr(lane.raw.ptr, timeout_ms, max_len)
    }

    /// Receive a single frame on an exclusively owned [`PluginLaneRx`] half.
    /// Returns `Ok(Some(bytes))` on frame, `Ok(None)` on timeout, `Err` on EOF/fatal error.
    pub fn recv_rx(
        &self,
        lane: &mut PluginLaneRx,
        timeout_ms: u64,
        buf: &mut Vec<u8>,
    ) -> ResultType<Option<Bytes>> {
        let mut out_len = 0usize;
        let rc = (self.vtable.lane_recv)(
            self.ptr,
            lane.raw.ptr,
            timeout_ms,
            buf.as_mut_ptr(),
            buf.len(),
            &mut out_len,
        );
        match rc {
            ABI_OK => Ok(Some(Bytes::copy_from_slice(&buf[..out_len]))),
            ABI_ERR_TIMEOUT => Ok(None),
            ABI_ERR_EOF => bail!("plugin lane_recv reached EOF"),
            ABI_ERR_BUFFER_TOO_SMALL => {
                bail!("plugin lane_recv buffer too small (needed {out_len}, cap {})", buf.len())
            }
            other => bail!("plugin lane_recv failed with code {other}"),
        }
    }

    fn recv_raw_ptr(
        &self,
        lane_ptr: *mut c_void,
        timeout_ms: u64,
        max_len: usize,
    ) -> ResultType<Vec<u8>> {
        let mut buf = vec![0u8; max_len];
        let mut out_len = 0usize;
        let rc = (self.vtable.lane_recv)(
            self.ptr,
            lane_ptr,
            timeout_ms,
            buf.as_mut_ptr(),
            buf.len(),
            &mut out_len,
        );
        match rc {
            ABI_OK => {
                buf.truncate(out_len);
                Ok(buf)
            }
            ABI_ERR_TIMEOUT => bail!("plugin lane_recv timed out"),
            ABI_ERR_EOF => bail!("plugin lane_recv reached EOF"),
            ABI_ERR_BUFFER_TOO_SMALL => {
                bail!("plugin lane_recv buffer too small (needed {out_len}, cap {max_len})")
            }
            other => bail!("plugin lane_recv failed with code {other}"),
        }
    }
}

impl Drop for PluginRuntime {
    fn drop(&mut self) {
        (self.vtable.runtime_destroy)(self.ptr);
    }
}

pub struct PluginKcpSession {
    _lib: Option<Arc<Library>>,
    vtable: &'static SolunarNetPluginV1,
    ptr: *mut c_void,
    host_ctx: Option<*mut c_void>,
    drop_host_ctx: Option<fn(*mut c_void)>,
}

// SAFETY: PluginSessionHandle internally synchronizes state via StdMutex and
// uses lock-free mpsc::UnboundedSender for `feed_datagram`.
unsafe impl Send for PluginKcpSession {}
unsafe impl Sync for PluginKcpSession {}

impl PluginKcpSession {
    pub fn peer_silent_ms(&self) -> Option<u64> {
        let v = (self.vtable.kcp_peer_silent_ms)(self.ptr);
        (v >= 0).then_some(v as u64)
    }

    /// Feed an inbound UDP datagram received by the host into this attached plugin session.
    pub fn feed_datagram(&self, data: &[u8]) -> ResultType<()> {
        let rc = (self.vtable.session_feed_datagram)(self.ptr, data.as_ptr(), data.len());
        if rc != ABI_OK {
            bail!("plugin session_feed_datagram failed with code {rc}");
        }
        Ok(())
    }
}

impl Drop for PluginKcpSession {
    fn drop(&mut self) {
        // CRITICAL DROP ORDER: Destroy plugin session FIRST so the plugin synchronously
        // disarms its datagram callback under mutex before we free `host_ctx`.
        (self.vtable.kcp_session_destroy)(self.ptr);
        if let (Some(ctx), Some(drop_fn)) = (self.host_ctx.take(), self.drop_host_ctx.take()) {
            drop_fn(ctx);
        }
    }
}

struct PluginLaneRaw {
    _lib: Option<Arc<Library>>,
    vtable: &'static SolunarNetPluginV1,
    ptr: *mut c_void,
}

unsafe impl Send for PluginLaneRaw {}
unsafe impl Sync for PluginLaneRaw {}

impl Drop for PluginLaneRaw {
    fn drop(&mut self) {
        (self.vtable.lane_destroy)(self.ptr);
    }
}

/// Owned handle to a plugin transport lane. Intentionally `!Sync` so concurrent
/// callers cannot alias `&mut` access; use [`PluginLane::split`] to obtain separate
/// thread-safe TX and exclusive RX halves.
pub struct PluginLane {
    raw: Arc<PluginLaneRaw>,
}

unsafe impl Send for PluginLane {}

/// Send-only half of a [`PluginLane`]. Thread-safe (`Send + Sync`) because the plugin's
/// `lane_send_*` entry points only push to an internal `mpsc::Sender`.
#[derive(Clone)]
pub struct PluginLaneTx {
    raw: Arc<PluginLaneRaw>,
}

unsafe impl Send for PluginLaneTx {}
unsafe impl Sync for PluginLaneTx {}

/// Receive-only half of a [`PluginLane`]. Intentionally `!Sync` so only a single
/// exclusive reader can call `recv_rx(&mut self)` at any time.
pub struct PluginLaneRx {
    raw: Arc<PluginLaneRaw>,
}

unsafe impl Send for PluginLaneRx {}

impl PluginLane {
    fn from_raw(lib: Option<Arc<Library>>, vtable: &'static SolunarNetPluginV1, ptr: *mut c_void) -> Self {
        Self {
            raw: Arc::new(PluginLaneRaw {
                _lib: lib,
                vtable,
                ptr,
            }),
        }
    }

    pub fn split(self) -> (PluginLaneTx, PluginLaneRx) {
        (
            PluginLaneTx {
                raw: self.raw.clone(),
            },
            PluginLaneRx { raw: self.raw },
        )
    }

    /// Adapt this external plugin lane into a standard framed `hbb_common::Stream`
    /// backed by `tokio::io::duplex`, bridging framed messages seamlessly to/from
    /// the plugin's C-ABI TX/RX halves without blocking host tokio worker threads.
    pub fn into_framed_stream(
        self,
        runtime: Arc<PluginRuntime>,
        local_addr: Option<SocketAddr>,
    ) -> Stream {
        let (host_end, bridge_end) = tokio::io::duplex(256 * 1024);
        let (mut bridge_sink, mut bridge_stream) =
            tokio_util::codec::Framed::new(bridge_end, BytesCodec::new()).split();
        let (lane_tx, mut lane_rx) = self.split();

        let rt_tx = runtime.clone();
        tokio::spawn(async move {
            while let Some(Ok(frame)) = bridge_stream.next().await {
                let bytes = frame.freeze();
                let rt_c = rt_tx.clone();
                let tx_c = lane_tx.clone();
                let res = tokio::task::spawn_blocking(move || rt_c.send_bytes_tx(&tx_c, &bytes))
                    .await;
                if !matches!(res, Ok(Ok(()))) {
                    break;
                }
            }
        });

        tokio::spawn(async move {
            let (out_tx, mut out_rx) = mpsc::channel::<Bytes>(128);
            let rt_rx = runtime;
            // Dedicated blocking RX reader thread on tokio's blocking pool so the
            // plugin's `lane_recv` never parks a host async worker thread.
            tokio::task::spawn_blocking(move || {
                let mut buf = vec![0u8; 2 * 1024 * 1024];
                loop {
                    if out_tx.is_closed() {
                        break;
                    }
                    match rt_rx.recv_rx(&mut lane_rx, 200, &mut buf) {
                        Ok(Some(bytes)) => {
                            if out_tx.blocking_send(bytes).is_err() {
                                break;
                            }
                        }
                        Ok(None) => continue,
                        Err(_) => break,
                    }
                }
            });
            while let Some(bytes) = out_rx.recv().await {
                if bridge_sink.send(bytes).await.is_err() {
                    break;
                }
            }
        });

        Stream::Tcp(FramedStream(
            tokio_util::codec::Framed::new(DynTcpStream(Box::new(host_end)), BytesCodec::new()),
            local_addr.unwrap_or(config::Config::get_any_listen_addr(true)),
            None,
            0,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verify_optional_sha256_accepts_none_empty_and_matching_digests() {
        let digest = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        assert!(verify_optional_sha256(digest, None).is_ok());
        assert!(verify_optional_sha256(digest, Some("")).is_ok());
        assert!(verify_optional_sha256(digest, Some("   ")).is_ok());
        assert!(verify_optional_sha256(digest, Some(digest)).is_ok());
        assert!(verify_optional_sha256(digest, Some(&digest.to_ascii_uppercase())).is_ok());
        assert!(
            verify_optional_sha256(digest, Some(&format!("sha256:{digest}"))).is_ok()
        );
    }

    #[test]
    fn verify_optional_sha256_rejects_mismatched_digest() {
        let digest = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        let err = verify_optional_sha256(digest, Some("0000000000000000")).unwrap_err();
        assert!(err.to_string().contains("SHA-256 mismatch"));
    }

    #[test]
    fn compute_file_sha256_matches_known_empty_hash() {
        let path = std::env::temp_dir().join(format!(
            "soluna_sha256_test_{}.bin",
            std::process::id()
        ));
        std::fs::write(&path, b"").unwrap();
        let actual = compute_file_sha256(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        assert_eq!(
            actual,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
    }
}
