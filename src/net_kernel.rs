//! Runtime net-kernel manager and Auto Mode preset controller for SolunarDesk.
//!
//! Wraps [`solunar_transport::LoadedNetPlugin`] with safe fallback to the built-in
//! `solunar-transport` core, strict ABI & protocol version verification, and
//! one-click Auto Mode preset wiring.

use std::{
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU32, AtomicU8, Ordering},
        Arc, Mutex, OnceLock, RwLock,
    },
};

use base::config::keys;
use hbb_common::{
    config::{Config, LocalConfig},
    log,
};
use serde_derive::Serialize;
use solunar_transport::{
    kcp_stream,
    plugin_loader::{default_plugin_filename, PluginRuntime, PLUGIN_ENV_VAR},
    rendezvous_ports, CongestionFeedbackV1, CongestionSampleV1, KcpTuningV1, LoadedNetPlugin,
    PluginCongestionController, RendezvousPortProbe, SolunarCongestionController,
    CONGESTION_LEVEL_NORMAL, NET_PLUGIN_ABI_VERSION, PUNCH_FLAGS_RUSTDESK_NATIVE,
    PUNCH_FLAGS_SOLUNAR_DEFAULT, PUNCH_FLAG_DIRECT_INPUT_LANE, PUNCH_FLAG_GATEWAY_MAPPING,
    PUNCH_FLAG_SPRAY_CANDIDATES, PUNCH_FLAG_PREFER_UDP, TRANSPORT_PROTOCOL_VERSION,
};

/// Read-only JSON status option key exposed through `main_get_option`.
pub const OPTION_NET_KERNEL_INFO: &str = "solunar-net-kernel-info";
/// Read-only JSON array of discovered Mihomo-style external kernels in `kernels/`.
pub const OPTION_NET_KERNELS_LIST: &str = "solunar-net-kernels";
/// Read/write option key for persisted external plugin path (`""` = built-in).
pub const OPTION_NET_PLUGIN_PATH: &str = "solunar-net-plugin-path";
/// Read/write optional SHA-256 hash pin enforced when loading external plugins.
pub const OPTION_NET_PLUGIN_SHA256: &str = "solunar-net-plugin-sha256";
/// Read/write option key for 3-way network profile (`"solunar"` | `"rustdesk-native"` | `"plugin"`).
pub const OPTION_NET_PROFILE: &str = "solunar-net-profile";
/// Read/write option key for one-click Auto Mode preset (`"Y"` default, `""` disabled).
pub const OPTION_AUTO_MODE: &str = "solunar-auto-mode";
/// Local option recording dedicated input lane preference when Auto Mode is applied.
pub const OPTION_DIRECT_INPUT_LANE: &str = "solunar-direct-input-lane";

pub const NET_PROFILE_SOLUNAR: &str = "solunar";
pub const NET_PROFILE_RUSTDESK_NATIVE: &str = "rustdesk-native";
pub const NET_PROFILE_PLUGIN: &str = "plugin";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetProfile {
    Solunar,
    RustDeskNative,
    Plugin,
}

impl NetProfile {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Solunar => NET_PROFILE_SOLUNAR,
            Self::RustDeskNative => NET_PROFILE_RUSTDESK_NATIVE,
            Self::Plugin => NET_PROFILE_PLUGIN,
        }
    }
}

pub fn normalize_net_profile(raw: &str) -> NetProfile {
    match raw.trim().to_ascii_lowercase().as_str() {
        "rustdesk" | "rustdesk-native" | "native" => NetProfile::RustDeskNative,
        "plugin" | "external" => NetProfile::Plugin,
        _ => NetProfile::Solunar,
    }
}

pub fn current_profile() -> NetProfile {
    let raw = Config::get_option(OPTION_NET_PROFILE);
    if raw.trim().is_empty() {
        // Default to plugin if an external plugin is explicitly loaded, else Solunar P2P.
        if !Config::get_option(OPTION_NET_PLUGIN_PATH).trim().is_empty() {
            return NetProfile::Plugin;
        }
        return NetProfile::Solunar;
    }
    normalize_net_profile(&raw)
}

pub fn get_net_profile_option() -> String {
    current_profile().as_str().to_owned()
}

pub const BUILTIN_KERNEL_NAME: &str = "solunar-pulse";
pub const BUILTIN_KERNEL_VERSION: &str = solunar_pulse::MODULE_VERSION;

lazy_static::lazy_static! {
    /// Statically embedded built-in Solunar Pulse kernel (zero `dlopen`, exact C-ABI v4 vtable).
    static ref BUILTIN_PULSE: Option<(Arc<LoadedNetPlugin>, Arc<PluginRuntime>)> = {
        match LoadedNetPlugin::from_builtin(unsafe { solunar_pulse::solunar_net_plugin_v1() }) {
            Ok(plugin) => match plugin.create_runtime() {
                Ok(rt) => Some((Arc::new(plugin), Arc::new(rt))),
                Err(e) => {
                    log::error!("Built-in solunar-pulse runtime_create failed: {e}");
                    None
                }
            },
            Err(e) => {
                log::error!("Built-in solunar-pulse vtable load failed: {e}");
                None
            }
        }
    };
}

