use crate::{
    codec::{base_bitrate, codec_thread_num, enable_hwcodec_option, EncoderApi, EncoderCfg},
    convert::*,
    CodecFormat, EncodeInput, ImageFormat, ImageRgb, Pixfmt, HW_STRIDE_ALIGN,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{
    anyhow::{anyhow, bail, Context},
    bytes::Bytes,
    log,
    serde_derive::{Deserialize, Serialize},
    serde_json, ResultType,
};
use hwcodec::{
    common::{
        DataFormat, HwcodecErrno,
        Quality::{self, *},
        RateControl::{self, *},
    },
    ffmpeg::AVPixelFormat,
    ffmpeg_ram::{
        decode::{DecodeContext, DecodeFrame, Decoder},
        encode::{EncodeContext, EncodeFrame, Encoder},
        ffmpeg_linesize_offset_length, CodecInfo,
    },
};

#[cfg(all(test, windows, feature = "vram"))]
mod tests;

const DEFAULT_PIXFMT: AVPixelFormat = AVPixelFormat::AV_PIX_FMT_NV12;
pub const DEFAULT_FPS: i32 = 30;
const DEFAULT_GOP: i32 = i32::MAX;
const DEFAULT_HW_QUALITY: Quality = Quality_Default;
pub const ERR_HEVC_POC: i32 = HwcodecErrno::HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC as i32;

crate::generate_call_macro!(call_yuv, false);

#[cfg(not(target_os = "android"))]
#[derive(Debug, Default, Clone)]
struct CooldownSlot {
    until: Option<std::time::Instant>,
    consecutive_failures: u32,
    last_failure: Option<std::time::Instant>,
    pending_recovery: bool,
}

#[cfg(not(target_os = "android"))]
impl CooldownSlot {
    fn record_failure(&mut self, now: std::time::Instant) -> std::time::Duration {
        if self
            .last_failure
            .map(|t| now.saturating_duration_since(t) >= std::time::Duration::from_secs(300))
            .unwrap_or(true)
        {
            self.consecutive_failures = 0;
        }
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        self.last_failure = Some(now);
        let secs = match self.consecutive_failures {
            1 => 15,
            2 => 30,
            _ => 60,
        };
        let dur = std::time::Duration::from_secs(secs);
        self.until = Some(now + dur);
        self.pending_recovery = true;
        dur
    }

    fn is_suppressed(&mut self, now: std::time::Instant) -> bool {
        match self.until {
            Some(t) if now < t => true,
            Some(_) => {
                self.until = None;
                false
            }
            None => false,
        }
    }

    fn poll_recovered(&mut self, now: std::time::Instant) -> bool {
        if !self.pending_recovery {
            return false;
        }
        if let Some(t) = self.until {
            if now < t {
                return false;
            }
            self.until = None;
        }
        self.pending_recovery = false;
        true
    }

    #[allow(dead_code)]
    fn reset(&mut self) {
        self.until = None;
        self.consecutive_failures = 0;
        self.last_failure = None;
        self.pending_recovery = false;
    }
}

#[cfg(not(target_os = "android"))]
#[derive(Debug, Default, Clone)]
struct HwCodecCooldown {
    ram_encode: CooldownSlot,
    ram_decode: CooldownSlot,
    vram_encode: CooldownSlot,
    vram_decode: CooldownSlot,
}

#[cfg(not(target_os = "android"))]
impl HwCodecCooldown {
    #[allow(dead_code)]
    fn reset_all(&mut self) {
        self.ram_encode.reset();
        self.ram_decode.reset();
        self.vram_encode.reset();
        self.vram_decode.reset();
    }
}

/// ITU-T H.265 / H.264 / AV1 Level 6.2 High Tier maximum bitrate (800 Mbps).
/// Hardware encoders (e.g. NVENC) strictly validate against the codec standard's
/// Level 6.2 ceiling and reject values > 800,000 kbps with invalid param.
pub(crate) const SPEC_MAX_HW_BITRATE_KBPS: u32 = 800_000;

/// Adaptive step-down ladder (kbps) used only when hardware encoder init fails
/// at a high bitrate (> 50 Mbps). If even 50 Mbps fails, the failure is treated
/// as a genuine hardware/driver fault for HwCodecCooldown and the learned ceiling
/// is NOT lowered.
const BITRATE_STEPDOWN_LADDER_KBPS: &[u32] = &[400_000, 240_000, 100_000, 50_000];

lazy_static::lazy_static! {
    static ref LEARNED_BITRATE_CEILINGS: std::sync::Arc<std::sync::Mutex<std::collections::HashMap<String, u32>>> = Default::default();
}

pub(crate) fn learned_bitrate_ceiling(key: &str) -> u32 {
    LEARNED_BITRATE_CEILINGS
        .lock()
        .unwrap()
        .get(key)
        .copied()
        .unwrap_or(SPEC_MAX_HW_BITRATE_KBPS)
}

pub(crate) fn record_learned_bitrate_ceiling(key: &str, ceiling_kbps: u32) {
    let clamped = ceiling_kbps.clamp(50_000, SPEC_MAX_HW_BITRATE_KBPS);
    let mut map = LEARNED_BITRATE_CEILINGS.lock().unwrap();
    let prev = map.get(key).copied().unwrap_or(SPEC_MAX_HW_BITRATE_KBPS);
    if clamped < prev {
        log::info!(
            "Learned hardware encoder bitrate ceiling for {}: {} -> {} kbps",
            key,
            prev,
            clamped
        );
        map.insert(key.to_string(), clamped);
    }
}

pub(crate) fn open_with_bitrate_stepdown<T, E, F>(
    key: &str,
    initial_kbps: u32,
    mut try_open: F,
) -> Result<(T, u32), E>
where
    F: FnMut(u32) -> Result<T, E>,
{
    match try_open(initial_kbps) {
        Ok(enc) => Ok((enc, initial_kbps)),
        Err(first_err) => {
            if initial_kbps <= *BITRATE_STEPDOWN_LADDER_KBPS.last().unwrap() {
                return Err(first_err);
            }
            let mut last_err = first_err;
            for &candidate in BITRATE_STEPDOWN_LADDER_KBPS {
                if candidate >= initial_kbps {
                    continue;
                }
                match try_open(candidate) {
                    Ok(enc) => {
                        record_learned_bitrate_ceiling(key, candidate);
                        return Ok((enc, candidate));
                    }
                    Err(e) => {
                        last_err = e;
                    }
                }
            }
            // Even 50 Mbps failed: genuine GPU/driver/mode error; preserve learned ceiling.
            Err(last_err)
        }
    }
}

#[cfg(not(target_os = "android"))]
lazy_static::lazy_static! {
    static ref CONFIG: std::sync::Arc<std::sync::Mutex<Option<HwCodecConfig>>> = Default::default();
    static ref CONFIG_SET_BY_IPC: std::sync::Arc<std::sync::Mutex<bool>> = Default::default();
    static ref COOLDOWN: std::sync::Arc<std::sync::Mutex<HwCodecCooldown>> = Default::default();
}

#[derive(Debug, Clone)]
pub struct HwRamEncoderConfig {
    pub name: String,
    pub mc_name: Option<String>,
    pub width: usize,
    pub height: usize,
    pub quality: f32,
    pub keyframe_interval: Option<usize>,
    pub fps: Option<u32>,
    pub max_bitrate_kbps: Option<u32>,
}

#[cfg(target_os = "macos")]
mod mac_vt_zc {
    use super::EncodeFrame;
    use crate::codec::AsyncVideoFrameSink;
    use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
    use hbb_common::bytes::Bytes;
    use hwcodec::common::DataFormat;
    use std::collections::VecDeque;
    use std::ffi::c_void;
    use std::os::raw::c_int;
    use std::slice;
    use hwcodec::control::{EncoderControlParams, EncoderTelemetry};
    use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU64, AtomicUsize, Ordering};
    use std::sync::mpsc::{channel, Sender};
    use std::sync::{Arc, Mutex};
    use std::thread::JoinHandle;
    use std::time::{Duration, Instant};

    extern "C" {
        fn solunar_vt_zc_create(
            is_hevc: c_int,
            width: c_int,
            height: c_int,
            fps: c_int,
            gop: c_int,
            kbs: c_int,
            is_10bit: c_int,
            is_hdr10: c_int,
            is_p3: c_int,
            is_444: c_int,
        ) -> *mut c_void;
        fn solunar_vt_zc_set_async_sink(
            handle: *mut c_void,
            cb: Option<extern "C" fn(*const u8, c_int, i64, c_int, *mut c_void)>,
            user_data: *mut c_void,
        );
        fn solunar_vt_zc_encode_iosurface(
            handle: *mut c_void,
            iosurface: *mut c_void,
            pts_ms: i64,
            force_keyframe: c_int,
            cb: extern "C" fn(*const u8, c_int, i64, c_int, *mut c_void),
            user_data: *mut c_void,
        ) -> c_int;
        fn solunar_vt_zc_set_bitrate(handle: *mut c_void, kbs: c_int) -> c_int;
        fn solunar_vt_zc_set_rate_control(
            handle: *mut c_void,
            avg_kbs: c_int,
            peak_kbs: c_int,
            fps: c_int,
            vbv_window_ms: c_int,
            min_qp: c_int,
            max_qp: c_int,
        ) -> c_int;
        fn solunar_vt_zc_low_latency_mode(handle: *mut c_void) -> c_int;
        fn solunar_vt_zc_destroy(handle: *mut c_void);
    }

    struct VtTelemetryShared {
        frames_encoded: AtomicU64,
        idr_count: AtomicU64,
        reconfig_count: AtomicU64,
        last_encode_us: AtomicU32,
        avg_encode_us: AtomicU32,
        last_frame_bytes: AtomicU32,
        last_frame_is_key: AtomicBool,
        current_bitrate_kbps: AtomicI32,
        current_framerate: AtomicI32,
        current_vbv_bits: AtomicU32,
        current_max_frame_bytes: AtomicU32,
        current_min_qp: AtomicI32,
        current_max_qp: AtomicI32,
    }

    impl VtTelemetryShared {
        fn new(kbs: u32, fps: i32) -> Self {
            Self {
                frames_encoded: AtomicU64::new(0),
                idr_count: AtomicU64::new(0),
                reconfig_count: AtomicU64::new(0),
                last_encode_us: AtomicU32::new(0),
                avg_encode_us: AtomicU32::new(0),
                last_frame_bytes: AtomicU32::new(0),
                last_frame_is_key: AtomicBool::new(false),
                current_bitrate_kbps: AtomicI32::new(kbs as i32),
                current_framerate: AtomicI32::new(fps),
                current_vbv_bits: AtomicU32::new(0),
                current_max_frame_bytes: AtomicU32::new(0),
                current_min_qp: AtomicI32::new(-1),
                current_max_qp: AtomicI32::new(-1),
            }
        }

        fn record_frame(&self, bytes: u32, is_key: bool, encode_us: u32) {
            self.frames_encoded.fetch_add(1, Ordering::Relaxed);
            if is_key {
                self.idr_count.fetch_add(1, Ordering::Relaxed);
            }
            self.last_frame_bytes.store(bytes, Ordering::Relaxed);
            self.last_frame_is_key.store(is_key, Ordering::Relaxed);
            if encode_us > 0 {
                self.last_encode_us.store(encode_us, Ordering::Relaxed);
                let prev = self.avg_encode_us.load(Ordering::Relaxed);
                let next = if prev == 0 {
                    encode_us
                } else {
                    ((prev as u64 * 7 + encode_us as u64) / 8) as u32
                };
                self.avg_encode_us.store(next, Ordering::Relaxed);
            }
        }

        fn snapshot(&self) -> EncoderTelemetry {
            let min_qp_raw = self.current_min_qp.load(Ordering::Relaxed);
            let max_qp_raw = self.current_max_qp.load(Ordering::Relaxed);
            EncoderTelemetry {
                frames_encoded: self.frames_encoded.load(Ordering::Relaxed),
                idr_count: self.idr_count.load(Ordering::Relaxed),
                reconfig_count: self.reconfig_count.load(Ordering::Relaxed),
                last_encode_us: self.last_encode_us.load(Ordering::Relaxed),
                avg_encode_us: self.avg_encode_us.load(Ordering::Relaxed),
                last_frame_bytes: self.last_frame_bytes.load(Ordering::Relaxed),
                last_frame_is_key: self.last_frame_is_key.load(Ordering::Relaxed),
                current_bitrate_kbps: self.current_bitrate_kbps.load(Ordering::Relaxed),
                current_framerate: self.current_framerate.load(Ordering::Relaxed),
                current_vbv_bits: self.current_vbv_bits.load(Ordering::Relaxed),
                current_max_frame_bytes: self.current_max_frame_bytes.load(Ordering::Relaxed),
                current_min_qp: (min_qp_raw >= 0).then_some(min_qp_raw as u8),
                current_max_qp: (max_qp_raw >= 0).then_some(max_qp_raw as u8),
                ..Default::default()
            }
        }
    }

    struct AsyncEncodedPacket {
        data: Vec<u8>,
        pts: i64,
        key: i32,
        ready_at: Instant,
    }

    struct AsyncPushContext {
        tx: Sender<AsyncEncodedPacket>,
        pending: Arc<AtomicUsize>,
    }

    pub struct VtZeroCopyEncoder {
        handle: *mut c_void,
        frames: Box<Vec<EncodeFrame>>,
        width: usize,
        height: usize,
        fps_hint: Arc<AtomicU32>,
        pending_force_idr: AtomicBool,
        telemetry: Arc<VtTelemetryShared>,
        submit_times: Arc<Mutex<VecDeque<(i64, Instant)>>>,
        async_ctx: Option<*mut AsyncPushContext>,
        async_tx_thread: Option<JoinHandle<()>>,
        async_emitted: Arc<AtomicU32>,
        async_micro_paced: Arc<AtomicU32>,
        stat_window_start: Instant,
        stat_calls: u32,
        stat_repeats: u32,
        stat_emitted: u32,
        stat_eagain: u32,
        stat_total_us: u64,
        stat_max_us: u64,
    }

    unsafe impl Send for VtZeroCopyEncoder {}

    impl VtZeroCopyEncoder {
        pub fn new(
            is_hevc: bool,
            width: usize,
            height: usize,
            fps: i32,
            gop: i32,
            kbs: u32,
            is_10bit: bool,
            is_hdr10: bool,
            is_p3: bool,
            is_444: bool,
        ) -> Result<Self, ()> {
            let handle = unsafe {
                solunar_vt_zc_create(
                    if is_hevc { 1 } else { 0 },
                    width as c_int,
                    height as c_int,
                    fps as c_int,
                    gop as c_int,
                    kbs as c_int,
                    if is_10bit { 1 } else { 0 },
                    if is_hdr10 { 1 } else { 0 },
                    if is_p3 { 1 } else { 0 },
                    if is_444 { 1 } else { 0 },
                )
            };
            if handle.is_null() {
                return Err(());
            }
            let clamped_fps = fps.clamp(15, 240);
            Ok(Self {
                handle,
                frames: Box::new(Vec::with_capacity(4)),
                width,
                height,
                fps_hint: Arc::new(AtomicU32::new(clamped_fps as u32)),
                pending_force_idr: AtomicBool::new(false),
                telemetry: Arc::new(VtTelemetryShared::new(kbs, clamped_fps)),
                submit_times: Arc::new(Mutex::new(VecDeque::with_capacity(16))),
                async_ctx: None,
                async_tx_thread: None,
                async_emitted: Arc::new(AtomicU32::new(0)),
                async_micro_paced: Arc::new(AtomicU32::new(0)),
                stat_window_start: Instant::now(),
                stat_calls: 0,
                stat_repeats: 0,
                stat_emitted: 0,
                stat_eagain: 0,
                stat_total_us: 0,
                stat_max_us: 0,
            })
        }

        extern "C" fn callback(
            data: *const u8,
            len: c_int,
            pts: i64,
            key: c_int,
            user_data: *mut c_void,
        ) {
            if data.is_null() || len <= 0 || user_data.is_null() {
                return;
            }
            unsafe {
                let out = &mut *(user_data as *mut Vec<EncodeFrame>);
                out.push(EncodeFrame {
                    data: slice::from_raw_parts(data, len as usize).to_vec(),
                    pts,
                    key,
                });
            }
        }

        extern "C" fn async_callback(
            data: *const u8,
            len: c_int,
            pts: i64,
            key: c_int,
            user_data: *mut c_void,
        ) {
            if data.is_null() || len <= 0 || user_data.is_null() {
                return;
            }
            let ready_at = Instant::now();
            unsafe {
                let ctx = &*(user_data as *const AsyncPushContext);
                let pkt = AsyncEncodedPacket {
                    data: slice::from_raw_parts(data, len as usize).to_vec(),
                    pts,
                    key,
                    ready_at,
                };
                ctx.pending.fetch_add(1, Ordering::AcqRel);
                if ctx.tx.send(pkt).is_err() {
                    ctx.pending.fetch_sub(1, Ordering::AcqRel);
                }
            }
        }

        pub fn set_async_sink(&mut self, format: DataFormat, sink: AsyncVideoFrameSink) -> bool {
            if self.handle.is_null() || self.async_ctx.is_some() {
                return false;
            }
            // Unbounded channel ensures no encoded HEVC P-frame is ever dropped;
            // backpressure is enforced upstream via MAX_IN_FLIGHT before VT submit.
            let (tx, rx) = channel::<AsyncEncodedPacket>();
            let pending = Arc::new(AtomicUsize::new(0));
            let ctx = Box::new(AsyncPushContext {
                tx,
                pending: pending.clone(),
            });
            let ctx_ptr = Box::into_raw(ctx);

            let fps_hint = self.fps_hint.clone();
            let submit_times = self.submit_times.clone();
            let async_emitted = self.async_emitted.clone();
            let async_micro_paced = self.async_micro_paced.clone();
            let telemetry = self.telemetry.clone();

            let thread = match std::thread::Builder::new()
                .name("solunar-vt-zc-tx".to_string())
                .spawn(move || {
                    let mut last_send_at: Option<Instant> = None;
                    while let Ok(pkt) = rx.recv() {
                        let remaining = pending
                            .fetch_sub(1, Ordering::AcqRel)
                            .saturating_sub(1);
                        let (encode_us, submit_at) = {
                            let mut q = submit_times.lock().unwrap();
                            let mut found = None;
                            while let Some(&(p, t)) = q.front() {
                                if p < pkt.pts {
                                    q.pop_front();
                                } else if p == pkt.pts {
                                    q.pop_front();
                                    found = Some(t);
                                    break;
                                } else {
                                    break;
                                }
                            }
                            let enc_us = found
                                .map(|t| {
                                    pkt.ready_at
                                        .saturating_duration_since(t)
                                        .as_micros()
                                        .min(u32::MAX as u128) as u32
                                })
                                .unwrap_or(0);
                            (enc_us, found.unwrap_or(pkt.ready_at))
                        };

                        // Light anti-burst micro-pacer: only smooth true sub-2ms
                        // back-to-back clumps when no backlog is queued, capped at
                        // 1.5ms so 120Hz cadence is never artificially delayed.
                        if remaining == 0 {
                            if let Some(prev) = last_send_at {
                                let fps = fps_hint.load(Ordering::Relaxed).clamp(15, 240);
                                let frame_us = 1_000_000u64 / (fps as u64);
                                let min_gap_us = (frame_us * 25 / 100).min(2_000);
                                let elapsed_us = Instant::now()
                                    .saturating_duration_since(prev)
                                    .as_micros() as u64;
                                if elapsed_us < min_gap_us {
                                    let wait_us = (min_gap_us - elapsed_us).min(1_500);
                                    if wait_us >= 300 {
                                        std::thread::sleep(Duration::from_micros(wait_us));
                                        async_micro_paced.fetch_add(1, Ordering::Relaxed);
                                    }
                                }
                            }
                        }
                        last_send_at = Some(Instant::now());

                        let frame_bytes = pkt.data.len().min(u32::MAX as usize) as u32;
                        let is_key = pkt.key == 1;
                        telemetry.record_frame(frame_bytes, is_key, encode_us);
                        let mut vf = VideoFrame::new();
                        let frames = EncodedVideoFrames {
                            frames: vec![EncodedVideoFrame {
                                data: Bytes::from(pkt.data),
                                pts: pkt.pts,
                                key: is_key,
                                ..Default::default()
                            }]
                            .into(),
                            ..Default::default()
                        };
                        match format {
                            DataFormat::H264 => vf.set_h264s(frames),
                            DataFormat::H265 => vf.set_h265s(frames),
                            DataFormat::AV1 => vf.set_av1s(frames),
                            _ => continue,
                        }
                        async_emitted.fetch_add(1, Ordering::Relaxed);
                        sink(vf, encode_us, submit_at);
                    }
                }) {
                Ok(handle) => handle,
                Err(e) => {
                    hbb_common::log::warn!("Failed to spawn solunar-vt-zc-tx thread: {e:?}");
                    unsafe {
                        drop(Box::from_raw(ctx_ptr));
                    }
                    return false;
                }
            };

            unsafe {
                solunar_vt_zc_set_async_sink(
                    self.handle,
                    Some(Self::async_callback),
                    ctx_ptr as *mut c_void,
                );
            }
            self.async_ctx = Some(ctx_ptr);
            self.async_tx_thread = Some(thread);
            hbb_common::log::info!(
                "VT_ZC callback-driven async push + micro-pacer enabled ({}x{}, fps_hint={})",
                self.width,
                self.height,
                self.fps_hint.load(Ordering::Relaxed)
            );
            true
        }

        pub fn is_async_push(&self) -> bool {
            self.async_ctx.is_some()
        }

        pub fn set_fps_hint(&self, fps: u32) {
            self.fps_hint.store(fps.clamp(15, 240), Ordering::Relaxed);
        }

        pub fn set_framerate(&mut self, fps: u32) {
            let clamped = fps.clamp(15, 240);
            let prev = self.fps_hint.swap(clamped, Ordering::Relaxed);
            let threshold = (prev / 10).max(5);
            if prev.abs_diff(clamped) >= threshold {
                let ret = unsafe {
                    solunar_vt_zc_set_rate_control(
                        self.handle,
                        0,
                        0,
                        clamped as c_int,
                        -1,
                        -1,
                        -1,
                    )
                };
                if ret == 0 {
                    self.telemetry
                        .current_framerate
                        .store(clamped as i32, Ordering::Relaxed);
                    self.telemetry
                        .reconfig_count
                        .fetch_add(1, Ordering::Relaxed);
                }
            }
        }

        pub fn encode_iosurface(
            &mut self,
            iosurface: *mut c_void,
            ms: i64,
        ) -> Result<Vec<EncodeFrame>, i32> {
            self.frames.clear();
            if iosurface.is_null() {
                self.stat_repeats += 1;
            }
            let t0 = Instant::now();
            if self.async_ctx.is_some() {
                let mut q = self.submit_times.lock().unwrap();
                if q.len() >= 16 {
                    q.pop_front();
                }
                q.push_back((ms, t0));
            }
            let force_idr = if self.pending_force_idr.swap(false, Ordering::AcqRel) {
                1
            } else {
                0
            };
            let ret = unsafe {
                solunar_vt_zc_encode_iosurface(
                    self.handle,
                    iosurface,
                    ms,
                    force_idr,
                    Self::callback,
                    (&mut *self.frames) as *mut Vec<EncodeFrame> as *mut c_void,
                )
            };
            let elapsed_us = t0.elapsed().as_micros() as u64;
            self.stat_calls += 1;
            self.stat_total_us += elapsed_us;
            if elapsed_us > self.stat_max_us {
                self.stat_max_us = elapsed_us;
            }
            if ret == 1 {
                self.stat_eagain += 1;
            } else if ret == 0 {
                self.stat_emitted += self.frames.len() as u32;
                let enc_us = elapsed_us.min(u32::MAX as u64) as u32;
                for f in self.frames.iter() {
                    self.telemetry.record_frame(
                        f.data.len().min(u32::MAX as usize) as u32,
                        f.key == 1,
                        enc_us,
                    );
                }
            }
            let window_ms = self.stat_window_start.elapsed().as_millis();
            if window_ms >= 5000 && self.stat_calls > 0 {
                let avg_us = self.stat_total_us / (self.stat_calls as u64);
                let emitted_async = self.async_emitted.swap(0, Ordering::Relaxed);
                let paced = self.async_micro_paced.swap(0, Ordering::Relaxed);
                let total_emitted = self.stat_emitted + emitted_async;
                let fps = (total_emitted as f64) * 1000.0 / (window_ms as f64);
                let cb_avg_us = self.telemetry.avg_encode_us.load(Ordering::Relaxed);
                let ll_mode = unsafe { solunar_vt_zc_low_latency_mode(self.handle) };
                hbb_common::log::info!(
                    "VT_ZC stats ({}x{}): fps={:.1}, calls={}, repeat={}, emitted={}, eagain={}, avg_us={}, max_us={}, cb_ms={:.1}, ll={}, push={}, micro_paced={}",
                    self.width,
                    self.height,
                    fps,
                    self.stat_calls,
                    self.stat_repeats,
                    total_emitted,
                    self.stat_eagain,
                    avg_us,
                    self.stat_max_us,
                    (cb_avg_us as f64) / 1000.0,
                    ll_mode,
                    self.async_ctx.is_some(),
                    paced
                );
                self.stat_window_start = Instant::now();
                self.stat_calls = 0;
                self.stat_repeats = 0;
                self.stat_emitted = 0;
                self.stat_eagain = 0;
                self.stat_total_us = 0;
                self.stat_max_us = 0;
            }
            if ret == 1 || ret == 2 {
                // Async pipeline warmup / EAGAIN (1) or callback-driven async push (2).
                return Ok(Vec::new());
            }
            if ret != 0 {
                return Err(ret);
            }
            Ok(std::mem::take(&mut *self.frames))
        }

        pub fn request_force_idr(&self) {
            self.pending_force_idr.store(true, Ordering::Release);
        }

        pub fn set_bitrate(&mut self, kbs: i32) -> Result<(), ()> {
            let ret = unsafe { solunar_vt_zc_set_bitrate(self.handle, kbs as c_int) };
            if ret == 0 {
                self.telemetry
                    .current_bitrate_kbps
                    .store(kbs, Ordering::Relaxed);
                self.telemetry
                    .reconfig_count
                    .fetch_add(1, Ordering::Relaxed);
                Ok(())
            } else {
                Err(())
            }
        }

        pub fn apply_runtime_control(
            &mut self,
            params: &EncoderControlParams,
            clamped_kbs: Option<i32>,
        ) -> Result<Option<u32>, ()> {
            if params.force_idr {
                self.request_force_idr();
            }
            let avg_kbs = clamped_kbs.unwrap_or(0);
            let fps = params.framerate.filter(|&f| f > 0).unwrap_or(0);
            let vbv_window_ms = params.vbv_window_ms.unwrap_or(-1);
            let encode_qp = |opt: Option<Option<u8>>| -> c_int {
                match opt {
                    None => -1,
                    Some(None) => -2,
                    Some(Some(q)) => q.min(51) as c_int,
                }
            };
            let min_qp = encode_qp(params.min_qp);
            let max_qp = encode_qp(params.max_qp);
            let target_fps = if fps > 0 {
                fps
            } else {
                self.fps_hint.load(Ordering::Relaxed) as i32
            }
            .max(1);
            let peak_kbs = params
                .max_frame_bytes
                .flatten()
                .map(|bytes| {
                    ((bytes as u64 * 8 * target_fps as u64) / 1000).min(i32::MAX as u64) as i32
                })
                .unwrap_or(0);
            if avg_kbs > 0
                || fps > 0
                || vbv_window_ms >= 0
                || min_qp != -1
                || max_qp != -1
                || params.max_frame_bytes.is_some()
            {
                let first_rc = self.telemetry.reconfig_count.load(Ordering::Relaxed) == 0;
                let t_rc = Instant::now();
                let ret = unsafe {
                    solunar_vt_zc_set_rate_control(
                        self.handle,
                        avg_kbs as c_int,
                        peak_kbs as c_int,
                        fps as c_int,
                        vbv_window_ms as c_int,
                        min_qp,
                        max_qp,
                    )
                };
                if first_rc || ret != 0 {
                    hbb_common::log::info!(
                        "VT_ZC set_rate_control ret={} in {}us (avg={}kbps, peak={}kbps, fps={}, vbv={}ms, qp={}..{})",
                        ret,
                        t_rc.elapsed().as_micros(),
                        avg_kbs,
                        peak_kbs,
                        fps,
                        vbv_window_ms,
                        min_qp,
                        max_qp
                    );
                }
                if ret < 0 {
                    return Err(());
                }
                if avg_kbs > 0 {
                    self.telemetry
                        .current_bitrate_kbps
                        .store(avg_kbs, Ordering::Relaxed);
                }
                if fps > 0 {
                    self.set_fps_hint(fps as u32);
                    self.telemetry
                        .current_framerate
                        .store(fps, Ordering::Relaxed);
                }
                if vbv_window_ms >= 0 {
                    let eff_kbs = if avg_kbs > 0 {
                        avg_kbs as u64
                    } else {
                        self.telemetry
                            .current_bitrate_kbps
                            .load(Ordering::Relaxed)
                            .max(0) as u64
                    };
                    let vbv_bits = (eff_kbs * vbv_window_ms as u64).min(u32::MAX as u64) as u32;
                    self.telemetry
                        .current_vbv_bits
                        .store(vbv_bits, Ordering::Relaxed);
                }
                if let Some(mfb) = params.max_frame_bytes {
                    self.telemetry
                        .current_max_frame_bytes
                        .store(mfb.unwrap_or(0), Ordering::Relaxed);
                }
                if min_qp == -2 {
                    self.telemetry.current_min_qp.store(-1, Ordering::Relaxed);
                } else if min_qp >= 0 {
                    self.telemetry
                        .current_min_qp
                        .store(min_qp, Ordering::Relaxed);
                }
                if max_qp == -2 {
                    self.telemetry.current_max_qp.store(-1, Ordering::Relaxed);
                } else if max_qp >= 0 {
                    self.telemetry
                        .current_max_qp
                        .store(max_qp, Ordering::Relaxed);
                }
                self.telemetry
                    .reconfig_count
                    .fetch_add(1, Ordering::Relaxed);
                return Ok(if avg_kbs > 0 { Some(avg_kbs as u32) } else { None });
            }
            Ok(None)
        }

        pub fn telemetry(&self) -> EncoderTelemetry {
            self.telemetry.snapshot()
        }

        pub fn width(&self) -> usize {
            self.width
        }

        pub fn height(&self) -> usize {
            self.height
        }
    }

    impl Drop for VtZeroCopyEncoder {
        fn drop(&mut self) {
            // 1. Synchronously invalidate VTCompressionSession first so no in-flight
            //    callback can access async_ctx after this returns.
            if !self.handle.is_null() {
                unsafe {
                    solunar_vt_zc_destroy(self.handle);
                }
                self.handle = std::ptr::null_mut();
            }
            // 2. Drop AsyncPushContext to close SyncSender and wake tx thread.
            if let Some(ctx) = self.async_ctx.take() {
                unsafe {
                    drop(Box::from_raw(ctx));
                }
            }
            // 3. Join tx thread cleanly before returning.
            if let Some(thread) = self.async_tx_thread.take() {
                let _ = thread.join();
            }
        }
    }
}

