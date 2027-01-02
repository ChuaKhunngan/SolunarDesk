// 24FPS (actually 23.976FPS) is what video professionals ages ago determined to be the
// slowest playback rate that still looks smooth enough to feel real.
// Our eyes can see a slight difference and even though 30FPS actually shows
// more information and is more realistic.
// 60FPS is commonly used in game, teamviewer 12 support this for video editing user.

// how to capture with mouse cursor:
// https://docs.microsoft.com/zh-cn/windows/win32/direct3ddxgi/desktop-dup-api?redirectedfrom=MSDN

// RECORD: The following Project has implemented audio capture, hardware codec and mouse cursor drawn.
// https://github.com/PHZ76/DesktopSharing

// dxgi memory leak issue
// https://stackoverflow.com/questions/47801238/memory-leak-in-creating-direct2d-device
// but per my test, it is more related to AcquireNextFrame,
// https://forums.developer.nvidia.com/t/dxgi-outputduplication-memory-leak-when-using-nv-but-not-amd-drivers/108582

// to-do:
// https://slhck.info/video/2017/03/01/rate-control.html

use super::{display_service::check_display_changed, service::ServiceTmpl, video_qos::VideoQoS, *};
#[cfg(target_os = "linux")]
use crate::common::SimpleCallOnReturn;
#[cfg(target_os = "linux")]
use crate::platform::linux::is_x11;
use crate::privacy_mode::{get_privacy_mode_conn_id, INVALID_PRIVACY_MODE_CONN_ID};
#[cfg(windows)]
use crate::{
    platform::windows::is_process_consent_running,
    privacy_mode::{is_current_privacy_mode_impl, PRIVACY_MODE_IMPL_WIN_MAG},
    ui_interface::is_installed,
};
use hbb_common::{anyhow::anyhow, config};
#[cfg(feature = "hwcodec")]
use scrap::hwcodec::{HwRamEncoder, HwRamEncoderConfig};
#[cfg(feature = "vram")]
use scrap::vram::{VRamEncoder, VRamEncoderConfig};
#[cfg(not(windows))]
use scrap::Capturer;
use scrap::{
    aom::AomEncoderConfig,
    codec::{Encoder, EncoderCfg},
    record::{Recorder, RecorderContext},
    vpxcodec::{VpxEncoderConfig, VpxVideoCodecId},
    CodecFormat, Display, EncodeInput, TraitCapturer, TraitPixelBuffer,
};
#[cfg(windows)]
use std::io::ErrorKind::ConnectionReset;
#[cfg(windows)]
use std::sync::Once;
use std::{
    collections::HashSet,
    io::ErrorKind::WouldBlock,
    ops::{Deref, DerefMut},
    time::{self, Duration, Instant},
};

pub const OPTION_REFRESH: &'static str = "refresh";

/// Protobuf unknown-field varint tag attached to `VideoFrame` carrying the host
/// capture timestamp in microseconds since stream start (Solunar-Phase 2.0).
/// Legacy viewers ignore unknown protobuf fields with zero wire incompatibility.
pub const VIDEO_FRAME_CAPTURE_TS_US_TAG: u32 = 99;

#[inline]
pub fn attach_capture_ts_us(vf: &mut VideoFrame, capture_ts_us: u64) {
    vf.special_fields
        .mut_unknown_fields()
        .add_varint(VIDEO_FRAME_CAPTURE_TS_US_TAG, capture_ts_us);
}

#[inline]
pub fn extract_capture_ts_us(vf: &VideoFrame) -> Option<u64> {
    for (field_num, value) in vf.special_fields.unknown_fields().iter() {
        if field_num == VIDEO_FRAME_CAPTURE_TS_US_TAG {
            if let hbb_common::protobuf::UnknownValueRef::Varint(v) = value {
                return Some(v);
            }
        }
    }
    None
}

mod static_refresh;

static HOST_CAPTURE_US: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
static HOST_ENCODE_US: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

#[inline]
fn update_ema_us(atom: &std::sync::atomic::AtomicU32, sample_us: u32) {
    let clamped = sample_us.clamp(1, 250_000);
    let prev = atom.load(std::sync::atomic::Ordering::Relaxed);
    let next = if prev == 0 {
        clamped
    } else {
        (prev.saturating_mul(7).saturating_add(clamped)) / 8
    };
    atom.store(next, std::sync::atomic::Ordering::Relaxed);
}

/// Latest lock-free EMA of host screen capture + color prep latency in microseconds.
#[inline]
pub fn last_capture_us() -> u32 {
    HOST_CAPTURE_US.load(std::sync::atomic::Ordering::Relaxed)
}

/// Latest lock-free EMA of host video encode + packetize latency in microseconds.
#[inline]
pub fn last_encode_us() -> u32 {
    HOST_ENCODE_US.load(std::sync::atomic::Ordering::Relaxed)
}

/// Whether the host video pipeline is currently encoding true 10-bit PQ HDR10 frames.
#[inline]
pub fn is_hdr10_active() -> bool {
    #[cfg(windows)]
    {
        scrap::dxgi::hdr::HDR10_PASSTHROUGH.load(std::sync::atomic::Ordering::Relaxed)
    }
    #[cfg(target_os = "macos")]
    {
        scrap::quartz::HDR10_ACTIVE.load(std::sync::atomic::Ordering::Relaxed)
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        false
    }
}

/// Returns the host display's static HDR10 metadata `(MaxCLL, MaxFALL)` in nits.
#[inline]
pub fn host_hdr_metadata() -> (u32, u32) {
    #[cfg(windows)]
    {
        scrap::dxgi::hdr::host_hdr_metadata()
    }
    #[cfg(target_os = "macos")]
    {
        scrap::quartz::host_hdr_metadata()
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        (0, 0)
    }
}

#[cfg(windows)]
const DXGI_RECOVERY_LIMIT: usize = 3;
#[cfg(windows)]
const DXGI_RECOVERY_WINDOW: Duration = Duration::from_secs(10);
#[cfg(windows)]
const DXGI_RECOVERY_FRAME_GRACE: Duration = Duration::from_secs(2);

#[cfg(windows)]
struct DxgiRecoveryState {
    attempts: usize,
    window_started: Option<Instant>,
    restart_pending: bool,
    fallback_pending: bool,
}

#[cfg(windows)]
impl DxgiRecoveryState {
    fn new() -> Self {
        Self {
            attempts: 0,
            window_started: None,
            restart_pending: false,
            fallback_pending: false,
        }
    }

    fn next_attempt(&mut self) -> Option<usize> {
        if self
            .window_started
            .map(|started| started.elapsed() > DXGI_RECOVERY_WINDOW)
            .unwrap_or(true)
        {
            self.attempts = 0;
            self.window_started = Some(Instant::now());
        }
        if self.attempts >= DXGI_RECOVERY_LIMIT {
            self.fallback_pending = true;
            return None;
        }
        self.attempts += 1;
        self.restart_pending = true;
        Some(self.attempts)
    }

    fn take_restart_pending(&mut self) -> bool {
        std::mem::take(&mut self.restart_pending)
    }

    fn take_fallback_pending(&mut self) -> bool {
        std::mem::take(&mut self.fallback_pending)
    }
}

type FrameFetchedNotifierSender = std::sync::mpsc::Sender<(i32, Option<Instant>)>;
type FrameFetchedNotifierReceiver = Arc<Mutex<std::sync::mpsc::Receiver<(i32, Option<Instant>)>>>;

lazy_static::lazy_static! {
    static ref FRAME_FETCHED_NOTIFIERS: Mutex<HashMap<usize, (FrameFetchedNotifierSender, FrameFetchedNotifierReceiver)>> = Mutex::new(HashMap::default());

    // display_idx -> set of conn id.
    // Used to record which connections need to be notified when
    // 1. A new frame is received from a web client.
    //   Because web client does not send the display index in message `VideoReceived`.
    // 2. The client is closing.
    static ref DISPLAY_CONN_IDS: Arc<Mutex<HashMap<usize, HashSet<i32>>>> = Default::default();
    pub static ref VIDEO_QOS: Arc<Mutex<VideoQoS>> = Default::default();
    pub static ref IS_UAC_RUNNING: Arc<Mutex<bool>> = Default::default();
    pub static ref IS_FOREGROUND_WINDOW_ELEVATED: Arc<Mutex<bool>> = Default::default();
    static ref SCREENSHOTS: Mutex<HashMap<(VideoSource, usize), Screenshot>> = Default::default();
}

struct Screenshot {
    sid: String,
    tx: Sender,
    restore_vram: bool,
}

#[inline]
pub fn notify_video_frame_fetched(display_idx: usize, conn_id: i32, frame_tm: Option<Instant>) {
    if let Some(notifier) = FRAME_FETCHED_NOTIFIERS.lock().unwrap().get(&display_idx) {
        notifier.0.send((conn_id, frame_tm)).ok();
    }
}

#[inline]
pub fn notify_video_frame_fetched_by_conn_id(conn_id: i32, frame_tm: Option<Instant>) {
    let vec_display_idx: Vec<usize> = {
        let display_conn_ids = DISPLAY_CONN_IDS.lock().unwrap();
        display_conn_ids
            .iter()
            .filter_map(|(display_idx, conn_ids)| {
                if conn_ids.contains(&conn_id) {
                    Some(*display_idx)
                } else {
                    None
                }
            })
            .collect()
    };
    let notifiers = FRAME_FETCHED_NOTIFIERS.lock().unwrap();
    for display_idx in vec_display_idx {
        if let Some(notifier) = notifiers.get(&display_idx) {
            notifier.0.send((conn_id, frame_tm)).ok();
        }
    }
}

struct VideoFrameController {
    display_idx: usize,
    cur: Instant,
    send_conn_ids: HashSet<i32>,
}

impl VideoFrameController {
    fn new(display_idx: usize) -> Self {
        Self {
            display_idx,
            cur: Instant::now(),
            send_conn_ids: HashSet::new(),
        }
    }

    fn reset(&mut self) {
        self.send_conn_ids.clear();
    }

    fn set_send(&mut self, tm: Instant, conn_ids: HashSet<i32>) {
        if !conn_ids.is_empty() {
            self.cur = tm;
            self.send_conn_ids = conn_ids;
            DISPLAY_CONN_IDS
                .lock()
                .unwrap()
                .insert(self.display_idx, self.send_conn_ids.clone());
        }
    }