/// JSON payload returned by [`get_net_kernel_info_json`] and `solunar-net-kernel-info`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct NetKernelInfo {
    /// `"builtin"` or `"plugin"`.
    pub mode: String,
    /// `"solunar"`, `"rustdesk-native"`, or `"plugin"`.
    pub profile: String,
    pub name: String,
    pub version: String,
    pub abi_version: u32,
    pub protocol_version: u32,
    pub path: String,
    pub sha256: String,
    pub kernels_dir: String,
    pub congestion_level: String,
    pub congestion_target_kbps: u32,
    pub loss_permille: u32,
    pub tx_kbps: u32,
    pub video_drop_count: u32,
    pub error: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct DiscoveredKernel {
    pub filename: String,
    pub path: String,
    pub sha256: String,
    pub active: bool,
}

pub fn kernels_dir_path() -> PathBuf {
    let base = Config::path("kernels");
    if !base.as_os_str().is_empty() {
        return base;
    }
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."))
        .join("kernels")
}

/// Scans `<config_dir>/kernels/` and the executable directory for hot-swappable
/// `libsolunar_net*.{dylib,so,dll}` kernels (Mihomo-style kernel directory).
pub fn list_discovered_kernels_json() -> String {
    let active_path = kernel_state()
        .read()
        .ok()
        .and_then(|s| s.plugin.as_ref().map(|p| p.path().to_path_buf()));
    let mut seen = std::collections::HashSet::new();
    let mut list = Vec::new();

    let mut scan_dir = |dir: &Path| {
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let Some(fname) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let lower = fname.to_ascii_lowercase();
            let is_lib = (lower.contains("solunar_net")
                || lower.contains("solunar-net")
                || lower.contains("solunar_pulse")
                || lower.contains("solunar-pulse")
                || lower.contains("soluna_net")
                || lower.contains("soluna-net")
                || lower.contains("soluna_pulse")
                || lower.contains("soluna-pulse"))
                && (lower.ends_with(".dylib") || lower.ends_with(".dll") || lower.ends_with(".so"));
            if !is_lib {
                continue;
            }
            let path_str = path.display().to_string();
            if !seen.insert(path_str.clone()) {
                continue;
            }
            let sha256 = solunar_transport::plugin_loader::compute_file_sha256(&path)
                .unwrap_or_default();
            let active = active_path.as_ref().map(|p| p == &path).unwrap_or(false);
            list.push(DiscoveredKernel {
                filename: fname.to_owned(),
                path: path_str,
                sha256,
                active,
            });
        }
    };

    let kdir = kernels_dir_path();
    let _ = std::fs::create_dir_all(&kdir);
    scan_dir(&kdir);
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            scan_dir(dir);
        }
    }
    serde_json::to_string(&list).unwrap_or_else(|_| "[]".to_owned())
}

fn congestion_level_label(level: u8) -> &'static str {
    match level {
        0 => "normal",
        1 => "elevated",
        _ => "congested",
    }
}

impl NetKernelInfo {
    fn builtin(path: impl Into<String>, error: impl Into<String>) -> Self {
        let profile = match current_profile() {
            NetProfile::RustDeskNative => NET_PROFILE_RUSTDESK_NATIVE,
            _ => NET_PROFILE_SOLUNAR,
        };
        Self {
            mode: "builtin".to_owned(),
            profile: profile.to_owned(),
            name: if profile == NET_PROFILE_RUSTDESK_NATIVE {
                "rustdesk-native".to_owned()
            } else {
                BUILTIN_KERNEL_NAME.to_owned()
            },
            version: BUILTIN_KERNEL_VERSION.to_owned(),
            abi_version: NET_PLUGIN_ABI_VERSION,
            protocol_version: TRANSPORT_PROTOCOL_VERSION,
            path: path.into(),
            sha256: String::new(),
            kernels_dir: kernels_dir_path().display().to_string(),
            congestion_level: congestion_level_label(congestion_level()).to_owned(),
            congestion_target_kbps: LATEST_TARGET_BITRATE_KBPS.load(Ordering::Relaxed),
            loss_permille: LATEST_LOSS_PERMILLE.load(Ordering::Relaxed),
            tx_kbps: LATEST_TX_KBPS.load(Ordering::Relaxed),
            video_drop_count: SESSION_VIDEO_DROP_COUNT.load(Ordering::Relaxed),
            error: error.into(),
        }
    }

    fn from_plugin(plugin: &LoadedNetPlugin) -> Self {
        Self {
            mode: "plugin".to_owned(),
            profile: NET_PROFILE_PLUGIN.to_owned(),
            name: plugin.name().to_owned(),
            version: plugin.version().to_owned(),
            abi_version: plugin.abi_version(),
            protocol_version: plugin.protocol_version(),
            path: plugin.path().display().to_string(),
            sha256: plugin.sha256().to_owned(),
            kernels_dir: kernels_dir_path().display().to_string(),
            congestion_level: congestion_level_label(congestion_level()).to_owned(),
            congestion_target_kbps: LATEST_TARGET_BITRATE_KBPS.load(Ordering::Relaxed),
            loss_permille: LATEST_LOSS_PERMILLE.load(Ordering::Relaxed),
            tx_kbps: LATEST_TX_KBPS.load(Ordering::Relaxed),
            video_drop_count: SESSION_VIDEO_DROP_COUNT.load(Ordering::Relaxed),
            error: String::new(),
        }
    }
}