pub struct HwRamEncoder {
    encoder: Option<Encoder>,
    #[cfg(target_os = "macos")]
    vt_zc: Option<mac_vt_zc::VtZeroCopyEncoder>,
    pub format: DataFormat,
    pub pixfmt: AVPixelFormat,
    bitrate: u32, //kbs
    config: HwRamEncoderConfig,
}

impl EncoderApi for HwRamEncoder {
    fn new(cfg: EncoderCfg, i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        match cfg {
            EncoderCfg::HWRAM(config) => {
                let rc = Self::rate_control(&config);
                let ceiling_key = format!("ram:{}", config.name);
                let hw_ceiling = learned_bitrate_ceiling(&ceiling_key);
                let effective_ceiling = config
                    .max_bitrate_kbps
                    .filter(|&v| v >= 400)
                    .map(|v| v.min(hw_ceiling))
                    .unwrap_or(hw_ceiling);
                let mut bitrate =
                    Self::bitrate(&config.name, config.width, config.height, config.quality)
                        .clamp(400, effective_ceiling);
                bitrate = Self::check_bitrate_range(&config, bitrate);
                let gop = config.keyframe_interval.unwrap_or(DEFAULT_GOP as _) as i32;
                // Hardware True-Color YUV 4:4:4 on NVENC (H.264 High 4:4:4 / HEVC RExt)
                // and 10-bit P010LE (HDR10 or auto 10-bit SDR) on macOS VideoToolbox HEVC Main10,
                // all with automatic NV12 fallback.
                let prefer_hw_444 = i444
                    && config.name.contains("nvenc")
                    && (config.name.contains("h264") || config.name.contains("hevc"));
                #[cfg(target_os = "macos")]
                let prefer_macos_hdr10 = crate::quartz::HDR10_ACTIVE
                    .load(std::sync::atomic::Ordering::Relaxed)
                    && !crate::quartz::HDR10_ENCODE_UNSUPPORTED
                        .load(std::sync::atomic::Ordering::Relaxed)
                    && config.name.contains("hevc_videotoolbox");
                #[cfg(not(target_os = "macos"))]
                let prefer_macos_hdr10 = false;
                #[cfg(target_os = "macos")]
                let prefer_macos_sdr10 = !prefer_macos_hdr10
                    && crate::quartz::SDR10_ACTIVE
                        .load(std::sync::atomic::Ordering::Relaxed)
                    && !crate::quartz::SDR10_ENCODE_UNSUPPORTED
                        .load(std::sync::atomic::Ordering::Relaxed)
                    && config.name.contains("hevc_videotoolbox");
                #[cfg(not(target_os = "macos"))]
                let prefer_macos_sdr10 = false;
                let pixfmt = if prefer_macos_hdr10 || prefer_macos_sdr10 {
                    AVPixelFormat::AV_PIX_FMT_P010LE
                } else if prefer_hw_444 {
                    AVPixelFormat::AV_PIX_FMT_YUV444P
                } else {
                    DEFAULT_PIXFMT
                };
                let fps_val = config
                    .fps
                    .map(|f| f.clamp(1, 480) as i32)
                    .unwrap_or(DEFAULT_FPS);
                let format = match Encoder::format_from_name(config.name.clone()) {
                    Ok(format) => format,
                    Err(_) => {
                        return Err(anyhow!(format!(
                            "failed to get format from name:{}",
                            config.name
                        )))
                    }
                };

                // macOS Gold-Standard Zero-Copy Path: IOSurface -> CVPixelBuffer -> VTCompressionSession
                // Bypasses CPU IOSurfaceLock, libyuv BGRA->NV12, Vec<u8> RAM copy, and FFmpeg RAM upload.
                // Automatically falls back to FFmpeg HWRAM if hardware session creation fails.
                #[cfg(target_os = "macos")]
                if config.name.contains("videotoolbox")
                    && matches!(format, DataFormat::H265 | DataFormat::H264)
                {
                    let is_hevc = format == DataFormat::H265;
                    let is_10bit = is_hevc && (prefer_macos_hdr10 || prefer_macos_sdr10);
                    let is_444 = is_hevc && i444;
                    let is_p3 = !prefer_macos_hdr10
                        && crate::quartz::WIDE_GAMUT_P3_ACTIVE
                            .load(std::sync::atomic::Ordering::Relaxed);
                    if let Ok((vt, actual_bitrate)) =
                        open_with_bitrate_stepdown(&ceiling_key, bitrate, |kbps| {
                            mac_vt_zc::VtZeroCopyEncoder::new(
                                is_hevc,
                                config.width,
                                config.height,
                                fps_val,
                                gop,
                                kbps,
                                is_10bit,
                                prefer_macos_hdr10,
                                is_p3,
                                is_444,
                            )
                        })
                    {
                        log::info!(
                            "macOS VideoToolbox zero-copy IOSurface encoder active ({}, {}x{} @{}fps, 10bit={}, hdr10={}, p3={}, 444={}, {}kbps)",
                            config.name,
                            config.width,
                            config.height,
                            fps_val,
                            is_10bit,
                            prefer_macos_hdr10,
                            is_p3,
                            is_444,
                            actual_bitrate
                        );
                        return Ok(HwRamEncoder {
                            encoder: None,
                            vt_zc: Some(vt),
                            format,
                            pixfmt: if is_10bit {
                                AVPixelFormat::AV_PIX_FMT_P010LE
                            } else {
                                DEFAULT_PIXFMT
                            },
                            bitrate: actual_bitrate,
                            config,
                        });
                    }
                    log::warn!(
                        "macOS VideoToolbox zero-copy init failed for {}; falling back to HWRAM",
                        config.name
                    );
                }

                let mut ctx = EncodeContext {
                    name: config.name.clone(),
                    mc_name: config.mc_name.clone(),
                    width: config.width as _,
                    height: config.height as _,
                    pixfmt,
                    align: HW_STRIDE_ALIGN as _,
                    kbs: bitrate as i32,
                    fps: fps_val,
                    gop,
                    quality: DEFAULT_HW_QUALITY,
                    rc,
                    q: -1,
                    thread_count: codec_thread_num(16) as _, // ffmpeg's thread_count is used for cpu
                };
                let primary = open_with_bitrate_stepdown(&ceiling_key, bitrate, |kbps| {
                    let mut attempt = ctx.clone();
                    attempt.kbs = kbps as i32;
                    Encoder::new(attempt)
                });
                match primary {
                    Ok((encoder, actual_bitrate)) => Ok(HwRamEncoder {
                        encoder: Some(encoder),
                        #[cfg(target_os = "macos")]
                        vt_zc: None,
                        format,
                        pixfmt: ctx.pixfmt,
                        bitrate: actual_bitrate,
                        config,
                    }),
                    Err(_) if prefer_macos_hdr10 || prefer_macos_sdr10 || prefer_hw_444 => {
                        if prefer_macos_hdr10 {
                            log::warn!(
                                "10-bit P010LE HDR10 encode failed on {}; latching unsupported and falling back to NV12",
                                config.name
                            );
                            #[cfg(target_os = "macos")]
                            {
                                crate::quartz::HDR10_ENCODE_UNSUPPORTED
                                    .store(true, std::sync::atomic::Ordering::Relaxed);
                                crate::quartz::set_hdr10_active(false);
                            }
                        } else if prefer_macos_sdr10 {
                            log::warn!(
                                "10-bit P010LE SDR encode failed on {}; latching unsupported and falling back to NV12",
                                config.name
                            );
                            #[cfg(target_os = "macos")]
                            {
                                crate::quartz::SDR10_ENCODE_UNSUPPORTED
                                    .store(true, std::sync::atomic::Ordering::Relaxed);
                                crate::quartz::set_sdr10_active(false);
                            }
                        } else {
                            log::warn!(
                                "Hardware YUV 4:4:4 failed on {}; falling back to NV12",
                                config.name
                            );
                        }
                        ctx.pixfmt = DEFAULT_PIXFMT;
                        let fallback_ceiling = learned_bitrate_ceiling(&ceiling_key);
                        let fallback_bitrate = bitrate.min(fallback_ceiling);
                        match open_with_bitrate_stepdown(&ceiling_key, fallback_bitrate, |kbps| {
                            let mut attempt = ctx.clone();
                            attempt.kbs = kbps as i32;
                            Encoder::new(attempt)
                        }) {
                            Ok((encoder, actual_bitrate)) => Ok(HwRamEncoder {
                                encoder: Some(encoder),
                                #[cfg(target_os = "macos")]
                                vt_zc: None,
                                format,
                                pixfmt: ctx.pixfmt,
                                bitrate: actual_bitrate,
                                config,
                            }),
                            Err(_) => Err(anyhow!(format!("Failed to create encoder"))),
                        }
                    }
                    Err(_) => Err(anyhow!(format!("Failed to create encoder"))),
                }
            }
            _ => Err(anyhow!("encoder type mismatch")),
        }
    }

    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        #[cfg(target_os = "macos")]
        let encoded_frames = if let Some(vt) = self.vt_zc.as_mut() {
            let iosurface = match input {
                EncodeInput::Texture((surf, _)) => surf,
                EncodeInput::Repeat => std::ptr::null_mut(),
                EncodeInput::YUV(_) => bail!("zero-copy VideoToolbox expects IOSurface texture"),
            };
            vt.encode_iosurface(iosurface, ms)
                .map_err(|code| anyhow!("VideoToolbox zero-copy encode failed: {}", code))?
        } else {
            self.encode(input.yuv()?, ms)
                .with_context(|| "Failed to encode")?
        };
        #[cfg(not(target_os = "macos"))]
        let encoded_frames = self
            .encode(input.yuv()?, ms)
            .with_context(|| "Failed to encode")?;