    /// Zero-allocation synchronous wait (replaces per-frame `#[tokio::main]` runtime creation).
    fn try_wait_next(&mut self, fetched_conn_ids: &mut HashSet<i32>, timeout_millis: u64) {
        if self.send_conn_ids.is_empty() {
            return;
        }

        let timeout_dur = Duration::from_millis(timeout_millis);
        let receiver = {
            match FRAME_FETCHED_NOTIFIERS
                .lock()
                .unwrap()
                .get(&self.display_idx)
            {
                Some(notifier) => notifier.1.clone(),
                None => {
                    return;
                }
            }
        };
        let receiver_guard = receiver.lock().unwrap();
        if let Ok((id, instant)) = receiver_guard.recv_timeout(timeout_dur) {
            if let Some(tm) = instant {
                log::trace!("Channel recv latency: {}", tm.elapsed().as_secs_f32());
            }
            fetched_conn_ids.insert(id);
            while let Ok((id, instant)) = receiver_guard.try_recv() {
                if let Some(tm) = instant {
                    log::trace!("Channel recv latency: {}", tm.elapsed().as_secs_f32());
                }
                fetched_conn_ids.insert(id);
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub enum VideoSource {
    Monitor,
    Camera,
}

impl VideoSource {
    pub fn service_name_prefix(&self) -> &'static str {
        match self {
            VideoSource::Monitor => "monitor",
            VideoSource::Camera => "camera",
        }
    }

    pub fn is_monitor(&self) -> bool {
        matches!(self, VideoSource::Monitor)
    }

    pub fn is_camera(&self) -> bool {
        matches!(self, VideoSource::Camera)
    }
}

#[derive(Clone)]
pub struct VideoService {
    sp: GenericService,
    idx: usize,
    source: VideoSource,
    #[cfg(windows)]
    dxgi_recovery_state: Arc<Mutex<DxgiRecoveryState>>,
}

impl Deref for VideoService {
    type Target = ServiceTmpl<ConnInner>;

    fn deref(&self) -> &Self::Target {
        &self.sp
    }
}

impl DerefMut for VideoService {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.sp
    }
}

pub fn get_service_name(source: VideoSource, idx: usize) -> String {
    format!("{}{}", source.service_name_prefix(), idx)
}

pub fn new(source: VideoSource, idx: usize) -> GenericService {
    let _ = FRAME_FETCHED_NOTIFIERS
        .lock()
        .unwrap()
        .entry(idx)
        .or_insert_with(|| {
            let (tx, rx) = std::sync::mpsc::channel();
            (tx, Arc::new(Mutex::new(rx)))
        });
    let vs = VideoService {
        sp: GenericService::new(get_service_name(source, idx), true),
        idx,
        source,
        #[cfg(windows)]
        dxgi_recovery_state: Arc::new(Mutex::new(DxgiRecoveryState::new())),
    };
    GenericService::run(&vs, run);
    vs.sp
}

// Capturer object is expensive, avoiding to create it frequently.
fn create_capturer(
    privacy_mode_id: i32,
    display: Display,
    _current: usize,
    _portable_service_running: bool,
) -> ResultType<Box<dyn TraitCapturer>> {
    #[cfg(not(windows))]
    let c: Option<Box<dyn TraitCapturer>> = None;
    #[cfg(windows)]
    let mut c: Option<Box<dyn TraitCapturer>> = None;
    if privacy_mode_id > 0 {
        #[cfg(windows)]
        {
            // Windows Mode 1 can cover every local monitor with overlay windows,
            // but the legacy magnifier capture backend is still single-monitor
            // constrained. Keep display-switch gating aligned with that backend
            // limit, not just the overlay coverage.
            if let Some(c1) = crate::privacy_mode::win_mag::create_capturer(
                privacy_mode_id,
                display.origin(),
                display.width(),
                display.height(),
            )? {
                c = Some(Box::new(c1));
            }
        }
    }

    match c {
        Some(c1) => return Ok(c1),
        None => {
            #[cfg(windows)]
            {
                log::debug!("Create capturer dxgi|gdi");
                return crate::portable_service::client::create_capturer(
                    _current,
                    display,
                    _portable_service_running,
                );
            }
            #[cfg(not(windows))]
            {
                log::debug!("Create capturer from scrap");
                return Ok(Box::new(
                    Capturer::new(display).with_context(|| "Failed to create capturer")?,
                ));
            }
        }
    };
}

// This function works on privacy mode. Windows only for now.
pub fn test_create_capturer(
    privacy_mode_id: i32,
    display_idx: usize,
    timeout_millis: u64,
) -> String {
    let test_begin = Instant::now();
    loop {
        let err = match Display::all() {
            Ok(mut displays) => {
                if displays.len() <= display_idx {
                    anyhow!(
                        "Failed to get display {}, the displays' count is {}",
                        display_idx,
                        displays.len()
                    )
                } else {
                    let display = displays.remove(display_idx);
                    match create_capturer(privacy_mode_id, display, display_idx, false) {
                        Ok(_) => return "".to_owned(),
                        Err(e) => e,
                    }
                }
            }
            Err(e) => e.into(),
        };
        if test_begin.elapsed().as_millis() >= timeout_millis as _ {
            return err.to_string();
        }
        std::thread::sleep(Duration::from_millis(300));
    }
}

// Note: This function is extremely expensive, do not call it frequently.
#[cfg(windows)]
fn check_uac_switch(privacy_mode_id: i32, capturer_privacy_mode_id: i32) -> ResultType<()> {
    if capturer_privacy_mode_id != INVALID_PRIVACY_MODE_CONN_ID
        && is_current_privacy_mode_impl(PRIVACY_MODE_IMPL_WIN_MAG)
    {
        if !is_installed() {
            if privacy_mode_id != capturer_privacy_mode_id {
                if !is_process_consent_running()? {
                    bail!("consent.exe is not running");
                }
            }
            if is_process_consent_running()? {
                bail!("consent.exe is running");
            }
        }
    }
    Ok(())
}

pub(super) struct CapturerInfo {
    pub origin: (i32, i32),
    pub width: usize,
    pub height: usize,
    pub ndisplay: usize,
    pub current: usize,
    pub privacy_mode_id: i32,
    pub _capturer_privacy_mode_id: i32,
    pub capturer: Box<dyn TraitCapturer>,
}

impl Deref for CapturerInfo {
    type Target = Box<dyn TraitCapturer>;

    fn deref(&self) -> &Self::Target {
        &self.capturer
    }
}

impl DerefMut for CapturerInfo {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.capturer
    }
}

fn get_capturer_monitor(
    current: usize,
    portable_service_running: bool,
) -> ResultType<CapturerInfo> {
    #[cfg(target_os = "linux")]
    {
        if !is_x11() {
            return super::wayland::get_capturer_for_display(current);
        }
    }

    let mut displays = Display::all()?;
    let ndisplay = displays.len();
    if ndisplay <= current {
        bail!(
            "Failed to get display {}, displays len: {}",
            current,
            ndisplay
        );
    }

    let display = displays.remove(current);

    #[cfg(target_os = "linux")]
    if let Display::X11(inner) = &display {
        if let Err(err) = inner.get_shm_status() {
            log::warn!(
                "MIT-SHM extension not working properly on select X11 server: {:?}",
                err
            );
        }
    }

    let (origin, width, height) = (display.origin(), display.width(), display.height());
    let name = display.name();
    log::debug!(
        "#displays={}, current={}, origin: {:?}, width={}, height={}, cpus={}/{}, name:{}",
        ndisplay,
        current,
        &origin,
        width,
        height,
        num_cpus::get_physical(),
        num_cpus::get(),
        &name,
    );

    let privacy_mode_id = get_privacy_mode_conn_id().unwrap_or(INVALID_PRIVACY_MODE_CONN_ID);
    #[cfg(not(windows))]
    let capturer_privacy_mode_id = privacy_mode_id;
    #[cfg(windows)]
    let mut capturer_privacy_mode_id = privacy_mode_id;
    #[cfg(windows)]
    {
        if capturer_privacy_mode_id != INVALID_PRIVACY_MODE_CONN_ID
            && is_current_privacy_mode_impl(PRIVACY_MODE_IMPL_WIN_MAG)
        {
            if !is_installed() {
                if is_process_consent_running()? {
                    capturer_privacy_mode_id = INVALID_PRIVACY_MODE_CONN_ID;
                }
            }
        }
    }
    log::debug!(
        "Try create capturer with capturer privacy mode id {}",
        capturer_privacy_mode_id,
    );

    if privacy_mode_id != INVALID_PRIVACY_MODE_CONN_ID {
        if privacy_mode_id != capturer_privacy_mode_id {
            log::info!("In privacy mode, but show UAC prompt window for now");
        } else {
            log::info!("In privacy mode, the peer side cannot watch the screen");
        }
    }
    let capturer = create_capturer(
        capturer_privacy_mode_id,
        display,
        current,
        portable_service_running,
    )?;
    Ok(CapturerInfo {
        origin,
        width,
        height,
        ndisplay,
        current,
        privacy_mode_id,
        _capturer_privacy_mode_id: capturer_privacy_mode_id,
        capturer,
    })
}

fn get_capturer_camera(current: usize) -> ResultType<CapturerInfo> {
    let cameras = camera::Cameras::get_sync_cameras();
    let ncamera = cameras.len();
    if ncamera <= current {
        bail!("Failed to get camera {}, cameras len: {}", current, ncamera,);
    }
    let Some(camera) = cameras.get(current) else {
        bail!(
            "Camera of index {} doesn't exist or platform not supported",
            current
        );
    };
    let capturer = camera::Cameras::get_capturer(current)?;
    let (width, height) = (camera.width as usize, camera.height as usize);
    let origin = (camera.x as i32, camera.y as i32);
    let name = &camera.name;
    let privacy_mode_id = get_privacy_mode_conn_id().unwrap_or(INVALID_PRIVACY_MODE_CONN_ID);
    let _capturer_privacy_mode_id = privacy_mode_id;
    log::debug!(
        "#cameras={}, current={}, origin: {:?}, width={}, height={}, cpus={}/{}, name:{}",
        ncamera,
        current,
        &origin,
        width,
        height,
        num_cpus::get_physical(),
        num_cpus::get(),
        name,
    );
    return Ok(CapturerInfo {
        origin,
        width,
        height,
        ndisplay: ncamera,
        current,
        privacy_mode_id,
        _capturer_privacy_mode_id: privacy_mode_id,
        capturer,
    });
}
fn get_capturer(
    source: VideoSource,
    current: usize,
    portable_service_running: bool,
) -> ResultType<CapturerInfo> {
    match source {
        VideoSource::Monitor => get_capturer_monitor(current, portable_service_running),
        VideoSource::Camera => get_capturer_camera(current),
    }
}

#[cfg(windows)]
fn maybe_self_heal_gdi_fallback(source: VideoSource, reason: &str) -> bool {
    if !source.is_monitor() {
        return false;
    }
    if !crate::virtual_display_manager::is_solunar_vdd() {
        return false;
    }
    if crate::virtual_display_manager::has_any_physical_display() {
        return false;
    }
    match crate::virtual_display_manager::solunar_vdd::try_self_heal_on_gdi_fallback(reason) {
        Ok(true) => {
            let _ = crate::display_service::check_displays_changed();
            true
        }
        Ok(false) => false,
        Err(e) => {
            log::warn!("SolunarVDD GDI self-heal ({reason}) failed: {e}");
            false
        }
    }
}

fn run(vs: VideoService) -> ResultType<()> {
    let mut _raii = Raii::new(vs.idx, vs.sp.name());
    // Wayland only support one video capturer for now. It is ok to call ensure_inited() here.
    //
    // ensure_inited() is needed because clear() may be called.
    // to-do: wayland ensure_inited should pass current display index.
    // But for now, we do not support multi-screen capture on wayland.
    #[cfg(target_os = "linux")]
    super::wayland::ensure_inited()?;
    #[cfg(target_os = "linux")]
    let _wayland_call_on_ret = {
        // Increment active display count when starting
        let _display_count = super::wayland::increment_active_display_count();

        SimpleCallOnReturn {
            b: true,
            f: Box::new(|| {
                // Decrement active display count and only clear if this was the last display
                let remaining_count = super::wayland::decrement_active_display_count();
                if remaining_count == 0 {
                    super::wayland::clear();
                }
            }),
        }
    };

    #[cfg(windows)]
    let last_portable_service_running = crate::portable_service::client::running();
    #[cfg(not(windows))]
    let last_portable_service_running = false;

    let display_idx = vs.idx;
    #[cfg(windows)]
    let dxgi_recovery_state = vs.dxgi_recovery_state.clone();
    let sp = vs.sp;
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    if Encoder::negotiated_codec() != CodecFormat::H265 {
        // Non-H265 encoders (e.g. H264 / VP9 / AV1) cannot consume macOS P010
        // IOSurfaces; clear any stale 10-bit capture flags before opening the
        // capturer so we never enter a cap_p010=true / enc_p010=false SWITCH loop.
        scrap::quartz::set_hdr10_active(false);
        scrap::quartz::set_sdr10_active(false);
        scrap::quartz::set_i444_active(false);
    } else {
        if !scrap::codec::prefer_10bit_sdr() {
            scrap::quartz::set_sdr10_active(false);
        }
        let allow_10bit_i444 = Encoder::prefer_i444()
            && Encoder::can_hw_10bit_444()
            && !scrap::quartz::I444_10BIT_CAPTURE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed);
        scrap::quartz::set_i444_active(allow_10bit_i444);
    }
    let mut c = get_capturer(vs.source, display_idx, last_portable_service_running)?;
    #[cfg(windows)]
    // ACCESS_LOST marks the next successful capturer creation as a recovery. This timestamp is
    // consumed once and temporarily holds off the normal WouldBlock-to-GDI fallback, giving the
    // replacement DXGI capturer time to produce its first frame. Normal startup is unaffected.
    let dxgi_recovery_started = dxgi_recovery_state
        .lock()
        .unwrap()
        .take_restart_pending()
        .then(Instant::now);
    #[cfg(windows)]
    if dxgi_recovery_state.lock().unwrap().take_fallback_pending() {
        if maybe_self_heal_gdi_fallback(vs.source, "dxgi_recovery_exhausted") {
            bail!("SWITCH");
        }
        c.set_gdi();
        log::info!("dxgi recovery exhausted, fall back to gdi");
    }
    #[cfg(windows)]
    if !scrap::codec::enable_directx_capture() && !c.is_gdi() {
        log::info!("disable dxgi with option, fall back to gdi");
        c.set_gdi();
    }
    let mut video_qos = VIDEO_QOS.lock().unwrap();
    let mut spf = video_qos.spf();
    let mut quality = video_qos.ratio();
    let record_incoming = config::option2bool(
        "allow-auto-record-incoming",
        &Config::get_option("allow-auto-record-incoming"),
    );
    let client_record = video_qos.record();
    drop(video_qos);
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    let cap_was_p010 = scrap::quartz::HDR10_ACTIVE.load(std::sync::atomic::Ordering::Relaxed)
        || scrap::quartz::SDR10_ACTIVE.load(std::sync::atomic::Ordering::Relaxed);
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    let cap_was_i444 =
        cap_was_p010 && scrap::quartz::I444_ACTIVE.load(std::sync::atomic::Ordering::Relaxed);
    let (mut encoder, encoder_cfg, codec_format, use_i444, recorder) = match setup_encoder(
        &c,
        sp.name(),
        quality,
        client_record,
        record_incoming,
        last_portable_service_running,
        vs.source,
        display_idx,
    ) {
        Ok(result) => result,
        Err(err) => {
            log::error!("Failed to create encoder: {err:?}, fallback directly to VP9");
            setup_vp9_fallback_encoder(
                &c,
                quality,
                client_record,
                record_incoming,
                vs.source,
                display_idx,
            )?
        }
    };
    #[cfg(any(feature = "vram", target_os = "macos"))]
    c.set_output_texture(encoder.input_texture());
    #[cfg(all(windows, feature = "vram"))]
    c.set_hdr10_passthrough(encoder.is_hdr10());
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    let (local_hdr10, local_sdr10, local_p3) = {
        let enc_is_p010 = encoder.yuvfmt().pixfmt == scrap::Pixfmt::P010;
        if cap_was_p010 != enc_is_p010 {
            if !enc_is_p010 {
                scrap::quartz::set_hdr10_active(false);
                scrap::quartz::set_sdr10_active(false);
                scrap::quartz::set_i444_active(false);
            }
            log::info!(
                "switch due to macOS P010 capturer/encoder pixel format sync (cap_p010={}, enc_p010={})",
                cap_was_p010,
                enc_is_p010
            );
            bail!("SWITCH");
        }
        let enc_wants_10bit_i444 = enc_is_p010
            && use_i444
            && Encoder::can_hw_10bit_444()
            && !scrap::quartz::I444_10BIT_CAPTURE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed);
        if cap_was_i444 != enc_wants_10bit_i444 {
            scrap::quartz::set_i444_active(enc_wants_10bit_i444);
            log::info!(
                "switch due to macOS 10-bit 4:4:4 capturer/encoder pixel format sync (cap_i444={}, enc_i444={})",
                cap_was_i444,
                enc_wants_10bit_i444
            );
            bail!("SWITCH");
        }
        let hdr10 = enc_is_p010
            && scrap::quartz::HDR10_ACTIVE.load(std::sync::atomic::Ordering::Relaxed);
        let sdr10 = enc_is_p010 && !hdr10;
        let p3 = !hdr10
            && scrap::quartz::WIDE_GAMUT_P3_ACTIVE.load(std::sync::atomic::Ordering::Relaxed);
        (hdr10, sdr10, p3)
    };
    #[cfg(target_os = "android")]
    if vs.source.is_monitor() {
        if let Err(e) = check_change_scale(encoder.is_hardware()) {
            try_broadcast_display_changed(&sp, display_idx, &c, true).ok();
            bail!(e);
        }
    }
    VIDEO_QOS.lock().unwrap().store_bitrate(encoder.bitrate());
    VIDEO_QOS
        .lock()
        .unwrap()
        .set_support_changing_quality(&sp.name(), encoder.support_changing_quality());
    log::info!("initial quality: {quality:?}");

    if sp.is_option_true(OPTION_REFRESH) {
        sp.set_option_bool(OPTION_REFRESH, false);
    }

    let mut frame_controller = VideoFrameController::new(display_idx);

    let initial_hwcodec = scrap::codec::enable_hwcodec_option();
    let start = time::Instant::now();
    let mut next_frame_deadline = time::Instant::now();
    let mut last_check_displays = time::Instant::now();
    #[cfg(windows)]
    let mut try_gdi = 1;
    #[cfg(windows)]
    log::info!("gdi: {}", c.is_gdi());
    #[cfg(windows)]
    start_uac_elevation_check();

    #[cfg(target_os = "linux")]
    let mut would_block_count = 0u32;
    let mut yuv = Vec::new();
    let mut mid_data = Vec::new();
    let mut repeat_encode_counter = 0;
    let repeat_encode_max = 10;
    let mut encode_fail_counter = 0;
    let mut first_frame = true;
    // Set once the encoder emits its first packet; until then it may legitimately return nothing.
    let mut encoder_warmed_up = false;
    // When a hot force_idr() is triggered on a static VFR screen, pump one repeat frame on WouldBlock
    // so the IDR is emitted immediately instead of waiting for the next screen change.
    let mut pending_idr_push = false;
    let mut phase_frame_seq: u64 = 0;
    let mut pending_phase_shift_us: i32 = 0;
    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    let mut last_phase_applied_ctrl: Option<(u32, i32, u32, u32, Option<u8>, Option<u8>)> = None;
    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    let mut last_phase_ctrl_applied_at: Option<Instant> = None;
    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    let mut last_phase_applied_cap: Option<u32> = None;
    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    let mut phase_ctrl_backoff_until: Option<Instant> = None;
    let capture_width = c.width;
    let capture_height = c.height;
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    struct AsyncTxActiveGuard(Arc<std::sync::atomic::AtomicBool>);
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    impl Drop for AsyncTxActiveGuard {
        fn drop(&mut self) {
            self.0.store(false, std::sync::atomic::Ordering::Release);
        }
    }
    #[cfg(all(target_os = "macos", feature = "hwcodec"))]
    let (async_emitted_frames, async_warmed_up, _async_tx_guard) = {
        let emitted = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let warmed = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let active = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let emitted_cb = emitted.clone();
        let warmed_cb = warmed.clone();
        let active_cb = active.clone();
        let sp_cb = sp.clone();
        let recorder_cb = recorder.clone();
        let start_cb = start;
        let disp = display_idx;
        let cap_w = capture_width;
        let cap_h = capture_height;
        let _ = encoder.set_async_frame_sink(Box::new(move |mut vf, encode_us, submit_at| {
            if !active_cb.load(std::sync::atomic::Ordering::Acquire) {
                return;
            }
            vf.display = disp as _;
            let cap_ts_us = submit_at
                .saturating_duration_since(start_cb)
                .as_micros()
                .min(u64::MAX as u128) as u64;
            attach_capture_ts_us(&mut vf, cap_ts_us);
            let mut msg = Message::new();
            msg.set_video_frame(vf);
            recorder_cb
                .lock()
                .unwrap()
                .as_mut()
                .map(|r| r.write_message(&msg, cap_w, cap_h));
            let send_conn_ids = sp_cb.send_video_frame(msg);
            if !send_conn_ids.is_empty() {
                emitted_cb.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                warmed_cb.store(true, std::sync::atomic::Ordering::Relaxed);
                if encode_us > 0 {
                    // Record Media Engine pipeline latency for telemetry / 10-bit pressure check,
                    // without feeding multi-frame pipeline latency into VIDEO_QOS.record_encode_time_ms
                    // (which expects synchronous per-frame blocking time and would falsely clamp FPS).
                    update_ema_us(&HOST_ENCODE_US, encode_us);
                }
            }
        }));
        (emitted, warmed, AsyncTxActiveGuard(active))
    };
    let mut static_refresh = static_refresh::StaticRefresh::new(
        vs.source,
        codec_format,
        &encoder_cfg,
        &sp,
        &recorder,
        display_idx,
        capture_width,
        capture_height,
    );
    let (mut second_instant, mut send_counter) = (Instant::now(), 0);
    #[cfg(all(windows, feature = "vram"))]
    let mut last_prefer_10bit_sdr = scrap::codec::prefer_10bit_sdr();
    let (split_per_display_cap, mut last_max_bitrate_kbps) = match &encoder_cfg {
        #[cfg(feature = "hwcodec")]
        EncoderCfg::HWRAM(cfg) => (true, cfg.max_bitrate_kbps),
        #[cfg(feature = "vram")]
        EncoderCfg::VRAM(cfg) => (false, cfg.max_bitrate_kbps),
        EncoderCfg::VPX(cfg) => (false, cfg.max_bitrate_kbps),
        EncoderCfg::AOM(cfg) => (false, cfg.max_bitrate_kbps),
        _ => (false, None),
    };

    while sp.ok() {
        #[cfg(windows)]
        check_uac_switch(c.privacy_mode_id, c._capturer_privacy_mode_id)?;
        #[cfg(all(target_os = "macos", feature = "hwcodec"))]
        if encoder.is_async_push() {
            let emitted = async_emitted_frames.swap(0, std::sync::atomic::Ordering::Relaxed);
            send_counter += emitted;
            if !encoder_warmed_up && async_warmed_up.load(std::sync::atomic::Ordering::Relaxed) {
                encoder_warmed_up = true;
            }
        }
        check_qos(
            &mut encoder,
            &mut quality,
            &mut spf,
            &mut last_max_bitrate_kbps,
            split_per_display_cap,
            client_record,
            &mut send_counter,
            &mut second_instant,
            &sp.name(),
        )?;
        // On macOS, a refresh here would destroy a hardware encoder that has been fed a frame but
        // not yet produced its first packet, restarting the warm-up forever. Defer until it has;
        // one that never does is still switched away from by max_fail_times in handle_one_frame.
        if sp.is_option_true(OPTION_REFRESH)
            && refresh_allowed(first_frame, encoder_warmed_up, encoder.latency_free())
        {
            if vs.source.is_monitor() {
                // If display geometry/count actually changed, try_broadcast_display_changed bails SWITCH.
                try_broadcast_display_changed(&sp, display_idx, &c, true)?;
            }
            let has_pending_screenshot = SCREENSHOTS
                .lock()
                .unwrap()
                .contains_key(&(vs.source, display_idx));
            if !first_frame
                && encoder_warmed_up
                && !has_pending_screenshot
                && encoder.supports_force_idr()
            {
                sp.set_option_bool(OPTION_REFRESH, false);
                match encoder.force_idr() {
                    Ok(()) => {
                        pending_idr_push = true;
                        log::info!("hot force_idr on OPTION_REFRESH (no encoder teardown)");
                    }
                    Err(err) => {
                        log::warn!("hot force_idr failed ({err:?}), falling back to SWITCH");
                        bail!("SWITCH");
                    }
                }
            } else {
                log::info!("switch to refresh");
                bail!("SWITCH");
            }
        }
        if scrap::codec::enable_hwcodec_option() != initial_hwcodec {
            log::info!(
                "switch due to enable-hwcodec changed: {} -> {}",
                initial_hwcodec,
                scrap::codec::enable_hwcodec_option()
            );
            Encoder::update(scrap::codec::EncodingUpdate::Check);
            bail!("SWITCH");
        }
        if codec_format != Encoder::negotiated_codec() {
            log::info!(
                "switch due to codec changed, {:?} -> {:?}",
                codec_format,
                Encoder::negotiated_codec()
            );
            bail!("SWITCH");
        }
        #[cfg(windows)]
        if last_portable_service_running != crate::portable_service::client::running() {
            log::info!("switch due to portable service running changed");
            bail!("SWITCH");
        }
        if Encoder::use_i444(&encoder_cfg) != use_i444
            || (codec_format == CodecFormat::AV1
                && !Encoder::hdr10_prioritized()
                && scrap::codec::scene_policy().allows_sw_i444()
                && Encoder::prefer_i444() != use_i444)
        {
            log::info!("switch due to i444 changed");
            bail!("SWITCH");
        }
        #[cfg(all(windows, feature = "vram"))]
        if c.is_gdi() && encoder.input_texture() {
            log::info!("changed to gdi when using vram");
            VRamEncoder::set_fallback_gdi(sp.name(), true);
            bail!("SWITCH");
        }
        #[cfg(all(windows, feature = "vram"))]
        if encoder.input_texture()
            && matches!(codec_format, CodecFormat::H265 | CodecFormat::AV1)
            && !scrap::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed)
        {
            let want_hdr10 = scrap::dxgi::hdr::HDR10_REQUESTED
                .load(std::sync::atomic::Ordering::Relaxed)
                && c.is_hdr_display();
            let is_hdr10 = encoder.is_hdr10();
            if want_hdr10 != is_hdr10 {
                log::info!(
                    "switch due to per-display HDR10 state changed ({} -> {})",
                    is_hdr10,
                    want_hdr10
                );
                bail!("SWITCH");
            }
            let cur_prefer_10bit_sdr = scrap::codec::prefer_10bit_sdr();
            if cur_prefer_10bit_sdr != last_prefer_10bit_sdr {
                last_prefer_10bit_sdr = cur_prefer_10bit_sdr;
                if !want_hdr10 {
                    log::info!(
                        "switch due to 10-bit SDR setting changed (-> {})",
                        cur_prefer_10bit_sdr
                    );
                    bail!("SWITCH");
                }
            }
        }
        #[cfg(all(windows, feature = "vram"))]
        if !matches!(codec_format, CodecFormat::H265 | CodecFormat::AV1)
            && scrap::dxgi::hdr::HDR10_REQUESTED.load(std::sync::atomic::Ordering::Relaxed)
            && c.is_hdr_display()
            && !scrap::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed)
            && Encoder::prefer_i444()
        {
            Encoder::update(scrap::codec::EncodingUpdate::Check);
            if codec_format != Encoder::negotiated_codec() {
                log::info!(
                    "switch due to HDR10 priority over I444 ({:?} -> {:?})",
                    codec_format,
                    Encoder::negotiated_codec()
                );
                bail!("SWITCH");
            }
        }
        #[cfg(all(target_os = "macos", feature = "hwcodec"))]
        {
            let want_hdr = scrap::quartz::HDR10_REQUESTED
                .load(std::sync::atomic::Ordering::Relaxed)
                && scrap::quartz::VIEWER_HDR_CAPABLE
                    .load(std::sync::atomic::Ordering::Relaxed)
                && scrap::quartz::HOST_DISPLAY_HDR_ACTIVE
                    .load(std::sync::atomic::Ordering::Relaxed)
                && !scrap::quartz::HDR10_ENCODE_UNSUPPORTED
                    .load(std::sync::atomic::Ordering::Relaxed)
                && matches!(codec_format, CodecFormat::H265);
            if want_hdr != local_hdr10 {
                scrap::quartz::set_hdr10_active(want_hdr);
                if want_hdr {
                    scrap::quartz::set_sdr10_active(false);
                }
                log::info!(
                    "switch due to macOS HDR10 negotiation changed ({}: {} -> {})",
                    sp.name(),
                    local_hdr10,
                    want_hdr
                );
                bail!("SWITCH");
            }
            let want_sdr10 = !want_hdr
                && !scrap::quartz::SDR10_ENCODE_UNSUPPORTED
                    .load(std::sync::atomic::Ordering::Relaxed)
                && scrap::codec::prefer_10bit_sdr()
                && matches!(codec_format, CodecFormat::H265);
            if want_sdr10 != local_sdr10 {
                scrap::quartz::set_sdr10_active(want_sdr10);
                log::info!(
                    "switch due to macOS 10-bit SDR negotiation changed ({}: {} -> {})",
                    sp.name(),
                    local_sdr10,
                    want_sdr10
                );
                bail!("SWITCH");
            }
            let want_p3 = !want_hdr
                && scrap::quartz::WIDE_GAMUT_P3_REQUESTED
                    .load(std::sync::atomic::Ordering::Relaxed)
                && scrap::quartz::HOST_DISPLAY_WIDE_GAMUT
                    .load(std::sync::atomic::Ordering::Relaxed)
                && matches!(codec_format, CodecFormat::H264 | CodecFormat::H265);
            if want_p3 != local_p3 {
                scrap::quartz::set_wide_gamut_p3_active(want_p3);
                log::info!(
                    "switch due to Display P3 wide-gamut negotiation changed ({}: {} -> {})",
                    sp.name(),
                    local_p3,
                    want_p3
                );
                bail!("SWITCH");
            }
        }
        if vs.source.is_monitor() {
            check_privacy_mode_changed(&sp, display_idx, &mut c)?;
        }
        #[cfg(windows)]
        {
            if crate::platform::windows::desktop_changed()
                && !crate::portable_service::client::running()
            {
                bail!("Desktop changed");
            }
        }
        let now = time::Instant::now();
        if vs.source.is_monitor() && last_check_displays.elapsed().as_millis() > 1000 {
            last_check_displays = now;
            // This check may be redundant, but it is better to be safe.
            // The previous check in `sp.is_option_true(OPTION_REFRESH)` block may be enough.
            try_broadcast_display_changed(&sp, display_idx, &c, false)?;
        }

        frame_controller.reset();

        let time = now - start;
        let ms = (time.as_secs() * 1000 + time.subsec_millis() as u64) as i64;
        let capture_ts_us = time.as_micros().min(u64::MAX as u128) as u64;
        let is_cfr =
            VIDEO_QOS.lock().unwrap().effective_fps_mode() == video_qos::FpsMode::Cfr;
        let capture_timeout = if is_cfr {
            // Non-blocking poll in CFR mode so ProMotion VRR / static frames
            // never stretch the frame interval below 120.0Hz; outer
            // next_frame_deadline handles exact 60/120/144Hz pacing.
            Duration::ZERO
        } else {
            spf
        };
        let cap_begin = Instant::now();
        let res = match c.frame(capture_timeout) {
            Ok(frame) => {
                repeat_encode_counter = 0;
                if frame.valid() {
                    pending_idr_push = false;
                    let screenshot_key = (vs.source, display_idx);
                    let screenshot = SCREENSHOTS.lock().unwrap().remove(&screenshot_key);
                    if let Some(mut screenshot) = screenshot {
                        let restore_vram = screenshot.restore_vram;
                        let (msg, w, h, data) = match &frame {
                            scrap::Frame::PixelBuffer(f) => match get_rgba_from_pixelbuf(f) {
                                Ok(rgba) => ("".to_owned(), f.width(), f.height(), rgba),
                                Err(e) => {
                                    let serr = e.to_string();
                                    log::error!(
                                        "Failed to convert the pix format into rgba, {}",
                                        &serr
                                    );
                                    (format!("Convert pixfmt: {}", serr), 0, 0, vec![])
                                }
                            },
                            scrap::Frame::Texture(_) => {
                                if restore_vram {
                                    // Already set one time, just ignore to break infinite loop.
                                    // Though it's unreachable, this branch is kept to avoid infinite loop.
                                    (
                                        "Please change codec and try again.".to_owned(),
                                        0,
                                        0,
                                        vec![],
                                    )
                                } else {
                                    #[cfg(all(windows, feature = "vram"))]
                                    VRamEncoder::set_not_use(sp.name(), true);
                                    screenshot.restore_vram = true;
                                    SCREENSHOTS
                                        .lock()
                                        .unwrap()
                                        .insert(screenshot_key, screenshot);
                                    _raii.try_vram = false;
                                    bail!("SWITCH");
                                }
                            }
                        };
                        std::thread::spawn(move || {
                            handle_screenshot(screenshot, msg, w, h, data);
                        });
                        if restore_vram {
                            bail!("SWITCH");
                        }
                    }

                    let prep_begin = Instant::now();
                    let frame = frame.to(encoder.yuvfmt(), &mut yuv, &mut mid_data)?;
                    let cap_raw_us = cap_begin.elapsed().as_micros().min(u32::MAX as u128) as u32;
                    let prep_us = prep_begin.elapsed().as_micros().min(u32::MAX as u128) as u32;
                    // In CFR mode capture_timeout is ZERO (no VSync idle wait), so cap_raw_us is pure
                    // capture+prep latency. In VFR mode c.frame(spf) may block waiting for screen change,
                    // so ignore long idle waits and fall back to active prep time.
                    let effective_cap_us = if capture_timeout.is_zero() || cap_raw_us <= 4_000 {
                        cap_raw_us
                    } else {
                        prep_us.max(500)
                    };
                    static_refresh.on_frame(&frame);
                    let enc_begin = Instant::now();
                    let result = handle_one_frame(
                        display_idx,
                        &sp,
                        frame,
                        ms,
                        capture_ts_us,
                        &mut encoder,
                        recorder.clone(),
                        &mut encode_fail_counter,
                        &mut first_frame,
                        &mut encoder_warmed_up,
                        capture_width,
                        capture_height,
                    )?;
                    let enc_elapsed = enc_begin.elapsed();
                    let enc_us = enc_elapsed.as_micros().min(u32::MAX as u128) as u32;
                    let enc_ms = enc_elapsed.as_millis() as u32;
                    #[cfg(target_os = "macos")]
                    let async_push = encoder.is_async_push();
                    #[cfg(not(target_os = "macos"))]
                    let async_push = false;
                    if !result.send_conn_ids.is_empty() {
                        update_ema_us(&HOST_CAPTURE_US, effective_cap_us);
                        update_ema_us(&HOST_ENCODE_US, enc_us);
                        VIDEO_QOS.lock().unwrap().record_encode_time_ms(enc_ms);
                    } else if async_push {
                        update_ema_us(&HOST_CAPTURE_US, effective_cap_us);
                        VIDEO_QOS.lock().unwrap().record_encode_time_ms(enc_ms);
                    }
                    // Solunar-Phase 2.0 Host convex optimization step: feed live encoder
                    // telemetry + SLNP link state and apply atomic runtime control.
                    if !result.send_conn_ids.is_empty() || async_push {
                        phase_frame_seq = phase_frame_seq.wrapping_add(1);
                        #[cfg(any(feature = "vram", feature = "hwcodec"))]
                        let telem = encoder.telemetry();
                        #[cfg(not(any(feature = "vram", feature = "hwcodec")))]
                        let telem: Option<()> = None;
                        let net_info = crate::net_kernel::get_net_kernel_info();
                        let slnp_target_kbps = net_info.congestion_target_kbps;
                        let link_bw_kbps = if slnp_target_kbps > 0 {
                            slnp_target_kbps
                        } else if net_info.tx_kbps > 0 {
                            net_info.tx_kbps
                        } else {
                            encoder.bitrate().max(4_000)
                        };
                        #[cfg(any(feature = "vram", feature = "hwcodec"))]
                        let (obs_enc_us, obs_conv_us, obs_bytes, obs_qp, obs_satd, obs_key) =
                            if let Some(t) = telem {
                                (
                                    // On macOS async_push, t.last_encode_us is multi-frame Media Engine
                                    // pipeline latency (~12-20ms across 2-3 in-flight frames), NOT
                                    // per-frame throughput time. Feeding it into HostPhaseController
                                    // would falsely clamp target_fps (~55fps) and double max_frame_bytes.
                                    if !async_push && t.last_encode_us > 0 {
                                        t.last_encode_us
                                    } else {
                                        enc_us
                                    },
                                    if t.last_convert_us > 0 { t.last_convert_us } else { prep_us },
                                    t.last_frame_bytes,
                                    t.last_frame_qp,
                                    t.last_frame_satd,
                                    t.last_frame_is_key,
                                )
                            } else {
                                (enc_us, prep_us, 0, 0, 0, false)
                            };
                        #[cfg(not(any(feature = "vram", feature = "hwcodec")))]
                        let (obs_enc_us, obs_conv_us, obs_bytes, obs_qp, obs_satd, obs_key) = {
                            let _ = telem;
                            (enc_us, prep_us, 0u32, 0u32, 0u32, false)
                        };
                        let is_10bit = encoder.yuvfmt().pixfmt == scrap::Pixfmt::P010
                            || encoder.is_hdr10();
                        let decision_opt = {
                            let mut qos = VIDEO_QOS.lock().unwrap();
                            if let Some(fb22) = solunar_pulse::take_latest_client_phase_feedback() {
                                qos.phase_v2_on_client_feedback(fb22, capture_ts_us);
                            }
                            let (net_rtt_us, net_queue_us) = qos.phase_v2_network_timing_us();
                            let obs = solunar_phase::HostFrameObservation {
                                frame_id: phase_frame_seq,
                                capture_ts_us,
                                encode_us: obs_enc_us,
                                host_convert_us: obs_conv_us,
                                frame_bytes: obs_bytes,
                                frame_qp: obs_qp,
                                frame_satd: obs_satd,
                                is_key: obs_key,
                                net_rtt_us,
                                link_bw_kbps,
                                slnp_target_kbps,
                                loss_permille: net_info.loss_permille.min(u16::MAX as u32) as u16,
                                net_queue_us,
                                input: solunar_phase::InputActivity::default(),
                            };
                            qos.phase_v2_step(
                                capture_width as u32,
                                capture_height as u32,
                                is_10bit,
                                obs,
                            )
                        };
                        if let Some(decision) = decision_opt {
                            pending_phase_shift_us =
                                decision.capture_phase_shift_us.clamp(-900, 900);
                            #[cfg(any(feature = "vram", feature = "hwcodec"))]
                            {
                                let target_fps = decision.target_fps.round().clamp(15.0, 480.0) as i32;
                                let next_tuple = (
                                    decision.target_bitrate_kbps,
                                    target_fps,
                                    decision.vbv_window_ms,
                                    decision.max_frame_bytes,
                                    decision.min_qp,
                                    decision.max_qp,
                                );
                                // Only macOS VideoToolbox needs dynamic framerate sync from
                                // HostPhaseController. Passing framerate on Windows triggers
                                // first-frame encoder resets/reinit (notably on Intel QSV) and
                                // can stall streams at "waiting for image".
                                let sync_phase_fps = cfg!(target_os = "macos");
                                let fps_changed = sync_phase_fps
                                    && last_phase_applied_ctrl
                                        .map(|(_, prev_fps, _, _, _, _)| prev_fps != target_fps)
                                        .unwrap_or(true);
                                let is_win_hw = cfg!(windows) && encoder.is_hardware();
                                let phase_cap_changed = last_max_bitrate_kbps != last_phase_applied_cap;
                                let should_apply = match last_phase_applied_ctrl {
                                    None => true,
                                    Some((
                                        prev_br,
                                        prev_fps,
                                        prev_vbv,
                                        prev_mfb,
                                        prev_min_q,
                                        prev_max_q,
                                    )) => {
                                        let br_diff = prev_br.abs_diff(next_tuple.0);
                                        let mfb_diff = prev_mfb.abs_diff(next_tuple.3);
                                        if is_win_hw {
                                            // Windows HW encoders (notably Intel QSV) may Reset/Reinit
                                            // and emit an IDR on runtime control changes, causing
                                            // periodic blur/recovery flashes at low bitrates. Gate
                                            // routine updates behind wider thresholds and a 1.5s cooldown.
                                            let big_drop = next_tuple.0 < prev_br
                                                && br_diff * 5 >= prev_br.max(1);
                                            let cooldown_ok = last_phase_ctrl_applied_at
                                                .map_or(true, |t| t.elapsed() >= Duration::from_millis(1500));
                                            let qp_diff_ge_3 = |a: Option<u8>, b: Option<u8>| match (a, b) {
                                                (Some(x), Some(y)) => x.abs_diff(y) >= 3,
                                                (None, None) => false,
                                                _ => true,
                                            };
                                            let significant_change = phase_cap_changed
                                                || br_diff * 10 >= prev_br.max(1)
                                                || qp_diff_ge_3(prev_min_q, next_tuple.4)
                                                || qp_diff_ge_3(prev_max_q, next_tuple.5);
                                            significant_change && (cooldown_ok || phase_cap_changed || big_drop)
                                        } else {
                                            phase_cap_changed
                                                || br_diff * 50 >= prev_br.max(1)
                                                || (sync_phase_fps && prev_fps != next_tuple.1)
                                                || prev_vbv != next_tuple.2
                                                || mfb_diff * 20 >= prev_mfb.max(1)
                                                || prev_min_q != next_tuple.4
                                                || prev_max_q != next_tuple.5
                                        }
                                    }
                                };
                                let backoff_ready = phase_ctrl_backoff_until
                                    .map_or(true, |until| Instant::now() >= until);
                                if should_apply && backoff_ready {
                                    let ctrl = scrap::codec::EncoderControlParams {
                                        kbitrate: Some(decision.target_bitrate_kbps as i32),
                                        framerate: fps_changed.then_some(target_fps),
                                        vbv_window_ms: Some(decision.vbv_window_ms as i32),
                                        max_frame_bytes: Some(if decision.max_frame_bytes > 0 {
                                            Some(decision.max_frame_bytes)
                                        } else {
                                            None
                                        }),
                                        min_qp: Some(decision.min_qp),
                                        max_qp: Some(decision.max_qp),
                                        force_idr: false,
                                    };
                                    match encoder.apply_runtime_control(&ctrl) {
                                        Ok(()) => {
                                            VIDEO_QOS
                                                .lock()
                                                .unwrap()
                                                .store_bitrate(encoder.bitrate());
                                            last_phase_applied_ctrl = Some(next_tuple);
                                            last_phase_ctrl_applied_at = Some(Instant::now());
                                            last_phase_applied_cap = last_max_bitrate_kbps;
                                            phase_ctrl_backoff_until = None;
                                        }
                                        Err(_) => {
                                            last_phase_applied_ctrl = Some(next_tuple);
                                            last_phase_ctrl_applied_at = Some(Instant::now());
                                            last_phase_applied_cap = last_max_bitrate_kbps;
                                            phase_ctrl_backoff_until =
                                                Some(Instant::now() + Duration::from_millis(500));
                                        }
                                    }
                                }
                            }
                        }
                    }
                    static_refresh.on_frame_encoded(&result);
                    frame_controller.set_send(now, result.send_conn_ids);
                    if !async_push {
                        send_counter += 1;
                    }
                }
                #[cfg(windows)]
                {
                    #[cfg(feature = "vram")]
                    if try_gdi > 0 && !c.is_gdi() {
                        VRamEncoder::set_fallback_gdi(sp.name(), false);
                    }
                    try_gdi = 0;
                }
                Ok(())
            }
            Err(err) => Err(err),
        };

        match res {
            Err(ref e) if e.kind() == WouldBlock => {
                #[cfg(windows)]
                if dxgi_recovery_started
                    .map(|started| started.elapsed() >= DXGI_RECOVERY_FRAME_GRACE)
                    .unwrap_or(true)
                {
                    if try_gdi > 0 && !c.is_gdi() {
                        if try_gdi > 3 && start.elapsed() >= time::Duration::from_millis(800) {
                            #[cfg(windows)]
                            if maybe_self_heal_gdi_fallback(vs.source, "dxgi_no_image_timeout") {
                                bail!("SWITCH");
                            }
                            c.set_gdi();
                            try_gdi = 0;
                            log::info!("No image, fall back to gdi");
                        }
                        try_gdi += 1;
                    }
                }
                #[cfg(target_os = "linux")]
                {
                    would_block_count += 1;
                    if !is_x11() {
                        if would_block_count >= 100 {
                            // to-do: Unknown reason for WouldBlock 100 times (seconds = 100 * 1 / fps)
                            // https://github.com/rustdesk/rustdesk/blob/63e6b2f8ab51743e77a151e2b7ff18816f5fa2fb/libs/scrap/src/common/wayland.rs#L81
                            //
                            // Do not reset the capturer for now, as it will cause the prompt to show every few minutes.
                            // https://github.com/rustdesk/rustdesk/issues/4276
                            //
                            // super::wayland::clear();
                            // bail!("Wayland capturer none 100 times, try restart capture");
                        }
                    }
                }
                let mut cfr_sent = false;
                let force_repeat_for_idr = pending_idr_push;
                if (is_cfr || force_repeat_for_idr) && !first_frame {
                    pending_idr_push = false;
                    if !yuv.is_empty() {
                        let send_conn_ids = handle_one_frame(
                            display_idx,
                            &sp,
                            EncodeInput::YUV(&yuv),
                            ms,
                            capture_ts_us,
                            &mut encoder,
                            recorder.clone(),
                            &mut encode_fail_counter,
                            &mut first_frame,
                            &mut encoder_warmed_up,
                            capture_width,
                            capture_height,
                        )?
                        .send_conn_ids;
                        static_refresh.on_encoded(!send_conn_ids.is_empty());
                        frame_controller.set_send(now, send_conn_ids);
                        send_counter += 1;
                        cfr_sent = true;
                    } else {
                        #[cfg(any(all(windows, feature = "vram"), target_os = "macos"))]
                        if encoder.input_texture() {
                            let send_conn_ids = handle_one_frame(
                                display_idx,
                                &sp,
                                EncodeInput::Repeat,
                                ms,
                                capture_ts_us,
                                &mut encoder,
                                recorder.clone(),
                                &mut encode_fail_counter,
                                &mut first_frame,
                                &mut encoder_warmed_up,
                                capture_width,
                                capture_height,
                            )?
                            .send_conn_ids;
                            static_refresh.on_encoded(!send_conn_ids.is_empty());
                            frame_controller.set_send(now, send_conn_ids);
                            #[cfg(target_os = "macos")]
                            let async_push = encoder.is_async_push();
                            #[cfg(not(target_os = "macos"))]
                            let async_push = false;
                            if !async_push {
                                send_counter += 1;
                            }
                            cfr_sent = true;
                        }
                    }
                }
                #[cfg(target_os = "macos")]
                let skip_repeat_pump = encoder.is_async_push();
                #[cfg(not(target_os = "macos"))]
                let skip_repeat_pump = false;
                if !cfr_sent && !encoder.latency_free() && !skip_repeat_pump {
                    if yuv.len() > 0 {
                        // yuv.len() > 0 means the frame is not texture.
                        if repeat_encode_counter < repeat_encode_max {
                            repeat_encode_counter += 1;
                            let send_conn_ids = handle_one_frame(
                                display_idx,
                                &sp,
                                EncodeInput::YUV(&yuv),
                                ms,
                                capture_ts_us,
                                &mut encoder,
                                recorder.clone(),
                                &mut encode_fail_counter,
                                &mut first_frame,
                                &mut encoder_warmed_up,
                                capture_width,
                                capture_height,
                            )?
                            .send_conn_ids;
                            static_refresh.on_encoded(!send_conn_ids.is_empty());
                            frame_controller.set_send(now, send_conn_ids);
                            send_counter += 1;
                        }
                    } else {
                        #[cfg(any(all(windows, feature = "vram"), target_os = "macos"))]
                        if !first_frame
                            && encoder.input_texture()
                            && repeat_encode_counter < repeat_encode_max
                        {
                            repeat_encode_counter += 1;
                            let send_conn_ids = handle_one_frame(
                                display_idx,
                                &sp,
                                EncodeInput::Repeat,
                                ms,
                                capture_ts_us,
                                &mut encoder,
                                recorder.clone(),
                                &mut encode_fail_counter,
                                &mut first_frame,
                                &mut encoder_warmed_up,
                                capture_width,
                                capture_height,
                            )?
                            .send_conn_ids;
                            static_refresh.on_encoded(!send_conn_ids.is_empty());
                            frame_controller.set_send(now, send_conn_ids);
                            send_counter += 1;
                        }
                    }
                }
                static_refresh.try_encode(
                    &yuv,
                    spf,
                    quality,
                    now,
                    ms,
                    &mut encoder,
                    &mut frame_controller,
                )?;
            }
            Err(err) => {
                #[cfg(windows)]
                // The display-change check can restart capture before error handling below.
                let recovery_attempt = if !c.is_gdi() && err.kind() == ConnectionReset {
                    dxgi_recovery_state.lock().unwrap().next_attempt()
                } else {
                    None
                };
                // This check may be redundant, but it is better to be safe.
                // The previous check in `sp.is_option_true(OPTION_REFRESH)` block may be enough.
                if vs.source.is_monitor() {
                    try_broadcast_display_changed(&sp, display_idx, &c, true)?;
                }

                #[cfg(windows)]
                if !c.is_gdi() {
                    if err.kind() == ConnectionReset {
                        if let Some(attempt) = recovery_attempt {
                            log::debug!(
                                "dxgi access lost, restart capture: attempt {attempt}, error: {err:?}"
                            );
                            bail!("SWITCH");
                        }
                        log::warn!(
                            "dxgi access lost after {DXGI_RECOVERY_LIMIT} restarts in {} seconds, fall back to gdi: {err:?}",
                            DXGI_RECOVERY_WINDOW.as_secs()
                        );
                        dxgi_recovery_state.lock().unwrap().take_fallback_pending();
                    }
                    #[cfg(windows)]
                    if maybe_self_heal_gdi_fallback(vs.source, "dxgi_error") {
                        bail!("SWITCH");
                    }
                    c.set_gdi();
                    log::info!("dxgi error, fall back to gdi: {:?}", err);
                    continue;
                }
                return Err(err.into());
            }
            _ => {
                #[cfg(target_os = "linux")]
                {
                    would_block_count = 0;
                }
            }
        }

        let mut fetched_conn_ids = HashSet::new();
        let timeout_millis = 3_000u64;
        let wait_begin = Instant::now();
        while wait_begin.elapsed().as_millis() < timeout_millis as _ {
            if vs.source.is_monitor() {
                check_privacy_mode_changed(&sp, display_idx, &mut c)?;
            }
            frame_controller.try_wait_next(&mut fetched_conn_ids, 300);
            // break if all connections have received current frame
            if fetched_conn_ids.len() >= frame_controller.send_conn_ids.len() {
                break;
            }
        }
        DISPLAY_CONN_IDS.lock().unwrap().remove(&display_idx);

        let elapsed = now.elapsed();
        log::trace!("{:?} {:?}", time::Instant::now(), elapsed);
        if is_cfr || spf <= Duration::from_millis(20) {
            // Absolute-deadline pacing with 1.5ms tail spin avoids Windows
            // thread::sleep 1-3ms oversleep drift at 60/120/144Hz.
            next_frame_deadline += spf;
            // Solunar-Phase 2.0 Smith-Predictor PLL capture phase nudge: smoothly
            // aligns host capture phase to the client VSync beat without frame jumps.
            let phase_nudge_us = std::mem::take(&mut pending_phase_shift_us);
            if phase_nudge_us > 0 {
                next_frame_deadline += Duration::from_micros(phase_nudge_us as u64);
            } else if phase_nudge_us < 0 {
                next_frame_deadline = next_frame_deadline
                    .checked_sub(Duration::from_micros((-phase_nudge_us) as u64))
                    .unwrap_or(next_frame_deadline);
            }
            let now_after = time::Instant::now();
            if next_frame_deadline <= now_after {
                if now_after.duration_since(next_frame_deadline) > spf.saturating_mul(2) {
                    next_frame_deadline = now_after;
                }
            } else {
                let remaining = next_frame_deadline - now_after;
                let spin_margin = Duration::from_micros(1500);
                if remaining > spin_margin {
                    std::thread::sleep(remaining - spin_margin);
                }
                while time::Instant::now() < next_frame_deadline {
                    std::hint::spin_loop();
                }
            }
        } else {
            next_frame_deadline = time::Instant::now();
            if elapsed < spf {
                std::thread::sleep(spf - elapsed);
            }
        }
    }

    Ok(())
}