struct KernelState {
    plugin: Option<Arc<LoadedNetPlugin>>,
    runtime: Option<Arc<PluginRuntime>>,
    info: NetKernelInfo,
}

static KERNEL_STATE: OnceLock<RwLock<KernelState>> = OnceLock::new();

fn kernel_state() -> &'static RwLock<KernelState> {
    KERNEL_STATE.get_or_init(|| RwLock::new(init_kernel_state()))
}

fn store_kernel_state(next_state: KernelState) {
    if let Some(lock) = KERNEL_STATE.get() {
        if let Ok(mut guard) = lock.write() {
            *guard = next_state;
        }
    } else if let Err(pending) = KERNEL_STATE.set(RwLock::new(next_state)) {
        if let Ok(mut guard) = kernel_state().write() {
            *guard = pending.into_inner().unwrap_or_else(|e| e.into_inner());
        }
    }
}

/// Resolution order:
/// 1. Persisted config key `solunar-net-plugin-path`
/// 2. Environment variable `SOLUNAR_NET_PLUGIN`
/// 3. Sibling `libsolunar_net.{dylib,so,dll}` (or `solunar_net.dll` on Windows) next to executable
/// 4. Safe fallback to built-in `solunar-transport`
fn init_kernel_state() -> KernelState {
    let state = init_kernel_state_inner();
    sync_transport_hooks(state.plugin.as_ref());
    state
}

fn init_kernel_state_inner() -> KernelState {
    let configured = Config::get_option(OPTION_NET_PLUGIN_PATH);
    let configured_trimmed = configured.trim();
    if !configured_trimmed.is_empty() {
        return load_or_fallback(Path::new(configured_trimmed));
    }

    if let Ok(env_path) = std::env::var(PLUGIN_ENV_VAR) {
        let trimmed = env_path.trim();
        if !trimmed.is_empty() {
            return load_or_fallback(Path::new(trimmed));
        }
    }

    if let Some(sibling) = find_sibling_plugin_path() {
        return load_or_fallback(&sibling);
    }

    KernelState {
        plugin: None,
        runtime: None,
        info: NetKernelInfo::builtin("", ""),
    }
}

fn find_sibling_plugin_path() -> Option<PathBuf> {
    let kdir = kernels_dir_path();
    let in_kdir = kdir.join(default_plugin_filename());
    if in_kdir.is_file() {
        return Some(in_kdir);
    }
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    let primary = dir.join(default_plugin_filename());
    if primary.is_file() {
        return Some(primary);
    }
    #[cfg(target_os = "windows")]
    {
        let alt = dir.join("libsolunar_net.dll");
        if alt.is_file() {
            return Some(alt);
        }
    }
    None
}

fn load_or_fallback(path: &Path) -> KernelState {
    // Enforce optional persisted SHA-256 pin before dlopen if configured.
    let pinned_sha = Config::get_option(OPTION_NET_PLUGIN_SHA256);
    if !pinned_sha.trim().is_empty() {
        if let Ok(actual) = solunar_transport::plugin_loader::compute_file_sha256(path) {
            let expected = pinned_sha
                .trim()
                .strip_prefix("sha256:")
                .or_else(|| pinned_sha.trim().strip_prefix("SHA256:"))
                .unwrap_or(pinned_sha.trim())
                .to_ascii_lowercase();
            if actual != expected {
                let err_msg = format!(
                    "Plugin SHA-256 pin mismatch: expected {}, got {}",
                    expected, actual
                );
                log::warn!("Refused external plugin `{}`: {}", path.display(), err_msg);
                return KernelState {
                    plugin: None,
                    runtime: None,
                    info: NetKernelInfo::builtin(path.display().to_string(), err_msg),
                };
            }
        }
    }
    match LoadedNetPlugin::load(path) {
        Ok(plugin) => {
            let runtime = match plugin.create_runtime() {
                Ok(rt) => Some(Arc::new(rt)),
                Err(err) => {
                    log::warn!("External plugin `{}` runtime_create failed: {}", plugin.name(), err);
                    None
                }
            };
            let info = NetKernelInfo::from_plugin(&plugin);
            log::info!(
                "Loaded external net-kernel plugin `{}` v{} (abi={}, proto={}, sha256={}) from {}",
                info.name,
                info.version,
                info.abi_version,
                info.protocol_version,
                info.sha256,
                info.path
            );
            KernelState {
                plugin: Some(Arc::new(plugin)),
                runtime,
                info,
            }
        }
        Err(err) => {
            let err_msg = err.to_string();
            log::warn!(
                "Failed to load net-kernel plugin `{}`; falling back to built-in {}: {}",
                path.display(),
                BUILTIN_KERNEL_NAME,
                err_msg
            );
            KernelState {
                plugin: None,
                runtime: None,
                info: NetKernelInfo::builtin(path.display().to_string(), err_msg),
            }
        }
    }
}

