use std::{
    collections::HashMap,
    ops::{Deref, DerefMut},
    sync::{Arc, Mutex},
    time::Instant,
};

#[cfg(feature = "hwcodec")]
use crate::hwcodec::*;
#[cfg(any(feature = "vram", feature = "hwcodec"))]
pub use hwcodec::control::{EncoderControlParams, EncoderTelemetry};
#[cfg(feature = "mediacodec")]
use crate::mediacodec::{MediaCodecDecoder, H264_DECODER_SUPPORT, H265_DECODER_SUPPORT};
#[cfg(feature = "vram")]
use crate::vram::*;
use crate::{
    aom::{self, AomDecoder, AomEncoder, AomEncoderConfig},
    common::GoogleImage,
    vpxcodec::{self, VpxDecoder, VpxDecoderConfig, VpxEncoder, VpxEncoderConfig, VpxVideoCodecId},
    CodecFormat, EncodeInput, EncodeYuvFormat, ImageRgb, ImageTexture,
};

use base::message_proto::{
    supported_decoding::PreferCodec, video_frame, Chroma, CodecAbility, EncodedVideoFrames,
    SupportedDecoding, SupportedEncoding, VideoFrame,
};
#[cfg(any(
    feature = "hwcodec",
    feature = "mediacodec",
    feature = "vram",
    target_os = "windows"
))]
use hbb_common::config::option2bool;
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::{Config, PeerConfig},
    lazy_static, log,
    sysinfo::System,
    ResultType,
};

lazy_static::lazy_static! {
    static ref PEER_DECODINGS: Arc<Mutex<HashMap<i32, SupportedDecoding>>> = Default::default();
    static ref ENCODE_CODEC_FORMAT: Arc<Mutex<CodecFormat>> = Arc::new(Mutex::new(CodecFormat::VP9));
    static ref THREAD_LOG_TIME: Arc<Mutex<Option<Instant>>> = Arc::new(Mutex::new(None));
    static ref USABLE_ENCODING: Arc<Mutex<Option<SupportedEncoding>>> = Arc::new(Mutex::new(None));
}

pub const ENCODE_NEED_SWITCH: &'static str = "ENCODE_NEED_SWITCH";
pub const DECODE_NEED_IDR_KEYFRAME: &'static str = "DECODE_NEED_IDR_KEYFRAME";

/// Viewer-requested explicit SDR color depth override (`OPTION_ALLOW_8BIT_FALLBACK_FIELD == 2`
/// forces 8-bit `NV12` SDR; `1` or unset enables default 10-bit SDR negotiation when supported
/// by the active codec and hardware encoder). HDR10 remains 10-bit whenever HDR10 is active.
pub static ALLOW_8BIT_FALLBACK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

#[inline]
pub fn allow_8bit_fallback() -> bool {
    ALLOW_8BIT_FALLBACK.load(std::sync::atomic::Ordering::Relaxed)
}

#[inline]
pub fn set_allow_8bit_fallback(force_8bit: bool) {
    ALLOW_8BIT_FALLBACK.store(force_8bit, std::sync::atomic::Ordering::Relaxed);
}

/// Returns `true` when 10-bit SDR is enabled (default), or `false` when the user
/// explicitly switched SDR output to 8-bit.
#[inline]
pub fn prefer_10bit_sdr() -> bool {
    !allow_8bit_fallback()
}

/// Active streaming scene policy synced from viewer (`OPTION_SCENE_POLICY_FIELD`).
/// Governs 4:4:4 software fallback and HDR10 vs 4:4:4 conflict resolution on the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum CodecScenePolicy {
    /// 办公 (Office): disallows SW 4:4:4; 4:4:4 wins over HDR10 only when HW 4:4:4 is available.
    Office = 1,
    /// 电影 / 均衡 (Cinema / Balanced, default): disallows SW 4:4:4; HDR10 wins over 4:4:4.
    Cinema = 2,
    /// 剪辑 (Editing): color accuracy first — allows VP9 4:4:4 SW fallback, 4:4:4 wins over HDR10.
    Editing = 3,
    /// 游戏 (Gaming): latency & HDR10 first — disallows SW 4:4:4, HDR10 wins over 4:4:4.
    Gaming = 4,
}

impl CodecScenePolicy {
    #[inline]
    pub fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::Office,
            3 => Self::Editing,
            4 => Self::Gaming,
            _ => Self::Cinema,
        }
    }

    /// Whether this scene permits falling back to software VP9 4:4:4 when HW 4:4:4 is unavailable.
    #[inline]
    pub fn allows_sw_i444(self) -> bool {
        matches!(self, Self::Editing)
    }

    /// Whether 4:4:4 takes precedence over HDR10 when 10-bit 4:4:4 coexistence is unavailable.
    #[inline]
    pub fn prioritize_i444_over_hdr10(self, has_hw_i444: bool) -> bool {
        match self {
            Self::Editing => true,
            Self::Office => has_hw_i444,
            Self::Cinema | Self::Gaming => false,
        }
    }
}

static CODEC_SCENE_POLICY: std::sync::atomic::AtomicU8 =
    std::sync::atomic::AtomicU8::new(CodecScenePolicy::Cinema as u8);

#[inline]
pub fn scene_policy() -> CodecScenePolicy {
    CodecScenePolicy::from_u8(CODEC_SCENE_POLICY.load(std::sync::atomic::Ordering::Relaxed))
}

#[inline]
pub fn set_scene_policy(policy: CodecScenePolicy) {
    CODEC_SCENE_POLICY.store(policy as u8, std::sync::atomic::Ordering::Relaxed);
}

#[derive(Debug, Clone)]
pub enum EncoderCfg {
    VPX(VpxEncoderConfig),
    AOM(AomEncoderConfig),
    #[cfg(feature = "hwcodec")]
    HWRAM(HwRamEncoderConfig),
    #[cfg(feature = "vram")]
    VRAM(VRamEncoderConfig),
}

#[cfg(target_os = "macos")]
pub type AsyncVideoFrameSink = Box<dyn Fn(VideoFrame, u32, Instant) + Send + Sync>;

pub trait EncoderApi {
    fn new(cfg: EncoderCfg, i444: bool) -> ResultType<Self>
    where
        Self: Sized;

    fn encode_to_message(&mut self, frame: EncodeInput, ms: i64) -> ResultType<VideoFrame>;

    fn yuvfmt(&self) -> EncodeYuvFormat;

    #[cfg(any(feature = "vram", target_os = "macos"))]
    fn input_texture(&self) -> bool {
        false
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()>;

    fn set_framerate(&mut self, _fps: u32) -> ResultType<()> {
        Ok(())
    }

    fn set_max_bitrate_kbps(&mut self, _cap: Option<u32>) {}

    fn bitrate(&self) -> u32;

    /// Whether this encoder supports hot in-place IDR generation via `force_idr()`
    /// without tearing down and recreating the encoder session.
    fn supports_force_idr(&self) -> bool {
        false
    }

    /// Request an immediate IDR keyframe on the next encoded frame (reserved for SLNP / pacing).
    fn force_idr(&mut self) -> ResultType<()> {
        Ok(())
    }

    /// Atomically apply runtime encoder control parameters (Solunar-Phase 2.0 / SLNP).
    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    fn apply_runtime_control(&mut self, _params: &EncoderControlParams) -> ResultType<()> {
        Ok(())
    }

    /// Query hardware encoder telemetry snapshot (Solunar-Phase 2.0 / SLNP).
    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    fn telemetry(&self) -> Option<EncoderTelemetry> {
        None
    }

    fn support_changing_quality(&self) -> bool;

    fn latency_free(&self) -> bool;

    fn is_hardware(&self) -> bool;

    fn is_hdr10(&self) -> bool {
        false
    }

    #[cfg(target_os = "macos")]
    fn set_async_frame_sink(&mut self, _sink: AsyncVideoFrameSink) -> bool {
        false
    }

    #[cfg(target_os = "macos")]
    fn is_async_push(&self) -> bool {
        false
    }

    fn disable(&self);
}

pub struct Encoder {
    pub codec: Box<dyn EncoderApi>,
}

impl Deref for Encoder {
    type Target = Box<dyn EncoderApi>;

    fn deref(&self) -> &Self::Target {
        &self.codec
    }
}

impl DerefMut for Encoder {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.codec
    }
}

pub struct Decoder {
    vp8: Option<VpxDecoder>,
    vp9: Option<VpxDecoder>,
    av1: Option<AomDecoder>,
    #[cfg(feature = "hwcodec")]
    av1_ram: Option<HwRamDecoder>,
    #[cfg(feature = "hwcodec")]
    h264_ram: Option<HwRamDecoder>,
    #[cfg(feature = "hwcodec")]
    h265_ram: Option<HwRamDecoder>,
    #[cfg(feature = "vram")]
    av1_vram: Option<VRamDecoder>,
    #[cfg(feature = "vram")]
    h264_vram: Option<VRamDecoder>,
    #[cfg(feature = "vram")]
    h265_vram: Option<VRamDecoder>,
    #[cfg(feature = "mediacodec")]
    h264_media_codec: MediaCodecDecoder,
    #[cfg(feature = "mediacodec")]
    h265_media_codec: MediaCodecDecoder,
    format: CodecFormat,
    valid: bool,
    #[cfg(feature = "hwcodec")]
    i420: Vec<u8>,
    awaiting_idr_until: Option<Instant>,
    last_idr_request: Option<Instant>,
    vram_consecutive_errors: u32,
    hwram_consecutive_errors: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HwRamErrorAction {
    /// Keep the active hardware decoder alive and request an IDR keyframe.
    RequestIdr,
    /// Recreate a fresh hardware decoder session and request an IDR keyframe.
    RecreateHwAndRequestIdr,
    /// Consecutive keyframe failures exceeded threshold; allow software fallback.
    FallbackSoft,
}

fn decide_hwram_error_action(
    err_str: &str,
    awaiting_idr: bool,
    has_keyframe: bool,
    consecutive_keyframe_errors: u32,
) -> HwRamErrorAction {
    // HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC (-2): missing reference frame.
    // Always stay on hardware and request an IDR keyframe.
    if err_str == "-2" {
        return HwRamErrorAction::RequestIdr;
    }
    // Never drop to software while awaiting IDR or on a mid-GOP P-frame error.
    if awaiting_idr && !has_keyframe {
        return HwRamErrorAction::RequestIdr;
    }
    if !has_keyframe {
        return HwRamErrorAction::RequestIdr;
    }
    if consecutive_keyframe_errors < 3 {
        HwRamErrorAction::RecreateHwAndRequestIdr
    } else {
        HwRamErrorAction::FallbackSoft
    }
}

#[derive(Debug, Clone)]
pub enum EncodingUpdate {
    Update(i32, SupportedDecoding),
    Remove(i32),
    NewOnlyVP9(i32),
    Check,
}

impl Encoder {
    pub fn new(config: EncoderCfg, i444: bool) -> ResultType<Encoder> {
        log::info!("new encoder: {config:?}, i444: {i444}");
        match config {
            EncoderCfg::VPX(_) => Ok(Encoder {
                codec: Box::new(VpxEncoder::new(config, i444)?),
            }),
            EncoderCfg::AOM(_) => Ok(Encoder {
                codec: Box::new(AomEncoder::new(config, i444)?),
            }),

            #[cfg(feature = "hwcodec")]
            EncoderCfg::HWRAM(_) => match HwRamEncoder::new(config.clone(), i444) {
                Ok(hw) => Ok(Encoder {
                    codec: Box::new(hw),
                }),
                Err(e) if i444 => {
                    log::warn!("HWRAM 4:4:4 encoder failed: {e:?}; stepping down to hardware 4:2:0 without SW fallback");
                    match HwRamEncoder::new(config, false) {
                        Ok(hw) => Ok(Encoder {
                            codec: Box::new(hw),
                        }),
                        Err(e2) => {
                            log::error!("HWRAM 4:2:0 step-down encoder also failed: {e2:?}, clear config");
                            #[cfg(any(windows, target_os = "macos"))]
                            let _ = crate::hwcodec::trigger_recheck_if_gpu_changed(
                                "hwram_encoder_create_failed",
                            );
                            HwCodecConfig::clear(false, true);
                            *ENCODE_CODEC_FORMAT.lock().unwrap() = CodecFormat::VP9;
                            Err(e2)
                        }
                    }
                }
                Err(e) => {
                    log::error!("new hw encoder failed: {e:?}, clear config");
                    #[cfg(any(windows, target_os = "macos"))]
                    let _ = crate::hwcodec::trigger_recheck_if_gpu_changed(
                        "hwram_encoder_create_failed",
                    );
                    HwCodecConfig::clear(false, true);
                    *ENCODE_CODEC_FORMAT.lock().unwrap() = CodecFormat::VP9;
                    Err(e)
                }
            },
            #[cfg(feature = "vram")]
            EncoderCfg::VRAM(_) => match VRamEncoder::new(config.clone(), i444) {
                Ok(tex) => Ok(Encoder {
                    codec: Box::new(tex),
                }),
                Err(e) if i444 => {
                    log::warn!("VRAM 4:4:4 encoder failed: {e:?}; stepping down to hardware 4:2:0 without SW fallback");
                    match VRamEncoder::new(config, false) {
                        Ok(tex) => Ok(Encoder {
                            codec: Box::new(tex),
                        }),
                        Err(e2) => {
                            log::error!("VRAM 4:2:0 step-down encoder also failed: {e2:?}, clear config");
                            #[cfg(any(windows, target_os = "macos"))]
                            let _ = crate::hwcodec::trigger_recheck_if_gpu_changed(
                                "vram_encoder_create_failed",
                            );
                            HwCodecConfig::clear(true, true);
                            *ENCODE_CODEC_FORMAT.lock().unwrap() = CodecFormat::VP9;
                            Err(e2)
                        }
                    }
                }
                Err(e) => {
                    log::error!("new vram encoder failed: {e:?}, clear config");
                    #[cfg(any(windows, target_os = "macos"))]
                    let _ = crate::hwcodec::trigger_recheck_if_gpu_changed(
                        "vram_encoder_create_failed",
                    );
                    HwCodecConfig::clear(true, true);
                    *ENCODE_CODEC_FORMAT.lock().unwrap() = CodecFormat::VP9;
                    Err(e)
                }
            },
        }
    }