struct Raii {
    display_idx: usize,
    name: String,
    try_vram: bool,
}

impl Raii {
    fn new(display_idx: usize, name: String) -> Self {
        log::info!("new video service: {}", name);
        VIDEO_QOS.lock().unwrap().new_display(name.clone());
        Raii {
            display_idx,
            name,
            try_vram: true,
        }
    }
}

impl Drop for Raii {
    fn drop(&mut self) {
        log::info!("stop video service: {}", self.name);
        #[cfg(feature = "vram")]
        if self.try_vram {
            VRamEncoder::set_not_use(self.name.clone(), false);
        }
        #[cfg(feature = "vram")]
        Encoder::update(scrap::codec::EncodingUpdate::Check);
        VIDEO_QOS.lock().unwrap().remove_display(&self.name);
        DISPLAY_CONN_IDS.lock().unwrap().remove(&self.display_idx);
    }
}

fn setup_encoder(
    c: &CapturerInfo,
    name: String,
    quality: f32,
    client_record: bool,
    record_incoming: bool,
    last_portable_service_running: bool,
    source: VideoSource,
    display_idx: usize,
) -> ResultType<(
    Encoder,
    EncoderCfg,
    CodecFormat,
    bool,
    Arc<Mutex<Option<Recorder>>>,
)> {
    let encoder_cfg = get_encoder_config(
        &c,
        name.to_string(),
        quality,
        client_record || record_incoming,
        last_portable_service_running,
        source,
    );
    Encoder::set_fallback(&encoder_cfg);
    let codec_format = Encoder::negotiated_codec();
    let recorder = get_recorder(record_incoming, display_idx, source == VideoSource::Camera);
    let use_i444 = Encoder::use_i444(&encoder_cfg);
    let encoder = Encoder::new(encoder_cfg.clone(), use_i444)?;
    Ok((encoder, encoder_cfg, codec_format, use_i444, recorder))
}