/// Returns the currently active kernel (`solunar-pulse` built-in for `"solunar"`,
/// external `.dylib/.dll` for `"plugin"`, or `None` for `"rustdesk-native"` compatibility mode).
pub fn active_plugin() -> Option<Arc<LoadedNetPlugin>> {
    match current_profile() {
        NetProfile::RustDeskNative => None,
        NetProfile::Solunar => BUILTIN_PULSE.as_ref().map(|(p, _)| p.clone()),
        NetProfile::Plugin => kernel_state()
            .read()
            .ok()
            .and_then(|state| state.plugin.clone())
            .or_else(|| BUILTIN_PULSE.as_ref().map(|(p, _)| p.clone())),
    }
}

/// Returns the active kernel's isolated async runtime for full C-ABI v4
/// data-plane execution (`transport_create` / `session_handshake` / `open_input_lane`).
pub fn active_plugin_runtime() -> Option<Arc<PluginRuntime>> {
    match current_profile() {
        NetProfile::RustDeskNative => None,
        NetProfile::Solunar => BUILTIN_PULSE.as_ref().map(|(_, rt)| rt.clone()),
        NetProfile::Plugin => kernel_state()
            .read()
            .ok()
            .and_then(|state| state.runtime.clone())
            .or_else(|| BUILTIN_PULSE.as_ref().map(|(_, rt)| rt.clone())),
    }
}

enum CongestionBackend {
    Builtin(SolunarCongestionController),
    Plugin(PluginCongestionController),
}

static LATEST_TARGET_BITRATE_KBPS: AtomicU32 = AtomicU32::new(0);
static LATEST_PACING_RATE_KBPS: AtomicU32 = AtomicU32::new(0);
static LATEST_MAX_BURST_BYTES: AtomicU32 = AtomicU32::new(16 * 1024);
static LATEST_DROP_VIDEO_AFTER_MS: AtomicU32 = AtomicU32::new(180);
static LATEST_CONGESTION_LEVEL: AtomicU8 = AtomicU8::new(CONGESTION_LEVEL_NORMAL);
static LATEST_LOSS_PERMILLE: AtomicU32 = AtomicU32::new(0);
static LATEST_TX_KBPS: AtomicU32 = AtomicU32::new(0);
static SESSION_VIDEO_DROP_COUNT: AtomicU32 = AtomicU32::new(0);

/// Record live link loss (permille) and TX throughput (kbps) from KCP telemetry.
pub fn record_link_telemetry(loss_permille: u32, tx_kbps: u32) {
    LATEST_LOSS_PERMILLE.store(loss_permille, Ordering::Relaxed);
    LATEST_TX_KBPS.store(tx_kbps, Ordering::Relaxed);
}

/// Increment the per-session congestion video drop counter.
pub fn record_video_drop() {
    SESSION_VIDEO_DROP_COUNT.fetch_add(1, Ordering::Relaxed);
}

lazy_static::lazy_static! {
    static ref CONGESTION_CTRL: Mutex<CongestionBackend> =
        Mutex::new(CongestionBackend::Builtin(SolunarCongestionController::new(6_000)));
}

fn reset_congestion_controller(plugin: Option<&Arc<LoadedNetPlugin>>) {
    let active = match current_profile() {
        NetProfile::RustDeskNative => None,
        NetProfile::Solunar => BUILTIN_PULSE.as_ref().map(|(p, _)| p.clone()),
        NetProfile::Plugin => plugin
            .cloned()
            .or_else(|| BUILTIN_PULSE.as_ref().map(|(p, _)| p.clone())),
    };
    let next = active
        .and_then(|p| p.create_congestion_controller(18_000).ok())
        .map(CongestionBackend::Plugin)
        .unwrap_or_else(|| CongestionBackend::Builtin(SolunarCongestionController::new(6_000)));
    if let Ok(mut guard) = CONGESTION_CTRL.lock() {
        *guard = next;
    }
    LATEST_TARGET_BITRATE_KBPS.store(0, Ordering::Relaxed);
    LATEST_PACING_RATE_KBPS.store(0, Ordering::Relaxed);
    LATEST_MAX_BURST_BYTES.store(16 * 1024, Ordering::Relaxed);
    LATEST_DROP_VIDEO_AFTER_MS.store(180, Ordering::Relaxed);
    LATEST_CONGESTION_LEVEL.store(CONGESTION_LEVEL_NORMAL, Ordering::Relaxed);
    LATEST_LOSS_PERMILLE.store(0, Ordering::Relaxed);
    LATEST_TX_KBPS.store(0, Ordering::Relaxed);
    SESSION_VIDEO_DROP_COUNT.store(0, Ordering::Relaxed);
    kcp_stream::reset_link_stats();
}

/// Resets congestion controller state for a newly opened streaming session
/// so baseline RTT and bitrate estimates from a previous link never leak across sessions.
pub fn reset_congestion_session() {
    let plugin = active_plugin();
    reset_congestion_controller(plugin.as_ref());
}