        for frame in encoded_frames {
            frames.push(EncodedVideoFrame {
                data: Bytes::from(frame.data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }
        if frames.len() > 0 {
            let frames = EncodedVideoFrames {
                frames: frames.into(),
                ..Default::default()
            };
            match self.format {
                DataFormat::H264 => vf.set_h264s(frames),
                DataFormat::H265 => vf.set_h265s(frames),
                DataFormat::AV1 => vf.set_av1s(frames),
                _ => bail!("unsupported format: {:?}", self.format),
            }
            Ok(vf)
        } else {
            #[cfg(target_os = "macos")]
            if self.vt_zc.is_some() {
                return Err(anyhow!(crate::VpxNoOutput));
            }
            Err(anyhow!("no valid frame"))
        }
    }

    fn yuvfmt(&self) -> crate::EncodeYuvFormat {
        let pixfmt = match self.pixfmt {
            AVPixelFormat::AV_PIX_FMT_NV12 => Pixfmt::NV12,
            AVPixelFormat::AV_PIX_FMT_P010LE => Pixfmt::P010,
            AVPixelFormat::AV_PIX_FMT_YUV444P => Pixfmt::I444,
            _ => Pixfmt::I420,
        };
        if let Some(enc) = self.encoder.as_ref() {
            let stride = enc
                .linesize
                .clone()
                .drain(..)
                .map(|i| i as usize)
                .collect();
            crate::EncodeYuvFormat {
                pixfmt,
                w: enc.ctx.width as _,
                h: enc.ctx.height as _,
                stride,
                u: enc.offset[0] as _,
                v: if matches!(pixfmt, Pixfmt::NV12 | Pixfmt::P010) {
                    0
                } else {
                    enc.offset[1] as _
                },
            }
        } else {
            #[cfg(target_os = "macos")]
            let (w, h) = self
                .vt_zc
                .as_ref()
                .map(|v| (v.width(), v.height()))
                .unwrap_or((self.config.width, self.config.height));
            #[cfg(not(target_os = "macos"))]
            let (w, h) = (self.config.width, self.config.height);
            crate::EncodeYuvFormat {
                pixfmt,
                w,
                h,
                stride: vec![w, w],
                u: w * h,
                v: 0,
            }
        }
    }

    #[cfg(any(feature = "vram", target_os = "macos"))]
    fn input_texture(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.vt_zc.is_some()
        }
        #[cfg(not(target_os = "macos"))]
        {
            false
        }
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let ceiling_key = format!("ram:{}", self.config.name);
        let hw_ceiling = learned_bitrate_ceiling(&ceiling_key);
        let effective_ceiling = self
            .config
            .max_bitrate_kbps
            .filter(|&v| v >= 400)
            .map(|v| v.min(hw_ceiling))
            .unwrap_or(hw_ceiling);
        let mut bitrate = Self::bitrate(
            &self.config.name,
            self.config.width,
            self.config.height,
            ratio,
        )
        .clamp(400, effective_ceiling);
        if bitrate > 0 {
            bitrate = Self::check_bitrate_range(&self.config, bitrate);
            let threshold = (self.bitrate / 20).clamp(150, 1_500);
            if self.bitrate == 0 || self.bitrate.abs_diff(bitrate) >= threshold {
                #[cfg(target_os = "macos")]
                let ok = if let Some(vt) = self.vt_zc.as_mut() {
                    vt.set_bitrate(bitrate as _).is_ok()
                } else if let Some(enc) = self.encoder.as_mut() {
                    enc.set_bitrate(bitrate as _).is_ok()
                } else {
                    false
                };
                #[cfg(not(target_os = "macos"))]
                let ok = self
                    .encoder
                    .as_mut()
                    .map(|enc| enc.set_bitrate(bitrate as _).is_ok())
                    .unwrap_or(false);
                if ok {
                    self.bitrate = bitrate;
                } else if bitrate > self.bitrate && self.bitrate >= 50_000 {
                    record_learned_bitrate_ceiling(&ceiling_key, self.bitrate);
                }
            }
        }
        self.config.quality = ratio;
        Ok(())
    }

    fn set_framerate(&mut self, fps: u32) -> ResultType<()> {
        #[cfg(target_os = "macos")]
        if let Some(vt) = self.vt_zc.as_mut() {
            vt.set_framerate(fps);
        }
        let _ = fps;
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn set_async_frame_sink(&mut self, sink: crate::codec::AsyncVideoFrameSink) -> bool {
        if let Some(vt) = self.vt_zc.as_mut() {
            vt.set_async_sink(self.format, sink)
        } else {
            false
        }
    }

    #[cfg(target_os = "macos")]
    fn is_async_push(&self) -> bool {
        self.vt_zc.as_ref().map(|v| v.is_async_push()).unwrap_or(false)
    }

    fn set_max_bitrate_kbps(&mut self, cap: Option<u32>) {
        self.config.max_bitrate_kbps = cap;
    }

    fn bitrate(&self) -> u32 {
        self.bitrate
    }

    fn supports_force_idr(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.vt_zc.is_some()
        }
        #[cfg(not(target_os = "macos"))]
        {
            false
        }
    }

    fn force_idr(&mut self) -> ResultType<()> {
        #[cfg(target_os = "macos")]
        if let Some(vt) = self.vt_zc.as_ref() {
            vt.request_force_idr();
        }
        Ok(())
    }

    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    fn apply_runtime_control(
        &mut self,
        params: &crate::codec::EncoderControlParams,
    ) -> ResultType<()> {
        let ceiling_key = format!("ram:{}", self.config.name);
        let hw_ceiling = learned_bitrate_ceiling(&ceiling_key);
        let effective_ceiling = self
            .config
            .max_bitrate_kbps
            .filter(|&v| v >= 400)
            .map(|v| v.min(hw_ceiling))
            .unwrap_or(hw_ceiling);
        let clamped_kbs = params.kbitrate.filter(|&k| k > 0).map(|k| {
            let b = (k as u32).clamp(400, effective_ceiling);
            Self::check_bitrate_range(&self.config, b) as i32
        });
        #[cfg(target_os = "macos")]
        if let Some(vt) = self.vt_zc.as_mut() {
            match vt.apply_runtime_control(params, clamped_kbs) {
                Ok(Some(new_kbs)) => {
                    self.bitrate = new_kbs;
                }
                Ok(None) => {}
                Err(()) => {
                    if let Some(k) = clamped_kbs {
                        if (k as u32) > self.bitrate && self.bitrate >= 50_000 {
                            record_learned_bitrate_ceiling(&ceiling_key, self.bitrate);
                        }
                    }
                }
            }
            return Ok(());
        }
        if let Some(k) = clamped_kbs {
            if let Some(enc) = self.encoder.as_mut() {
                if enc.set_bitrate(k).is_ok() {
                    self.bitrate = k as u32;
                }
            }
        }
        Ok(())
    }

    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    fn telemetry(&self) -> Option<crate::codec::EncoderTelemetry> {
        #[cfg(target_os = "macos")]
        if let Some(vt) = self.vt_zc.as_ref() {
            return Some(vt.telemetry());
        }
        None
    }

    fn support_changing_quality(&self) -> bool {
        ["vaapi"].iter().all(|&x| !self.config.name.contains(x))
    }

    fn latency_free(&self) -> bool {
        ["mediacodec", "videotoolbox"]
            .iter()
            .all(|&x| !self.config.name.contains(x))
    }

    fn is_hardware(&self) -> bool {
        true
    }

    fn disable(&self) {
        HwCodecConfig::clear(false, true);
    }
}

impl HwRamEncoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let best = CodecInfo::prioritized(HwCodecConfig::get().ram_encode);
        match format {
            CodecFormat::H264 => {
                if let Some(v) = best.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = best.h265 {
                    info = Some(v);
                }
            }
            CodecFormat::AV1 => {
                if let Some(v) = best.av1 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        info
    }

    pub fn encode(&mut self, yuv: &[u8], ms: i64) -> ResultType<Vec<EncodeFrame>> {
        let encoder = self
            .encoder
            .as_mut()
            .ok_or_else(|| anyhow!("RAM encoder not initialized"))?;
        match encoder.encode(yuv, ms) {
            Ok(v) => {
                let mut data = Vec::<EncodeFrame>::new();
                data.append(v);
                Ok(data)
            }
            Err(code) => Err(anyhow!("RAM encode failed: {}", code)),
        }
    }

    fn rate_control(_config: &HwRamEncoderConfig) -> RateControl {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            return RC_VBR;
        }
        RC_CBR
    }