/// Constructs a guaranteed VP9 software fallback encoder directly without
/// re-running `get_encoder_config` / `EncodingUpdate::Check` (which could
/// bounce back to a failing hardware codec and cause an infinite crash loop).
fn setup_vp9_fallback_encoder(
    c: &CapturerInfo,
    quality: f32,
    client_record: bool,
    record_incoming: bool,
    source: VideoSource,
    display_idx: usize,
) -> ResultType<(
    Encoder,
    EncoderCfg,
    CodecFormat,
    bool,
    Arc<Mutex<Option<Recorder>>>,
)> {
    let keyframe_interval = if client_record || record_incoming {
        Some(240)
    } else {
        None
    };
    let encoder_cfg = EncoderCfg::VPX(VpxEncoderConfig {
        width: c.width as _,
        height: c.height as _,
        quality,
        codec: VpxVideoCodecId::VP9,
        keyframe_interval,
        max_bitrate_kbps: VIDEO_QOS.lock().unwrap().effective_max_bitrate_kbps(),
    });
    Encoder::set_fallback(&encoder_cfg);
    let codec_format = CodecFormat::VP9;
    let recorder = get_recorder(record_incoming, display_idx, source == VideoSource::Camera);
    let use_i444 = Encoder::use_i444(&encoder_cfg);
    let encoder = Encoder::new(encoder_cfg.clone(), use_i444)?;
    Ok((encoder, encoder_cfg, codec_format, use_i444, recorder))
}