/// Feeds a live network delay/loss sample into the active congestion controller
/// (external `libsolunar_net` plugin when loaded, otherwise built-in `solunar-transport`).
/// Returns `None` in `"rustdesk-native"` compatibility mode.
pub fn record_congestion_sample(sample: CongestionSampleV1) -> Option<CongestionFeedbackV1> {
    if current_profile() == NetProfile::RustDeskNative {
        return None;
    }
    let fb = {
        let mut guard = CONGESTION_CTRL.lock().ok()?;
        match &mut *guard {
            CongestionBackend::Builtin(cc) => cc.on_sample(sample),
            CongestionBackend::Plugin(cc) => cc.on_sample(sample),
        }
    };
    LATEST_TARGET_BITRATE_KBPS.store(fb.target_bitrate_kbps, Ordering::Relaxed);
    LATEST_PACING_RATE_KBPS.store(fb.pacing_rate_kbps, Ordering::Relaxed);
    LATEST_MAX_BURST_BYTES.store(fb.max_burst_bytes, Ordering::Relaxed);
    LATEST_DROP_VIDEO_AFTER_MS.store(fb.drop_video_after_ms, Ordering::Relaxed);
    LATEST_CONGESTION_LEVEL.store(fb.congestion_level, Ordering::Relaxed);
    Some(fb)
}

/// Latest encoder target bitrate (kbps) estimated by the active net-kernel, or `None`
/// if no sample has been recorded yet or in `"rustdesk-native"` mode.
pub fn congestion_target_bitrate_kbps() -> Option<u32> {
    if current_profile() == NetProfile::RustDeskNative {
        return None;
    }
    let v = LATEST_TARGET_BITRATE_KBPS.load(Ordering::Relaxed);
    (v > 0).then_some(v)
}

/// Latest `(pacing_rate_kbps, max_burst_bytes)` for KCP/UDP sender pacing.
pub fn congestion_pacing_params() -> (u32, u32) {
    if current_profile() == NetProfile::RustDeskNative {
        return (0, 0);
    }
    (
        LATEST_PACING_RATE_KBPS.load(Ordering::Relaxed),
        LATEST_MAX_BURST_BYTES.load(Ordering::Relaxed),
    )
}

/// Latest adaptive video drop deadline in ms from the active net-kernel.
pub fn congestion_drop_video_after_ms() -> Option<u32> {
    if current_profile() == NetProfile::RustDeskNative {
        return None;
    }
    let v = LATEST_DROP_VIDEO_AFTER_MS.load(Ordering::Relaxed);
    (v > 0).then_some(v)
}

/// Latest congestion severity level (`0=normal`, `1=elevated`, `2=congested`).
pub fn congestion_level() -> u8 {
    LATEST_CONGESTION_LEVEL.load(Ordering::Relaxed)
}

/// Latest host link loss rate in permille (`10` = `1.0%`).
pub fn loss_permille() -> u32 {
    LATEST_LOSS_PERMILLE.load(Ordering::Relaxed)
}

/// Per-session congestion video drop counter on the host.
pub fn video_drop_count() -> u32 {
    SESSION_VIDEO_DROP_COUNT.load(Ordering::Relaxed)
}

fn plugin_choose_rendezvous_port(probes: &[RendezvousPortProbe]) -> Option<u16> {
    active_plugin().and_then(|plugin| plugin.choose_rendezvous_port(probes))
}

fn sync_transport_hooks(plugin: Option<&Arc<LoadedNetPlugin>>) {
    let profile = current_profile();
    // Never call `active_plugin()` here: `init_kernel_state()` invokes this helper
    // while `KERNEL_STATE` is still initializing, so reading `KERNEL_STATE` would
    // re-enter its `OnceLock` on the same thread and deadlock permanently.
    let has_active_plugin = match profile {
        NetProfile::RustDeskNative => false,
        NetProfile::Solunar => BUILTIN_PULSE.is_some(),
        NetProfile::Plugin => plugin.is_some() || BUILTIN_PULSE.is_some(),
    };
    if has_active_plugin {
        rendezvous_ports::set_port_chooser(Some(plugin_choose_rendezvous_port));
    } else {
        rendezvous_ports::set_port_chooser(None);
    }
    if profile == NetProfile::RustDeskNative {
        kcp_stream::set_pacing_hook(None);
    } else {
        kcp_stream::set_pacing_hook(Some(Arc::new(congestion_pacing_params)));
    }
    reset_congestion_controller(plugin);
}

/// Runtime P2P punch strategy bitflags (`PUNCH_FLAG_*`) dispatched through the
/// active profile or external `libsolunar_net` plugin.
pub fn punch_strategy_flags() -> u32 {
    match current_profile() {
        NetProfile::RustDeskNative => PUNCH_FLAGS_RUSTDESK_NATIVE,
        NetProfile::Solunar | NetProfile::Plugin => active_plugin()
            .map(|plugin| plugin.punch_strategy_flags())
            .unwrap_or(PUNCH_FLAGS_SOLUNAR_DEFAULT),
    }
}