    pub fn update(update: EncodingUpdate) {
        log::info!("update:{:?}", update);
        let mut decodings = PEER_DECODINGS.lock().unwrap();
        match update {
            EncodingUpdate::Update(id, decoding) => {
                decodings.insert(id, decoding);
            }
            EncodingUpdate::Remove(id) => {
                decodings.remove(&id);
            }
            EncodingUpdate::NewOnlyVP9(id) => {
                decodings.insert(
                    id,
                    SupportedDecoding {
                        ability_vp9: 1,
                        ..Default::default()
                    },
                );
            }
            EncodingUpdate::Check => {}
        }

        let vp8_useable = decodings.len() > 0 && decodings.iter().all(|(_, s)| s.ability_vp8 > 0);
        let av1_useable = decodings.len() > 0
            && decodings.iter().all(|(_, s)| s.ability_av1 > 0)
            && !disable_av1();
        let _all_support_h264_decoding =
            decodings.len() > 0 && decodings.iter().all(|(_, s)| s.ability_h264 > 0);
        let _all_support_h265_decoding =
            decodings.len() > 0 && decodings.iter().all(|(_, s)| s.ability_h265 > 0);
        #[allow(unused_mut)]
        let mut av1vram_encoding = false;
        #[allow(unused_mut)]
        let mut h264vram_encoding = false;
        #[allow(unused_mut)]
        let mut h265vram_encoding = false;
        #[cfg(feature = "vram")]
        if enable_vram_option(true) {
            if av1_useable {
                if VRamEncoder::available(CodecFormat::AV1).len() > 0 {
                    av1vram_encoding = true;
                }
            }
            if _all_support_h264_decoding {
                if VRamEncoder::available(CodecFormat::H264).len() > 0 {
                    h264vram_encoding = true;
                }
            }
            if _all_support_h265_decoding {
                if VRamEncoder::available(CodecFormat::H265).len() > 0 {
                    h265vram_encoding = true;
                }
            }
        }
        #[allow(unused_mut)]
        let mut h264hw_encoding: Option<String> = None;
        #[allow(unused_mut)]
        let mut h265hw_encoding: Option<String> = None;
        #[cfg(feature = "hwcodec")]
        if enable_hwcodec_option() {
            if _all_support_h264_decoding {
                h264hw_encoding =
                    HwRamEncoder::try_get(CodecFormat::H264).map_or(None, |c| Some(c.name));
            }
            if _all_support_h265_decoding {
                h265hw_encoding =
                    HwRamEncoder::try_get(CodecFormat::H265).map_or(None, |c| Some(c.name));
            }
        }
        let h264_useable =
            _all_support_h264_decoding && (h264vram_encoding || h264hw_encoding.is_some());
        let h265_useable =
            _all_support_h265_decoding && (h265vram_encoding || h265hw_encoding.is_some());
        let mut format = ENCODE_CODEC_FORMAT.lock().unwrap();
        let preferences: Vec<_> = decodings
            .iter()
            .filter(|(_, s)| {
                s.prefer == PreferCodec::VP9.into()
                    || s.prefer == PreferCodec::VP8.into() && vp8_useable
                    || s.prefer == PreferCodec::AV1.into() && av1_useable
                    || s.prefer == PreferCodec::H264.into() && h264_useable
                    || s.prefer == PreferCodec::H265.into() && h265_useable
            })
            .map(|(_, s)| s.prefer)
            .collect();
        *USABLE_ENCODING.lock().unwrap() = Some(SupportedEncoding {
            vp8: vp8_useable,
            av1: av1_useable,
            h264: h264_useable,
            h265: h265_useable,
            ..Default::default()
        });
        // find the most frequent preference
        let mut counts = Vec::new();
        for pref in &preferences {
            match counts.iter_mut().find(|(p, _)| p == pref) {
                Some((_, count)) => *count += 1,
                None => counts.push((pref.clone(), 1)),
            }
        }
        let max_count = counts.iter().map(|(_, count)| *count).max().unwrap_or(0);
        let (most_frequent, _) = counts
            .into_iter()
            .find(|(_, count)| *count == max_count)
            .unwrap_or((PreferCodec::Auto.into(), 0));
        let preference = most_frequent.enum_value_or(PreferCodec::Auto);

        // auto: h265 > h264 > av1/vp9/vp8
        let av1_test = Config::get_option(base::config::keys::OPTION_AV1_TEST) != "N";
        let mut auto_codec = if av1_useable && (av1vram_encoding || av1_test) {
            CodecFormat::AV1
        } else {
            CodecFormat::VP9
        };
        if h264_useable {
            auto_codec = CodecFormat::H264;
        }
        if h265_useable {
            auto_codec = CodecFormat::H265;
        }
        if auto_codec == CodecFormat::VP9 || auto_codec == CodecFormat::AV1 {
            let mut system = System::new();
            system.refresh_memory();
            if vp8_useable && system.total_memory() <= 4 * 1024 * 1024 * 1024 {
                // 4 Gb
                auto_codec = CodecFormat::VP8
            }
        }

        *format = match preference {
            PreferCodec::VP8 => CodecFormat::VP8,
            PreferCodec::VP9 => CodecFormat::VP9,
            PreferCodec::AV1 => CodecFormat::AV1,
            PreferCodec::H264 => {
                if h264vram_encoding || h264hw_encoding.is_some() {
                    CodecFormat::H264
                } else {
                    auto_codec
                }
            }
            PreferCodec::H265 => {
                if h265vram_encoding || h265hw_encoding.is_some() {
                    CodecFormat::H265
                } else {
                    auto_codec
                }
            }
            PreferCodec::Auto => auto_codec,
        };
        // Per-scene 4:4:4 & HDR10 negotiation matrix:
        // - Editing: color accuracy first; allows VP9 4:4:4 SW fallback when HW 4:4:4
        //   is unavailable, and prioritizes 4:4:4 over HDR10 when 10-bit 4:4:4 cannot coexist.
        // - Office: disallows SW 4:4:4; 4:4:4 wins over HDR10 only when HW 4:4:4 is available.
        // - Cinema / Gaming: disallows SW 4:4:4; HDR10 wins over 4:4:4 when non-coexisting.
        let policy = scene_policy();
        let all_prefer_i444 = !decodings.is_empty()
            && decodings
                .iter()
                .all(|(_, s)| s.prefer_chroma == Chroma::I444.into());
        let host_enc = Self::supported_encoding();
        let host_i444 = host_enc.i444.as_ref();
        let peer_supports_hw_444 = |s: &SupportedDecoding, codec_flag: bool| -> bool {
            if (s.hw_caps_mask & HW_CAP_PROBED) != 0 {
                codec_flag && (s.hw_caps_mask & (HW_CAP_I444_8BIT | HW_CAP_I444_10BIT)) != 0
            } else {
                codec_flag
            }
        };
        let h265_i444 = h265_useable
            && host_i444.map(|a| a.h265).unwrap_or(false)
            && decodings
                .iter()
                .all(|(_, s)| peer_supports_hw_444(s, s.i444.h265));
        let h264_i444 = h264_useable
            && host_i444.map(|a| a.h264).unwrap_or(false)
            && decodings
                .iter()
                .all(|(_, s)| peer_supports_hw_444(s, s.i444.h264));
        let has_hw_i444 = h265_i444 || h264_i444;
        let can_hw_hdr10_444 = h265_i444
            && (host_enc.hw_caps_mask & HW_CAP_I444_10BIT) != 0
            && decodings.iter().all(|(_, s)| {
                (s.hw_caps_mask & HW_CAP_PROBED) != 0 && (s.hw_caps_mask & HW_CAP_I444_10BIT) != 0
            });
        let hdr10_active_conflict =
            Self::hdr10_prioritized() && matches!(*format, CodecFormat::H265 | CodecFormat::AV1);
        let hdr10_wins = hdr10_active_conflict
            && !can_hw_hdr10_444
            && !policy.prioritize_i444_over_hdr10(has_hw_i444);
        if all_prefer_i444 && !hdr10_wins {
            let current_supports_hw_i444 = match *format {
                CodecFormat::H265 => h265_i444,
                CodecFormat::H264 => h264_i444,
                _ => false,
            };
            if !current_supports_hw_i444 {
                if h265_i444 {
                    log::info!(
                        "i444 requested (scene={:?}): switching negotiated codec {:?} -> H265 (HW I444, hdr10_coexist={})",
                        policy,
                        *format,
                        can_hw_hdr10_444
                    );
                    *format = CodecFormat::H265;
                } else if h264_i444 {
                    log::info!(
                        "i444 requested (scene={:?}): switching negotiated codec {:?} -> H264 (HW I444)",
                        policy,
                        *format
                    );
                    *format = CodecFormat::H264;
                } else if policy.allows_sw_i444()
                    && decodings.iter().all(|(_, s)| s.i444.vp9)
                {
                    log::info!(
                        "i444 requested (scene={:?}, HW 4:4:4 unavailable): switching negotiated codec {:?} -> VP9 (SW 4:4:4 color-accurate)",
                        policy,
                        *format
                    );
                    *format = CodecFormat::VP9;
                } else {
                    log::info!(
                        "i444 requested (scene={:?}), HW 4:4:4 unavailable and SW 4:4:4 disallowed; keeping HW {:?} (4:2:0)",
                        policy,
                        *format
                    );
                }
            } else {
                log::info!(
                    "i444 requested (scene={:?}): keeping negotiated codec {:?} (HW I444, hdr10_coexist={})",
                    policy,
                    *format,
                    can_hw_hdr10_444
                );
            }
        } else if all_prefer_i444 && hdr10_wins {
            log::info!(
                "HDR10 prioritized over 4:4:4 (scene={:?}, 10-bit 4:4:4 coexistence unavailable): keeping {:?} HDR10 4:2:0",
                policy,
                *format
            );
        }
        if decodings.len() > 0 {
            log::info!(
                "usable: vp8={vp8_useable}, av1={av1_useable}, h264={h264_useable}, h265={h265_useable}",
            );
            log::info!(
                "connection count: {}, used preference: {:?}, encoder: {:?}",
                decodings.len(),
                preference,
                *format
            )
        }
    }

    #[inline]
    pub fn negotiated_codec() -> CodecFormat {
        ENCODE_CODEC_FORMAT.lock().unwrap().clone()
    }

    pub fn supported_encoding() -> SupportedEncoding {
        let (enc_mask, _) = local_hw_caps_masks();
        let probed_hw_444 = (enc_mask & (HW_CAP_I444_8BIT | HW_CAP_I444_10BIT)) != 0;
        #[allow(unused_mut)]
        let mut encoding = SupportedEncoding {
            vp8: true,
            av1: !disable_av1(),
            i444: Some(CodecAbility {
                vp9: true,
                av1: true,
                ..Default::default()
            })
            .into(),
            hw_caps_mask: enc_mask,
            ..Default::default()
        };
        #[cfg(feature = "hwcodec")]
        if enable_hwcodec_option() {
            let h264_hw = HwRamEncoder::try_get(CodecFormat::H264);
            let h265_hw = HwRamEncoder::try_get(CodecFormat::H265);
            encoding.h264 |= h264_hw.is_some();
            encoding.h265 |= h265_hw.is_some();
            if let Some(i444) = encoding.i444.as_mut() {
                if h265_hw.is_some() && probed_hw_444 {
                    i444.h265 = true;
                }
                if h264_hw.is_some() && (enc_mask & HW_CAP_I444_8BIT) != 0 && !cfg!(target_os = "macos") {
                    i444.h264 = true;
                }
            }
        }
        #[cfg(feature = "vram")]
        if enable_vram_option(true) {
            let vram_av1 = VRamEncoder::available(CodecFormat::AV1);
            let vram_h264 = VRamEncoder::available(CodecFormat::H264);
            let vram_h265 = VRamEncoder::available(CodecFormat::H265);
            encoding.av1 |= !vram_av1.is_empty();
            encoding.h264 |= !vram_h264.is_empty();
            encoding.h265 |= !vram_h265.is_empty();
            if let Some(i444) = encoding.i444.as_mut() {
                if !vram_h265.is_empty() && probed_hw_444 {
                    i444.h265 = true;
                }
                if !vram_h264.is_empty() && (enc_mask & HW_CAP_I444_8BIT) != 0 {
                    i444.h264 = true;
                }
            }
        }
        encoding
    }

    pub fn usable_encoding() -> Option<SupportedEncoding> {
        USABLE_ENCODING.lock().unwrap().clone()
    }

    pub fn set_fallback(config: &EncoderCfg) {
        let format = match config {
            EncoderCfg::VPX(vpx) => match vpx.codec {
                VpxVideoCodecId::VP8 => CodecFormat::VP8,
                VpxVideoCodecId::VP9 => CodecFormat::VP9,
            },
            EncoderCfg::AOM(_) => CodecFormat::AV1,
            #[cfg(feature = "hwcodec")]
            EncoderCfg::HWRAM(hw) => {
                let name = hw.name.to_lowercase();
                if name.contains("vp8") {
                    CodecFormat::VP8
                } else if name.contains("vp9") {
                    CodecFormat::VP9
                } else if name.contains("av1") {
                    CodecFormat::AV1
                } else if name.contains("h264") {
                    CodecFormat::H264
                } else {
                    CodecFormat::H265
                }
            }
            #[cfg(feature = "vram")]
            EncoderCfg::VRAM(vram) => match vram.feature.data_format {
                hwcodec::common::DataFormat::H264 => CodecFormat::H264,
                hwcodec::common::DataFormat::H265 => CodecFormat::H265,
                hwcodec::common::DataFormat::AV1 => CodecFormat::AV1,
                _ => {
                    log::error!(
                        "should not reach here, vram not support {:?}",
                        vram.feature.data_format
                    );
                    return;
                }
            },
        };
        let current = ENCODE_CODEC_FORMAT.lock().unwrap().clone();
        if current != format {
            log::info!("codec fallback: {:?} -> {:?}", current, format);
            *ENCODE_CODEC_FORMAT.lock().unwrap() = format;
        }
    }

    pub fn hdr10_prioritized() -> bool {
        #[cfg(windows)]
        {
            crate::dxgi::hdr::HDR10_REQUESTED.load(std::sync::atomic::Ordering::Relaxed)
                && !crate::dxgi::hdr::HDR10_ENCODE_UNSUPPORTED
                    .load(std::sync::atomic::Ordering::Relaxed)
                && crate::dxgi::hdr::probe_primary_display_hdr().0
        }
        #[cfg(target_os = "macos")]
        {
            crate::quartz::HDR10_REQUESTED.load(std::sync::atomic::Ordering::Relaxed)
                && crate::quartz::VIEWER_HDR_CAPABLE.load(std::sync::atomic::Ordering::Relaxed)
                && crate::quartz::HOST_DISPLAY_HDR_ACTIVE.load(std::sync::atomic::Ordering::Relaxed)
                && !crate::quartz::HDR10_ENCODE_UNSUPPORTED
                    .load(std::sync::atomic::Ordering::Relaxed)
        }
        #[cfg(not(any(windows, target_os = "macos")))]
        {
            false
        }
    }