#[cfg(any(feature = "vram", test))]
fn should_use_vram_for_h26x(
    hdr10: bool,
    prefer_i444: bool,
    hdr10_prioritized: bool,
    host_supports_hw_i444: bool,
    is_nv_vendor: bool,
    nv_cuda_i444_supported: bool,
) -> bool {
    hdr10
        || !prefer_i444
        || hdr10_prioritized
        || !host_supports_hw_i444
        || (is_nv_vendor && nv_cuda_i444_supported)
}

fn get_encoder_config(
    c: &CapturerInfo,
    #[allow(unused_variables)] name: String,
    quality: f32,
    record: bool,
    _portable_service: bool,
    _source: VideoSource,
) -> EncoderCfg {
    #[cfg(all(windows, feature = "vram"))]
    if _portable_service || c.is_gdi() || _source == VideoSource::Camera {
        log::info!("gdi:{}, portable:{}", c.is_gdi(), _portable_service);
        VRamEncoder::set_not_use(name.clone(), true);
    }
    #[cfg(feature = "vram")]
    Encoder::update(scrap::codec::EncodingUpdate::Check);
    // https://www.wowza.com/community/t/the-correct-keyframe-interval-in-obs-studio/95162
    let keyframe_interval = if record { Some(240) } else { None };
    let negotiated_codec = Encoder::negotiated_codec();
    match negotiated_codec {
        CodecFormat::H264 | CodecFormat::H265 => {
            // VRAM zero-copy: NV12 (4:2:0) on all GPUs, plus native CUDA-D3D11
            // Interop YUV 4:4:4 zero-copy on NVIDIA (NVENC) when I444 is requested.
            #[cfg(feature = "vram")]
            if let Some(feature) =
                VRamEncoder::try_get_for_display(&name, &c.device(), negotiated_codec)
            {
                #[cfg(windows)]
                let hdr10 = negotiated_codec == CodecFormat::H265
                    && scrap::dxgi::hdr::HDR10_REQUESTED
                        .load(std::sync::atomic::Ordering::Relaxed)
                    && c.is_hdr_display()
                    && !scrap::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                        .load(std::sync::atomic::Ordering::Relaxed);
                #[cfg(not(windows))]
                let hdr10 = false;
                // HDR10 takes priority over 4:4:4 uniformly across NVIDIA, AMD, and Intel
                // when the captured display is actively in Windows HDR mode. Non-4:4:4 GPUs
                // (e.g. AMD AMF / Intel QSV) stay on VRAM 4:2:0 even when the client prefers 4:4:4.
                if should_use_vram_for_h26x(
                    hdr10,
                    Encoder::prefer_i444(),
                    Encoder::hdr10_prioritized(),
                    Encoder::host_supports_hw_i444(negotiated_codec),
                    feature.vendor == scrap::vram::Driver::NV,
                    scrap::vram::is_vram_cuda_i444_supported(),
                ) {
                    let (target_fps, max_bitrate_kbps) = {
                        let qos = VIDEO_QOS.lock().unwrap();
                        (
                            qos.target_fps_cap().clamp(30, 480),
                            qos.effective_max_bitrate_kbps(),
                        )
                    };
                    return EncoderCfg::VRAM(VRamEncoderConfig {
                        device: c.device(),
                        width: c.width,
                        height: c.height,
                        quality,
                        feature,
                        keyframe_interval,
                        framerate: target_fps,
                        max_bitrate_kbps,
                        hdr10,
                    });
                }
            }
            #[cfg(feature = "hwcodec")]
            if let Some(hw) = HwRamEncoder::try_get(negotiated_codec) {
                let (target_fps, max_bitrate_kbps) = {
                    let qos = VIDEO_QOS.lock().unwrap();
                    let active_displays = qos.active_display_count() as u32;
                    let per_display_cap = qos.effective_max_bitrate_kbps().map(|cap| {
                        if active_displays > 1 {
                            (cap / active_displays).max(8_000).min(cap)
                        } else {
                            cap
                        }
                    });
                    (qos.target_fps_cap().clamp(30, 480), per_display_cap)
                };
                return EncoderCfg::HWRAM(HwRamEncoderConfig {
                    name: hw.name,
                    mc_name: hw.mc_name,
                    width: c.width,
                    height: c.height,
                    quality,
                    keyframe_interval,
                    fps: Some(target_fps),
                    max_bitrate_kbps,
                });
            }
            EncoderCfg::VPX(VpxEncoderConfig {
                width: c.width as _,
                height: c.height as _,
                quality,
                codec: VpxVideoCodecId::VP9,
                keyframe_interval,
                max_bitrate_kbps: VIDEO_QOS.lock().unwrap().effective_max_bitrate_kbps(),
            })
        }
        format @ (CodecFormat::VP8 | CodecFormat::VP9) => EncoderCfg::VPX(VpxEncoderConfig {
            width: c.width as _,
            height: c.height as _,
            quality,
            codec: if format == CodecFormat::VP8 {
                VpxVideoCodecId::VP8
            } else {
                VpxVideoCodecId::VP9
            },
            keyframe_interval,
            max_bitrate_kbps: VIDEO_QOS.lock().unwrap().effective_max_bitrate_kbps(),
        }),
        CodecFormat::AV1 => {
            #[cfg(windows)]
            let av1_hdr10 = scrap::dxgi::hdr::HDR10_REQUESTED
                .load(std::sync::atomic::Ordering::Relaxed)
                && c.is_hdr_display()
                && !scrap::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                    .load(std::sync::atomic::Ordering::Relaxed);
            #[cfg(not(windows))]
            let av1_hdr10 = false;
            let av1_sw_i444 = Encoder::prefer_i444()
                && !av1_hdr10
                && !Encoder::hdr10_prioritized()
                && scrap::codec::scene_policy().allows_sw_i444();
            if !av1_sw_i444 {
                #[cfg(feature = "vram")]
                if let Some(feature) =
                    VRamEncoder::try_get_for_display(&name, &c.device(), CodecFormat::AV1)
                {
                    let (target_fps, max_bitrate_kbps) = {
                        let qos = VIDEO_QOS.lock().unwrap();
                        (
                            qos.target_fps_cap().clamp(30, 480),
                            qos.effective_max_bitrate_kbps(),
                        )
                    };
                    return EncoderCfg::VRAM(VRamEncoderConfig {
                        device: c.device(),
                        width: c.width,
                        height: c.height,
                        quality,
                        feature,
                        keyframe_interval,
                        framerate: target_fps,
                        max_bitrate_kbps,
                        hdr10: av1_hdr10,
                    });
                }
                #[cfg(feature = "hwcodec")]
                if let Some(hw) = HwRamEncoder::try_get(CodecFormat::AV1) {
                    let (target_fps, max_bitrate_kbps) = {
                        let qos = VIDEO_QOS.lock().unwrap();
                        let active_displays = qos.active_display_count() as u32;
                        let per_display_cap = qos.effective_max_bitrate_kbps().map(|cap| {
                            if active_displays > 1 {
                                (cap / active_displays).max(8_000).min(cap)
                            } else {
                                cap
                            }
                        });
                        (qos.target_fps_cap().clamp(30, 480), per_display_cap)
                    };
                    return EncoderCfg::HWRAM(HwRamEncoderConfig {
                        name: hw.name,
                        mc_name: hw.mc_name,
                        width: c.width,
                        height: c.height,
                        quality,
                        keyframe_interval,
                        fps: Some(target_fps),
                        max_bitrate_kbps,
                    });
                }
            }
            EncoderCfg::AOM(AomEncoderConfig {
                width: c.width as _,
                height: c.height as _,
                quality,
                keyframe_interval,
                max_bitrate_kbps: VIDEO_QOS.lock().unwrap().effective_max_bitrate_kbps(),
            })
        }
        _ => EncoderCfg::VPX(VpxEncoderConfig {
            width: c.width as _,
            height: c.height as _,
            quality,
            codec: VpxVideoCodecId::VP9,
            keyframe_interval,
            max_bitrate_kbps: VIDEO_QOS.lock().unwrap().effective_max_bitrate_kbps(),
        }),
    }
}