    pub fn bitrate(name: &str, width: usize, height: usize, ratio: f32) -> u32 {
        Self::calc_bitrate(width, height, ratio, name.contains("h264"))
    }

    pub fn calc_bitrate(width: usize, height: usize, ratio: f32, h264: bool) -> u32 {
        let base = base_bitrate(width as _, height as _) as f32 * ratio;
        let threshold = 2000.0;
        let decay_rate = 0.001; // 1000 * 0.001 = 1
        let factor: f32 = if cfg!(target_os = "android") {
            // https://stackoverflow.com/questions/26110337/what-are-valid-bit-rates-to-set-for-mediacodec?rq=3
            if base > threshold {
                1.0 + 4.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                5.0
            }
        } else if h264 {
            if base > threshold {
                1.0 + 1.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                2.0
            }
        } else {
            if base > threshold {
                1.0 + 0.5 / (1.0 + (base - threshold) * decay_rate)
            } else {
                1.5
            }
        };
        (base * factor) as u32
    }

    pub fn check_bitrate_range(_config: &HwRamEncoderConfig, bitrate: u32) -> u32 {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            let info = crate::android::ffi::get_codec_info();
            if let Some(info) = info {
                if let Some(codec) = info
                    .codecs
                    .iter()
                    .find(|c| Some(c.name.clone()) == _config.mc_name && c.is_encoder)
                {
                    if codec.max_bitrate > codec.min_bitrate {
                        if bitrate > codec.max_bitrate {
                            return codec.max_bitrate;
                        }
                        if bitrate < codec.min_bitrate {
                            return codec.min_bitrate;
                        }
                    }
                }
            }
        }
        bitrate
    }
}

