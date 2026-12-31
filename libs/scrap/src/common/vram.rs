use std::{
    collections::{HashMap, HashSet},
    ffi::c_void,
    sync::{Arc, Mutex},
};

use crate::{
    codec::{enable_vram_option, EncoderApi, EncoderCfg},
    hwcodec::HwCodecConfig,
    AdapterDevice, CodecFormat, EncodeInput, EncodeYuvFormat, Pixfmt,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{
    anyhow::{anyhow, bail, Context},
    bytes::Bytes,
    log, ResultType,
};
pub use hwcodec::common::Driver;
pub use hwcodec::vram::{
    DecoderControlParams, DecoderTelemetry, EncoderControlParams, EncoderTelemetry,
};
use hwcodec::{
    common::{DataFormat, MAX_GOP},
    vram::{
        decode::{self, DecodeFrame, Decoder},
        encode::{self, EncodeFrame, Encoder},
        Available, DecodeContext, DynamicContext, EncodeContext, FeatureContext,
    },
};

#[cfg(test)]
mod repeat_tests;

// https://www.reddit.com/r/buildapc/comments/d2m4ny/two_graphics_cards_two_monitors/
// https://www.reddit.com/r/techsupport/comments/t2v9u6/dual_monitor_setup_with_dual_gpu/
// https://cybersided.com/two-monitors-two-gpus/
// https://learn.microsoft.com/en-us/windows/win32/api/d3d12/nf-d3d12-id3d12device-getadapterluid#remarks
lazy_static::lazy_static! {
    static ref ENOCDE_NOT_USE: Arc<Mutex<HashMap<String, bool>>> = Default::default();
    static ref FALLBACK_GDI_DISPLAYS: Arc<Mutex<HashSet<String>>> = Default::default();
    static ref ADAPTER_UMA_CACHE: Mutex<HashMap<i64, Option<bool>>> = Default::default();
}

static VRAM_CUDA_I444_UNSUPPORTED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

pub fn is_vram_cuda_i444_supported() -> bool {
    !VRAM_CUDA_I444_UNSUPPORTED.load(std::sync::atomic::Ordering::Relaxed)
}

pub fn reset_vram_cuda_i444_unsupported() {
    VRAM_CUDA_I444_UNSUPPORTED.store(false, std::sync::atomic::Ordering::Relaxed);
}

#[derive(Debug, Clone)]
pub struct VRamEncoderConfig {
    pub device: AdapterDevice,
    pub width: usize,
    pub height: usize,
    pub quality: f32,
    pub feature: FeatureContext,
    pub keyframe_interval: Option<usize>,
    /// Target capture/encode framerate (replaces legacy hardcoded 30fps).
    pub framerate: u32,
    /// Optional explicit bitrate ceiling in kbps (e.g. 25_000 = 25 Mbps).
    pub max_bitrate_kbps: Option<u32>,
    /// Whether this specific display should encode 10-bit P010 PQ HDR10.
    pub hdr10: bool,
}

pub struct VRamEncoder {
    encoder: Encoder,
    pub format: DataFormat,
    ctx: EncodeContext,
    bitrate: u32,
    framerate: u32,
    max_bitrate_kbps: Option<u32>,
    hdr10: bool,
    i444: bool,
}

impl Drop for VRamEncoder {
    fn drop(&mut self) {
        #[cfg(windows)]
        if self.hdr10 {
            crate::dxgi::hdr::unregister_hdr10_encoder();
        }
    }
}

impl EncoderApi for VRamEncoder {
    fn new(cfg: EncoderCfg, i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        match cfg {
            EncoderCfg::VRAM(config) => {
                let ceiling_key = format!(
                    "vram:{:?}:{:?}",
                    config.feature.vendor, config.feature.data_format
                );
                let hw_bitrate_ceiling = crate::hwcodec::learned_bitrate_ceiling(&ceiling_key);
                let mut bitrate = Self::bitrate(
                    config.feature.data_format,
                    config.width,
                    config.height,
                    config.quality,
                )
                .clamp(400, hw_bitrate_ceiling);
                if let Some(cap) = config.max_bitrate_kbps {
                    bitrate = bitrate.min(cap.clamp(400, hw_bitrate_ceiling));
                }
                let framerate = config.framerate.clamp(15, 480);
                let gop = config.keyframe_interval.unwrap_or(MAX_GOP as _) as i32;
                let is_cross_gpu =
                    config.device.luid != 0 && config.feature.luid != config.device.luid;
                let mut ctx = EncodeContext {
                    f: config.feature.clone(),
                    d: DynamicContext {
                        // Same-GPU zero-copy shares the capture D3D11 device; cross-GPU
                        // offload (iGPU capture -> discrete GPU encode) creates a dedicated
                        // D3D11 device on `config.feature.luid` and stages the native
                        // capture texture bit-for-bit without intermediate color conversion.
                        device: if is_cross_gpu {
                            None
                        } else {
                            Some(config.device.device)
                        },
                        width: config.width as _,
                        height: config.height as _,
                        kbitrate: bitrate as _,
                        framerate: framerate as _,
                        gop,
                    },
                };
                // HDR10 takes priority over 4:4:4 when both are enabled and the captured
                // display is actively outputting HDR (10-bit P010 PQ). For SDR 4:2:0 on
                // H.265/AV1, automatically prefer 10-bit SDR (P010 BT.709) with seamless
                // fallback to 8-bit NV12 if the GPU/driver does not support 10-bit encode.
                #[cfg(windows)]
                let can_hw_10bit_444 = i444
                    && config.feature.data_format == DataFormat::H265
                    && crate::codec::Encoder::can_hw_10bit_444();
                #[cfg(not(windows))]
                let can_hw_10bit_444 = false;

                #[cfg(windows)]
                let want_hdr10 = config.hdr10
                    && matches!(
                        config.feature.data_format,
                        DataFormat::H265 | DataFormat::AV1
                    )
                    && !crate::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                        .load(std::sync::atomic::Ordering::Relaxed);
                #[cfg(not(windows))]
                let want_hdr10 = false;

                #[cfg(windows)]
                let want_sdr10 = !want_hdr10
                    && (!i444 || can_hw_10bit_444)
                    && matches!(
                        config.feature.data_format,
                        DataFormat::H265 | DataFormat::AV1
                    )
                    && !crate::dxgi::hdr::SDR10_ENCODE_UNSUPPORTED
                        .load(std::sync::atomic::Ordering::Relaxed)
                    && crate::codec::prefer_10bit_sdr();
                #[cfg(not(windows))]
                let want_sdr10 = false;

                let (encoder_res, active_hdr10, active_sdr10) = if want_hdr10 {
                    match crate::hwcodec::open_with_bitrate_stepdown(&ceiling_key, bitrate, |kbps| {
                        let mut attempt = ctx.clone();
                        attempt.d.kbitrate = kbps as _;
                        Encoder::new_with_mode(attempt, can_hw_10bit_444, true, false)
                    }) {
                        Ok(res) => (Ok(res), true, false),
                        Err(_) => {
                            log::warn!("VRAM 10-bit HDR10 encoder unavailable; falling back to 8-bit");
                            #[cfg(windows)]
                            crate::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                                .store(true, std::sync::atomic::Ordering::Relaxed);
                            let fb_bitrate = bitrate.min(crate::hwcodec::learned_bitrate_ceiling(&ceiling_key));
                            (
                                crate::hwcodec::open_with_bitrate_stepdown(&ceiling_key, fb_bitrate, |kbps| {
                                    let mut attempt = ctx.clone();
                                    attempt.d.kbitrate = kbps as _;
                                    Encoder::new_with_mode(attempt, i444, false, false)
                                }),
                                false,
                                false,
                            )
                        }
                    }
                } else if want_sdr10 {
                    match crate::hwcodec::open_with_bitrate_stepdown(&ceiling_key, bitrate, |kbps| {
                        let mut attempt = ctx.clone();
                        attempt.d.kbitrate = kbps as _;
                        Encoder::new_with_mode(attempt, can_hw_10bit_444, false, true)
                    }) {
                        Ok(res) => (Ok(res), false, true),
                        Err(_) => {
                            log::warn!("VRAM 10-bit SDR encoder unavailable; latching unsupported and falling back to 8-bit");
                            #[cfg(windows)]
                            crate::dxgi::hdr::SDR10_ENCODE_UNSUPPORTED
                                .store(true, std::sync::atomic::Ordering::Relaxed);
                            let fb_bitrate = bitrate.min(crate::hwcodec::learned_bitrate_ceiling(&ceiling_key));
                            (
                                crate::hwcodec::open_with_bitrate_stepdown(&ceiling_key, fb_bitrate, |kbps| {
                                    let mut attempt = ctx.clone();
                                    attempt.d.kbitrate = kbps as _;
                                    Encoder::new_with_mode(attempt, i444, false, false)
                                }),
                                false,
                                false,
                            )
                        }
                    }
                } else {
                    (
                        crate::hwcodec::open_with_bitrate_stepdown(&ceiling_key, bitrate, |kbps| {
                            let mut attempt = ctx.clone();
                            attempt.d.kbitrate = kbps as _;
                            Encoder::new_with_mode(attempt, i444, false, false)
                        }),
                        false,
                        false,
                    )
                };

                let effective_i444 = if active_hdr10 || active_sdr10 {
                    can_hw_10bit_444
                } else {
                    i444
                };
                match encoder_res {
                    Ok((encoder, actual_bitrate)) => {
                        ctx.d.kbitrate = actual_bitrate as _;
                        #[cfg(windows)]
                        if active_hdr10 {
                            crate::dxgi::hdr::register_hdr10_encoder();
                        }
                        if is_cross_gpu {
                            log::info!(
                                "VRAM cross-GPU offload encoder active: capture_luid={} -> encode_luid={}, vendor={:?}, format={:?}, i444={}, hdr10={}, sdr10={}, {}x{} @ {}fps, bitrate={}kbps (cap={:?}, ceiling={}kbps)",
                                config.device.luid,
                                config.feature.luid,
                                config.feature.vendor,
                                config.feature.data_format,
                                effective_i444,
                                active_hdr10,
                                active_sdr10,
                                config.width,
                                config.height,
                                framerate,
                                actual_bitrate,
                                config.max_bitrate_kbps,
                                crate::hwcodec::learned_bitrate_ceiling(&ceiling_key)
                            );
                        } else {
                            log::info!(
                                "VRAM zero-copy encoder active: vendor={:?}, luid={}, format={:?}, i444={}, hdr10={}, sdr10={}, {}x{} @ {}fps, bitrate={}kbps (cap={:?}, ceiling={}kbps)",
                                config.feature.vendor,
                                config.feature.luid,
                                config.feature.data_format,
                                effective_i444,
                                active_hdr10,
                                active_sdr10,
                                config.width,
                                config.height,
                                framerate,
                                actual_bitrate,
                                config.max_bitrate_kbps,
                                crate::hwcodec::learned_bitrate_ceiling(&ceiling_key)
                            );
                        }
                        Ok(VRamEncoder {
                            encoder,
                            ctx,
                            format: config.feature.data_format,
                            bitrate: actual_bitrate,
                            framerate,
                            max_bitrate_kbps: config.max_bitrate_kbps,
                            hdr10: active_hdr10,
                            i444: effective_i444,
                        })
                    }
                    Err(_) => {
                        if i444 {
                            VRAM_CUDA_I444_UNSUPPORTED
                                .store(true, std::sync::atomic::Ordering::Relaxed);
                        }
                        Err(anyhow!(format!("Failed to create encoder")))
                    }
                }
            }
            _ => Err(anyhow!("encoder type mismatch")),
        }
    }

    fn encode_to_message(
        &mut self,
        frame: EncodeInput,
        ms: i64,
    ) -> ResultType<base::message_proto::VideoFrame> {
        #[cfg(all(windows, feature = "vram"))]
        let repeated = matches!(&frame, EncodeInput::Repeat);
        #[cfg(not(all(windows, feature = "vram")))]
        let repeated = false;
        let (texture, rotation) = if repeated {
            (std::ptr::null_mut(), 0)
        } else {
            frame.texture()?
        };
        if rotation != 0 {
            // to-do: support rotation
            // Both the encoder and display(w,h) information need to be changed.
            bail!("rotation not supported");
        }
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        let result = if repeated {
            self.encode_repeat(ms)
        } else {
            self.encode(texture, ms)
        };
        for frame in result.with_context(|| "Failed to encode")? {
            frames.push(EncodedVideoFrame {
                data: Bytes::from(frame.data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }
        if repeated && frames.is_empty() {
            return Ok(vf);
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
                _ => bail!("{:?} not supported", self.format),
            }
            Ok(vf)
        } else {
            Err(anyhow!("no valid frame"))
        }
    }

    fn yuvfmt(&self) -> EncodeYuvFormat {
        // useless
        EncodeYuvFormat {
            pixfmt: Pixfmt::BGRA,
            w: self.ctx.d.width as _,
            h: self.ctx.d.height as _,
            stride: Vec::new(),
            u: 0,
            v: 0,
        }
    }

    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        true
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let ceiling_key = format!(
            "vram:{:?}:{:?}",
            self.ctx.f.vendor, self.ctx.f.data_format
        );
        let hw_bitrate_ceiling = crate::hwcodec::learned_bitrate_ceiling(&ceiling_key);
        let mut bitrate = Self::bitrate(
            self.ctx.f.data_format,
            self.ctx.d.width as _,
            self.ctx.d.height as _,
            ratio,
        )
        .clamp(400, hw_bitrate_ceiling);
        if let Some(cap) = self.max_bitrate_kbps {
            bitrate = bitrate.min(cap.clamp(400, hw_bitrate_ceiling));
        }
        if bitrate > 0 {
            // Avoid hammering NVENC/AMF/QSV dynamic reconfigure on tiny 4Hz QoS tweaks,
            // which stalls the GPU encode pipeline and causes frame-pacing jitter.
            let threshold = (self.bitrate / 20).clamp(150, 1_500);
            if self.bitrate > 0 && self.bitrate.abs_diff(bitrate) < threshold {
                return Ok(());
            }
            if self.encoder.set_bitrate(bitrate as _).is_ok() {
                if self.bitrate.abs_diff(bitrate) >= 500 {
                    log::debug!(
                        "VRAM encoder bitrate updated: {} -> {} kbps (ratio={:.2})",
                        self.bitrate,
                        bitrate,
                        ratio
                    );
                }
                self.bitrate = bitrate;
            } else if bitrate > self.bitrate && self.bitrate >= 50_000 {
                crate::hwcodec::record_learned_bitrate_ceiling(&ceiling_key, self.bitrate);
            }
        }
        Ok(())
    }

    fn set_framerate(&mut self, fps: u32) -> ResultType<()> {
        let fps = fps.clamp(15, 480);
        let threshold = (self.framerate / 10).max(5);
        if self.framerate.abs_diff(fps) >= threshold {
            if self.encoder.set_framerate(fps as i32).is_ok() {
                log::info!(
                    "VRAM encoder framerate updated: {} -> {} fps",
                    self.framerate,
                    fps
                );
                self.framerate = fps;
            }
        }
        Ok(())
    }

    fn set_max_bitrate_kbps(&mut self, cap: Option<u32>) {
        self.max_bitrate_kbps = cap;
    }

    fn bitrate(&self) -> u32 {
        self.bitrate
    }

    fn supports_force_idr(&self) -> bool {
        true
    }

    fn force_idr(&mut self) -> ResultType<()> {
        self.encoder
            .force_idr()
            .map_err(|e| anyhow!("VRAM force_idr failed: {}", e))
    }

    fn apply_runtime_control(&mut self, params: &EncoderControlParams) -> ResultType<()> {
        let ceiling_key = format!(
            "vram:{:?}:{:?}",
            self.ctx.f.vendor, self.ctx.f.data_format
        );
        let hw_bitrate_ceiling = crate::hwcodec::learned_bitrate_ceiling(&ceiling_key);
        let mut clamped = params.clone();
        if let Some(kbps) = clamped.kbitrate {
            if kbps > 0 {
                let mut b = (kbps as u32).clamp(400, hw_bitrate_ceiling);
                if let Some(cap) = self.max_bitrate_kbps {
                    b = b.min(cap.clamp(400, hw_bitrate_ceiling));
                }
                clamped.kbitrate = Some(b as i32);
            }
        }
        if let Err(e) = self.encoder.set_runtime_params(&clamped) {
            if let Some(req_kbps) = clamped.kbitrate {
                if req_kbps > 0 && (req_kbps as u32) > self.bitrate && self.bitrate >= 50_000 {
                    crate::hwcodec::record_learned_bitrate_ceiling(&ceiling_key, self.bitrate);
                    clamped.kbitrate = Some(self.bitrate as i32);
                    self.encoder
                        .set_runtime_params(&clamped)
                        .map_err(|e2| anyhow!("VRAM set_runtime_params retry failed: {}", e2))?;
                } else {
                    return Err(anyhow!("VRAM set_runtime_params failed: {}", e));
                }
            } else {
                return Err(anyhow!("VRAM set_runtime_params failed: {}", e));
            }
        }
        if let Some(kbps) = clamped.kbitrate {
            if kbps > 0 {
                self.bitrate = kbps as u32;
            }
        }
        if let Some(fps) = clamped.framerate {
            if fps > 0 {
                self.framerate = fps as u32;
            }
        }
        Ok(())
    }

    fn telemetry(&self) -> Option<EncoderTelemetry> {
        self.encoder.telemetry()
    }

    fn support_changing_quality(&self) -> bool {
        true
    }

    fn latency_free(&self) -> bool {
        true
    }

    fn is_hardware(&self) -> bool {
        true
    }

    fn is_hdr10(&self) -> bool {
        self.hdr10
    }

    fn disable(&self) {
        if self.i444 {
            // Do not wipe working 4:2:0 VRAM codec config if only 4:4:4 CUDA interop failed.
            VRAM_CUDA_I444_UNSUPPORTED.store(true, std::sync::atomic::Ordering::Relaxed);
            log::warn!("Disabling VRAM 4:4:4 CUDA interop for this session while preserving 4:2:0 VRAM config");
            return;
        }
        HwCodecConfig::clear(true, true);
    }
}

impl VRamEncoder {
    pub fn try_get(device: &AdapterDevice, format: CodecFormat) -> Option<FeatureContext> {
        Self::try_get_for_display("", device, format)
    }

    /// Per-display VRAM encoder lookup: a GDI fallback or opt-out on one display
    /// (e.g. a virtual display adapter) never disables VRAM zero-copy on other
    /// physical GPU displays.
    pub fn try_get_for_display(
        display_name: &str,
        device: &AdapterDevice,
        format: CodecFormat,
    ) -> Option<FeatureContext> {
        let candidates = Self::available_for_display(display_name, format);
        let adapters = query_dxgi_adapter_vram_info();
        if let Some(selected) = select_vram_feature_with_adapter_info(
            &candidates,
            device.luid,
            &adapters,
        ) {
            if device.luid != 0 && selected.luid != device.luid {
                log::info!(
                    "display {display_name}: capture GPU (luid={}) has no local VRAM {:?} encoder -> falling back to best hardware GPU (luid={}, vendor={:?})",
                    device.luid,
                    format,
                    selected.luid,
                    selected.vendor
                );
            }
            return Some(selected);
        }
        #[cfg(any(windows, target_os = "macos"))]
        if device.luid != 0 {
            let _ = crate::hwcodec::trigger_recheck_if_gpu_changed("unknown_vram_luid");
        }
        None
    }

    pub fn available(format: CodecFormat) -> Vec<FeatureContext> {
        Self::available_for_display("", format)
    }

    pub fn available_for_display(display_name: &str, format: CodecFormat) -> Vec<FeatureContext> {
        if !crate::codec::enable_hwcodec_option() {
            return vec![];
        }
        if !display_name.is_empty() {
            let fallbacks = FALLBACK_GDI_DISPLAYS.lock().unwrap();
            if fallbacks.contains(display_name) {
                log::info!("display {display_name} is in GDI fallback; skipping VRAM for it only");
                return vec![];
            }
            let not_use = ENOCDE_NOT_USE.lock().unwrap();
            if not_use.get(display_name).copied().unwrap_or(false) {
                log::info!("display {display_name} opted out of VRAM encode; skipping for it only");
                return vec![];
            }
        }
        let data_format = match format {
            CodecFormat::H264 => DataFormat::H264,
            CodecFormat::H265 => DataFormat::H265,
            CodecFormat::AV1 => DataFormat::AV1,
            _ => return vec![],
        };
        crate::hwcodec::HwCodecConfig::get()
            .vram_encode
            .drain(..)
            .filter(|c| c.driver == Driver::FFMPEG)
            .filter(|c| c.data_format == data_format)
            .collect()
    }

    pub fn encode(
        &mut self,
        texture: *mut c_void,
        ms: i64,
    ) -> ResultType<std::vec::Drain<'_, EncodeFrame>> {
        match self.encoder.encode(texture, ms) {
            Ok(frames) => Ok(frames.drain(..)),
            Err(code) => Err(anyhow!("VRAM encode failed: {}", code)),
        }
    }

    fn encode_repeat(&mut self, ms: i64) -> ResultType<std::vec::Drain<'_, EncodeFrame>> {
        match self.encoder.encode_repeat(ms) {
            Ok(frames) => Ok(frames.drain(..)),
            Err(code) => Err(anyhow!("VRAM repeat encode failed: {}", code)),
        }
    }

    pub fn bitrate(fmt: DataFormat, width: usize, height: usize, ratio: f32) -> u32 {
        crate::hwcodec::HwRamEncoder::calc_bitrate(width, height, ratio, fmt == DataFormat::H264)
    }

    pub fn set_not_use(video_service_name: String, not_use: bool) {
        log::info!("set {video_service_name} not use vram encode to {not_use}");
        ENOCDE_NOT_USE
            .lock()
            .unwrap()
            .insert(video_service_name, not_use);
    }

    pub fn set_fallback_gdi(video_service_name: String, fallback: bool) {
        if fallback {
            FALLBACK_GDI_DISPLAYS
                .lock()
                .unwrap()
                .insert(video_service_name);
        } else {
            FALLBACK_GDI_DISPLAYS
                .lock()
                .unwrap()
                .remove(&video_service_name);
        }
    }
}