fn get_recorder(
    record_incoming: bool,
    display_idx: usize,
    camera: bool,
) -> Arc<Mutex<Option<Recorder>>> {
    #[cfg(windows)]
    let root = crate::platform::is_root();
    #[cfg(not(windows))]
    let root = false;
    let recorder = if record_incoming {
        use crate::hbbs_http::record_upload;

        let tx = if record_upload::is_enable() {
            let (tx, rx) = std::sync::mpsc::channel();
            record_upload::run(rx);
            Some(tx)
        } else {
            None
        };
        Recorder::new(RecorderContext {
            server: true,
            id: Config::get_id(),
            dir: crate::ui_interface::video_save_directory(root),
            display_idx,
            camera,
            tx,
        })
        .map_or(Default::default(), |r| Arc::new(Mutex::new(Some(r))))
    } else {
        Default::default()
    };

    recorder
}

#[cfg(target_os = "android")]
fn check_change_scale(hardware: bool) -> ResultType<()> {
    use base::config::keys::OPTION_ENABLE_ANDROID_SOFTWARE_ENCODING_HALF_SCALE as SCALE_SOFT;

    // isStart flag is set at the end of startCapture() in Android, wait it to be set.
    let n = 60; // 3s
    for i in 0..n {
        if scrap::is_start() == Some(true) {
            log::info!("start flag is set");
            break;
        }
        log::info!("wait for start, {i}");
        std::thread::sleep(Duration::from_millis(50));
        if i == n - 1 {
            log::error!("wait for start timeout");
        }
    }
    let screen_size = scrap::screen_size();
    let scale_soft = hbb_common::config::option2bool(SCALE_SOFT, &Config::get_option(SCALE_SOFT));
    let half_scale = !hardware && scale_soft;
    log::info!("hardware: {hardware}, scale_soft: {scale_soft}, screen_size: {screen_size:?}",);
    scrap::android::call_main_service_set_by_name(
        "half_scale",
        Some(half_scale.to_string().as_str()),
        None,
    )
    .ok();
    let old_scale = screen_size.2;
    let new_scale = scrap::screen_size().2;
    log::info!("old_scale: {old_scale}, new_scale: {new_scale}");
    if old_scale != new_scale {
        log::info!("switch due to scale changed, {old_scale} -> {new_scale}");
        // switch is not a must, but it is better to do so.
        bail!("SWITCH");
    }
    Ok(())
}

