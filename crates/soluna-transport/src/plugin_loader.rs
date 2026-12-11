//! Runtime `dlopen` loader for hot-swappable `libsoluna_net.{dylib,so,dll}` plugins.
//!
//! Resolution order for [`LoadedNetPlugin::load_default`]:
//! 1. `SOLUNA_NET_PLUGIN` environment variable (explicit override)
//! 2. Platform library filename next to the current executable

use std::{
    ffi::{c_void, CStr, CString},
    path::{Path, PathBuf},
    sync::Arc,
};

use dlopen::raw::Library;
use hbb_common::{anyhow::anyhow, bail, ResultType};
use soluna_protocol::{
    plugin_abi::{
        CongestionFeedbackV1, CongestionSampleV1, KcpTuningV1, PluginEntryFn, RendezvousPortProbe,
        SolunaNetPluginV1, ABI_ERR_BUFFER_TOO_SMALL, ABI_ERR_EOF, ABI_ERR_TIMEOUT, ABI_OK,
        PLUGIN_ENTRY_SYMBOL,
    },
    port_hint::PortHint,
    punch::PUNCH_PACKET_LEN,
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};

pub const PLUGIN_ENV_VAR: &str = "SOLUNA_NET_PLUGIN";

pub fn default_plugin_filename() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "libsoluna_net.dylib"
    }
    #[cfg(target_os = "windows")]
    {
        "soluna_net.dll"
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        "libsoluna_net.so"
    }
}

/// Safe wrapper over a dynamically loaded `libsoluna_net` plugin.
pub struct LoadedNetPlugin {
    _lib: Arc<Library>,
    vtable: &'static SolunaNetPluginV1,
    path: PathBuf,
    name: String,
    version: String,
}

unsafe impl Send for LoadedNetPlugin {}
unsafe impl Sync for LoadedNetPlugin {}

impl LoadedNetPlugin {
    /// Load from `SOLUNA_NET_PLUGIN` or from the executable's directory.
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

    /// Dynamically open `path`, resolve `soluna_net_plugin_v1`, and verify both
    /// ABI version and paired transport protocol version.
    pub fn load(path: &Path) -> ResultType<Self> {
        let lib = Library::open(path)
            .map_err(|e| anyhow!("Failed to load transport plugin {}: {e}", path.display()))?;
        let entry: PluginEntryFn = unsafe { lib.symbol(PLUGIN_ENTRY_SYMBOL) }.map_err(|e| {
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
        let vtable: &'static SolunaNetPluginV1 = unsafe { &*ptr };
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
            _lib: Arc::new(lib),
            vtable,
            path: path.to_path_buf(),
            name,
            version,
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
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
    _lib: Arc<Library>,
    vtable: &'static SolunaNetPluginV1,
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
    _lib: Arc<Library>,
    vtable: &'static SolunaNetPluginV1,
    ptr: *mut c_void,
}

unsafe impl Send for PluginRuntime {}
unsafe impl Sync for PluginRuntime {}

impl PluginRuntime {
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
            },
            PluginLane {
                _lib: self._lib.clone(),
                vtable: self.vtable,
                ptr: lane,
            },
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
            },
            PluginLane {
                _lib: self._lib.clone(),
                vtable: self.vtable,
                ptr: lane,
            },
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
        Ok(PluginLane {
            _lib: self._lib.clone(),
            vtable: self.vtable,
            ptr: lane,
        })
    }

    pub fn send_bytes(&self, lane: &PluginLane, data: &[u8]) -> ResultType<()> {
        let rc = (self.vtable.lane_send_bytes)(self.ptr, lane.ptr, data.as_ptr(), data.len());
        if rc != ABI_OK {
            bail!("plugin lane_send_bytes failed with code {rc}");
        }
        Ok(())
    }

    pub fn send_raw(&self, lane: &PluginLane, data: &[u8]) -> ResultType<()> {
        let rc = (self.vtable.lane_send_raw)(self.ptr, lane.ptr, data.as_ptr(), data.len());
        if rc != ABI_OK {
            bail!("plugin lane_send_raw failed with code {rc}");
        }
        Ok(())
    }

    pub fn recv(&self, lane: &PluginLane, timeout_ms: u64, max_len: usize) -> ResultType<Vec<u8>> {
        let mut buf = vec![0u8; max_len];
        let mut out_len = 0usize;
        let rc = (self.vtable.lane_recv)(
            self.ptr,
            lane.ptr,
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
    _lib: Arc<Library>,
    vtable: &'static SolunaNetPluginV1,
    ptr: *mut c_void,
}

unsafe impl Send for PluginKcpSession {}
unsafe impl Sync for PluginKcpSession {}

impl PluginKcpSession {
    pub fn peer_silent_ms(&self) -> Option<u64> {
        let v = (self.vtable.kcp_peer_silent_ms)(self.ptr);
        (v >= 0).then_some(v as u64)
    }
}

impl Drop for PluginKcpSession {
    fn drop(&mut self) {
        (self.vtable.kcp_session_destroy)(self.ptr);
    }
}

pub struct PluginLane {
    _lib: Arc<Library>,
    vtable: &'static SolunaNetPluginV1,
    ptr: *mut c_void,
}

unsafe impl Send for PluginLane {}
unsafe impl Sync for PluginLane {}

impl Drop for PluginLane {
    fn drop(&mut self) {
        (self.vtable.lane_destroy)(self.ptr);
    }
}