pub struct VRamDecoder {
    decoder: Decoder,
}

impl VRamDecoder {
    pub fn try_get(format: CodecFormat, luid: Option<i64>) -> Option<DecodeContext> {
        let v: Vec<_> = Self::available(format, luid);
        if v.len() > 0 {
            // prefer ffmpeg
            if let Some(ctx) = v.iter().find(|c| c.driver == Driver::FFMPEG) {
                return Some(ctx.clone());
            }
            Some(v[0].clone())
        } else {
            None
        }
    }

    pub fn available(format: CodecFormat, luid: Option<i64>) -> Vec<DecodeContext> {
        let luid = luid.unwrap_or_default();
        let data_format = match format {
            CodecFormat::H264 => DataFormat::H264,
            CodecFormat::H265 => DataFormat::H265,
            CodecFormat::AV1 => DataFormat::AV1,
            _ => return vec![],
        };
        crate::hwcodec::HwCodecConfig::get()
            .vram_decode
            .drain(..)
            .filter(|c| c.driver == Driver::FFMPEG)
            .filter(|c| c.data_format == data_format && c.luid == luid && luid != 0)
            .collect()
    }

    pub fn possible_available_without_check() -> (bool, bool) {
        if !enable_vram_option(false) {
            return (false, false);
        }
        let v = crate::hwcodec::HwCodecConfig::get().vram_decode;
        (
            v.iter()
                .any(|d| d.driver == Driver::FFMPEG && d.data_format == DataFormat::H264),
            v.iter()
                .any(|d| d.driver == Driver::FFMPEG && d.data_format == DataFormat::H265),
        )
    }