    pub fn prefer_i444() -> bool {
        let decodings = PEER_DECODINGS.lock().unwrap().clone();
        !decodings.is_empty()
            && decodings
                .iter()
                .all(|d| d.1.prefer_chroma == Chroma::I444.into())
    }

    /// Single source of truth for whether the local host supports hardware 4:4:4
    /// encoding for `format`, derived directly from `local_hw_caps_masks()`.
    pub fn host_supports_hw_i444(format: CodecFormat) -> bool {
        let (enc_mask, _) = local_hw_caps_masks();
        match format {
            CodecFormat::H265 => (enc_mask & (HW_CAP_I444_8BIT | HW_CAP_I444_10BIT)) != 0,
            CodecFormat::H264 => {
                (enc_mask & HW_CAP_I444_8BIT) != 0 && !cfg!(target_os = "macos")
            }
            _ => false,
        }
    }

    pub fn can_hw_10bit_444() -> bool {
        let (enc_mask, _) = local_hw_caps_masks();
        if (enc_mask & HW_CAP_I444_10BIT) == 0 {
            return false;
        }
        let decodings = PEER_DECODINGS.lock().unwrap().clone();
        !decodings.is_empty()
            && decodings.iter().all(|(_, s)| {
                (s.hw_caps_mask & HW_CAP_PROBED) != 0 && (s.hw_caps_mask & HW_CAP_I444_10BIT) != 0
            })
    }

    pub fn use_i444(config: &EncoderCfg) -> bool {
        let decodings = PEER_DECODINGS.lock().unwrap().clone();
        if decodings.is_empty() {
            return false;
        }
        let prefer_i444 = decodings
            .iter()
            .all(|d| d.1.prefer_chroma == Chroma::I444.into());
        if !prefer_i444 {
            return false;
        }
        let (enc_mask, _) = local_hw_caps_masks();
        let host_hw_444 = (enc_mask & (HW_CAP_I444_8BIT | HW_CAP_I444_10BIT)) != 0;
        let all_peers_hw_444 = |is_hevc: bool| -> bool {
            decodings.iter().all(|(_, s)| {
                let codec_ok = if is_hevc { s.i444.h265 } else { s.i444.h264 };
                if (s.hw_caps_mask & HW_CAP_PROBED) != 0 {
                    codec_ok && (s.hw_caps_mask & (HW_CAP_I444_8BIT | HW_CAP_I444_10BIT)) != 0
                } else {
                    codec_ok
                }
            })
        };
        match config {
            EncoderCfg::VPX(vpx) => match vpx.codec {
                VpxVideoCodecId::VP8 => false,
                VpxVideoCodecId::VP9 => decodings.iter().all(|d| d.1.i444.vp9),
            },
            EncoderCfg::AOM(_) => decodings.iter().all(|d| d.1.i444.av1),
            #[cfg(feature = "hwcodec")]
            EncoderCfg::HWRAM(cfg) => {
                let name_lc = cfg.name.to_lowercase();
                let is_hevc = name_lc.contains("hevc") || name_lc.contains("265");
                let is_h264 = name_lc.contains("264");
                if is_hevc {
                    host_hw_444 && all_peers_hw_444(true)
                } else if is_h264 {
                    (enc_mask & HW_CAP_I444_8BIT) != 0
                        && !cfg!(target_os = "macos")
                        && all_peers_hw_444(false)
                } else {
                    false
                }
            }
            #[cfg(feature = "vram")]
            EncoderCfg::VRAM(cfg) => match cfg.feature.data_format {
                hwcodec::common::DataFormat::H265 => host_hw_444 && all_peers_hw_444(true),
                hwcodec::common::DataFormat::H264 => {
                    (enc_mask & HW_CAP_I444_8BIT) != 0 && all_peers_hw_444(false)
                }
                _ => false,
            },
        }
    }
}

impl Decoder {
    pub fn supported_decodings(
        id_for_perfer: Option<&str>,
        _use_texture_render: bool,
        _luid: Option<i64>,
        mark_unsupported: &Vec<CodecFormat>,
    ) -> SupportedDecoding {
        let (prefer, prefer_chroma) = Self::preference(id_for_perfer);
        let (_, dec_mask) = local_hw_caps_masks();
        let probed_dec_444 = (dec_mask & (HW_CAP_I444_8BIT | HW_CAP_I444_10BIT)) != 0;

        #[allow(unused_mut)]
        let mut decoding = SupportedDecoding {
            ability_vp8: 1,
            ability_vp9: 1,
            ability_av1: if disable_av1() { 0 } else { 1 },
            i444: Some(CodecAbility {
                vp9: true,
                av1: true,
                ..Default::default()
            })
            .into(),
            prefer: prefer.into(),
            prefer_chroma: prefer_chroma.into(),
            hw_caps_mask: dec_mask,
            ..Default::default()
        };
        #[cfg(feature = "hwcodec")]
        {
            let has_av1_dec = HwRamDecoder::try_get(CodecFormat::AV1).is_some();
            let has_h264_dec = HwRamDecoder::try_get(CodecFormat::H264).is_some();
            let has_h265_dec = HwRamDecoder::try_get(CodecFormat::H265).is_some();
            if has_av1_dec {
                decoding.ability_av1 |= 1;
            }
            decoding.ability_h264 |= if has_h264_dec { 1 } else { 0 };
            decoding.ability_h265 |= if has_h265_dec { 1 } else { 0 };
            if let Some(i444) = decoding.i444.as_mut() {
                if (dec_mask & HW_CAP_PROBED) != 0 {
                    i444.h265 |= has_h265_dec && probed_dec_444;
                    i444.h264 |= has_h264_dec && (dec_mask & HW_CAP_I444_8BIT) != 0 && !cfg!(target_os = "macos");
                } else {
                    i444.h264 |= has_h264_dec;
                    i444.h265 |= has_h265_dec;
                }
            }
        }
        #[cfg(feature = "vram")]
        if enable_vram_option(false) && _use_texture_render {
            if VRamDecoder::available(CodecFormat::AV1, _luid).len() > 0 {
                decoding.ability_av1 |= 1;
            }
            decoding.ability_h264 |= if VRamDecoder::available(CodecFormat::H264, _luid).len() > 0 {
                1
            } else {
                0
            };
            let has_vram_h264 = VRamDecoder::available(CodecFormat::H264, _luid).len() > 0;
            let has_vram_h265 = VRamDecoder::available(CodecFormat::H265, _luid).len() > 0;
            decoding.ability_h265 |= if has_vram_h265 { 1 } else { 0 };
            if let Some(i444) = decoding.i444.as_mut() {
                if (dec_mask & HW_CAP_PROBED) != 0 {
                    i444.h265 |= has_vram_h265 && probed_dec_444;
                    i444.h264 |= has_vram_h264 && (dec_mask & HW_CAP_I444_8BIT) != 0;
                }
            }
        }
        #[cfg(feature = "mediacodec")]
        if enable_hwcodec_option() {
            decoding.ability_h264 =
                if H264_DECODER_SUPPORT.load(std::sync::atomic::Ordering::SeqCst) {
                    1
                } else {
                    0
                };
            decoding.ability_h265 =
                if H265_DECODER_SUPPORT.load(std::sync::atomic::Ordering::SeqCst) {
                    1
                } else {
                    0
                };
        }
        for unsupported in mark_unsupported {
            match unsupported {
                CodecFormat::VP8 => decoding.ability_vp8 = 0,
                CodecFormat::VP9 => decoding.ability_vp9 = 0,
                CodecFormat::AV1 => decoding.ability_av1 = 0,
                CodecFormat::H264 => decoding.ability_h264 = 0,
                CodecFormat::H265 => decoding.ability_h265 = 0,
                _ => {}
            }
        }
        decoding
    }

    pub fn new(format: CodecFormat, _luid: Option<i64>) -> Decoder {
        log::info!("try create new decoder, format: {format:?}, _luid: {_luid:?}");
        let (mut vp8, mut vp9, mut av1) = (None, None, None);
        #[cfg(feature = "hwcodec")]
        let (mut av1_ram, mut h264_ram, mut h265_ram) = (None, None, None);
        #[cfg(feature = "vram")]
        let (mut av1_vram, mut h264_vram, mut h265_vram) = (None, None, None);
        #[cfg(feature = "mediacodec")]
        let (mut h264_media_codec, mut h265_media_codec) = (None, None);
        let mut valid = false;

        match format {
            CodecFormat::VP8 => {
                match VpxDecoder::new(VpxDecoderConfig {
                    codec: VpxVideoCodecId::VP8,
                }) {
                    Ok(v) => vp8 = Some(v),
                    Err(e) => log::error!("create VP8 decoder failed: {}", e),
                }
                valid = vp8.is_some();
            }
            CodecFormat::VP9 => {
                match VpxDecoder::new(VpxDecoderConfig {
                    codec: VpxVideoCodecId::VP9,
                }) {
                    Ok(v) => vp9 = Some(v),
                    Err(e) => log::error!("create VP9 decoder failed: {}", e),
                }
                valid = vp9.is_some();
            }
            CodecFormat::AV1 => {
                #[cfg(feature = "vram")]
                if !valid && enable_vram_option(false) && _luid.clone().unwrap_or_default() != 0 {
                    match VRamDecoder::new(format, _luid) {
                        Ok(v) => {
                            log::info!("AV1 VRAM hardware decoder active (native zero-copy)");
                            av1_vram = Some(v);
                        }
                        Err(e) => log::warn!(
                            "create AV1 vram decoder failed, falling back to RAM/AomDecoder: {}",
                            e
                        ),
                    }
                    valid = av1_vram.is_some();
                }
                #[cfg(feature = "hwcodec")]
                if !valid && enable_hwcodec_option() && HwRamDecoder::try_get(format).is_some() {
                    match HwRamDecoder::new(format) {
                        Ok(v) => {
                            log::info!("AV1 hardware decoder active (VideoToolbox/FFmpeg)");
                            av1_ram = Some(v);
                        }
                        Err(e) => log::warn!(
                            "create AV1 hardware decoder failed, falling back to AomDecoder: {}",
                            e
                        ),
                    }
                }
                if !valid {
                    match AomDecoder::new() {
                        Ok(v) => av1 = Some(v),
                        Err(e) => log::error!("create AV1 decoder failed: {}", e),
                    }
                    #[cfg(feature = "hwcodec")]
                    {
                        valid = av1_ram.is_some() || av1.is_some();
                    }
                    #[cfg(not(feature = "hwcodec"))]
                    {
                        valid = av1.is_some();
                    }
                }
            }
            CodecFormat::H264 => {
                #[cfg(feature = "vram")]
                if !valid && enable_vram_option(false) && _luid.clone().unwrap_or_default() != 0 {
                    match VRamDecoder::new(format, _luid) {
                        Ok(v) => h264_vram = Some(v),
                        Err(e) => log::error!("create H264 vram decoder failed: {}", e),
                    }
                    valid = h264_vram.is_some();
                }
                #[cfg(feature = "hwcodec")]
                if !valid {
                    match HwRamDecoder::new(format) {
                        Ok(v) => h264_ram = Some(v),
                        Err(e) => log::error!("create H264 ram decoder failed: {}", e),
                    }
                    valid = h264_ram.is_some();
                }
                #[cfg(feature = "mediacodec")]
                if !valid && enable_hwcodec_option() {
                    h264_media_codec = MediaCodecDecoder::new(format);
                    if h264_media_codec.is_none() {
                        log::error!("create H264 media codec decoder failed");
                    }
                    valid = h264_media_codec.is_some();
                }
            }
            CodecFormat::H265 => {
                #[cfg(feature = "vram")]
                if !valid && enable_vram_option(false) && _luid.clone().unwrap_or_default() != 0 {
                    match VRamDecoder::new(format, _luid) {
                        Ok(v) => h265_vram = Some(v),
                        Err(e) => log::error!("create H265 vram decoder failed: {}", e),
                    }
                    valid = h265_vram.is_some();
                }
                #[cfg(feature = "hwcodec")]
                if !valid {
                    match HwRamDecoder::new(format) {
                        Ok(v) => h265_ram = Some(v),
                        Err(e) => log::error!("create H265 ram decoder failed: {}", e),
                    }
                    valid = h265_ram.is_some();
                }
                #[cfg(feature = "mediacodec")]
                if !valid && enable_hwcodec_option() {
                    h265_media_codec = MediaCodecDecoder::new(format);
                    if h265_media_codec.is_none() {
                        log::error!("create H265 media codec decoder failed");
                    }
                    valid = h265_media_codec.is_some();
                }
            }
            CodecFormat::Unknown => {
                log::error!("unknown codec format, cannot create decoder");
            }
        }
        if !valid {
            log::error!("failed to create {format:?} decoder");
        } else {
            log::info!("create {format:?} decoder success");
        }
        Decoder {
            vp8,
            vp9,
            av1,
            #[cfg(feature = "hwcodec")]
            av1_ram,
            #[cfg(feature = "hwcodec")]
            h264_ram,
            #[cfg(feature = "hwcodec")]
            h265_ram,
            #[cfg(feature = "vram")]
            av1_vram,
            #[cfg(feature = "vram")]
            h264_vram,
            #[cfg(feature = "vram")]
            h265_vram,
            #[cfg(feature = "mediacodec")]
            h264_media_codec,
            #[cfg(feature = "mediacodec")]
            h265_media_codec,
            format,
            valid,
            #[cfg(feature = "hwcodec")]
            i420: vec![],
            awaiting_idr_until: None,
            last_idr_request: None,
            vram_consecutive_errors: 0,
            hwram_consecutive_errors: 0,
        }
    }

    pub fn format(&self) -> CodecFormat {
        self.format
    }

    pub fn valid(&self) -> bool {
        self.valid
    }

    /// Query active VRAM hardware decoder telemetry (reserved for SLNP / pacing).
    #[cfg(feature = "vram")]
    pub fn vram_telemetry(&self) -> Option<DecoderTelemetry> {
        match self.format {
            CodecFormat::AV1 => self.av1_vram.as_ref().and_then(|d| d.telemetry()),
            CodecFormat::H264 => self.h264_vram.as_ref().and_then(|d| d.telemetry()),
            CodecFormat::H265 => self.h265_vram.as_ref().and_then(|d| d.telemetry()),
            _ => None,
        }
    }