fn check_privacy_mode_changed(
    sp: &GenericService,
    display_idx: usize,
    ci: &mut CapturerInfo,
) -> ResultType<()> {
    let privacy_mode_id_2 = get_privacy_mode_conn_id().unwrap_or(INVALID_PRIVACY_MODE_CONN_ID);
    if ci.privacy_mode_id != privacy_mode_id_2 {
        if privacy_mode_id_2 != INVALID_PRIVACY_MODE_CONN_ID {
            let msg_out = crate::common::make_privacy_mode_msg(
                back_notification::PrivacyModeState::PrvOnByOther,
                "".to_owned(),
            );
            sp.send_to_others(msg_out, privacy_mode_id_2);
        }
        // Only privacy implementations that swap the capture backend (legacy
        // Windows Magnifier) or alter active displays (Windows Virtual Display)
        // need a full capturer/encoder restart. Overlay/gamma-based modes
        // (Windows WDA_EXCLUDEFROMCAPTURE and macOS) keep the exact same
        // capturer; tearing down DXGI/SCK mid-startup on a static screen can
        // stall on WouldBlock / GDI fallback and leave the viewer black.
        #[cfg(windows)]
        let need_switch = !is_current_privacy_mode_impl(
            crate::privacy_mode::PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE,
        );
        #[cfg(target_os = "macos")]
        let need_switch = false;
        #[cfg(not(any(windows, target_os = "macos")))]
        let need_switch = true;

        if !need_switch {
            log::info!(
                "privacy mode changed ({} -> {}) without capturer switch",
                ci.privacy_mode_id,
                privacy_mode_id_2
            );
            ci.privacy_mode_id = privacy_mode_id_2;
            ci._capturer_privacy_mode_id = privacy_mode_id_2;
            return Ok(());
        }

        log::info!("switch due to privacy mode changed");
        try_broadcast_display_changed(&sp, display_idx, ci, true).ok();
        bail!("SWITCH");
    }
    Ok(())
}

#[inline]
fn refresh_allowed(unfed: bool, warmed_up: bool, latency_free: bool) -> bool {
    // Only VideoToolbox has been seen to need this; other platforms keep refreshing as before.
    !cfg!(target_os = "macos") || unfed || warmed_up || latency_free
}

#[inline]
fn handle_one_frame(
    display: usize,
    sp: &GenericService,
    frame: EncodeInput,
    ms: i64,
    capture_ts_us: u64,
    encoder: &mut Encoder,
    recorder: Arc<Mutex<Option<Recorder>>>,
    encode_fail_counter: &mut usize,
    first_frame: &mut bool,
    encoder_warmed_up: &mut bool,
    width: usize,
    height: usize,
) -> ResultType<static_refresh::FrameEncodeResult> {
    sp.snapshot(|sps| {
        // so that new sub and old sub share the same encoder after switch
        if sps.has_subscribes() {
            log::info!("switch due to new subscriber");
            bail!("SWITCH");
        }
        Ok(())
    })?;

    let mut send_conn_ids: HashSet<i32> = Default::default();
    let mut vpx_no_output = false;
    let first = *first_frame;
    *first_frame = false;
    match encoder.encode_to_message(frame, ms) {
        Ok(mut vf) => {
            *encode_fail_counter = 0;
            *encoder_warmed_up = true;
            vf.display = display as _;
            attach_capture_ts_us(&mut vf, capture_ts_us);
            let mut msg = Message::new();
            msg.set_video_frame(vf);
            recorder
                .lock()
                .unwrap()
                .as_mut()
                .map(|r| r.write_message(&msg, width, height));
            send_conn_ids = sp.send_video_frame(msg);
        }
        Err(e) => {
            vpx_no_output = e.is::<scrap::VpxNoOutput>();
            #[cfg(target_os = "macos")]
            if encoder.is_async_push() && vpx_no_output {
                *encode_fail_counter = 0;
                return Ok(static_refresh::FrameEncodeResult {
                    send_conn_ids,
                    vpx_no_output: false,
                });
            }
            *encode_fail_counter += 1;
            // Encoding errors are not frequent except on Android.
            // VpxNoOutput during async pipeline warmup is normal, so log at debug.
            if !cfg!(target_os = "android") {
                if vpx_no_output {
                    log::debug!("encode warmup/no-output: {e:?}, times: {}", *encode_fail_counter);
                } else {
                    log::error!("encode fail: {e:?}, times: {}", *encode_fail_counter,);
                }
            }
            let max_fail_times =
                if (cfg!(target_os = "android") || cfg!(target_os = "macos"))
                    && encoder.is_hardware()
                {
                    9
                } else {
                    3
                };
            let repeat = !encoder.latency_free();
            // repeat encoders can reach max_fail_times on the first frame
            if (first && !repeat) || *encode_fail_counter >= max_fail_times {
                *encode_fail_counter = 0;
                if encoder.is_hardware() {
                    encoder.disable();
                    log::error!("switch due to encoding fails, first frame: {first}, error: {e:?}");
                    bail!("SWITCH");
                }
            }
            match e.to_string().as_str() {
                scrap::codec::ENCODE_NEED_SWITCH => {
                    encoder.disable();
                    log::error!("switch due to encoder need switch");
                    bail!("SWITCH");
                }
                _ => {}
            }
        }
    }
    Ok(static_refresh::FrameEncodeResult {
        send_conn_ids,
        vpx_no_output,
    })
}