    pub fn new(format: CodecFormat, luid: Option<i64>) -> ResultType<Self> {
        let ctx = Self::try_get(format, luid).ok_or(anyhow!("Failed to get decode context"))?;
        log::info!("try create vram decoder: {ctx:?}");
        match Decoder::new(ctx) {
            Ok(decoder) => Ok(Self { decoder }),
            Err(_) => {
                HwCodecConfig::clear(true, false);
                Err(anyhow!(format!(
                    "Failed to create decoder, format: {:?}",
                    format
                )))
            }
        }
    }
    pub fn decode<'a>(&'a mut self, data: &[u8]) -> ResultType<Vec<VRamDecoderImage<'a>>> {
        match self.decoder.decode(data) {
            Ok(v) => Ok(v.iter().map(|f| VRamDecoderImage { frame: f }).collect()),
            Err(e) => Err(anyhow!(e)),
        }
    }

    pub fn flush<'a>(&'a mut self) -> ResultType<Vec<VRamDecoderImage<'a>>> {
        match self.decoder.flush() {
            Ok(v) => Ok(v.iter().map(|f| VRamDecoderImage { frame: f }).collect()),
            Err(e) => Err(anyhow!(e)),
        }
    }

    pub fn set_max_display_delay(&mut self, max_delay: u32) -> ResultType<()> {
        self.decoder
            .set_max_display_delay(max_delay)
            .map_err(|e| anyhow!("VRAM set_max_display_delay failed: {}", e))
    }

    pub fn apply_control<'a>(
        &'a mut self,
        params: &DecoderControlParams,
    ) -> ResultType<Vec<VRamDecoderImage<'a>>> {
        match self.decoder.apply_control(params) {
            Ok(v) => Ok(v.iter().map(|f| VRamDecoderImage { frame: f }).collect()),
            Err(e) => Err(anyhow!(e)),
        }
    }

    pub fn telemetry(&self) -> Option<DecoderTelemetry> {
        self.decoder.telemetry()
    }

    pub fn is_native_nvdec(&self) -> bool {
        self.decoder.is_native_nvdec()
    }

    pub fn is_native_amf(&self) -> bool {
        self.decoder.is_native_amf()
    }

    pub fn is_native_qsv(&self) -> bool {
        self.decoder.is_native_qsv()
    }

    pub fn is_native_vram(&self) -> bool {
        self.decoder.is_native_vram()
    }
}