    /// Configure maximum display delay on the active VRAM decoder (reserved for SLNP / pacing).
    #[cfg(feature = "vram")]
    pub fn set_vram_max_display_delay(&mut self, max_delay: u32) -> ResultType<()> {
        match self.format {
            CodecFormat::AV1 => {
                if let Some(d) = self.av1_vram.as_mut() {
                    d.set_max_display_delay(max_delay)?;
                }
            }
            CodecFormat::H264 => {
                if let Some(d) = self.h264_vram.as_mut() {
                    d.set_max_display_delay(max_delay)?;
                }
            }
            CodecFormat::H265 => {
                if let Some(d) = self.h265_vram.as_mut() {
                    d.set_max_display_delay(max_delay)?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// Whether the active VRAM decoder is running on the native NVDEC zero-copy backend.
    #[cfg(feature = "vram")]
    pub fn is_native_nvdec(&self) -> bool {
        match self.format {
            CodecFormat::AV1 => self.av1_vram.as_ref().map(|d| d.is_native_nvdec()).unwrap_or(false),
            CodecFormat::H264 => self.h264_vram.as_ref().map(|d| d.is_native_nvdec()).unwrap_or(false),
            CodecFormat::H265 => self.h265_vram.as_ref().map(|d| d.is_native_nvdec()).unwrap_or(false),
            _ => false,
        }
    }

    /// Whether the active VRAM decoder is running on any vendor-native zero-copy backend
    /// (NVDEC / AMF / QSV, without FFmpeg on the hot path).
    #[cfg(feature = "vram")]
    pub fn is_native_vram(&self) -> bool {
        match self.format {
            CodecFormat::AV1 => self.av1_vram.as_ref().map(|d| d.is_native_vram()).unwrap_or(false),
            CodecFormat::H264 => self.h264_vram.as_ref().map(|d| d.is_native_vram()).unwrap_or(false),
            CodecFormat::H265 => self.h265_vram.as_ref().map(|d| d.is_native_vram()).unwrap_or(false),
            _ => false,
        }
    }

    /// Flush buffered frames from the active VRAM decoder (reserved for SLNP / pacing).
    #[cfg(feature = "vram")]
    pub fn vram_flush(&mut self) -> ResultType<()> {
        match self.format {
            CodecFormat::AV1 => {
                if let Some(d) = self.av1_vram.as_mut() {
                    let _ = d.flush()?;
                }
            }
            CodecFormat::H264 => {
                if let Some(d) = self.h264_vram.as_mut() {
                    let _ = d.flush()?;
                }
            }
            CodecFormat::H265 => {
                if let Some(d) = self.h265_vram.as_mut() {
                    let _ = d.flush()?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// Apply runtime decoder control parameters on the active VRAM decoder (reserved for SLNP / pacing).
    #[cfg(feature = "vram")]
    pub fn apply_vram_control(&mut self, params: &crate::vram::DecoderControlParams) -> ResultType<()> {
        match self.format {
            CodecFormat::AV1 => {
                if let Some(d) = self.av1_vram.as_mut() {
                    let _ = d.apply_control(params)?;
                }
            }
            CodecFormat::H264 => {
                if let Some(d) = self.h264_vram.as_mut() {
                    let _ = d.apply_control(params)?;
                }
            }
            CodecFormat::H265 => {
                if let Some(d) = self.h265_vram.as_mut() {
                    let _ = d.apply_control(params)?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    pub fn is_awaiting_idr(&self) -> bool {
        self.awaiting_idr_until
            .map(|deadline| Instant::now() < deadline)
            .unwrap_or(false)
    }

    fn mark_awaiting_idr(&mut self, window_ms: u64) {
        self.awaiting_idr_until = Some(Instant::now() + std::time::Duration::from_millis(window_ms));
    }

    fn clear_awaiting_idr(&mut self) {
        self.awaiting_idr_until = None;
        self.last_idr_request = None;
        self.vram_consecutive_errors = 0;
        self.hwram_consecutive_errors = 0;
    }

    fn request_idr_throttled(&mut self, min_interval_ms: u64, reason: String) -> ResultType<bool> {
        let now = Instant::now();
        let should_request = self
            .last_idr_request
            .map(|t| now.duration_since(t) >= std::time::Duration::from_millis(min_interval_ms))
            .unwrap_or(true);
        if should_request {
            self.last_idr_request = Some(now);
            Err(anyhow!("{DECODE_NEED_IDR_KEYFRAME}: {reason}"))
        } else {
            Ok(false)
        }
    }

    // rgb [in/out] fmt and stride must be set in ImageRgb
    pub fn handle_video_frame(
        &mut self,
        frame: &video_frame::Union,
        rgb: &mut ImageRgb,
        _texture: &mut ImageTexture,
        _pixelbuffer: &mut bool,
        chroma: &mut Option<Chroma>,
    ) -> ResultType<bool> {
        match frame {
            video_frame::Union::Vp8s(vp8s) => {
                if let Some(vp8) = &mut self.vp8 {
                    Decoder::handle_vpxs_video_frame(vp8, vp8s, rgb, chroma)
                } else {
                    bail!("vp8 decoder not available");
                }
            }
            video_frame::Union::Vp9s(vp9s) => {
                if let Some(vp9) = &mut self.vp9 {
                    Decoder::handle_vpxs_video_frame(vp9, vp9s, rgb, chroma)
                } else {
                    bail!("vp9 decoder not available");
                }
            }
            video_frame::Union::Av1s(av1s) => {
                #[allow(unused_mut)]
                let mut fell_back_from_vram = false;
                let has_keyframe = av1s.frames.iter().any(|f| f.key);
                #[cfg(feature = "vram")]
                if let Some(decoder) = &mut self.av1_vram {
                    *chroma = Some(Chroma::I420);
                    match Decoder::handle_vram_video_frame(decoder, av1s, _texture) {
                        Ok(true) => {
                            *_pixelbuffer = false;
                            self.clear_awaiting_idr();
                            return Ok(true);
                        }
                        Ok(false) => {
                            *_pixelbuffer = false;
                            return Ok(false);
                        }
                        Err(e) => {
                            let err_str = e.to_string();
                            if err_str == "-2" {
                                log::warn!(
                                    "AV1 VRAM missing reference ({}), keeping VRAM decoder and requesting IDR",
                                    err_str
                                );
                                self.mark_awaiting_idr(1500);
                                return self.request_idr_throttled(
                                    250,
                                    format!("AV1 VRAM missing ref ({err_str})"),
                                );
                            }
                            if self.is_awaiting_idr() && !has_keyframe {
                                return self.request_idr_throttled(
                                    300,
                                    format!("AV1 VRAM awaiting IDR ({err_str})"),
                                );
                            }
                            self.vram_consecutive_errors =
                                self.vram_consecutive_errors.saturating_add(1);
                            if !has_keyframe && self.vram_consecutive_errors < 3 {
                                log::warn!(
                                    "AV1 VRAM transient decode error #{} ({}), requesting IDR before fallback",
                                    self.vram_consecutive_errors,
                                    err_str
                                );
                                self.mark_awaiting_idr(1500);
                                return self.request_idr_throttled(
                                    250,
                                    format!("AV1 VRAM transient error ({err_str})"),
                                );
                            }
                            log::warn!(
                                "AV1 VRAM decode failed ({}), falling back to RAM/AomDecoder",
                                err_str
                            );
                            self.av1_vram = None;
                            self.vram_consecutive_errors = 0;
                            fell_back_from_vram = true;
                            self.mark_awaiting_idr(1500);
                            #[cfg(feature = "hwcodec")]
                            if self.av1_ram.is_none()
                                && enable_hwcodec_option()
                                && HwRamDecoder::try_get(CodecFormat::AV1).is_some()
                            {
                                self.av1_ram = HwRamDecoder::new(CodecFormat::AV1).ok();
                            }
                            if self.av1.is_none() {
                                self.av1 = AomDecoder::new().ok();
                            }
                        }
                    }
                }
                #[cfg(feature = "hwcodec")]
                if self.av1_ram.is_some() {
                    let was_hw = self.av1_ram.as_ref().map(|d| d.is_hw()).unwrap_or(false);
                    let waiting_for_idr =
                        fell_back_from_vram || (self.is_awaiting_idr() && !has_keyframe);
                    let res = Decoder::handle_hwram_video_frame(
                        self.av1_ram.as_mut().unwrap(),
                        av1s,
                        rgb,
                        _texture,
                        _pixelbuffer,
                        &mut self.i420,
                        chroma,
                    );
                    match res {
                        Ok(true) => {
                            if chroma.is_none() {
                                *chroma = Some(Chroma::I420);
                            }
                            self.clear_awaiting_idr();
                            return Ok(true);
                        }
                        Ok(false) if waiting_for_idr => {
                            return self.request_idr_throttled(
                                300,
                                "AV1 HW RAM awaiting IDR keyframe".to_owned(),
                            );
                        }
                        Ok(false) => return Ok(false),
                        Err(_) if waiting_for_idr => {
                            return self.request_idr_throttled(
                                300,
                                "AV1 HW RAM awaiting IDR keyframe".to_owned(),
                            );
                        }
                        Err(e) if was_hw => {
                            let err_str = e.to_string();
                            let next_kf_err = if has_keyframe && err_str != "-2" {
                                self.hwram_consecutive_errors =
                                    self.hwram_consecutive_errors.saturating_add(1);
                                self.hwram_consecutive_errors
                            } else {
                                self.hwram_consecutive_errors
                            };
                            match decide_hwram_error_action(
                                &err_str,
                                waiting_for_idr,
                                has_keyframe,
                                next_kf_err,
                            ) {
                                HwRamErrorAction::RequestIdr => {
                                    log::warn!(
                                        "AV1 hardware decode transient error ({}), keeping HW decoder and requesting IDR",
                                        err_str
                                    );
                                    self.mark_awaiting_idr(1500);
                                    return self.request_idr_throttled(
                                        250,
                                        format!("AV1 HW RAM transient error ({err_str})"),
                                    );
                                }
                                HwRamErrorAction::RecreateHwAndRequestIdr => {
                                    log::warn!(
                                        "AV1 hardware keyframe decode failed #{} ({}), recreating HW decoder before SW fallback",
                                        next_kf_err,
                                        err_str
                                    );
                                    if let Ok(recreated) = HwRamDecoder::new(CodecFormat::AV1) {
                                        if recreated.is_hw() {
                                            self.av1_ram = Some(recreated);
                                            if let Ok(true) = Decoder::handle_hwram_video_frame(
                                                self.av1_ram.as_mut().unwrap(),
                                                av1s,
                                                rgb,
                                                _texture,
                                                _pixelbuffer,
                                                &mut self.i420,
                                                chroma,
                                            ) {
                                                if chroma.is_none() {
                                                    *chroma = Some(Chroma::I420);
                                                }
                                                self.clear_awaiting_idr();
                                                return Ok(true);
                                            }
                                            self.mark_awaiting_idr(1500);
                                            return self.request_idr_throttled(
                                                250,
                                                format!("AV1 HW RAM recreated, awaiting IDR ({err_str})"),
                                            );
                                        }
                                    }
                                    log::warn!(
                                        "AV1 hardware decoder recreate failed ({}), falling back to AomDecoder",
                                        err_str
                                    );
                                    self.av1_ram = None;
                                    self.hwram_consecutive_errors = 0;
                                    self.mark_awaiting_idr(1500);
                                    if self.av1.is_none() {
                                        self.av1 = AomDecoder::new().ok();
                                    }
                                }
                                HwRamErrorAction::FallbackSoft => {
                                    log::warn!(
                                        "AV1 hardware decode failed {} consecutive keyframes ({}), falling back to AomDecoder",
                                        next_kf_err,
                                        err_str
                                    );
                                    self.av1_ram = None;
                                    self.hwram_consecutive_errors = 0;
                                    self.mark_awaiting_idr(1500);
                                    if self.av1.is_none() {
                                        self.av1 = AomDecoder::new().ok();
                                    }
                                }
                            }
                        }
                        Err(e) => {
                            log::warn!(
                                "AV1 RAM decode failed ({}), falling back to AomDecoder",
                                e
                            );
                            self.av1_ram = None;
                            self.hwram_consecutive_errors = 0;
                            if self.av1.is_none() {
                                self.av1 = AomDecoder::new().ok();
                            }
                        }
                    }
                }
                if let Some(av1) = &mut self.av1 {
                    Decoder::handle_av1s_video_frame(av1, av1s, rgb, chroma)
                } else {
                    bail!("av1 decoder not available");
                }
            }
            #[cfg(any(feature = "hwcodec", feature = "vram"))]
            video_frame::Union::H264s(h264s) => {
                *chroma = Some(Chroma::I420);
                let mut fell_back_from_vram = false;
                let has_keyframe = h264s.frames.iter().any(|f| f.key);
                #[cfg(feature = "vram")]
                if let Some(decoder) = &mut self.h264_vram {
                    match Decoder::handle_vram_video_frame(decoder, h264s, _texture) {
                        Ok(true) => {
                            *_pixelbuffer = false;
                            self.clear_awaiting_idr();
                            return Ok(true);
                        }
                        Ok(false) => {
                            *_pixelbuffer = false;
                            return Ok(false);
                        }
                        Err(e) => {
                            let err_str = e.to_string();
                            if err_str == "-2" {
                                log::warn!(
                                    "H264 VRAM missing reference ({}), keeping VRAM decoder and requesting IDR",
                                    err_str
                                );
                                self.mark_awaiting_idr(1500);
                                return self.request_idr_throttled(
                                    250,
                                    format!("H264 VRAM missing ref ({err_str})"),
                                );
                            }
                            if self.is_awaiting_idr() && !has_keyframe {
                                return self.request_idr_throttled(
                                    300,
                                    format!("H264 VRAM awaiting IDR ({err_str})"),
                                );
                            }
                            self.vram_consecutive_errors =
                                self.vram_consecutive_errors.saturating_add(1);
                            if !has_keyframe && self.vram_consecutive_errors < 3 {
                                log::warn!(
                                    "H264 VRAM transient decode error #{} ({}), requesting IDR before fallback",
                                    self.vram_consecutive_errors,
                                    err_str
                                );
                                self.mark_awaiting_idr(1500);
                                return self.request_idr_throttled(
                                    250,
                                    format!("H264 VRAM transient error ({err_str})"),
                                );
                            }
                            // D3D11VA VRAM decoder only supports NV12 (4:2:0).
                            // When the host switches to H.264 4:4:4 or keyframe decode fails,
                            // fall back seamlessly to HwRamDecoder.
                            log::warn!(
                                "H264 VRAM decode failed ({}), falling back to HwRamDecoder",
                                err_str
                            );
                            self.h264_vram = None;
                            self.vram_consecutive_errors = 0;
                            fell_back_from_vram = true;
                            self.mark_awaiting_idr(1500);
                            #[cfg(feature = "hwcodec")]
                            if self.h264_ram.is_none() {
                                self.h264_ram = HwRamDecoder::new(CodecFormat::H264).ok();
                            }
                        }
                    }
                }
                #[cfg(feature = "hwcodec")]
                if self.h264_ram.is_some() {
                    let was_hw = self.h264_ram.as_ref().map(|d| d.is_hw()).unwrap_or(false);
                    let waiting_for_idr =
                        fell_back_from_vram || (self.is_awaiting_idr() && !has_keyframe);
                    let res = Decoder::handle_hwram_video_frame(
                        self.h264_ram.as_mut().unwrap(),
                        h264s,
                        rgb,
                        _texture,
                        _pixelbuffer,
                        &mut self.i420,
                        chroma,
                    );
                    match res {
                        Ok(true) => {
                            self.clear_awaiting_idr();
                            return Ok(true);
                        }
                        Ok(false) if waiting_for_idr => {
                            return self.request_idr_throttled(
                                300,
                                "H264 RAM fallback awaiting IDR keyframe".to_owned(),
                            );
                        }
                        Ok(false) => return Ok(false),
                        Err(_) if waiting_for_idr => {
                            // Brand-new or recovering RAM decoder cannot decode queued mid-GOP
                            // P-frames before the requested IDR arrives; keep it alive.
                            return self.request_idr_throttled(
                                300,
                                "H264 RAM fallback awaiting IDR keyframe".to_owned(),
                            );
                        }
                        Err(e) if was_hw => {
                            let err_str = e.to_string();
                            let next_kf_err = if has_keyframe && err_str != "-2" {
                                self.hwram_consecutive_errors =
                                    self.hwram_consecutive_errors.saturating_add(1);
                                self.hwram_consecutive_errors
                            } else {
                                self.hwram_consecutive_errors
                            };
                            match decide_hwram_error_action(
                                &err_str,
                                waiting_for_idr,
                                has_keyframe,
                                next_kf_err,
                            ) {
                                HwRamErrorAction::RequestIdr => {
                                    log::warn!(
                                        "H264 hardware RAM transient error ({}), keeping HW decoder and requesting IDR",
                                        err_str
                                    );
                                    self.mark_awaiting_idr(1500);
                                    return self.request_idr_throttled(
                                        250,
                                        format!("H264 HW RAM transient error ({err_str})"),
                                    );
                                }
                                HwRamErrorAction::RecreateHwAndRequestIdr => {
                                    log::warn!(
                                        "H264 hardware RAM keyframe decode failed #{} ({}), recreating HW decoder before SW fallback",
                                        next_kf_err,
                                        err_str
                                    );
                                    if let Ok(recreated) = HwRamDecoder::new(CodecFormat::H264) {
                                        if recreated.is_hw() {
                                            self.h264_ram = Some(recreated);
                                            if let Ok(true) = Decoder::handle_hwram_video_frame(
                                                self.h264_ram.as_mut().unwrap(),
                                                h264s,
                                                rgb,
                                                _texture,
                                                _pixelbuffer,
                                                &mut self.i420,
                                                chroma,
                                            ) {
                                                self.clear_awaiting_idr();
                                                return Ok(true);
                                            }
                                            self.mark_awaiting_idr(1500);
                                            return self.request_idr_throttled(
                                                250,
                                                format!("H264 HW RAM recreated, awaiting IDR ({err_str})"),
                                            );
                                        }
                                    }
                                    log::warn!(
                                        "H264 hardware RAM recreate failed ({}), falling back to software FFmpeg decoder",
                                        err_str
                                    );
                                    self.hwram_consecutive_errors = 0;
                                    if let Ok(soft) = HwRamDecoder::new_soft(CodecFormat::H264) {
                                        self.h264_ram = Some(soft);
                                        self.mark_awaiting_idr(1500);
                                        return Decoder::handle_hwram_video_frame(
                                            self.h264_ram.as_mut().unwrap(),
                                            h264s,
                                            rgb,
                                            _texture,
                                            _pixelbuffer,
                                            &mut self.i420,
                                            chroma,
                                        );
                                    }
                                    return Err(e);
                                }
                                HwRamErrorAction::FallbackSoft => {
                                    log::warn!(
                                        "H264 hardware RAM decode failed {} consecutive keyframes ({}), falling back to software FFmpeg decoder",
                                        next_kf_err,
                                        err_str
                                    );
                                    self.hwram_consecutive_errors = 0;
                                    if let Ok(soft) = HwRamDecoder::new_soft(CodecFormat::H264) {
                                        self.h264_ram = Some(soft);
                                        self.mark_awaiting_idr(1500);
                                        return Decoder::handle_hwram_video_frame(
                                            self.h264_ram.as_mut().unwrap(),
                                            h264s,
                                            rgb,
                                            _texture,
                                            _pixelbuffer,
                                            &mut self.i420,
                                            chroma,
                                        );
                                    }
                                    return Err(e);
                                }
                            }
                        }
                        Err(e) => return Err(e),
                    }
                }
                Err(anyhow!("don't support h264!"))
            }
            #[cfg(any(feature = "hwcodec", feature = "vram"))]
            video_frame::Union::H265s(h265s) => {
                *chroma = Some(Chroma::I420);
                let mut fell_back_from_vram = false;
                let has_keyframe = h265s.frames.iter().any(|f| f.key);
                #[cfg(feature = "vram")]
                if let Some(decoder) = &mut self.h265_vram {
                    match Decoder::handle_vram_video_frame(decoder, h265s, _texture) {
                        Ok(true) => {
                            *_pixelbuffer = false;
                            self.clear_awaiting_idr();
                            return Ok(true);
                        }
                        Ok(false) => {
                            *_pixelbuffer = false;
                            return Ok(false);
                        }
                        Err(e) => {
                            let err_str = e.to_string();
                            if err_str == "-2" {
                                // HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC (-2): transient missing
                                // reference after display refresh or packet loss. Keep VRAM
                                // decoder alive and request an IDR keyframe instead of killing
                                // DirectDComp.
                                log::warn!(
                                    "H265 VRAM missing reference ({}), keeping VRAM decoder and requesting IDR",
                                    err_str
                                );
                                self.mark_awaiting_idr(1500);
                                return self.request_idr_throttled(
                                    250,
                                    format!("H265 VRAM missing ref ({err_str})"),
                                );
                            }
                            if self.is_awaiting_idr() && !has_keyframe {
                                return self.request_idr_throttled(
                                    300,
                                    format!("H265 VRAM awaiting IDR ({err_str})"),
                                );
                            }
                            self.vram_consecutive_errors =
                                self.vram_consecutive_errors.saturating_add(1);
                            if !has_keyframe && self.vram_consecutive_errors < 3 {
                                log::warn!(
                                    "H265 VRAM transient decode error #{} ({}), requesting IDR before fallback",
                                    self.vram_consecutive_errors,
                                    err_str
                                );
                                self.mark_awaiting_idr(1500);
                                return self.request_idr_throttled(
                                    250,
                                    format!("H265 VRAM transient error ({err_str})"),
                                );
                            }
                            // D3D11VA VRAM decoder only supports NV12/P010 (4:2:0).
                            // When the host switches to H.265 4:4:4 or keyframe decode fails,
                            // fall back seamlessly to HwRamDecoder.
                            log::warn!(
                                "H265 VRAM decode failed ({}), falling back to HwRamDecoder",
                                err_str
                            );
                            self.h265_vram = None;
                            self.vram_consecutive_errors = 0;
                            fell_back_from_vram = true;
                            self.mark_awaiting_idr(1500);
                            #[cfg(feature = "hwcodec")]
                            if self.h265_ram.is_none() {
                                self.h265_ram = HwRamDecoder::new(CodecFormat::H265).ok();
                            }
                        }
                    }
                }
                #[cfg(feature = "hwcodec")]
                if self.h265_ram.is_some() {
                    let was_hw = self.h265_ram.as_ref().map(|d| d.is_hw()).unwrap_or(false);
                    let waiting_for_idr =
                        fell_back_from_vram || (self.is_awaiting_idr() && !has_keyframe);
                    let res = Decoder::handle_hwram_video_frame(
                        self.h265_ram.as_mut().unwrap(),
                        h265s,
                        rgb,
                        _texture,
                        _pixelbuffer,
                        &mut self.i420,
                        chroma,
                    );
                    match res {
                        Ok(true) => {
                            self.clear_awaiting_idr();
                            return Ok(true);
                        }
                        Ok(false) if waiting_for_idr => {
                            return self.request_idr_throttled(
                                300,
                                "H265 RAM fallback awaiting IDR keyframe".to_owned(),
                            );
                        }
                        Ok(false) => return Ok(false),
                        Err(_) if waiting_for_idr => {
                            // Brand-new or recovering RAM decoder cannot decode queued mid-GOP
                            // P-frames before the requested IDR arrives; keep it alive.
                            return self.request_idr_throttled(
                                300,
                                "H265 RAM fallback awaiting IDR keyframe".to_owned(),
                            );
                        }
                        Err(e) if was_hw => {
                            let err_str = e.to_string();
                            let next_kf_err = if has_keyframe && err_str != "-2" {
                                self.hwram_consecutive_errors =
                                    self.hwram_consecutive_errors.saturating_add(1);
                                self.hwram_consecutive_errors
                            } else {
                                self.hwram_consecutive_errors
                            };
                            match decide_hwram_error_action(
                                &err_str,
                                waiting_for_idr,
                                has_keyframe,
                                next_kf_err,
                            ) {
                                HwRamErrorAction::RequestIdr => {
                                    log::warn!(
                                        "H265 hardware RAM transient error ({}), keeping HW decoder and requesting IDR",
                                        err_str
                                    );
                                    self.mark_awaiting_idr(1500);
                                    return self.request_idr_throttled(
                                        250,
                                        format!("H265 HW RAM transient error ({err_str})"),
                                    );
                                }
                                HwRamErrorAction::RecreateHwAndRequestIdr => {
                                    log::warn!(
                                        "H265 hardware RAM keyframe decode failed #{} ({}), recreating HW decoder before SW fallback",
                                        next_kf_err,
                                        err_str
                                    );
                                    if let Ok(recreated) = HwRamDecoder::new(CodecFormat::H265) {
                                        if recreated.is_hw() {
                                            self.h265_ram = Some(recreated);
                                            if let Ok(true) = Decoder::handle_hwram_video_frame(
                                                self.h265_ram.as_mut().unwrap(),
                                                h265s,
                                                rgb,
                                                _texture,
                                                _pixelbuffer,
                                                &mut self.i420,
                                                chroma,
                                            ) {
                                                self.clear_awaiting_idr();
                                                return Ok(true);
                                            }
                                            self.mark_awaiting_idr(1500);
                                            return self.request_idr_throttled(
                                                250,
                                                format!("H265 HW RAM recreated, awaiting IDR ({err_str})"),
                                            );
                                        }
                                    }
                                    log::warn!(
                                        "H265 hardware RAM recreate failed ({}), falling back to software FFmpeg decoder",
                                        err_str
                                    );
                                    self.hwram_consecutive_errors = 0;
                                    if let Ok(soft) = HwRamDecoder::new_soft(CodecFormat::H265) {
                                        self.h265_ram = Some(soft);
                                        self.mark_awaiting_idr(1500);
                                        return Decoder::handle_hwram_video_frame(
                                            self.h265_ram.as_mut().unwrap(),
                                            h265s,
                                            rgb,
                                            _texture,
                                            _pixelbuffer,
                                            &mut self.i420,
                                            chroma,
                                        );
                                    }
                                    return Err(e);
                                }
                                HwRamErrorAction::FallbackSoft => {
                                    log::warn!(
                                        "H265 hardware RAM decode failed {} consecutive keyframes ({}), falling back to software FFmpeg decoder",
                                        next_kf_err,
                                        err_str
                                    );
                                    self.hwram_consecutive_errors = 0;
                                    if let Ok(soft) = HwRamDecoder::new_soft(CodecFormat::H265) {
                                        self.h265_ram = Some(soft);
                                        self.mark_awaiting_idr(1500);
                                        return Decoder::handle_hwram_video_frame(
                                            self.h265_ram.as_mut().unwrap(),
                                            h265s,
                                            rgb,
                                            _texture,
                                            _pixelbuffer,
                                            &mut self.i420,
                                            chroma,
                                        );
                                    }
                                    return Err(e);
                                }
                            }
                        }
                        Err(e) => return Err(e),
                    }
                }
                Err(anyhow!("don't support h265!"))
            }
            #[cfg(feature = "mediacodec")]
            video_frame::Union::H264s(h264s) => {
                *chroma = Some(Chroma::I420);
                if let Some(decoder) = &mut self.h264_media_codec {
                    Decoder::handle_mediacodec_video_frame(decoder, h264s, rgb)
                } else {
                    Err(anyhow!("don't support h264!"))
                }
            }
            #[cfg(feature = "mediacodec")]
            video_frame::Union::H265s(h265s) => {
                *chroma = Some(Chroma::I420);
                if let Some(decoder) = &mut self.h265_media_codec {
                    Decoder::handle_mediacodec_video_frame(decoder, h265s, rgb)
                } else {
                    Err(anyhow!("don't support h265!"))
                }
            }
            _ => Err(anyhow!("unsupported video frame type!")),
        }
    }

    // rgb [in/out] fmt and stride must be set in ImageRgb
    fn handle_vpxs_video_frame(
        decoder: &mut VpxDecoder,
        vpxs: &EncodedVideoFrames,
        rgb: &mut ImageRgb,
        chroma: &mut Option<Chroma>,
    ) -> ResultType<bool> {
        let mut last_frame = vpxcodec::Image::new();
        for vpx in vpxs.frames.iter() {
            for frame in decoder.decode(&vpx.data)? {
                drop(last_frame);
                last_frame = frame;
            }
        }
        if last_frame.is_null() {
            for frame in decoder.flush()? {
                drop(last_frame);
                last_frame = frame;
            }
        }
        if last_frame.is_null() {
            Ok(false)
        } else {
            *chroma = Some(last_frame.chroma());
            last_frame.to(rgb);
            Ok(true)
        }
    }

    // rgb [in/out] fmt and stride must be set in ImageRgb
    fn handle_av1s_video_frame(
        decoder: &mut AomDecoder,
        av1s: &EncodedVideoFrames,
        rgb: &mut ImageRgb,
        chroma: &mut Option<Chroma>,
    ) -> ResultType<bool> {
        let mut last_frame = aom::Image::new();
        for av1 in av1s.frames.iter() {
            for frame in decoder.decode(&av1.data)? {
                drop(last_frame);
                last_frame = frame;
            }
        }
        for frame in decoder.flush()? {
            drop(last_frame);
            last_frame = frame;
        }
        if last_frame.is_null() {
            Ok(false)
        } else {
            *chroma = Some(last_frame.chroma());
            last_frame.to(rgb);
            Ok(true)
        }
    }

    // rgb [in/out] fmt and stride must be set in ImageRgb
    #[cfg(feature = "hwcodec")]
    fn handle_hwram_video_frame(
        decoder: &mut HwRamDecoder,
        frames: &EncodedVideoFrames,
        rgb: &mut ImageRgb,
        texture: &mut ImageTexture,
        pixelbuffer: &mut bool,
        i420: &mut Vec<u8>,
        chroma: &mut Option<Chroma>,
    ) -> ResultType<bool> {
        let mut ret = false;
        for h264 in frames.frames.iter() {
            for image in decoder.decode(&h264.data)? {
                if matches!(
                    image.pixfmt(),
                    hwcodec::ffmpeg::AVPixelFormat::AV_PIX_FMT_YUV444P
                        | hwcodec::ffmpeg::AVPixelFormat::AV_PIX_FMT_VIDEOTOOLBOX_CV_444
                ) {
                    *chroma = Some(Chroma::I444);
                }
                #[cfg(target_os = "macos")]
                if !image.cv_pixel_buffer().is_null() {
                    *texture = ImageTexture {
                        texture: image.cv_pixel_buffer(),
                        w: image.width(),
                        h: image.height(),
                    };
                    *pixelbuffer = false;
                    ret = true;
                    continue;
                }
                // TODO: just process the last frame
                if image.to_fmt(rgb, i420).is_ok() {
                    *pixelbuffer = true;
                    ret = true;
                }
            }
        }
        return Ok(ret);
    }

    #[cfg(feature = "vram")]
    fn handle_vram_video_frame(
        decoder: &mut VRamDecoder,
        frames: &EncodedVideoFrames,
        texture: &mut ImageTexture,
    ) -> ResultType<bool> {
        let mut ret = false;
        for h26x in frames.frames.iter() {
            for image in decoder.decode(&h26x.data)? {
                *texture = ImageTexture {
                    texture: image.frame.texture,
                    w: image.frame.width as _,
                    h: image.frame.height as _,
                };
                ret = true;
            }
        }
        return Ok(ret);
    }

    // rgb [in/out] fmt and stride must be set in ImageRgb
    #[cfg(feature = "mediacodec")]
    fn handle_mediacodec_video_frame(
        decoder: &mut MediaCodecDecoder,
        frames: &EncodedVideoFrames,
        rgb: &mut ImageRgb,
    ) -> ResultType<bool> {
        let mut ret = false;
        for h264 in frames.frames.iter() {
            return decoder.decode(&h264.data, rgb);
        }
        return Ok(false);
    }

    fn preference(id: Option<&str>) -> (PreferCodec, Chroma) {
        let id = id.unwrap_or_default();
        if id.is_empty() {
            return (PreferCodec::Auto, Chroma::I420);
        }
        let options = PeerConfig::load(id).options;
        let codec = options
            .get("codec-preference")
            .map_or("".to_owned(), |c| c.to_owned());
        let codec = if codec == "vp8" {
            PreferCodec::VP8
        } else if codec == "vp9" {
            PreferCodec::VP9
        } else if codec == "av1" {
            PreferCodec::AV1
        } else if codec == "h264" {
            PreferCodec::H264
        } else if codec == "h265" {
            PreferCodec::H265
        } else {
            PreferCodec::Auto
        };
        let chroma = if options.get("i444") == Some(&"Y".to_string()) {
            Chroma::I444
        } else {
            Chroma::I420
        };
        (codec, chroma)
    }
}

#[cfg(any(feature = "hwcodec", feature = "mediacodec"))]
pub fn enable_hwcodec_option() -> bool {
    use base::config::keys::OPTION_ENABLE_HWCODEC;

    if !cfg!(target_os = "ios") {
        return option2bool(
            OPTION_ENABLE_HWCODEC,
            &Config::get_option(OPTION_ENABLE_HWCODEC),
        );
    }
    false
}
#[cfg(feature = "vram")]
pub fn enable_vram_option(encode: bool) -> bool {
    use base::config::keys::OPTION_ENABLE_HWCODEC;

    if cfg!(windows) {
        let enable = option2bool(
            OPTION_ENABLE_HWCODEC,
            &Config::get_option(OPTION_ENABLE_HWCODEC),
        );
        if encode {
            enable && enable_directx_capture()
        } else {
            enable && allow_d3d_render()
        }
    } else {
        false
    }
}

#[cfg(windows)]
pub fn enable_directx_capture() -> bool {
    use base::config::keys::OPTION_ENABLE_DIRECTX_CAPTURE as OPTION;
    option2bool(OPTION, &Config::get_option(OPTION))
}

#[cfg(windows)]
pub fn allow_d3d_render() -> bool {
    use base::config::keys::OPTION_ALLOW_D3D_RENDER as OPTION;
    hbb_common::config::LocalConfig::get_option(OPTION) != "N"
}

pub const BR_BEST: f32 = 1.5;
pub const BR_BALANCED: f32 = 0.67;
pub const BR_SPEED: f32 = 0.5;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Quality {
    Best,
    Balanced,
    Low,
    Custom(f32),
}

impl Default for Quality {
    fn default() -> Self {
        Self::Balanced
    }
}

impl Quality {
    pub fn is_custom(&self) -> bool {
        match self {
            Quality::Custom(_) => true,
            _ => false,
        }
    }

    pub fn ratio(&self) -> f32 {
        match self {
            Quality::Best => BR_BEST,
            Quality::Balanced => BR_BALANCED,
            Quality::Low => BR_SPEED,
            Quality::Custom(v) => *v,
        }
    }
}

pub fn base_bitrate(width: u32, height: u32) -> u32 {
    const RESOLUTION_PRESETS: &[(u32, u32, u32)] = &[
        (640, 480, 400),     // VGA, 307k pixels
        (800, 600, 500),     // SVGA, 480k pixels
        (1024, 768, 800),    // XGA, 786k pixels
        (1280, 720, 1000),   // 720p, 921k pixels
        (1366, 768, 1100),   // HD, 1049k pixels
        (1440, 900, 1300),   // WXGA+, 1296k pixels
        (1600, 900, 1500),   // HD+, 1440k pixels
        (1920, 1080, 2073),  // 1080p, 2073k pixels
        (2048, 1080, 2200),  // 2K DCI, 2211k pixels
        (2560, 1440, 3000),  // 2K QHD, 3686k pixels
        (3440, 1440, 4000),  // UWQHD, 4953k pixels
        (3840, 2160, 5000),  // 4K UHD, 8294k pixels
        (7680, 4320, 12000), // 8K UHD, 33177k pixels
    ];
    let pixels = width * height;

    let (preset_pixels, preset_bitrate) = RESOLUTION_PRESETS
        .iter()
        .map(|(w, h, bitrate)| (w * h, bitrate))
        .min_by_key(|(preset_pixels, _)| {
            if *preset_pixels >= pixels {
                preset_pixels - pixels
            } else {
                pixels - preset_pixels
            }
        })
        .unwrap_or(((1920 * 1080) as u32, &2073)); // default 1080p

    let bitrate = (*preset_bitrate as f32 * (pixels as f32 / preset_pixels as f32)).round() as u32;

    #[cfg(target_os = "android")]
    {
        let fix = crate::Display::fix_quality() as u32;
        log::debug!("Android screen, fix quality:{}", fix);
        bitrate * fix
    }
    #[cfg(not(target_os = "android"))]
    {
        bitrate
    }
}

pub fn codec_thread_num(limit: usize) -> usize {
    let max: usize = num_cpus::get().max(1);
    let mut s = System::new();
    s.refresh_memory();
    let avail_gb = s.available_memory() / 1024 / 1024 / 1024;
    let total_gb = s.total_memory() / 1024 / 1024 / 1024;
    // On macOS, sysinfo's available_memory() often returns 0; fall back to total_memory()
    // so we never falsely cap software codecs to 2 threads on multi-core Macs.
    let memory = if avail_gb > 0 { avail_gb } else { total_gb };
    let info;
    let mut res;

    #[cfg(target_os = "macos")]
    {
        // Target Apple Silicon (M1+, >=8 cores): leave 2 cores for WindowServer /
        // ScreenCaptureKit / network I/O and unleash the rest for VP9/AV1 4:4:4.
        res = max.saturating_sub(2).max(1);
        info = format!("macos apple-silicon (total_mem: {total_gb}G)");
    }
    #[cfg(windows)]
    {
        let percent = base::platform::windows::cpu_uage_one_minute();
        info = format!("cpu usage: {:?}", percent);
        res = match percent {
            Some(p) if p < 90.0 => (((100.0 - p) * (max as f64) / 100.0).round() as usize)
                .max(max / 2),
            _ => (max / 2).max(1),
        };
        res = res.min(max.saturating_sub(1).max(1));
    }
    #[cfg(all(not(windows), not(target_os = "macos")))]
    {
        s.refresh_cpu_usage();
        let avg = s.load_average();
        info = format!("cpu loadavg: {:.2}", avg.one);
        let free = ((max as f64) - avg.one * 0.5).round().max(1.0) as usize;
        res = free.max(max / 2).min(max.saturating_sub(1).max(1));
    }

    // Only throttle threads on genuinely low-memory (< 4G) environments.
    if memory > 0 && memory < 4 {
        res = res.min((memory as usize).max(2));
    }
    // libaom: MAX_NUM_THREADS = 64
    // libvpx: MAX_NUM_THREADS = 64
    // ffmpeg: MAX_AUTO_THREADS = 16
    res = res.clamp(1, limit.max(1));
    // avoid frequent log
    let log = match THREAD_LOG_TIME.lock().unwrap().clone() {
        Some(instant) => instant.elapsed().as_secs() > 1,
        None => true,
    };
    if log {
        log::info!("cpu num: {max}, {info}, available memory: {memory}G, codec thread: {res}");
        *THREAD_LOG_TIME.lock().unwrap() = Some(Instant::now());
    }
    res
}

pub const OPTION_LOCAL_HW_PROFILE: &str = "solunar-local-hw-profile";

/// Hardware capability bitmask constants shared across host (`SupportedEncoding.hw_caps_mask`)
/// and client (`SupportedDecoding.hw_caps_mask`).
///
/// 3-Tier bit layout (zero Protobuf breaking changes):
/// - `bits 0..=6`  (`HW_CAP_*`): Hardware-accelerated capability supported (`Tier >= 1`).
/// - `bits 8..=14` (`HW_ASIC_*`): Pure ASIC zero-copy fixed-function path (`Tier == 2`).
///   When `HW_CAP_*` is set and `HW_ASIC_*` is NOT set (with `HW_CAP_TIER_V2` set), the
///   capability is classified as `Tier 1` (Heavy HW: 3D/Shader-assisted or RAM round-trip).
/// - `bit 30` (`HW_CAP_TIER_V2`): Marks the 3-tier `HW_ASIC_*` bits as valid.
/// - `bit 31` (`HW_CAP_PROBED`): Marks this mask as populated by a live hardware probe.
pub const HW_CAP_H264: u32 = 1 << 0;
pub const HW_CAP_H265: u32 = 1 << 1;
pub const HW_CAP_AV1: u32 = 1 << 2;
pub const HW_CAP_SDR10: u32 = 1 << 3;
pub const HW_CAP_HDR10: u32 = 1 << 4;
pub const HW_CAP_I444_8BIT: u32 = 1 << 5;
pub const HW_CAP_I444_10BIT: u32 = 1 << 6;

pub const HW_ASIC_H264: u32 = 1 << 8;
pub const HW_ASIC_H265: u32 = 1 << 9;
pub const HW_ASIC_AV1: u32 = 1 << 10;
pub const HW_ASIC_SDR10: u32 = 1 << 11;
pub const HW_ASIC_HDR10: u32 = 1 << 12;
pub const HW_ASIC_I444_8BIT: u32 = 1 << 13;
pub const HW_ASIC_I444_10BIT: u32 = 1 << 14;

pub const HW_CAP_TIER_V2: u32 = 1 << 30;
pub const HW_CAP_PROBED: u32 = 1 << 31;

/// 3-Tier hardware acceleration classification shared as Single Source of Truth
/// across Hardware Probe, Settings About page, Host-Client Negotiation, and Live Panel UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
#[repr(u8)]
pub enum CapTier {
    /// Tier 0 (Dark Slate `#525C72`): Pure software encode/decode or OS/HW prerequisite unmet.
    Software = 0,
    /// Tier 1 (Purple `#818CF8`): Hardware codec requiring GPU 3D/Shader pass or RAM round-trip.
    HeavyHw = 1,
    /// Tier 2 (Gold `#F5B963`): Pure fixed-function ASIC zero-copy pipeline.
    PureAsic = 2,
}

impl CapTier {
    #[inline]
    pub fn as_u8(self) -> u8 {
        self as u8
    }

    #[inline]
    pub fn is_hw(self) -> bool {
        self != Self::Software
    }
}

/// Extracts the 3-tier classification for a single capability from a `hw_caps_mask`.
/// Legacy peers that set `HW_CAP_PROBED` without `HW_CAP_TIER_V2` infer conservative tiers
/// (4:4:4 -> `HeavyHw`, standard 4:2:0/10-bit -> `PureAsic`).
#[inline]
pub fn cap_tier(mask: u32, hw_bit: u32, asic_bit: u32) -> CapTier {
    if (mask & hw_bit) == 0 {
        return CapTier::Software;
    }
    if (mask & HW_CAP_TIER_V2) != 0 {
        if (mask & asic_bit) != 0 {
            CapTier::PureAsic
        } else {
            CapTier::HeavyHw
        }
    } else if hw_bit == HW_CAP_I444_8BIT || hw_bit == HW_CAP_I444_10BIT {
        CapTier::HeavyHw
    } else {
        CapTier::PureAsic
    }
}

/// Computes the end-to-end effective tier `min(host_enc_tier, client_dec_tier)`.
#[inline]
pub fn effective_cap_tier(
    host_mask: u32,
    client_mask: u32,
    client_probed: bool,
    hw_bit: u32,
    asic_bit: u32,
) -> CapTier {
    let h = cap_tier(host_mask, hw_bit, asic_bit);
    if !client_probed {
        return h;
    }
    let c = cap_tier(client_mask, hw_bit, asic_bit);
    h.min(c)
}

static LOCAL_HW_CAPS_CACHE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Clears the cached hardware capability bitmasks so the next
/// `local_hw_caps_masks()` call re-probes live GPU capabilities
/// (e.g. after `--check-hwcodec-config`, GPU hot-switch, or cooldown recovery).
#[inline]
pub fn invalidate_local_hw_caps_cache() {
    LOCAL_HW_CAPS_CACHE.store(0, std::sync::atomic::Ordering::Release);
}

/// Returns `(encode_mask, decode_mask)` populated directly from the live
/// platform hardware probe (vendor-agnostic across NVIDIA, AMD, Intel, Apple).
///
/// Results are cached in a lock-free atomic because `Encoder::use_i444()` and
/// `Encoder::supported_encoding()` are queried on the per-frame video loop;
/// uncached probing on Windows/macOS re-creates D3D11/CUDA/NVENC or VideoToolbox
/// mini-session contexts (~200 ms/call), which would stall 4:4:4 streaming to ~5 fps.
pub fn local_hw_caps_masks() -> (u32, u32) {
    let cached = LOCAL_HW_CAPS_CACHE.load(std::sync::atomic::Ordering::Acquire);
    if cached != 0 {
        return ((cached >> 32) as u32, cached as u32);
    }
    let (enc, dec) = probe_local_hw_caps_masks();
    let packed = ((enc as u64) << 32) | (dec as u64);
    if packed != 0 {
        LOCAL_HW_CAPS_CACHE.store(packed, std::sync::atomic::Ordering::Release);
    }
    (enc, dec)
}

fn probe_local_hw_caps_masks() -> (u32, u32) {
    #[cfg(target_os = "windows")]
    {
        #[cfg(feature = "vram")]
        {
            let v_e264 = VRamEncoder::available(CodecFormat::H264);
            let v_e265 = VRamEncoder::available(CodecFormat::H265);
            let v_eav1 = VRamEncoder::available(CodecFormat::AV1);
            let win_caps = ::hwcodec::common::query_windows_hardware_caps();
            let has_non_nv_10bit_enc = v_e265.iter().chain(v_eav1.iter()).any(|c| {
                matches!(c.vendor, crate::vram::Driver::AMF | crate::vram::Driver::MFX)
            });
            let enc_sdr10 = win_caps.enc_nv_10bit || has_non_nv_10bit_enc;
            let mut enc = HW_CAP_PROBED | HW_CAP_TIER_V2;
            // Windows VRAM 4:2:0 encoders (NVENC/AMF/QSV) run on fixed-function ASIC zero-copy (Tier 2).
            if !v_e264.is_empty() {
                enc |= HW_CAP_H264 | HW_ASIC_H264;
            }
            if !v_e265.is_empty() {
                enc |= HW_CAP_H265 | HW_ASIC_H265;
            }
            if !v_eav1.is_empty() {
                enc |= HW_CAP_AV1 | HW_ASIC_AV1;
            }
            if enc_sdr10 {
                enc |= HW_CAP_SDR10 | HW_ASIC_SDR10 | HW_CAP_HDR10 | HW_ASIC_HDR10;
            }
            // Windows NVIDIA D3D11 4:4:4 encode uses ABGR10/ARGB + GPU 3D/Shader conversion:
            // classified accurately as Tier 1 (Heavy HW, HW_CAP set, HW_ASIC unset).
            if win_caps.enc_nv_i444_8bit {
                enc |= HW_CAP_I444_8BIT;
            }
            if win_caps.enc_nv_i444_10bit {
                enc |= HW_CAP_I444_10BIT;
            }

            let vram_decodes = crate::hwcodec::HwCodecConfig::get().vram_decode;
            let dec_h264 = win_caps.dec_h264
                || vram_decodes.iter().any(|d| {
                    d.driver == crate::vram::Driver::FFMPEG
                        && d.luid != 0
                        && d.data_format == hwcodec::common::DataFormat::H264
                });
            let dec_h265 = win_caps.dec_h265
                || vram_decodes.iter().any(|d| {
                    d.driver == crate::vram::Driver::FFMPEG
                        && d.luid != 0
                        && d.data_format == hwcodec::common::DataFormat::H265
                });
            let dec_av1 = win_caps.dec_av1
                || vram_decodes.iter().any(|d| {
                    d.driver == crate::vram::Driver::FFMPEG
                        && d.luid != 0
                        && d.data_format == hwcodec::common::DataFormat::AV1
                });
            let mut dec = HW_CAP_PROBED | HW_CAP_TIER_V2;
            // Windows D3D11VA 4:2:0/P010 decode is Pure ASIC zero-copy (Tier 2).
            if dec_h264 {
                dec |= HW_CAP_H264 | HW_ASIC_H264;
            }
            if dec_h265 {
                dec |= HW_CAP_H265 | HW_ASIC_H265;
            }
            if dec_av1 {
                dec |= HW_CAP_AV1 | HW_ASIC_AV1;
            }
            if win_caps.dec_sdr10 {
                dec |= HW_CAP_SDR10 | HW_ASIC_SDR10;
            }
            if win_caps.dec_hdr10 {
                dec |= HW_CAP_HDR10 | HW_ASIC_HDR10;
            }
            // Windows 4:4:4 decode currently runs via HwRamDecoder (RAM round-trip), never
            // D3D11VA VRAM zero-copy: classified as Tier 1 (Heavy HW, HW_ASIC unset).
            if win_caps.dec_i444_8bit {
                dec |= HW_CAP_I444_8BIT;
            }
            if win_caps.dec_i444_10bit {
                dec |= HW_CAP_I444_10BIT;
            }
            log::info!(
                "Probed Windows HW caps: enc_mask=0x{:08x} dec_mask=0x{:08x} (nv_enc_444_8={} nv_enc_444_10={} dec_444_8={} dec_444_10={})",
                enc,
                dec,
                win_caps.enc_nv_i444_8bit,
                win_caps.enc_nv_i444_10bit,
                win_caps.dec_i444_8bit,
                win_caps.dec_i444_10bit
            );
            return (enc, dec);
        }
        #[cfg(not(feature = "vram"))]
        {
            return (HW_CAP_PROBED | HW_CAP_TIER_V2, HW_CAP_PROBED | HW_CAP_TIER_V2);
        }
    }

    #[cfg(target_os = "macos")]
    {
        #[cfg(feature = "hwcodec")]
        {
            let p = ::hwcodec::common::query_macos_hardware_profile();
            // On macOS, VideoToolbox Apple Media Engine capabilities that pass the live
            // mini-session round-trip probe are fixed-function ASIC zero-copy (Tier 2).
            let mut enc = HW_CAP_PROBED | HW_CAP_TIER_V2;
            if p.enc_h264 {
                enc |= HW_CAP_H264 | HW_ASIC_H264;
            }
            if p.enc_h265 {
                enc |= HW_CAP_H265 | HW_ASIC_H265;
            }
            if p.enc_av1 {
                enc |= HW_CAP_AV1 | HW_ASIC_AV1;
            }
            if p.enc_sdr10 {
                enc |= HW_CAP_SDR10 | HW_ASIC_SDR10;
            }
            if p.enc_hdr10 {
                enc |= HW_CAP_HDR10 | HW_ASIC_HDR10;
            }
            if p.enc_i444_8bit {
                enc |= HW_CAP_I444_8BIT | HW_ASIC_I444_8BIT;
            }
            if p.enc_i444_10bit {
                enc |= HW_CAP_I444_10BIT | HW_ASIC_I444_10BIT;
            }

            let mut dec = HW_CAP_PROBED | HW_CAP_TIER_V2;
            if p.dec_h264 {
                dec |= HW_CAP_H264 | HW_ASIC_H264;
            }
            if p.dec_h265 {
                dec |= HW_CAP_H265 | HW_ASIC_H265;
            }
            if p.dec_av1 {
                dec |= HW_CAP_AV1 | HW_ASIC_AV1;
            }
            if p.dec_sdr10 {
                dec |= HW_CAP_SDR10 | HW_ASIC_SDR10;
            }
            if p.dec_hdr10 {
                dec |= HW_CAP_HDR10 | HW_ASIC_HDR10;
            }
            if p.dec_i444_8bit {
                dec |= HW_CAP_I444_8BIT | HW_ASIC_I444_8BIT;
            }
            if p.dec_i444_10bit {
                dec |= HW_CAP_I444_10BIT | HW_ASIC_I444_10BIT;
            }
            log::info!(
                "Probed macOS HW caps: enc_mask=0x{:08x} dec_mask=0x{:08x} (enc_444_8={} enc_444_10={} dec_444_8={} dec_444_10={})",
                enc,
                dec,
                p.enc_i444_8bit,
                p.enc_i444_10bit,
                p.dec_i444_8bit,
                p.dec_i444_10bit
            );
            return (enc, dec);
        }
        #[cfg(not(feature = "hwcodec"))]
        {
            return (HW_CAP_PROBED | HW_CAP_TIER_V2, HW_CAP_PROBED | HW_CAP_TIER_V2);
        }
    }

    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        let mut enc = HW_CAP_PROBED | HW_CAP_TIER_V2;
        let mut dec = HW_CAP_PROBED | HW_CAP_TIER_V2;
        #[cfg(feature = "hwcodec")]
        {
            // Linux / non-VRAM HwRam codecs use RAM round-trip -> Tier 1 (Heavy HW).
            if HwRamEncoder::try_get(CodecFormat::H264).is_some() {
                enc |= HW_CAP_H264;
            }
            if HwRamEncoder::try_get(CodecFormat::H265).is_some() {
                enc |= HW_CAP_H265;
            }
            if HwRamDecoder::try_get(CodecFormat::H264).is_some() {
                dec |= HW_CAP_H264;
            }
            if HwRamDecoder::try_get(CodecFormat::H265).is_some() {
                dec |= HW_CAP_H265;
            }
            if HwRamDecoder::try_get(CodecFormat::AV1).is_some() {
                dec |= HW_CAP_AV1;
            }
        }
        (enc, dec)
    }
}

fn mask_to_profile_json(mask: u32) -> (hbb_common::serde_json::Value, hbb_common::serde_json::Value) {
    use hbb_common::serde_json::json;
    let t_h264 = cap_tier(mask, HW_CAP_H264, HW_ASIC_H264);
    let t_h265 = cap_tier(mask, HW_CAP_H265, HW_ASIC_H265);
    let t_av1 = cap_tier(mask, HW_CAP_AV1, HW_ASIC_AV1);
    let t_sdr10 = cap_tier(mask, HW_CAP_SDR10, HW_ASIC_SDR10);
    let t_hdr10 = cap_tier(mask, HW_CAP_HDR10, HW_ASIC_HDR10);
    let t_i444_8 = cap_tier(mask, HW_CAP_I444_8BIT, HW_ASIC_I444_8BIT);
    let t_i444_10 = cap_tier(mask, HW_CAP_I444_10BIT, HW_ASIC_I444_10BIT);
    let t_i444 = t_i444_8.max(t_i444_10);

    let bools = json!({
        "h264": t_h264.is_hw(),
        "h265": t_h265.is_hw(),
        "av1": t_av1.is_hw(),
        "sdr10": t_sdr10.is_hw(),
        "hdr10": t_hdr10.is_hw(),
        "i444": t_i444.is_hw(),
        "i444_8bit": t_i444_8.is_hw(),
        "i444_10bit": t_i444_10.is_hw(),
    });
    let tiers = json!({
        "h264": t_h264.as_u8(),
        "h265": t_h265.as_u8(),
        "av1": t_av1.as_u8(),
        "sdr10": t_sdr10.as_u8(),
        "hdr10": t_hdr10.as_u8(),
        "i444": t_i444.as_u8(),
        "i444_8bit": t_i444_8.as_u8(),
        "i444_10bit": t_i444_10.as_u8(),
    });
    (bools, tiers)
}

/// Returns a read-only JSON summary of this machine's hardware GPU/codec/render
/// capabilities across Windows, macOS, and Linux.
///
/// Single Source of Truth (SSOT): `encode`, `decode`, `encode_tiers`, and `decode_tiers`
/// are derived directly from `local_hw_caps_masks()`, guaranteeing that the Settings ->
/// About page and the runtime host/client negotiation engine never diverge.
pub fn local_hardware_profile_json() -> String {
    use hbb_common::serde_json::json;

    let (enc_mask, dec_mask) = local_hw_caps_masks();
    let (encode_bools, encode_tiers) = mask_to_profile_json(enc_mask);
    let (decode_bools, decode_tiers) = mask_to_profile_json(dec_mask);

    #[cfg(target_os = "windows")]
    {
        let mut gpus = Vec::new();
        let mut seen_luids = std::collections::HashSet::<i64>::new();
        unsafe {
            use winapi::shared::dxgi::{
                CreateDXGIFactory1, IDXGIFactory1, DXGI_ADAPTER_DESC1,
                DXGI_ADAPTER_FLAG_REMOTE, DXGI_ADAPTER_FLAG_SOFTWARE,
            };
            use winapi::Interface;
            let mut factory_ptr: *mut IDXGIFactory1 = std::ptr::null_mut();
            if CreateDXGIFactory1(&IDXGIFactory1::uuidof(), &mut factory_ptr as *mut _ as *mut _) >= 0
                && !factory_ptr.is_null()
            {
                let factory = &*factory_ptr;
                let mut idx = 0u32;
                loop {
                    let mut adapter_ptr = std::ptr::null_mut();
                    if factory.EnumAdapters1(idx, &mut adapter_ptr) < 0 || adapter_ptr.is_null() {
                        break;
                    }
                    idx += 1;
                    let adapter = &*adapter_ptr;
                    let mut desc: DXGI_ADAPTER_DESC1 = std::mem::zeroed();
                    if adapter.GetDesc1(&mut desc) >= 0 {
                        let is_sw = desc.VendorId == 0x1414
                            || (desc.Flags & (DXGI_ADAPTER_FLAG_SOFTWARE | DXGI_ADAPTER_FLAG_REMOTE)) != 0;
                        let luid_i64 = ((desc.AdapterLuid.HighPart as i64) << 32)
                            | (desc.AdapterLuid.LowPart as u32 as i64);
                        if !is_sw
                            && (luid_i64 == 0
                                || (crate::is_physical_render_adapter(luid_i64)
                                    && seen_luids.insert(luid_i64)))
                        {
                            let name_len = desc.Description.iter().position(|&c| c == 0).unwrap_or(desc.Description.len());
                            let name = String::from_utf16_lossy(&desc.Description[..name_len]);
                            let vendor = match desc.VendorId {
                                0x10DE => "NVIDIA",
                                0x1002 => "AMD",
                                0x8086 => "Intel",
                                _ => "Other",
                            };
                            let is_uma = crate::query_adapter_is_uma(luid_i64);
                            let vram_mb = (desc.DedicatedVideoMemory as u64) / (1024 * 1024);
                            gpus.push(json!({
                                "name": name,
                                "vendor": vendor,
                                "vram_mb": vram_mb,
                                "is_uma": is_uma,
                            }));
                        }
                    }
                    adapter.Release();
                }
                factory.Release();
            }
        }

        #[allow(unused_mut)]
        let mut vendors = Vec::<&'static str>::new();
        #[cfg(feature = "vram")]
        {
            for drv in VRamEncoder::available(CodecFormat::H265)
                .iter()
                .chain(VRamEncoder::available(CodecFormat::H264).iter())
                .chain(VRamEncoder::available(CodecFormat::AV1).iter())
                .map(|c| &c.vendor)
            {
                let label = match drv {
                    crate::vram::Driver::NV => "NVENC/NVDEC",
                    crate::vram::Driver::AMF => "AMD AMF",
                    crate::vram::Driver::MFX => "Intel QSV",
                    _ => continue,
                };
                if !vendors.contains(&label) {
                    vendors.push(label);
                }
            }
        }
        let engine = if vendors.is_empty() {
            "Software Fallback".to_string()
        } else {
            format!("{} (Zero-Copy VRAM)", vendors.join(" / "))
        };
        return json!({
            "platform": "windows",
            "render_backend": "DirectComposition (D3D11 Zero-Copy)",
            "engine": engine,
            "gpus": gpus,
            "encode": encode_bools,
            "decode": decode_bools,
            "encode_tiers": encode_tiers,
            "decode_tiers": decode_tiers,
        })
        .to_string();
    }

    #[cfg(target_os = "macos")]
    {
        #[cfg(feature = "hwcodec")]
        let gpus: Vec<_> = ::hwcodec::common::query_macos_hardware_profile()
            .gpus
            .into_iter()
            .map(|g| {
                let vendor = if g.name.contains("Apple") {
                    "Apple"
                } else if g.name.contains("AMD") || g.name.contains("Radeon") {
                    "AMD"
                } else if g.name.contains("Intel") {
                    "Intel"
                } else {
                    "Metal"
                };
                json!({
                    "name": g.name,
                    "vendor": vendor,
                    "vram_mb": g.vram_mb,
                    "is_uma": g.is_uma,
                })
            })
            .collect();
        #[cfg(not(feature = "hwcodec"))]
        let gpus: Vec<hbb_common::serde_json::Value> = Vec::new();
        let engine = if cfg!(feature = "hwcodec") {
            "Apple VideoToolbox (Zero-Copy)"
        } else {
            "Software Fallback"
        };
        return json!({
            "platform": "macos",
            "render_backend": "Direct Metal (CVPixelBuffer Zero-Copy)",
            "engine": engine,
            "gpus": gpus,
            "encode": encode_bools,
            "decode": decode_bools,
            "encode_tiers": encode_tiers,
            "decode_tiers": decode_tiers,
        })
        .to_string();
    }

    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        return json!({
            "platform": std::env::consts::OS,
            "render_backend": "Texture Renderer",
            "engine": "Native / Software",
            "gpus": [],
            "encode": encode_bools,
            "decode": decode_bools,
            "encode_tiers": encode_tiers,
            "decode_tiers": decode_tiers,
        })
        .to_string();
    }
}

fn disable_av1() -> bool {
    // aom is very slow for x86 sciter version on windows x64
    // disable it for all 32 bit platforms
    std::mem::size_of::<usize>() == 4
}

#[cfg(not(target_os = "ios"))]
pub fn test_av1() {
    use base::config::keys::OPTION_AV1_TEST;
    use hbb_common::rand::Rng;
    use std::{sync::Once, time::Duration};

    if disable_av1() || !Config::get_option(OPTION_AV1_TEST).is_empty() {
        log::info!("skip test av1");
        return;
    }

    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let f = || {
            let (width, height, quality, keyframe_interval, i444) = (1920, 1080, 1.0, None, false);
            let frame_count = 10;
            let block_size = 300;
            let move_step = 50;
            let generate_fake_data =
                |frame_index: u32, dst_fmt: EncodeYuvFormat| -> ResultType<Vec<u8>> {
                    let mut rng = hbb_common::rand::thread_rng();
                    let mut bgra = vec![0u8; (width * height * 4) as usize];
                    let gradient = frame_index as f32 / frame_count as f32;
                    // floating block
                    let x0 = (frame_index * move_step) % (width - block_size);
                    let y0 = (frame_index * move_step) % (height - block_size);
                    // Fill the block with random colors
                    for y in 0..block_size {
                        for x in 0..block_size {
                            let index = (((y0 + y) * width + x0 + x) * 4) as usize;
                            if index + 3 < bgra.len() {
                                let noise = rng.gen_range(0..255) as f32 / 255.0;
                                let value = (255.0 * gradient + noise * 50.0) as u8;
                                bgra[index] = value;
                                bgra[index + 1] = value;
                                bgra[index + 2] = value;
                                bgra[index + 3] = 255;
                            }
                        }
                    }
                    let dst_stride_y = dst_fmt.stride[0];
                    let dst_stride_uv = dst_fmt.stride[1];
                    let mut dst = vec![0u8; (dst_fmt.h * dst_stride_y * 2) as usize];
                    let dst_y = dst.as_mut_ptr();
                    let dst_u = dst[dst_fmt.u..].as_mut_ptr();
                    let dst_v = dst[dst_fmt.v..].as_mut_ptr();
                    let res = unsafe {
                        crate::ARGBToI420(
                            bgra.as_ptr(),
                            (width * 4) as _,
                            dst_y,
                            dst_stride_y as _,
                            dst_u,
                            dst_stride_uv as _,
                            dst_v,
                            dst_stride_uv as _,
                            width as _,
                            height as _,
                        )
                    };
                    if res != 0 {
                        bail!("ARGBToI420 failed: {}", res);
                    }
                    Ok(dst)
                };
            let Ok(mut av1) = AomEncoder::new(
                EncoderCfg::AOM(AomEncoderConfig {
                    width,
                    height,
                    quality,
                    keyframe_interval,
                }),
                i444,
            ) else {
                return false;
            };
            let mut key_frame_time = Duration::ZERO;
            let mut non_key_frame_time_sum = Duration::ZERO;
            let pts = Instant::now();
            let yuvfmt = av1.yuvfmt();
            for i in 0..frame_count {
                let Ok(yuv) = generate_fake_data(i, yuvfmt.clone()) else {
                    return false;
                };
                let start = Instant::now();
                if av1
                    .encode(pts.elapsed().as_millis() as _, &yuv, super::STRIDE_ALIGN)
                    .is_err()
                {
                    log::debug!("av1 encode failed");
                    if i == 0 {
                        return false;
                    }
                }
                if i == 0 {
                    key_frame_time = start.elapsed();
                } else {
                    non_key_frame_time_sum += start.elapsed();
                }
            }
            let non_key_frame_time = non_key_frame_time_sum / (frame_count - 1);
            log::info!(
                "av1 time: key: {:?}, non-key: {:?}, consume: {:?}",
                key_frame_time,
                non_key_frame_time,
                pts.elapsed()
            );
            key_frame_time < Duration::from_millis(90)
                && non_key_frame_time < Duration::from_millis(30)
        };
        std::thread::spawn(move || {
            let v = f();
            Config::set_option(
                OPTION_AV1_TEST.to_string(),
                if v { "Y" } else { "N" }.to_string(),
            );
        });
    });
}

#[cfg(test)]
mod hw_caps_cache_tests {
    use super::*;
    use std::sync::atomic::Ordering;

    #[test]
    fn local_hw_caps_masks_caches_and_invalidates() {
        invalidate_local_hw_caps_cache();
        assert_eq!(LOCAL_HW_CAPS_CACHE.load(Ordering::Acquire), 0);

        let first = local_hw_caps_masks();
        assert_ne!(first.0 & HW_CAP_PROBED, 0);
        assert_ne!(first.1 & HW_CAP_PROBED, 0);
        assert_ne!(LOCAL_HW_CAPS_CACHE.load(Ordering::Acquire), 0);

        let second = local_hw_caps_masks();
        assert_eq!(first, second);

        invalidate_local_hw_caps_cache();
        assert_eq!(LOCAL_HW_CAPS_CACHE.load(Ordering::Acquire), 0);
    }

    #[test]
    fn hwram_transient_errors_never_fallback_to_software() {
        // Missing reference (-2) always requests IDR, even if flagged as keyframe or repeated.
        assert_eq!(
            decide_hwram_error_action("-2", false, false, 0),
            HwRamErrorAction::RequestIdr
        );
        assert_eq!(
            decide_hwram_error_action("-2", false, true, 99),
            HwRamErrorAction::RequestIdr
        );
        // Mid-GOP P-frame errors never drop to software, regardless of count.
        assert_eq!(
            decide_hwram_error_action("decode error -12909", false, false, 0),
            HwRamErrorAction::RequestIdr
        );
        assert_eq!(
            decide_hwram_error_action("decode error -12909", false, false, 50),
            HwRamErrorAction::RequestIdr
        );
        assert_eq!(
            decide_hwram_error_action("any error", true, false, 10),
            HwRamErrorAction::RequestIdr
        );
        // Keyframe failures #1 and #2 recreate HW decoder first; #3 allows SW fallback.
        assert_eq!(
            decide_hwram_error_action("vt error", false, true, 1),
            HwRamErrorAction::RecreateHwAndRequestIdr
        );
        assert_eq!(
            decide_hwram_error_action("vt error", false, true, 2),
            HwRamErrorAction::RecreateHwAndRequestIdr
        );
        assert_eq!(
            decide_hwram_error_action("vt error", false, true, 3),
            HwRamErrorAction::FallbackSoft
        );
    }

    #[test]
    fn cap_tier_three_level_classification_and_legacy_fallback() {
        // V2 mask: H.265 is Pure ASIC (Tier 2), I444_10BIT is Heavy HW (Tier 1), AV1 is Software (Tier 0).
        let host_v2 = HW_CAP_PROBED
            | HW_CAP_TIER_V2
            | HW_CAP_H265
            | HW_ASIC_H265
            | HW_CAP_I444_10BIT;
        assert_eq!(cap_tier(host_v2, HW_CAP_H265, HW_ASIC_H265), CapTier::PureAsic);
        assert_eq!(
            cap_tier(host_v2, HW_CAP_I444_10BIT, HW_ASIC_I444_10BIT),
            CapTier::HeavyHw
        );
        assert_eq!(cap_tier(host_v2, HW_CAP_AV1, HW_ASIC_AV1), CapTier::Software);

        // Client V2 mask: H.265 Pure ASIC (Tier 2), I444_10BIT Pure ASIC (Tier 2).
        let client_v2 = HW_CAP_PROBED
            | HW_CAP_TIER_V2
            | HW_CAP_H265
            | HW_ASIC_H265
            | HW_CAP_I444_10BIT
            | HW_ASIC_I444_10BIT;
        // Effective tier = min(host, client).
        assert_eq!(
            effective_cap_tier(host_v2, client_v2, true, HW_CAP_H265, HW_ASIC_H265),
            CapTier::PureAsic
        );
        assert_eq!(
            effective_cap_tier(host_v2, client_v2, true, HW_CAP_I444_10BIT, HW_ASIC_I444_10BIT),
            CapTier::HeavyHw
        );
        assert_eq!(
            effective_cap_tier(host_v2, client_v2, true, HW_CAP_AV1, HW_ASIC_AV1),
            CapTier::Software
        );

        // Legacy peer (HW_CAP_PROBED without HW_CAP_TIER_V2): conservative inference.
        let legacy = HW_CAP_PROBED | HW_CAP_H265 | HW_CAP_I444_8BIT;
        assert_eq!(cap_tier(legacy, HW_CAP_H265, HW_ASIC_H265), CapTier::PureAsic);
        assert_eq!(
            cap_tier(legacy, HW_CAP_I444_8BIT, HW_ASIC_I444_8BIT),
            CapTier::HeavyHw
        );
    }

    #[test]
    fn scene_policy_four_scene_conflict_matrix() {
        // Only Editing permits SW VP9 4:4:4 fallback on Tier 0.
        assert!(!CodecScenePolicy::Office.allows_sw_i444());
        assert!(!CodecScenePolicy::Cinema.allows_sw_i444());
        assert!(CodecScenePolicy::Editing.allows_sw_i444());
        assert!(!CodecScenePolicy::Gaming.allows_sw_i444());

        // HDR10 vs 4:4:4 conflict when 10-bit 4:4:4 coexistence is unavailable:
        // - Editing: 4:4:4 always wins (even SW).
        assert!(CodecScenePolicy::Editing.prioritize_i444_over_hdr10(true));
        assert!(CodecScenePolicy::Editing.prioritize_i444_over_hdr10(false));
        // - Office: 4:4:4 wins only when HW 4:4:4 is available.
        assert!(CodecScenePolicy::Office.prioritize_i444_over_hdr10(true));
        assert!(!CodecScenePolicy::Office.prioritize_i444_over_hdr10(false));
        // - Cinema & Gaming: HDR10 always wins.
        assert!(!CodecScenePolicy::Cinema.prioritize_i444_over_hdr10(true));
        assert!(!CodecScenePolicy::Cinema.prioritize_i444_over_hdr10(false));
        assert!(!CodecScenePolicy::Gaming.prioritize_i444_over_hdr10(true));
        assert!(!CodecScenePolicy::Gaming.prioritize_i444_over_hdr10(false));
    }

    #[test]
    fn local_hardware_profile_json_is_ssot_with_hw_caps_masks() {
        let (enc_mask, dec_mask) = local_hw_caps_masks();
        assert_ne!(enc_mask & HW_CAP_TIER_V2, 0);
        assert_ne!(dec_mask & HW_CAP_TIER_V2, 0);
        let parsed: hbb_common::serde_json::Value =
            hbb_common::serde_json::from_str(&local_hardware_profile_json())
                .expect("valid profile json");
        assert_eq!(
            parsed["encode_tiers"]["h265"].as_u64().unwrap() as u8,
            cap_tier(enc_mask, HW_CAP_H265, HW_ASIC_H265).as_u8()
        );
        assert_eq!(
            parsed["decode_tiers"]["h265"].as_u64().unwrap() as u8,
            cap_tier(dec_mask, HW_CAP_H265, HW_ASIC_H265).as_u8()
        );
        assert_eq!(
            parsed["encode_tiers"]["i444_10bit"].as_u64().unwrap() as u8,
            cap_tier(enc_mask, HW_CAP_I444_10BIT, HW_ASIC_I444_10BIT).as_u8()
        );
        assert_eq!(
            parsed["decode_tiers"]["i444_10bit"].as_u64().unwrap() as u8,
            cap_tier(dec_mask, HW_CAP_I444_10BIT, HW_ASIC_I444_10BIT).as_u8()
        );
        assert_eq!(
            parsed["encode"]["i444_10bit"].as_bool().unwrap(),
            cap_tier(enc_mask, HW_CAP_I444_10BIT, HW_ASIC_I444_10BIT).is_hw()
        );
    }
}