pub struct HwRamDecoder {
    decoder: Decoder,
    pub info: CodecInfo,
}

impl HwRamDecoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let soft = CodecInfo::soft();
        match format {
            CodecFormat::H264 => {
                if let Some(v) = soft.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = soft.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        if enable_hwcodec_option() {
            let best = CodecInfo::prioritized(HwCodecConfig::get().ram_decode);
            match format {
                CodecFormat::H264 => {
                    if let Some(v) = best.h264 {
                        info = Some(v);
                    }
                }
                CodecFormat::H265 => {
                    if let Some(v) = best.h265 {
                        info = Some(v);
                    }
                }
                CodecFormat::AV1 => {
                    if let Some(v) = best.av1 {
                        info = Some(v);
                    }
                }
                _ => {}
            }
        }
        info
    }

    pub fn new(format: CodecFormat) -> ResultType<Self> {
        let info = HwRamDecoder::try_get(format);
        log::info!("try create {info:?} ram decoder");
        let Some(info) = info else {
            bail!("unsupported format: {:?}", format);
        };
        let ctx = DecodeContext {
            name: info.name.clone(),
            device_type: info.hwdevice.clone(),
            thread_count: codec_thread_num(16) as _,
        };
        match Decoder::new(ctx) {
            Ok(decoder) => Ok(HwRamDecoder { decoder, info }),
            Err(_) => {
                HwCodecConfig::clear(false, false);
                Err(anyhow!(format!("Failed to create decoder")))
            }
        }
    }

    pub fn new_soft(format: CodecFormat) -> ResultType<Self> {
        let soft = CodecInfo::soft();
        let info = match format {
            CodecFormat::H264 => soft.h264,
            CodecFormat::H265 => soft.h265,
            _ => None,
        };
        log::info!("try create software {info:?} ram decoder");
        let Some(info) = info else {
            bail!("unsupported software format: {:?}", format);
        };
        let ctx = DecodeContext {
            name: info.name.clone(),
            device_type: info.hwdevice.clone(),
            thread_count: codec_thread_num(16) as _,
        };
        match Decoder::new(ctx) {
            Ok(decoder) => Ok(HwRamDecoder { decoder, info }),
            Err(_) => Err(anyhow!("Failed to create software decoder")),
        }
    }

    pub fn is_hw(&self) -> bool {
        self.info.hwdevice != hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE
    }

    pub fn decode<'a>(&'a mut self, data: &[u8]) -> ResultType<Vec<HwRamDecoderImage<'a>>> {
        match self.decoder.decode(data) {
            Ok(v) => Ok(v.iter().map(|f| HwRamDecoderImage { frame: f }).collect()),
            Err(e) => Err(anyhow!(e)),
        }
    }
}