pub struct VRamDecoderImage<'a> {
    pub frame: &'a DecodeFrame,
}

impl VRamDecoderImage<'_> {}

pub(crate) fn check_available_vram() -> (Vec<FeatureContext>, Vec<DecodeContext>, String) {
    let d = DynamicContext {
        device: None,
        width: 1280,
        height: 720,
        kbitrate: 5000,
        framerate: 60,
        gop: MAX_GOP as _,
    };
    let encoders = encode::available(d);
    let decoders = decode::available();
    let available = Available {
        e: encoders.clone(),
        d: decoders.clone(),
    };
    (
        encoders,
        decoders,
        available.serialize().unwrap_or_default(),
    )
}

const DISCRETE_GPU_MIN_VRAM_BYTES: u64 = 512 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct AdapterVramInfo {
    dedicated_vram: u64,
    is_software: bool,
    /// Authoritative D3D12 `D3D12_FEATURE_ARCHITECTURE::UMA` flag when available:
    /// `Some(true)` = integrated / UMA GPU (even when BIOS allocates 512MB-4GB+ UMA),
    /// `Some(false)` = discrete GPU, `None` = fall back to VRAM threshold heuristic.
    is_uma: Option<bool>,
}

impl AdapterVramInfo {
    fn is_discrete(&self) -> bool {
        if self.is_software {
            return false;
        }
        match self.is_uma {
            Some(is_uma) => !is_uma,
            None => self.dedicated_vram >= DISCRETE_GPU_MIN_VRAM_BYTES,
        }
    }
}