#[inline]
pub fn refresh() {
    #[cfg(target_os = "android")]
    Display::refresh_size();
}

#[cfg(windows)]
fn start_uac_elevation_check() {
    static START: Once = Once::new();
    START.call_once(|| {
        if !crate::platform::is_installed() && !crate::platform::is_root() {
            std::thread::spawn(|| loop {
                std::thread::sleep(std::time::Duration::from_secs(1));
                if let Ok(uac) = is_process_consent_running() {
                    *IS_UAC_RUNNING.lock().unwrap() = uac;
                }
                if !crate::platform::is_elevated(None).unwrap_or(false) {
                    if let Ok(elevated) = crate::platform::is_foreground_window_elevated() {
                        *IS_FOREGROUND_WINDOW_ELEVATED.lock().unwrap() = elevated;
                    }
                }
            });
        }
    });
}

#[inline]
fn try_broadcast_display_changed(
    sp: &GenericService,
    display_idx: usize,
    cap: &CapturerInfo,
    refresh: bool,
) -> ResultType<()> {
    if refresh {
        // Get display information immediately.
        crate::display_service::check_displays_changed().ok();
    }
    if let Some(display) = check_display_changed(
        cap.ndisplay,
        cap.current,
        (cap.origin.0, cap.origin.1, cap.width, cap.height),
    ) {
        log::info!("Display {} changed", display);
        if let Some(msg_out) =
            make_display_changed_msg(display_idx, Some(display), VideoSource::Monitor)
        {
            let msg_out = Arc::new(msg_out);
            sp.send_shared(msg_out.clone());
            // switch display may occur before the first video frame, add snapshot to send to new subscribers
            sp.snapshot(move |sps| {
                sps.send_shared(msg_out.clone());
                Ok(())
            })?;
            bail!("SWITCH");
        }
    }
    Ok(())
}

pub fn make_display_changed_msg(
    display_idx: usize,
    opt_display: Option<DisplayInfo>,
    source: VideoSource,
) -> Option<Message> {
    let display = match opt_display {
        Some(d) => d,
        None => match source {
            VideoSource::Monitor => display_service::get_display_info(display_idx)?,
            VideoSource::Camera => camera::Cameras::get_sync_cameras()
                .get(display_idx)?
                .clone(),
        },
    };
    let mut misc = Misc::new();
    misc.set_switch_display(SwitchDisplay {
        display: display_idx as _,
        x: display.x,
        y: display.y,
        width: display.width,
        height: display.height,
        cursor_embedded: match source {
            VideoSource::Monitor => display_service::capture_cursor_embedded(),
            VideoSource::Camera => false,
        },
        #[cfg(not(target_os = "android"))]
        resolutions: Some(SupportedResolutions {
            resolutions: match source {
                VideoSource::Monitor => {
                    if display.name.is_empty() {
                        vec![]
                    } else {
                        crate::platform::resolutions(&display.name)
                    }
                }
                VideoSource::Camera => camera::Cameras::get_camera_resolution(display_idx)
                    .ok()
                    .into_iter()
                    .collect(),
            },
            ..SupportedResolutions::default()
        })
        .into(),
        original_resolution: display.original_resolution,
        ..Default::default()
    });
    let mut msg_out = Message::new();
    msg_out.set_misc(misc);
    Some(msg_out)
}

fn effective_encoder_max_bitrate_kbps(qos: &VideoQoS, split_per_display: bool) -> Option<u32> {
    let cap = qos.effective_max_bitrate_kbps()?;
    if split_per_display {
        let active_displays = qos.active_display_count() as u32;
        if active_displays > 1 {
            return Some((cap / active_displays).max(8_000).min(cap));
        }
    }
    Some(cap)
}

fn check_qos(
    encoder: &mut Encoder,
    ratio: &mut f32,
    spf: &mut Duration,
    last_max_bitrate_kbps: &mut Option<u32>,
    split_per_display_cap: bool,
    client_record: bool,
    send_counter: &mut usize,
    second_instant: &mut Instant,
    name: &str,
) -> ResultType<()> {
    let mut video_qos = VIDEO_QOS.lock().unwrap();
    *spf = video_qos.spf();
    allow_err!(encoder.set_framerate(video_qos.fps()));
    video_qos.tick_pulse_feedback();
    let cur_max_bitrate_kbps =
        effective_encoder_max_bitrate_kbps(&video_qos, split_per_display_cap);
    let cap_changed = cur_max_bitrate_kbps != *last_max_bitrate_kbps;
    if cap_changed {
        *last_max_bitrate_kbps = cur_max_bitrate_kbps;
        encoder.set_max_bitrate_kbps(cur_max_bitrate_kbps);
    }
    if *ratio != video_qos.ratio() || cap_changed {
        *ratio = video_qos.ratio();
        if encoder.support_changing_quality() {
            // Single source of truth: when Solunar-Phase 2.0 is active, do NOT let
            // legacy QoS `set_quality` overwrite NVENC bitrate/VBV/QP (prevents
            // dual-controller fighting and preset-switch 3.1 Mbps bitrate plunges).
            if video_qos.phase_v2_active() {
                if cap_changed {
                    log::info!(
                        "encoder max_bitrate_kbps updated ({name}): cap={cur_max_bitrate_kbps:?} (managed by Solunar-Phase 2.0)"
                    );
                }
            } else {
                let prev_bitrate = encoder.bitrate();
                allow_err!(encoder.set_quality(*ratio));
                let new_bitrate = encoder.bitrate();
                if cap_changed {
                    log::info!(
                        "encoder max_bitrate_kbps updated ({name}): cap={cur_max_bitrate_kbps:?}, bitrate {prev_bitrate} -> {new_bitrate} kbps (ratio={:.2})",
                        *ratio
                    );
                }
                if new_bitrate != prev_bitrate {
                    video_qos.store_bitrate(new_bitrate);
                }
            }
        } else {
            // Now only vaapi doesn't support changing quality
            if !video_qos.in_vbr_state() && !video_qos.latest_quality().is_custom() {
                log::info!("switch to change quality");
                bail!("SWITCH");
            }
        }
    }
    if client_record != video_qos.record() {
        log::info!("switch due to record changed");
        bail!("SWITCH");
    }
    if second_instant.elapsed() > Duration::from_secs(1) {
        *second_instant = Instant::now();
        video_qos.update_display_data(&name, *send_counter);
        *send_counter = 0;
    }
    drop(video_qos);
    Ok(())
}

pub fn set_take_screenshot(source: VideoSource, display_idx: usize, sid: String, tx: Sender) {
    SCREENSHOTS.lock().unwrap().insert(
        (source, display_idx),
        Screenshot {
            sid,
            tx,
            restore_vram: false,
        },
    );
}

// We need to this function, because the `stride` may be larger than `width * 4`.
fn get_rgba_from_pixelbuf<'a>(pixbuf: &scrap::PixelBuffer<'a>) -> ResultType<Vec<u8>> {
    let w = pixbuf.width();
    let h = pixbuf.height();
    let stride = pixbuf.stride();
    let Some(s) = stride.get(0) else {
        bail!("Invalid pixel buf stride.")
    };

    if *s == w * 4 {
        let mut rgba = vec![];
        scrap::convert(pixbuf, scrap::Pixfmt::RGBA, &mut rgba)?;
        Ok(rgba)
    } else {
        let bgra = pixbuf.data();
        let mut bit_flipped = Vec::with_capacity(w * h * 4);
        for y in 0..h {
            for x in 0..w {
                let i = s * y + 4 * x;
                bit_flipped.extend_from_slice(&[bgra[i + 2], bgra[i + 1], bgra[i], bgra[i + 3]]);
            }
        }
        Ok(bit_flipped)
    }
}

fn handle_screenshot(screenshot: Screenshot, msg: String, w: usize, h: usize, data: Vec<u8>) {
    let mut response = ScreenshotResponse::new();
    response.sid = screenshot.sid;
    if msg.is_empty() {
        if data.is_empty() {
            response.msg = "Failed to take screenshot, please try again later.".to_owned();
        } else {
            fn encode_png(width: usize, height: usize, rgba: Vec<u8>) -> ResultType<Vec<u8>> {
                let mut png = Vec::new();
                let mut encoder =
                    repng::Options::smallest(width as _, height as _).build(&mut png)?;
                encoder.write(&rgba)?;
                encoder.finish()?;
                Ok(png)
            }
            match encode_png(w as _, h as _, data) {
                Ok(png) => {
                    response.data = png.into();
                }
                Err(e) => {
                    response.msg = format!("Error encoding png: {}", e);
                }
            }
        }
    } else {
        response.msg = msg;
    }
    let mut msg_out = Message::new();
    msg_out.set_screenshot_response(response);
    if let Err(e) = screenshot
        .tx
        .send((hbb_common::tokio::time::Instant::now(), Arc::new(msg_out)))
    {
        log::error!("Failed to send screenshot, {}", e);
    }
}

#[cfg(test)]
mod tests {
    use super::{attach_capture_ts_us, extract_capture_ts_us, refresh_allowed};
    use base::message_proto::VideoFrame;
    use hbb_common::protobuf::Message as ProtoMessage;

    #[test]
    fn refresh_waits_for_hw_encoder_warmup() {
        // Deferred on macOS only; everywhere else a refresh is always allowed.
        assert_eq!(
            refresh_allowed(false, false, false),
            !cfg!(target_os = "macos")
        );
        assert!(refresh_allowed(false, true, false));
        assert!(refresh_allowed(false, false, true));
        // Nothing fed yet: no warm-up to lose, and a refresh can restart a stalled capturer.
        assert!(refresh_allowed(true, false, false));
    }

    #[test]
    fn video_frame_capture_ts_us_unknown_field_roundtrip() {
        let mut vf = VideoFrame::new();
        vf.display = 1;
        attach_capture_ts_us(&mut vf, 123_456_789);
        assert_eq!(extract_capture_ts_us(&vf), Some(123_456_789));

        let bytes = vf.write_to_bytes().expect("serialize VideoFrame");
        let parsed = VideoFrame::parse_from_bytes(&bytes).expect("parse VideoFrame");
        assert_eq!(parsed.display, 1);
        assert_eq!(extract_capture_ts_us(&parsed), Some(123_456_789));
    }

    #[test]
    fn non_nv_gpu_stays_on_vram_when_client_prefers_444_without_host_hw_444() {
        use super::should_use_vram_for_h26x;

        // AMD iGPU / Intel QSV without HW 4:4:4: client prefers 4:4:4, SDR -> MUST stay on VRAM 4:2:0.
        assert!(should_use_vram_for_h26x(false, true, false, false, false, true));
        assert!(should_use_vram_for_h26x(false, true, false, false, false, false));

        // NVIDIA GPU with HW 4:4:4 + CUDA 4:4:4 supported -> uses VRAM CUDA 4:4:4.
        assert!(should_use_vram_for_h26x(false, true, false, true, true, true));

        // NVIDIA GPU with HW 4:4:4, CUDA 4:4:4 latched unsupported, SDR -> falls through to HWRAM 4:4:4.
        assert!(!should_use_vram_for_h26x(false, true, false, true, true, false));

        // Dual-GPU laptop (NV dGPU provides HW 4:4:4, capture on AMD iGPU) -> falls through to HWRAM NVENC 4:4:4.
        assert!(!should_use_vram_for_h26x(false, true, false, true, false, true));

        // HDR10 active or prioritized -> always uses VRAM regardless of 4:4:4 preference.
        assert!(should_use_vram_for_h26x(true, true, false, true, false, false));
        assert!(should_use_vram_for_h26x(false, true, true, true, false, false));

        // Client does not prefer 4:4:4 -> always uses VRAM.
        assert!(should_use_vram_for_h26x(false, false, false, true, false, false));
    }
}