/// Runtime KCP & dedicated input lane tuning dispatched through the active
/// profile or external `libsolunar_net` plugin.
pub fn kcp_tuning(congestion_control_hint: bool) -> KcpTuningV1 {
    match current_profile() {
        NetProfile::RustDeskNative => KcpTuningV1 {
            congestion_control: u8::from(congestion_control_hint),
            direct_input_lane: 0,
            relay_fallback_delay_ms: 0,
        },
        NetProfile::Solunar | NetProfile::Plugin => active_plugin()
            .map(|plugin| plugin.kcp_tuning(congestion_control_hint))
            .unwrap_or(KcpTuningV1 {
                congestion_control: u8::from(congestion_control_hint),
                direct_input_lane: 1,
                relay_fallback_delay_ms: 0,
            }),
    }
}

pub fn use_gateway_mapping() -> bool {
    (punch_strategy_flags() & PUNCH_FLAG_GATEWAY_MAPPING) != 0
}

pub fn use_spray_candidates() -> bool {
    (punch_strategy_flags() & PUNCH_FLAG_SPRAY_CANDIDATES) != 0
}

pub fn use_direct_input_lane() -> bool {
    (punch_strategy_flags() & PUNCH_FLAG_DIRECT_INPUT_LANE) != 0
}

pub fn prefer_udp_over_tcp() -> bool {
    (punch_strategy_flags() & PUNCH_FLAG_PREFER_UDP) != 0
}

/// Milliseconds to delay the pure-TCP (`udp_port=0`) fallback punch request so the
/// preferred UDP+KCP punch finishes NAT probing first. Controlled by the active kernel
/// via `punch_strategy_flags()` (upper 16 bits = explicit ms, or 1200ms default when
/// `PUNCH_FLAG_PREFER_UDP` is set; 0ms for `rustdesk-native`).
pub fn tcp_punch_fallback_delay_ms() -> u64 {
    let flags = punch_strategy_flags();
    let explicit = (flags >> 16) as u64;
    if explicit > 0 {
        explicit
    } else if (flags & PUNCH_FLAG_PREFER_UDP) != 0 {
        1200
    } else {
        0
    }
}

/// Removes read-only synthetic net-kernel status keys from an options map so
/// they are never persisted into `SolunarDesk2.toml` across IPC round-trips.
pub fn strip_readonly_options(options: &mut std::collections::HashMap<String, String>) {
    options.remove(OPTION_NET_KERNEL_INFO);
    options.remove(OPTION_NET_KERNELS_LIST);
}

/// Switch the 3-way network profile (`"solunar"` | `"rustdesk-native"` | `"plugin"`),
/// persist it, and invalidate cached rendezvous port probes so the new profile
/// takes effect immediately.
pub fn set_net_profile(raw: &str) -> String {
    let prev_profile = current_profile();
    let profile = normalize_net_profile(raw);
    Config::set_option(OPTION_NET_PROFILE.to_owned(), profile.as_str().to_owned());
    // Only switching to/from `rustdesk-native` changes the default Signal server;
    // toggling between built-in `solunar` and external `plugin` shares the same Signal server.
    let changes_signal = prev_profile != profile
        && (prev_profile == NetProfile::RustDeskNative
            || profile == NetProfile::RustDeskNative);
    if changes_signal && Config::get_option("custom-rendezvous-server").trim().is_empty() {
        Config::clear_cached_rendezvous_server();
        Config::reset_online();
        crate::rendezvous_mediator::RendezvousMediator::restart();
    }
    rendezvous_ports::invalidate();

    match profile {
        NetProfile::Plugin => {
            let has_loaded = kernel_state()
                .read()
                .map(|s| s.plugin.is_some())
                .unwrap_or(false);
            if !has_loaded {
                let configured = get_configured_plugin_path();
                if !configured.is_empty() {
                    let _ = reload_net_plugin(&configured);
                }
            }
            let loaded_plugin = kernel_state()
                .read()
                .ok()
                .and_then(|s| s.plugin.clone());
            sync_transport_hooks(loaded_plugin.as_ref());
        }
        NetProfile::Solunar | NetProfile::RustDeskNative => {
            sync_transport_hooks(None);
            if let Ok(mut guard) = kernel_state().write() {
                if guard.plugin.is_none() {
                    guard.info = NetKernelInfo::builtin("", "");
                }
            }
        }
    }
    log::info!("Switched net-kernel profile to `{}`", profile.as_str());
    profile.as_str().to_owned()
}