/// Select the VRAM encoder feature for a display:
/// - Always prefer same-GPU zero-copy (`e.luid == capture_luid`) whenever the
///   display's own adapter has a working hardware VRAM encoder (including
///   integrated GPUs physically wired to a laptop panel — avoids forced
///   cross-GPU readback stalls and dual-driver instability).
/// - Fallback (only when the capture adapter has no local VRAM encoder, e.g.
///   WARP/software/virtual adapter or `capture_luid == 0`): pick the best
///   available hardware GPU, preferring discrete GPUs (D3D12 `UMA == false`)
///   with the largest dedicated VRAM regardless of vendor.
fn select_vram_feature_with_adapter_info(
    candidates: &[FeatureContext],
    capture_luid: i64,
    adapters: &HashMap<i64, AdapterVramInfo>,
) -> Option<FeatureContext> {
    let pick_preferred = |mut list: Vec<&FeatureContext>| -> Option<FeatureContext> {
        if list.is_empty() {
            return None;
        }
        if let Some(ctx) = list.iter().find(|c| c.driver == Driver::FFMPEG) {
            return Some((*ctx).clone());
        }
        Some(list.remove(0).clone())
    };

    // 1. Same-GPU zero-copy path (highest priority whenever available).
    if capture_luid != 0 {
        let same_gpu: Vec<&FeatureContext> = candidates
            .iter()
            .filter(|e| e.luid == capture_luid)
            .collect();
        if let Some(selected) = pick_preferred(same_gpu) {
            return Some(selected);
        }
    }

    // 2. Fallback when capture adapter has no local VRAM encoder: select the
    //    best hardware GPU (FFMPEG -> discrete non-UMA -> largest dedicated VRAM).
    let mut ranked: Vec<(&FeatureContext, bool, u64)> = candidates
        .iter()
        .filter(|c| c.luid != 0)
        .filter_map(|c| {
            let info = adapters.get(&c.luid);
            if info.is_some_and(|i| i.is_software) {
                return None;
            }
            let is_discrete = info.map(|i| i.is_discrete()).unwrap_or(false);
            let vram = info.map(|i| i.dedicated_vram).unwrap_or(0);
            Some((c, is_discrete, vram))
        })
        .collect();
    if ranked.is_empty() {
        return None;
    }
    ranked.sort_by(|(a, a_disc, a_vram), (b, b_disc, b_vram)| {
        let a_ffmpeg = a.driver == Driver::FFMPEG;
        let b_ffmpeg = b.driver == Driver::FFMPEG;
        b_ffmpeg
            .cmp(&a_ffmpeg)
            .then_with(|| b_disc.cmp(a_disc))
            .then_with(|| b_vram.cmp(a_vram))
    });
    Some(ranked[0].0.clone())
}