pub struct HwRamDecoderImage<'a> {
    frame: &'a DecodeFrame,
}

impl HwRamDecoderImage<'_> {
    pub fn cv_pixel_buffer(&self) -> *mut std::ffi::c_void {
        self.frame.cv_pixel_buffer
    }

    pub fn pixfmt(&self) -> AVPixelFormat {
        self.frame.pixfmt
    }

    pub fn width(&self) -> usize {
        self.frame.width as _
    }

    pub fn height(&self) -> usize {
        self.frame.height as _
    }

    // rgb [in/out] fmt and stride must be set in ImageRgb
    pub fn to_fmt(&self, rgb: &mut ImageRgb, i420: &mut Vec<u8>) -> ResultType<()> {
        let frame = self.frame;
        let width = frame.width;
        let height = frame.height;
        rgb.w = width as _;
        rgb.h = height as _;
        let dst_align = rgb.align();
        let bytes_per_row = (rgb.w * 4 + dst_align - 1) & !(dst_align - 1);
        rgb.raw.resize(rgb.h * bytes_per_row, 0);
        match frame.pixfmt {
            AVPixelFormat::AV_PIX_FMT_NV12 => {
                // I420ToARGB is much faster than NV12ToARGB in tests on Windows
                if cfg!(windows) {
                    let Ok((linesize_i420, offset_i420, len_i420)) = ffmpeg_linesize_offset_length(
                        AVPixelFormat::AV_PIX_FMT_YUV420P,
                        width as _,
                        height as _,
                        HW_STRIDE_ALIGN,
                    ) else {
                        bail!("failed to get i420 linesize, offset, length");
                    };
                    i420.resize(len_i420 as _, 0);
                    let i420_offset_y = unsafe { i420.as_ptr().add(0) as _ };
                    let i420_offset_u = unsafe { i420.as_ptr().add(offset_i420[0] as _) as _ };
                    let i420_offset_v = unsafe { i420.as_ptr().add(offset_i420[1] as _) as _ };
                    call_yuv!(NV12ToI420(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        width,
                        height,
                    ));
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => I420ToARGB,
                        ImageFormat::ABGR => I420ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                } else {
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => NV12ToARGB,
                        ImageFormat::ABGR => NV12ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                }
            }
            AVPixelFormat::AV_PIX_FMT_YUV420P => {
                let f = match rgb.fmt() {
                    ImageFormat::ARGB => I420ToARGB,
                    ImageFormat::ABGR => I420ToABGR,
                    _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                };
                call_yuv!(f(
                    frame.data[0].as_ptr(),
                    frame.linesize[0],
                    frame.data[1].as_ptr(),
                    frame.linesize[1],
                    frame.data[2].as_ptr(),
                    frame.linesize[2],
                    rgb.raw.as_mut_ptr(),
                    bytes_per_row as _,
                    width,
                    height,
                ));
            }
            AVPixelFormat::AV_PIX_FMT_YUV444P => {
                let f = match rgb.fmt() {
                    ImageFormat::ARGB => I444ToARGB,
                    ImageFormat::ABGR => I444ToABGR,
                    _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                };
                call_yuv!(f(
                    frame.data[0].as_ptr(),
                    frame.linesize[0],
                    frame.data[1].as_ptr(),
                    frame.linesize[1],
                    frame.data[2].as_ptr(),
                    frame.linesize[2],
                    rgb.raw.as_mut_ptr(),
                    bytes_per_row as _,
                    width,
                    height,
                ));
            }
            AVPixelFormat::AV_PIX_FMT_P010LE
            | AVPixelFormat::AV_PIX_FMT_VIDEOTOOLBOX_CV
            | AVPixelFormat::AV_PIX_FMT_VIDEOTOOLBOX_CV_444 => {
                bail!("10-bit P010 / CVPixelBuffer zero-copy frame should be rendered via GPU texture path")
            }
        }
        Ok(())
    }
}