/// Returns a snapshot of the current net-kernel metadata.
pub fn get_net_kernel_info() -> NetKernelInfo {
    let profile = current_profile();
    let mut info = kernel_state()
        .read()
        .map(|state| {
            if profile == NetProfile::Plugin && state.plugin.is_some() {
                state.info.clone()
            } else if profile == NetProfile::Plugin {
                // Plugin profile requested, but no plugin loaded (keep any load error)
                let mut fallback = NetKernelInfo::builtin(state.info.path.clone(), state.info.error.clone());
                fallback.profile = NET_PROFILE_PLUGIN.to_owned();
                fallback
            } else {
                NetKernelInfo::builtin("", "")
            }
        })
        .unwrap_or_else(|_| NetKernelInfo::builtin("", "net-kernel state lock poisoned"));
    info.profile = profile.as_str().to_owned();
    info.congestion_level = congestion_level_label(congestion_level()).to_owned();
    info.congestion_target_kbps = LATEST_TARGET_BITRATE_KBPS.load(Ordering::Relaxed);
    info.loss_permille = LATEST_LOSS_PERMILLE.load(Ordering::Relaxed);
    info.tx_kbps = LATEST_TX_KBPS.load(Ordering::Relaxed);
    info.video_drop_count = SESSION_VIDEO_DROP_COUNT.load(Ordering::Relaxed);
    info
}

/// Returns the current net-kernel status serialized as JSON:
/// `{mode, name, version, abi_version, protocol_version, path, error}`.
pub fn get_net_kernel_info_json() -> String {
    let info = get_net_kernel_info();
    serde_json::to_string(&info).unwrap_or_else(|_| {
        format!(
            r#"{{"mode":"builtin","name":"{}","version":"{}","abi_version":{},"protocol_version":{},"path":"","error":""}}"#,
            BUILTIN_KERNEL_NAME,
            BUILTIN_KERNEL_VERSION,
            NET_PLUGIN_ABI_VERSION,
            TRANSPORT_PROTOCOL_VERSION
        )
    })
}

/// Returns the persisted `solunar-net-plugin-path` value (`""` when using built-in/default).
pub fn get_configured_plugin_path() -> String {
    Config::get_option(OPTION_NET_PLUGIN_PATH).trim().to_owned()
}

/// Hot-reload the net-kernel plugin from `path`, persisting `solunar-net-plugin-path`.
///
/// - Passing an empty/whitespace path resets to the built-in `solunar-transport`
///   kernel, clears persisted path and error, and returns `Ok(info_json)`.
/// - Passing a non-empty path attempts `LoadedNetPlugin::load` with strict ABI &
///   protocol version checks. On success it activates the plugin and returns
///   `Ok(info_json)`. On failure it safely falls back to built-in, records the
///   human-readable error in kernel info, and returns `Err(error_message)`.
pub fn reload_net_plugin(path: &str) -> Result<String, String> {
    let trimmed = path.trim();
    Config::set_option(OPTION_NET_PLUGIN_PATH.to_owned(), trimmed.to_owned());

    if trimmed.is_empty() {
        if current_profile() == NetProfile::Plugin {
            Config::set_option(
                OPTION_NET_PROFILE.to_owned(),
                NET_PROFILE_SOLUNAR.to_owned(),
            );
        }
        let info = NetKernelInfo::builtin("", "");
        let json = serde_json::to_string(&info).unwrap_or_default();
        store_kernel_state(KernelState {
            plugin: None,
            runtime: None,
            info,
        });
        sync_transport_hooks(None);
        rendezvous_ports::invalidate();
        log::info!("Reset net-kernel to built-in {}", BUILTIN_KERNEL_NAME);
        return Ok(json);
    }

    let next_state = load_or_fallback(Path::new(trimmed));
    let loaded_plugin = next_state.plugin.clone();
    let loaded_ok = loaded_plugin.is_some();
    let failed_err = if !loaded_ok {
        Some(next_state.info.error.clone())
    } else {
        None
    };
    if loaded_ok {
        Config::set_option(
            OPTION_NET_PROFILE.to_owned(),
            NET_PROFILE_PLUGIN.to_owned(),
        );
    }
    let json = serde_json::to_string(&next_state.info).unwrap_or_default();
    store_kernel_state(next_state);
    sync_transport_hooks(loaded_plugin.as_ref());
    rendezvous_ports::invalidate();

    match failed_err {
        Some(err) => Err(err),
        None => Ok(json),
    }
}

/// Synchronize the in-process net-kernel runtime inside `--server` after IPC
/// `Data::Options` persists updated config values.
///
/// Unlike blindly calling `reload_net_plugin(&next_plugin_path)` (which forces
/// `solunar-net-profile` back to `"plugin"` whenever a plugin path is still
/// remembered), this respects the target `solunar-net-profile` so switching
/// back to `"solunar"` or `"rustdesk-native"` sticks cleanly.
pub fn sync_from_config(prev_profile: &str, prev_plugin_path: &str) -> Result<(), String> {
    let next_profile_raw = Config::get_option(OPTION_NET_PROFILE);
    let next_plugin_path = Config::get_option(OPTION_NET_PLUGIN_PATH).trim().to_owned();
    if prev_profile.trim() == next_profile_raw.trim()
        && prev_plugin_path.trim() == next_plugin_path
    {
        return Ok(());
    }

    match current_profile() {
        NetProfile::Plugin => {
            if next_plugin_path.is_empty() {
                reload_net_plugin("").map(|_| ())
            } else {
                reload_net_plugin(&next_plugin_path).map(|_| ())
            }
        }
        target @ (NetProfile::Solunar | NetProfile::RustDeskNative) => {
            if next_plugin_path.is_empty() && !prev_plugin_path.trim().is_empty() {
                store_kernel_state(KernelState {
                    plugin: None,
                    runtime: None,
                    info: NetKernelInfo::builtin("", ""),
                });
            }
            let _ = set_net_profile(target.as_str());
            Ok(())
        }
    }
}