#[cfg(windows)]
fn cached_adapter_is_uma(luid: i64, vendor_id: u32, dedicated_vram: u64) -> Option<bool> {
    if let Ok(cache) = ADAPTER_UMA_CACHE.lock() {
        if let Some(&cached) = cache.get(&luid) {
            return cached;
        }
    }
    let is_uma = hwcodec::common::query_adapter_is_uma(luid);
    let discrete = match is_uma {
        Some(uma) => !uma,
        None => dedicated_vram >= DISCRETE_GPU_MIN_VRAM_BYTES,
    };
    log::info!(
        "DXGI adapter classification: luid={}, vendor=0x{:04x}, dedicated_vram={}MB, uma={:?}, discrete={}",
        luid,
        vendor_id,
        dedicated_vram / (1024 * 1024),
        is_uma,
        discrete
    );
    if let Ok(mut cache) = ADAPTER_UMA_CACHE.lock() {
        cache.insert(luid, is_uma);
    }
    is_uma
}

#[cfg(windows)]
fn query_dxgi_adapter_vram_info() -> HashMap<i64, AdapterVramInfo> {
    use winapi::shared::dxgi::{
        CreateDXGIFactory1, IDXGIAdapter1, IDXGIFactory1, DXGI_ADAPTER_DESC1,
        DXGI_ADAPTER_FLAG_SOFTWARE,
    };
    use winapi::shared::winerror::{DXGI_ERROR_NOT_FOUND, SUCCEEDED};
    use winapi::Interface;

    let mut map = HashMap::new();
    unsafe {
        let mut factory: *mut IDXGIFactory1 = std::ptr::null_mut();
        if !SUCCEEDED(CreateDXGIFactory1(
            &IDXGIFactory1::uuidof(),
            &mut factory as *mut _ as *mut *mut winapi::ctypes::c_void,
        )) || factory.is_null()
        {
            return map;
        }
        let mut i = 0u32;
        loop {
            let mut adapter: *mut IDXGIAdapter1 = std::ptr::null_mut();
            let hr = (*factory).EnumAdapters1(i, &mut adapter);
            if hr == DXGI_ERROR_NOT_FOUND || !SUCCEEDED(hr) || adapter.is_null() {
                break;
            }
            let mut desc: DXGI_ADAPTER_DESC1 = std::mem::zeroed();
            if SUCCEEDED((*adapter).GetDesc1(&mut desc)) {
                let luid = ((desc.AdapterLuid.HighPart as i64) << 32)
                    | (desc.AdapterLuid.LowPart as i64);
                let is_software = desc.VendorId == 0x1414
                    || (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0
                    || !hwcodec::common::is_physical_render_adapter(luid);
                let dedicated_vram = desc.DedicatedVideoMemory as u64;
                let is_uma = if is_software {
                    None
                } else {
                    cached_adapter_is_uma(luid, desc.VendorId, dedicated_vram)
                };
                map.insert(
                    luid,
                    AdapterVramInfo {
                        dedicated_vram,
                        is_software,
                        is_uma,
                    },
                );
            }
            (*adapter).Release();
            i += 1;
        }
        (*factory).Release();
    }
    map
}

#[cfg(not(windows))]
fn query_dxgi_adapter_vram_info() -> HashMap<i64, AdapterVramInfo> {
    HashMap::new()
}

#[cfg(test)]
mod cross_gpu_selection_tests {
    use super::*;

    fn make_feature(luid: i64, vendor: Driver) -> FeatureContext {
        FeatureContext {
            driver: Driver::FFMPEG,
            vendor,
            data_format: DataFormat::H265,
            luid,
        }
    }

    #[test]
    fn discrete_capture_stays_zero_copy_even_with_larger_secondary_dgpu() {
        let cap_luid = 100;
        let other_dgpu = 200;
        let candidates = vec![
            make_feature(cap_luid, Driver::AMF),
            make_feature(other_dgpu, Driver::NV),
        ];
        let mut adapters = HashMap::new();
        adapters.insert(
            cap_luid,
            AdapterVramInfo {
                dedicated_vram: 8 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(false),
            },
        );
        adapters.insert(
            other_dgpu,
            AdapterVramInfo {
                dedicated_vram: 24 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(false),
            },
        );
        let selected = select_vram_feature_with_adapter_info(&candidates, cap_luid, &adapters)
            .expect("should select encoder");
        assert_eq!(selected.luid, cap_luid);
    }

    #[test]
    fn igpu_only_host_stays_zero_copy() {
        let igpu = 100;
        let candidates = vec![make_feature(igpu, Driver::AMF)];
        let mut adapters = HashMap::new();
        adapters.insert(
            igpu,
            AdapterVramInfo {
                dedicated_vram: 4 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(true),
            },
        );
        let selected = select_vram_feature_with_adapter_info(&candidates, igpu, &adapters)
            .expect("should select igpu encoder");
        assert_eq!(selected.luid, igpu);
    }

    #[test]
    fn igpu_with_local_encoder_stays_zero_copy_even_with_discrete_gpu() {
        // Physical panel wired to an iGPU stays same-GPU zero-copy when the iGPU
        // has a working hardware encoder, avoiding forced cross-GPU copies.
        let igpu = 64500;
        let nv_dgpu = 51337311;
        let mut adapters = HashMap::new();
        adapters.insert(
            igpu,
            AdapterVramInfo {
                dedicated_vram: 4 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(true),
            },
        );
        adapters.insert(
            nv_dgpu,
            AdapterVramInfo {
                dedicated_vram: 8 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(false),
            },
        );
        let candidates = vec![
            make_feature(igpu, Driver::AMF),
            make_feature(nv_dgpu, Driver::NV),
        ];
        let selected = select_vram_feature_with_adapter_info(&candidates, igpu, &adapters)
            .expect("should keep same-GPU zero-copy on iGPU");
        assert_eq!(selected.luid, igpu);
    }

    #[test]
    fn capture_without_local_encoder_picks_best_discrete_gpu_vendor_agnostically() {
        let sw_capture = 999;
        let igpu = 100;
        let amd_dgpu = 200;
        let intel_arc_dgpu = 300;
        let nv_dgpu = 400;
        let warp = 500;

        // Case 1: Software/virtual capture adapter with 4GB UMA iGPU + 8GB NV dGPU -> picks NV dGPU
        let mut adapters = HashMap::new();
        adapters.insert(
            igpu,
            AdapterVramInfo {
                dedicated_vram: 4 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(true),
            },
        );
        adapters.insert(
            nv_dgpu,
            AdapterVramInfo {
                dedicated_vram: 8 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(false),
            },
        );
        adapters.insert(
            warp,
            AdapterVramInfo {
                dedicated_vram: 16 * 1024 * 1024 * 1024,
                is_software: true,
                is_uma: Some(false),
            },
        );
        let candidates = vec![
            make_feature(igpu, Driver::AMF),
            make_feature(warp, Driver::MFX),
            make_feature(nv_dgpu, Driver::NV),
        ];
        let selected = select_vram_feature_with_adapter_info(&candidates, sw_capture, &adapters)
            .expect("should fallback to nv dgpu");
        assert_eq!(selected.luid, nv_dgpu);

        // Case 2: No local encoder + Intel iGPU + AMD discrete GPU -> picks AMD discrete GPU
        let mut adapters2 = HashMap::new();
        adapters2.insert(
            igpu,
            AdapterVramInfo {
                dedicated_vram: 128 * 1024 * 1024,
                is_software: false,
                is_uma: Some(true),
            },
        );
        adapters2.insert(
            amd_dgpu,
            AdapterVramInfo {
                dedicated_vram: 12 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(false),
            },
        );
        let candidates2 = vec![
            make_feature(igpu, Driver::MFX),
            make_feature(amd_dgpu, Driver::AMF),
        ];
        let selected2 = select_vram_feature_with_adapter_info(&candidates2, 0, &adapters2)
            .expect("should fallback to amd dgpu");
        assert_eq!(selected2.luid, amd_dgpu);

        // Case 3: No local encoder + AMD iGPU + Intel Arc discrete GPU -> picks Intel Arc
        let mut adapters3 = HashMap::new();
        adapters3.insert(
            igpu,
            AdapterVramInfo {
                dedicated_vram: 256 * 1024 * 1024,
                is_software: false,
                is_uma: Some(true),
            },
        );
        adapters3.insert(
            intel_arc_dgpu,
            AdapterVramInfo {
                dedicated_vram: 16 * 1024 * 1024 * 1024,
                is_software: false,
                is_uma: Some(false),
            },
        );
        let candidates3 = vec![
            make_feature(igpu, Driver::AMF),
            make_feature(intel_arc_dgpu, Driver::MFX),
        ];
        let selected3 = select_vram_feature_with_adapter_info(&candidates3, sw_capture, &adapters3)
            .expect("should fallback to intel arc dgpu");
        assert_eq!(selected3.luid, intel_arc_dgpu);
    }
}