#[cfg(target_os = "android")]
fn get_mime_type(codec: DataFormat) -> &'static str {
    match codec {
        DataFormat::VP8 => "video/x-vnd.on2.vp8",
        DataFormat::VP9 => "video/x-vnd.on2.vp9",
        DataFormat::AV1 => "video/av01",
        DataFormat::H264 => "video/avc",
        DataFormat::H265 => "video/hevc",
    }
}

#[derive(Debug, Default, Serialize, Deserialize, Clone)]
pub struct HwCodecConfig {
    #[serde(default)]
    pub signature: u64,
    #[serde(default)]
    pub ram_encode: Vec<CodecInfo>,
    #[serde(default)]
    pub ram_decode: Vec<CodecInfo>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_encode: Vec<hwcodec::vram::FeatureContext>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_decode: Vec<hwcodec::vram::DecodeContext>,
}

// HwCodecConfig2 is used to store the config in json format,
// confy can't serde HwCodecConfig successfully if the non-first struct Vec is empty due to old toml version.
// struct T { a: Vec<A>, b: Vec<String>} will fail if b is empty, but struct T { a: Vec<String>, b: Vec<String>} is ok.
#[derive(Debug, Default, Serialize, Deserialize, Clone)]
struct HwCodecConfig2 {
    #[serde(default)]
    pub config: String,
}

// ipc server process start check process once, other process get from ipc server once
// install: --server start check process, check process send to --server,  ui get from --server
// portable: ui start check process, check process send to ui
// sciter and unilink: get from ipc server
impl HwCodecConfig {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn set(config: String) {
        let config = serde_json::from_str(&config).unwrap_or_default();
        log::info!("set hwcodec config");
        log::debug!("{config:?}");
        #[cfg(any(windows, target_os = "macos"))]
        hbb_common::config::common_store(
            &HwCodecConfig2 {
                config: serde_json::to_string_pretty(&config).unwrap_or_default(),
            },
            "_hwcodec",
        );
        *CONFIG.lock().unwrap() = Some(config);
        *CONFIG_SET_BY_IPC.lock().unwrap() = true;
        COOLDOWN.lock().unwrap().reset_all();
        LEARNED_BITRATE_CEILINGS.lock().unwrap().clear();
        #[cfg(feature = "vram")]
        crate::vram::reset_vram_cuda_i444_unsupported();
        crate::codec::invalidate_local_hw_caps_cache();
        crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    }