/// Returns whether SolunarDesk Auto Mode is currently enabled (default: `true`).
pub fn is_auto_mode_enabled() -> bool {
    Config::get_option(OPTION_AUTO_MODE) != "N"
}

/// Returns `"Y"` when Auto Mode is enabled (including default unset state), or `""` when disabled.
pub fn get_auto_mode_option() -> String {
    if is_auto_mode_enabled() {
        "Y".to_owned()
    } else {
        String::new()
    }
}

/// Recommended main `Config` options applied when Auto Mode is enabled.
pub fn auto_mode_main_preset() -> &'static [(&'static str, &'static str)] {
    &[
        // Keep UDP active for direct P2P hole-punching and KCP transport.
        (keys::OPTION_DISABLE_UDP, ""),
        // Use low-latency turbo KCP profile by default.
        (keys::OPTION_ALLOW_KCP_CC, ""),
        // Enable hardware codec & adaptive bitrate for smooth responsive streaming.
        (keys::OPTION_ENABLE_HWCODEC, "Y"),
        (keys::OPTION_ENABLE_ABR, "Y"),
        // Enable LAN discovery for zero-hop local P2P connections.
        (keys::OPTION_ENABLE_LAN_DISCOVERY, "Y"),
    ]
}

/// Recommended `LocalConfig` options applied when Auto Mode is enabled.
pub fn auto_mode_local_preset() -> &'static [(&'static str, &'static str)] {
    &[
        // Aggressive direct P2P punching across UDP, TCP, and IPv6.
        (keys::OPTION_ENABLE_UDP_PUNCH, "Y"),
        (keys::OPTION_ENABLE_TCP_PUNCH, "Y"),
        (keys::OPTION_ENABLE_IPV6_PUNCH, "Y"),
        // Use default fast relay fallback delay (no forced relay).
        (keys::OPTION_RELAY_FALLBACK_DELAY, ""),
        // Prefer dedicated encrypted keyboard/mouse sibling lane.
        (OPTION_DIRECT_INPUT_LANE, "Y"),
    ]
}

/// Enables or disables Auto Mode (`solunar-auto-mode`).
///
/// When `enabled` is `true`, persists `"Y"` and applies all recommended
/// SolunarDesk preset settings (direct P2P punching, dedicated input lane,
/// hardware decode, adaptive quality), returning the main config key/value
/// pairs so desktop callers can also mirror them into the IPC options cache.
/// When `enabled` is `false`, persists `"N"` without overwriting manual tweaks.
pub fn set_auto_mode(enabled: bool) -> &'static [(&'static str, &'static str)] {
    Config::set_option(
        OPTION_AUTO_MODE.to_owned(),
        if enabled { "Y" } else { "N" }.to_owned(),
    );
    if !enabled {
        return &[];
    }
    apply_auto_mode_preset()
}

/// Applies the recommended SolunarDesk Auto Mode settings to both `LocalConfig`
/// and `Config`, returning the main config pairs for IPC synchronization.
pub fn apply_auto_mode_preset() -> &'static [(&'static str, &'static str)] {
    for &(k, v) in auto_mode_local_preset() {
        LocalConfig::set_option(k.to_owned(), v.to_owned());
    }
    for &(k, v) in auto_mode_main_preset() {
        Config::set_option(k.to_owned(), v.to_owned());
    }
    auto_mode_main_preset()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;

    struct RestoreOptionsGuard {
        prev_profile: String,
        prev_plugin_path: String,
    }

    impl Drop for RestoreOptionsGuard {
        fn drop(&mut self) {
            Config::set_option(OPTION_NET_PROFILE.to_owned(), self.prev_profile.clone());
            Config::set_option(
                OPTION_NET_PLUGIN_PATH.to_owned(),
                self.prev_plugin_path.clone(),
            );
        }
    }

    /// Regression test: initializing `KERNEL_STATE` when `solunar-net-profile = "plugin"`
    /// must not re-enter `KERNEL_STATE` via `sync_transport_hooks -> active_plugin` and deadlock.
    #[test]
    fn plugin_profile_kernel_state_init_does_not_deadlock() {
        let _guard = RestoreOptionsGuard {
            prev_profile: Config::get_option(OPTION_NET_PROFILE),
            prev_plugin_path: Config::get_option(OPTION_NET_PLUGIN_PATH),
        };
        Config::set_option(OPTION_NET_PROFILE.to_owned(), NET_PROFILE_PLUGIN.to_owned());
        Config::set_option(OPTION_NET_PLUGIN_PATH.to_owned(), String::new());

        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = active_plugin();
            let info = get_net_kernel_info();
            let _ = tx.send(info.profile);
        });

        let profile = rx
            .recv_timeout(Duration::from_secs(3))
            .expect("KERNEL_STATE init deadlocked under NetProfile::Plugin");
        assert_eq!(profile, NET_PROFILE_PLUGIN);
    }
}