    pub fn get() -> HwCodecConfig {
        #[cfg(target_os = "android")]
        {
            let info = crate::android::ffi::get_codec_info();
            log::info!("all codec info: {info:?}");
            struct T {
                name_prefix: &'static str,
                data_format: DataFormat,
            }
            let ts = vec![
                T {
                    name_prefix: "h264",
                    data_format: DataFormat::H264,
                },
                T {
                    name_prefix: "hevc",
                    data_format: DataFormat::H265,
                },
            ];
            let mut e = vec![];
            if let Some(info) = info {
                ts.iter().for_each(|t| {
                    let codecs: Vec<_> = info
                        .codecs
                        .iter()
                        .filter(|c| {
                            c.is_encoder
                                && c.mime_type.as_str() == get_mime_type(t.data_format)
                                && c.nv12
                                && c.hw == Some(true) //only use hardware codec
                        })
                        .collect();
                    let screen_wh = std::cmp::max(info.w, info.h);
                    let mut best = None;
                    if let Some(codec) = codecs
                        .iter()
                        .find(|c| c.max_width >= screen_wh && c.max_height >= screen_wh)
                    {
                        best = Some(codec.name.clone());
                    } else {
                        // find the max resolution
                        let mut max_area = 0;
                        for codec in codecs.iter() {
                            if codec.max_width * codec.max_height > max_area {
                                best = Some(codec.name.clone());
                                max_area = codec.max_width * codec.max_height;
                            }
                        }
                    }
                    if let Some(best) = best {
                        e.push(CodecInfo {
                            name: format!("{}_mediacodec", t.name_prefix),
                            mc_name: Some(best),
                            format: t.data_format,
                            hwdevice: hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE,
                            priority: 0,
                        });
                    }
                });
            }
            log::debug!("e: {e:?}");
            HwCodecConfig {
                ram_encode: e,
                ..Default::default()
            }
        }
        #[cfg(not(target_os = "android"))]
        {
            #[cfg(any(windows, target_os = "macos"))]
            let mut config = {
                let cached = CONFIG.lock().unwrap().clone();
                match cached {
                    Some(c) => c,
                    None => {
                        log::info!("try load cached hwcodec config");
                        let c = hbb_common::config::common_load::<HwCodecConfig2>("_hwcodec");
                        let c: HwCodecConfig = serde_json::from_str(&c.config).unwrap_or_default();
                        let new_signature = hwcodec::common::get_gpu_signature() ^ 0x534F_4C55_0004;
                        if c.signature == new_signature {
                            log::debug!("load cached hwcodec config: {c:?}");
                            *CONFIG.lock().unwrap() = Some(c.clone());
                            c
                        } else {
                            log::info!(
                                "gpu signature changed, {} -> {}",
                                c.signature,
                                new_signature
                            );
                            HwCodecConfig::default()
                        }
                    }
                }
            };
            #[cfg(target_os = "linux")]
            let mut config = CONFIG.lock().unwrap().clone().unwrap_or_default();
            #[cfg(target_os = "ios")]
            let mut config = HwCodecConfig::default();

            let now = std::time::Instant::now();
            let mut cd = COOLDOWN.lock().unwrap();
            if cd.ram_encode.is_suppressed(now) {
                config.ram_encode.clear();
            }
            if cd.ram_decode.is_suppressed(now) {
                config.ram_decode.clear();
            }
            #[cfg(feature = "vram")]
            {
                if cd.vram_encode.is_suppressed(now) {
                    config.vram_encode.clear();
                }
                if cd.vram_decode.is_suppressed(now) {
                    config.vram_decode.clear();
                }
            }
            config
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn get_set_value() -> Option<HwCodecConfig> {
        let set = CONFIG_SET_BY_IPC.lock().unwrap().clone();
        if set {
            CONFIG.lock().unwrap().clone()
        } else {
            None
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn already_set() -> bool {
        CONFIG_SET_BY_IPC.lock().unwrap().clone()
    }

    pub fn clear(vram: bool, encode: bool) {
        #[cfg(target_os = "android")]
        {
            log::info!("clear hwcodec config, vram: {vram}, encode: {encode}");
            crate::android::ffi::clear_codec_info();
        }
        #[cfg(not(target_os = "android"))]
        {
            // Temporarily suppress the failing hardware codec path with backoff
            // instead of permanently wiping CONFIG, so transient GPU/lockscreen
            // resets never disable H.265/H.264 until a service restart.
            let now = std::time::Instant::now();
            let (dur, failures) = {
                let mut cd = COOLDOWN.lock().unwrap();
                let slot = match (vram, encode) {
                    (true, true) => &mut cd.vram_encode,
                    (true, false) => &mut cd.vram_decode,
                    (false, true) => &mut cd.ram_encode,
                    (false, false) => &mut cd.ram_decode,
                };
                let dur = slot.record_failure(now);
                (dur, slot.consecutive_failures)
            };
            log::warn!(
                "temporarily suppressing hwcodec (vram: {vram}, encode: {encode}) for {}s (failure #{failures}); keeping cached config for auto-recovery",
                dur.as_secs()
            );
        }
        crate::codec::invalidate_local_hw_caps_cache();
        crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    }

    #[cfg(not(target_os = "android"))]
    pub fn poll_encode_recovery() -> bool {
        let now = std::time::Instant::now();
        let (ram_recovered, vram_recovered) = {
            let mut cd = COOLDOWN.lock().unwrap();
            (
                cd.ram_encode.poll_recovered(now),
                cd.vram_encode.poll_recovered(now),
            )
        };
        if ram_recovered || vram_recovered {
            log::info!(
                "hwcodec encode cooldown expired (vram_recovered: {vram_recovered}, ram_recovered: {ram_recovered}); re-evaluating supported encodings"
            );
            crate::codec::invalidate_local_hw_caps_cache();
            crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
            return true;
        }
        false
    }
}

pub fn check_available_hwcodec() -> String {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    hwcodec::common::setup_parent_death_signal();
    let ctx = EncodeContext {
        name: String::from(""),
        mc_name: None,
        width: 1280,
        height: 720,
        pixfmt: DEFAULT_PIXFMT,
        align: HW_STRIDE_ALIGN as _,
        kbs: 1000,
        fps: DEFAULT_FPS,
        gop: DEFAULT_GOP,
        quality: DEFAULT_HW_QUALITY,
        rc: RC_CBR,
        q: -1,
        thread_count: 4,
    };
    #[cfg(feature = "vram")]
    let vram = crate::vram::check_available_vram();
    #[cfg(feature = "vram")]
    let vram_string = vram.2;
    #[cfg(not(feature = "vram"))]
    let vram_string = "".to_owned();
    let c = HwCodecConfig {
        ram_encode: Encoder::available_encoders(ctx, Some(vram_string)),
        ram_decode: Decoder::available_decoders(),
        #[cfg(feature = "vram")]
        vram_encode: vram.0,
        #[cfg(feature = "vram")]
        vram_decode: vram.1,
        signature: hwcodec::common::get_gpu_signature() ^ 0x534F_4C55_0004,
    };
    log::debug!("{c:?}");
    serde_json::to_string(&c).unwrap_or_default()
}

#[cfg(any(windows, target_os = "macos"))]
const GPU_SIGNATURE_SALT: u64 = 0x534F_4C55_0004;

#[cfg(not(any(target_os = "android", target_os = "ios")))]
static CHECK_IN_PROGRESS: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

#[cfg(not(any(target_os = "android", target_os = "ios")))]
lazy_static::lazy_static! {
    static ref LAST_CHECK_TRIGGERED: std::sync::Mutex<Option<std::time::Instant>> =
        std::sync::Mutex::new(None);
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn spawn_check_process(force: bool) -> bool {
    if !enable_hwcodec_option() {
        return false;
    }
    if !force && HwCodecConfig::already_set() {
        return false;
    }
    {
        let mut last = LAST_CHECK_TRIGGERED.lock().unwrap();
        let now = std::time::Instant::now();
        if let Some(prev) = *last {
            if now.saturating_duration_since(prev) < std::time::Duration::from_secs(15) {
                return false;
            }
        }
        if CHECK_IN_PROGRESS
            .compare_exchange(
                false,
                true,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            )
            .is_err()
        {
            return false;
        }
        *last = Some(now);
    }

    use hbb_common::allow_err;
    std::thread::spawn(move || {
        struct ResetGuard;
        impl Drop for ResetGuard {
            fn drop(&mut self) {
                CHECK_IN_PROGRESS.store(false, std::sync::atomic::Ordering::Release);
            }
        }
        let _guard = ResetGuard;
        if let Ok(exe) = std::env::current_exe() {
            if exe.file_name().is_some() {
                let arg = "--check-hwcodec-config";
                if let Ok(mut child) = std::process::Command::new(exe).arg(arg).spawn() {
                    #[cfg(windows)]
                    hwcodec::common::child_exit_when_parent_exit(child.id());
                    // wait up to 30 seconds, it maybe slow on windows startup for poorly performing machines
                    for _ in 0..30 {
                        std::thread::sleep(std::time::Duration::from_secs(1));
                        if let Ok(Some(_)) = child.try_wait() {
                            break;
                        }
                    }
                    allow_err!(child.kill());
                    std::thread::sleep(std::time::Duration::from_millis(30));
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            log::info!("Check hwcodec config, exit with: {status}")
                        }
                        Ok(None) => {
                            log::info!(
                                "Check hwcodec config, status not ready yet, let's really wait"
                            );
                            let res = child.wait();
                            log::info!("Check hwcodec config, wait result: {res:?}");
                        }
                        Err(e) => {
                            log::error!("Check hwcodec config, error attempting to wait: {e}")
                        }
                    }
                }
            }
        }
    });
    true
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn start_check_process() {
    let _ = spawn_check_process(false);
}

#[cfg(any(windows, target_os = "macos"))]
fn invalidate_stale_gpu_state(live_sig: u64, reason: &str) -> bool {
    let mut guard = CONFIG.lock().unwrap();
    let cached_sig = guard.as_ref().map(|c| c.signature);
    if cached_sig == Some(live_sig) {
        return false;
    }
    let had_stale_config = guard.take().is_some();
    drop(guard);
    if had_stale_config {
        *CONFIG_SET_BY_IPC.lock().unwrap() = false;
        COOLDOWN.lock().unwrap().reset_all();
        LEARNED_BITRATE_CEILINGS.lock().unwrap().clear();
        #[cfg(feature = "vram")]
        crate::vram::reset_vram_cuda_i444_unsupported();
    }
    log::info!(
        "GPU signature changed at runtime ({:?} -> {}, had_stale_config={}, reason={}); evicting stale config and re-probing hwcodec",
        cached_sig,
        live_sig,
        had_stale_config,
        reason
    );
    crate::codec::invalidate_local_hw_caps_cache();
    if had_stale_config {
        crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    }
    true
}

#[cfg(any(windows, target_os = "macos"))]
pub fn trigger_recheck_if_gpu_changed(reason: &str) -> bool {
    if !enable_hwcodec_option() {
        return false;
    }
    // Populate CONFIG from disk cache on cold start if its signature matches the live GPU.
    if CONFIG.lock().unwrap().is_none() {
        let _ = HwCodecConfig::get();
    }
    let live_sig = hwcodec::common::get_gpu_signature() ^ GPU_SIGNATURE_SALT;
    if !invalidate_stale_gpu_state(live_sig, reason) {
        return false;
    }
    spawn_check_process(true)
}

#[cfg(all(test, not(target_os = "android")))]
mod cooldown_tests {
    use super::CooldownSlot;
    use std::time::{Duration, Instant};

    #[test]
    fn cooldown_backs_off_and_auto_recovers() {
        let mut slot = CooldownSlot::default();
        let t0 = Instant::now();

        // 1st failure -> 15s cooldown
        assert_eq!(slot.record_failure(t0), Duration::from_secs(15));
        assert!(slot.is_suppressed(t0 + Duration::from_secs(14)));
        assert!(!slot.poll_recovered(t0 + Duration::from_secs(14)));
        assert!(slot.poll_recovered(t0 + Duration::from_secs(15)));
        // Recovery fires once, then slot is no longer suppressed
        assert!(!slot.poll_recovered(t0 + Duration::from_secs(16)));
        assert!(!slot.is_suppressed(t0 + Duration::from_secs(16)));

        // 2nd failure within 5 min -> 30s cooldown
        // Verify poll_recovered still fires even if is_suppressed ran first after expiry
        let t1 = t0 + Duration::from_secs(20);
        assert_eq!(slot.record_failure(t1), Duration::from_secs(30));
        assert!(slot.is_suppressed(t1 + Duration::from_secs(29)));
        assert!(!slot.is_suppressed(t1 + Duration::from_secs(30)));
        assert!(slot.poll_recovered(t1 + Duration::from_secs(30)));
        assert!(!slot.poll_recovered(t1 + Duration::from_secs(31)));

        // 3rd+ failure within 5 min -> 60s cap
        let t2 = t1 + Duration::from_secs(35);
        assert_eq!(slot.record_failure(t2), Duration::from_secs(60));
        let t3 = t2 + Duration::from_secs(65);
        assert_eq!(slot.record_failure(t3), Duration::from_secs(60));

        // After 5+ minutes without failures, backoff resets to 15s
        let t4 = t3 + Duration::from_secs(301);
        assert_eq!(slot.record_failure(t4), Duration::from_secs(15));
    }

    #[test]
    fn bitrate_stepdown_learns_gpu_ceiling_without_corrupting_on_true_fault() {
        use super::{learned_bitrate_ceiling, open_with_bitrate_stepdown, SPEC_MAX_HW_BITRATE_KBPS};

        // 1. Mid-range GPU capped at 240 Mbps: steps down, succeeds, and latches 240 Mbps.
        let key_mid = "test:mid_gpu_240m";
        assert_eq!(learned_bitrate_ceiling(key_mid), SPEC_MAX_HW_BITRATE_KBPS);
        let mut attempts = Vec::new();
        let res = open_with_bitrate_stepdown(key_mid, 800_000, |kbps| {
            attempts.push(kbps);
            if kbps <= 240_000 {
                Ok("ok")
            } else {
                Err("invalid param")
            }
        });
        assert_eq!(res, Ok(("ok", 240_000)));
        assert_eq!(attempts, vec![800_000, 400_000, 240_000]);
        assert_eq!(learned_bitrate_ceiling(key_mid), 240_000);

        // 2. Genuine GPU/driver fault (fails even at 50 Mbps): returns Err for HwCodecCooldown
        // and MUST NOT lower the previously learned ceiling.
        let key_fault = "test:high_gpu_transient_fault";
        assert_eq!(learned_bitrate_ceiling(key_fault), SPEC_MAX_HW_BITRATE_KBPS);
        let fault_res: Result<(&str, u32), &str> =
            open_with_bitrate_stepdown(key_fault, 800_000, |_| Err("gpu reset"));
        assert!(fault_res.is_err());
        assert_eq!(learned_bitrate_ceiling(key_fault), SPEC_MAX_HW_BITRATE_KBPS);
    }

    #[cfg(any(windows, target_os = "macos"))]
    #[test]
    fn gpu_signature_change_immediately_evicts_stale_hwcodec_config() {
        use super::{
            invalidate_stale_gpu_state, learned_bitrate_ceiling, record_learned_bitrate_ceiling,
            HwCodecConfig, CONFIG, CONFIG_SET_BY_IPC, COOLDOWN, SPEC_MAX_HW_BITRATE_KBPS,
        };

        let old_sig = 0x1111_2222_3333_4444;
        let new_sig = 0x5555_6666_7777_8888;
        let ceiling_key = "test:stale_gpu_evict";

        *CONFIG.lock().unwrap() = Some(HwCodecConfig {
            signature: old_sig,
            ..Default::default()
        });
        *CONFIG_SET_BY_IPC.lock().unwrap() = true;
        COOLDOWN
            .lock()
            .unwrap()
            .ram_encode
            .record_failure(Instant::now());
        record_learned_bitrate_ceiling(ceiling_key, 100_000);
        assert_eq!(learned_bitrate_ceiling(ceiling_key), 100_000);

        // Matching signature keeps config intact.
        assert!(!invalidate_stale_gpu_state(old_sig, "test_same"));
        assert!(CONFIG.lock().unwrap().is_some());
        assert!(*CONFIG_SET_BY_IPC.lock().unwrap());

        // Mismatched signature immediately evicts stale config, resets IPC flag, cooldown, and learned ceilings.
        assert!(invalidate_stale_gpu_state(new_sig, "test_switch"));
        assert!(CONFIG.lock().unwrap().is_none());
        assert!(!*CONFIG_SET_BY_IPC.lock().unwrap());
        assert!(!COOLDOWN
            .lock()
            .unwrap()
            .ram_encode
            .is_suppressed(Instant::now()));
        assert_eq!(
            learned_bitrate_ceiling(ceiling_key),
            SPEC_MAX_HW_BITRATE_KBPS
        );
    }
}
