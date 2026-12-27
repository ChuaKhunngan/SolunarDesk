// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

use crate::{
    common::Driver::*,
    ffmpeg::init_av_log,
    vram::{
        ffmpeg, DynamicContext, EncodeContext, EncoderControlParams, EncoderTelemetry,
        FeatureContext,
    },
};
#[cfg(windows)]
use crate::vram::{amf, mfx, nv};
use log::{info, trace, warn};
use std::{
    fmt::Display,
    os::raw::{c_int, c_void},
    slice::from_raw_parts,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EncoderBackend {
    #[cfg(windows)]
    NvencNative,
    #[cfg(windows)]
    AmfNative,
    #[cfg(windows)]
    QsvNative,
    Ffmpeg,
}

pub struct Encoder {
    backend: EncoderBackend,
    codec: *mut c_void,
    frames: *mut Vec<EncodeFrame>,
    pub ctx: EncodeContext,
}

unsafe impl Send for Encoder {}
unsafe impl Sync for Encoder {}

impl Encoder {
    pub fn new(ctx: EncodeContext) -> Result<Self, ()> {
        Self::new_with_i444(ctx, false)
    }

    pub fn new_with_i444(ctx: EncodeContext, i444: bool) -> Result<Self, ()> {
        Self::new_with_flags(ctx, i444, false)
    }

    pub fn new_with_flags(ctx: EncodeContext, i444: bool, hdr10: bool) -> Result<Self, ()> {
        Self::new_with_mode(ctx, i444, hdr10, false)
    }

    pub fn new_with_mode(
        ctx: EncodeContext,
        i444: bool,
        hdr10: bool,
        sdr10: bool,
    ) -> Result<Self, ()> {
        init_av_log();
        if ctx.d.width % 2 == 1 || ctx.d.height % 2 == 1 {
            return Err(());
        }
        if ctx.f.driver != FFMPEG && ctx.f.driver != NV && ctx.f.driver != AMF && ctx.f.driver != MFX {
            return Err(());
        }
        let flags = (if i444 { 1 } else { 0 })
            | (if hdr10 { 2 } else { 0 })
            | (if sdr10 { 4 } else { 0 });

        #[cfg(windows)]
        {
            // Primary path on Windows NVIDIA GPUs: native D3D11 + NVENC 12.1 zero-copy encoder
            // (no FFmpeg in the hot path). Set SOLUNAR_DISABLE_NVENC_NATIVE=1 for A/B comparison
            // or debugging; FFmpeg remains strictly as last-resort fallback if native init fails.
            let nv_native_disabled = std::env::var("SOLUNAR_DISABLE_NVENC_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !nv_native_disabled && (ctx.f.vendor == NV || ctx.f.driver == NV) {
                unsafe {
                    let codec = nv::nvenc_native_new_encoder(
                        ctx.d.device.unwrap_or(std::ptr::null_mut()),
                        ctx.f.luid,
                        ctx.f.data_format as i32,
                        ctx.d.width,
                        ctx.d.height,
                        ctx.d.kbitrate,
                        ctx.d.framerate,
                        ctx.d.gop,
                        flags,
                    );
                    if !codec.is_null() {
                        info!(
                            "VRam Encoder using native NVENC (fmt={:?}, {}x{}@{}fps, {}kbps, i444={}, hdr10={}, sdr10={})",
                            ctx.f.data_format,
                            ctx.d.width,
                            ctx.d.height,
                            ctx.d.framerate,
                            ctx.d.kbitrate,
                            i444,
                            hdr10,
                            sdr10
                        );
                        return Ok(Self {
                            backend: EncoderBackend::NvencNative,
                            codec,
                            frames: Box::into_raw(Box::new(Vec::<EncodeFrame>::new())),
                            ctx,
                        });
                    }
                    warn!(
                        "Native NVENC init failed (fmt={:?}, {}x{}, i444={}, hdr10={}, sdr10={}); falling back to FFmpeg",
                        ctx.f.data_format, ctx.d.width, ctx.d.height, i444, hdr10, sdr10
                    );
                }
            }

            // Primary path on Windows AMD GPUs: native D3D11 + AMF v1.5.3 zero-copy encoder
            // (no FFmpeg in the hot path). Set SOLUNAR_DISABLE_AMF_NATIVE=1 for debugging;
            // FFmpeg remains strictly as last-resort fallback if native init fails.
            let amf_native_disabled = std::env::var("SOLUNAR_DISABLE_AMF_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !amf_native_disabled && (ctx.f.vendor == AMF || ctx.f.driver == AMF) {
                unsafe {
                    let codec = amf::amf_enc_native_new_encoder(
                        ctx.d.device.unwrap_or(std::ptr::null_mut()),
                        ctx.f.luid,
                        ctx.f.data_format as i32,
                        ctx.d.width,
                        ctx.d.height,
                        ctx.d.kbitrate,
                        ctx.d.framerate,
                        ctx.d.gop,
                        flags,
                    );
                    if !codec.is_null() {
                        info!(
                            "VRam Encoder using native AMF v1.5.3 (fmt={:?}, {}x{}@{}fps, {}kbps, i444={}, hdr10={}, sdr10={})",
                            ctx.f.data_format,
                            ctx.d.width,
                            ctx.d.height,
                            ctx.d.framerate,
                            ctx.d.kbitrate,
                            i444,
                            hdr10,
                            sdr10
                        );
                        return Ok(Self {
                            backend: EncoderBackend::AmfNative,
                            codec,
                            frames: Box::into_raw(Box::new(Vec::<EncodeFrame>::new())),
                            ctx,
                        });
                    }
                    warn!(
                        "Native AMF init failed (fmt={:?}, {}x{}, i444={}, hdr10={}, sdr10={}); falling back to FFmpeg",
                        ctx.f.data_format, ctx.d.width, ctx.d.height, i444, hdr10, sdr10
                    );
                }
            }

            // Primary path on Windows Intel GPUs: native D3D11 + Intel oneVPL (libvpl v2.18.0)
            // zero-copy encoder (no FFmpeg in the hot path). Set SOLUNAR_DISABLE_QSV_NATIVE=1
            // for A/B comparison or debugging; FFmpeg remains strictly as last-resort fallback.
            let qsv_native_disabled = std::env::var("SOLUNAR_DISABLE_QSV_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !qsv_native_disabled && (ctx.f.vendor == MFX || ctx.f.driver == MFX) {
                unsafe {
                    let codec = mfx::qsv_enc_native_new_encoder(
                        ctx.d.device.unwrap_or(std::ptr::null_mut()),
                        ctx.f.luid,
                        ctx.f.data_format as i32,
                        ctx.d.width,
                        ctx.d.height,
                        ctx.d.kbitrate,
                        ctx.d.framerate,
                        ctx.d.gop,
                        flags,
                    );
                    if !codec.is_null() {
                        info!(
                            "VRam Encoder using native Intel oneVPL (fmt={:?}, {}x{}@{}fps, {}kbps, i444={}, hdr10={}, sdr10={})",
                            ctx.f.data_format,
                            ctx.d.width,
                            ctx.d.height,
                            ctx.d.framerate,
                            ctx.d.kbitrate,
                            i444,
                            hdr10,
                            sdr10
                        );
                        return Ok(Self {
                            backend: EncoderBackend::QsvNative,
                            codec,
                            frames: Box::into_raw(Box::new(Vec::<EncodeFrame>::new())),
                            ctx,
                        });
                    }
                    warn!(
                        "Native Intel oneVPL init failed (fmt={:?}, {}x{}, i444={}, hdr10={}, sdr10={}); falling back to FFmpeg",
                        ctx.f.data_format, ctx.d.width, ctx.d.height, i444, hdr10, sdr10
                    );
                }
            }
        }

        unsafe {
            let codec = ffmpeg::ffmpeg_vram_new_encoder(
                ctx.d.device.unwrap_or(std::ptr::null_mut()),
                ctx.f.luid,
                ctx.f.data_format as i32,
                ctx.d.width,
                ctx.d.height,
                ctx.d.kbitrate,
                ctx.d.framerate,
                ctx.d.gop,
                flags,
            );
            if codec.is_null() {
                return Err(());
            }
            Ok(Self {
                backend: EncoderBackend::Ffmpeg,
                codec,
                frames: Box::into_raw(Box::new(Vec::<EncodeFrame>::new())),
                ctx,
            })
        }
    }

    pub fn is_native_nvenc(&self) -> bool {
        #[cfg(windows)]
        {
            return self.backend == EncoderBackend::NvencNative;
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn is_native_amf(&self) -> bool {
        #[cfg(windows)]
        {
            return self.backend == EncoderBackend::AmfNative;
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn is_native_qsv(&self) -> bool {
        #[cfg(windows)]
        {
            return self.backend == EncoderBackend::QsvNative;
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn is_native_vram(&self) -> bool {
        #[cfg(windows)]
        {
            return !matches!(self.backend, EncoderBackend::Ffmpeg);
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn encode(&mut self, tex: *mut c_void, ms: i64) -> Result<&mut Vec<EncodeFrame>, i32> {
        unsafe {
            (&mut *self.frames).clear();
            let result = match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_encode(
                    self.codec,
                    tex,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
                #[cfg(windows)]
                EncoderBackend::AmfNative => amf::amf_enc_native_encode(
                    self.codec,
                    tex,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
                #[cfg(windows)]
                EncoderBackend::QsvNative => mfx::qsv_enc_native_encode(
                    self.codec,
                    tex,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
                EncoderBackend::Ffmpeg => ffmpeg::ffmpeg_vram_encode(
                    self.codec,
                    tex,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
            };
            if result != 0 {
                Err(result)
            } else {
                Ok(&mut *self.frames)
            }
        }
    }

    /// Re-encode the last successful input with the caller-supplied timestamp `ms`.
    pub fn encode_repeat(&mut self, ms: i64) -> Result<&mut Vec<EncodeFrame>, i32> {
        unsafe {
            (&mut *self.frames).clear();
            let result = match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_encode_repeat(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
                #[cfg(windows)]
                EncoderBackend::AmfNative => amf::amf_enc_native_encode_repeat(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
                #[cfg(windows)]
                EncoderBackend::QsvNative => mfx::qsv_enc_native_encode_repeat(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
                EncoderBackend::Ffmpeg => ffmpeg::ffmpeg_vram_encode_repeat(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                    ms,
                ),
            };
            if result != 0 {
                Err(result)
            } else {
                Ok(&mut *self.frames)
            }
        }
    }

    extern "C" fn callback(data: *const u8, size: c_int, key: i32, obj: *const c_void, pts: i64) {
        unsafe {
            let frames = &mut *(obj as *mut Vec<EncodeFrame>);
            frames.push(EncodeFrame {
                data: from_raw_parts(data, size as usize).to_vec(),
                pts,
                key,
            });
        }
    }

    pub fn set_bitrate(&mut self, kbs: i32) -> Result<(), i32> {
        unsafe {
            let rc = match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_set_bitrate(self.codec, kbs),
                #[cfg(windows)]
                EncoderBackend::AmfNative => amf::amf_enc_native_set_bitrate(self.codec, kbs),
                #[cfg(windows)]
                EncoderBackend::QsvNative => mfx::qsv_enc_native_set_bitrate(self.codec, kbs),
                EncoderBackend::Ffmpeg => ffmpeg::ffmpeg_vram_set_bitrate(self.codec, kbs),
            };
            match rc {
                0 => Ok(()),
                err => Err(err),
            }
        }
    }

    pub fn set_framerate(&mut self, framerate: i32) -> Result<(), i32> {
        unsafe {
            let rc = match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_set_framerate(self.codec, framerate),
                #[cfg(windows)]
                EncoderBackend::AmfNative => {
                    amf::amf_enc_native_set_framerate(self.codec, framerate)
                }
                #[cfg(windows)]
                EncoderBackend::QsvNative => {
                    mfx::qsv_enc_native_set_framerate(self.codec, framerate)
                }
                EncoderBackend::Ffmpeg => ffmpeg::ffmpeg_vram_set_framerate(self.codec, framerate),
            };
            match rc {
                0 => Ok(()),
                err => Err(err),
            }
        }
    }

    /// Request an immediate IDR keyframe with inline SPS/PPS on the next encoded frame.
    pub fn force_idr(&mut self) -> Result<(), i32> {
        unsafe {
            let rc = match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_force_idr(self.codec),
                #[cfg(windows)]
                EncoderBackend::AmfNative => amf::amf_enc_native_force_idr(self.codec),
                #[cfg(windows)]
                EncoderBackend::QsvNative => mfx::qsv_enc_native_force_idr(self.codec),
                EncoderBackend::Ffmpeg => 0,
            };
            match rc {
                0 => Ok(()),
                err => Err(err),
            }
        }
    }

    /// Atomically apply runtime encoder control parameters (reserved for upper-layer
    /// adaptive frame pacing + SLNP feedback loop).
    pub fn set_runtime_params(&mut self, params: &EncoderControlParams) -> Result<(), i32> {
        match self.backend {
            #[cfg(windows)]
            EncoderBackend::NvencNative => {
                let raw = nv::NvencNativeRuntimeParams {
                    kbitrate: params.kbitrate.unwrap_or(0),
                    framerate: params.framerate.unwrap_or(0),
                    vbv_window_ms: params.vbv_window_ms.unwrap_or(-1),
                    max_frame_bytes: match params.max_frame_bytes {
                        Some(Some(b)) => b.min(i32::MAX as u32) as i32,
                        Some(None) => -1,
                        None => 0,
                    },
                    min_qp: match params.min_qp {
                        Some(Some(qp)) => qp.min(51) as i32,
                        Some(None) => -2,
                        None => -1,
                    },
                    max_qp: match params.max_qp {
                        Some(Some(qp)) => qp.clamp(1, 51) as i32,
                        Some(None) => -2,
                        None => -1,
                    },
                    force_idr: if params.force_idr { 1 } else { 0 },
                };
                let rc = unsafe { nv::nvenc_native_set_runtime_params(self.codec, &raw) };
                if rc == 0 {
                    Ok(())
                } else {
                    Err(rc)
                }
            }
            #[cfg(windows)]
            EncoderBackend::AmfNative => {
                let raw = amf::AmfNativeRuntimeParams {
                    kbitrate: params.kbitrate.unwrap_or(0),
                    framerate: params.framerate.unwrap_or(0),
                    vbv_window_ms: params.vbv_window_ms.unwrap_or(-1),
                    max_frame_bytes: match params.max_frame_bytes {
                        Some(Some(b)) => b.min(i32::MAX as u32) as i32,
                        Some(None) => -1,
                        None => 0,
                    },
                    min_qp: match params.min_qp {
                        Some(Some(qp)) => qp.min(51) as i32,
                        Some(None) => -2,
                        None => -1,
                    },
                    max_qp: match params.max_qp {
                        Some(Some(qp)) => qp.clamp(1, 51) as i32,
                        Some(None) => -2,
                        None => -1,
                    },
                    force_idr: if params.force_idr { 1 } else { 0 },
                };
                let rc = unsafe { amf::amf_enc_native_set_runtime_params(self.codec, &raw) };
                if rc == 0 {
                    Ok(())
                } else {
                    Err(rc)
                }
            }
            #[cfg(windows)]
            EncoderBackend::QsvNative => {
                let raw = mfx::QsvNativeRuntimeParams {
                    kbitrate: params.kbitrate.unwrap_or(0),
                    framerate: params.framerate.unwrap_or(0),
                    vbv_window_ms: params.vbv_window_ms.unwrap_or(-1),
                    max_frame_bytes: match params.max_frame_bytes {
                        Some(Some(b)) => b.min(i32::MAX as u32) as i32,
                        Some(None) => -1,
                        None => 0,
                    },
                    min_qp: match params.min_qp {
                        Some(Some(qp)) => qp.min(51) as i32,
                        Some(None) => -2,
                        None => -1,
                    },
                    max_qp: match params.max_qp {
                        Some(Some(qp)) => qp.clamp(1, 51) as i32,
                        Some(None) => -2,
                        None => -1,
                    },
                    force_idr: if params.force_idr { 1 } else { 0 },
                };
                let rc = unsafe { mfx::qsv_enc_native_set_runtime_params(self.codec, &raw) };
                if rc == 0 {
                    Ok(())
                } else {
                    Err(rc)
                }
            }
            EncoderBackend::Ffmpeg => {
                if let Some(fps) = params.framerate {
                    if fps > 0 {
                        self.set_framerate(fps)?;
                    }
                }
                if let Some(kbps) = params.kbitrate {
                    if kbps > 0 {
                        self.set_bitrate(kbps)?;
                    }
                }
                Ok(())
            }
        }
    }

    /// Query the latest hardware encoder telemetry snapshot.
    pub fn telemetry(&self) -> Option<EncoderTelemetry> {
        match self.backend {
            #[cfg(windows)]
            EncoderBackend::NvencNative => {
                let mut raw = nv::NvencNativeTelemetry {
                    frames_encoded: 0,
                    idr_count: 0,
                    reconfig_count: 0,
                    last_encode_us: 0,
                    last_convert_us: 0,
                    avg_encode_us: 0,
                    last_frame_bytes: 0,
                    last_frame_qp: 0,
                    last_frame_satd: 0,
                    last_frame_is_key: 0,
                    current_bitrate_kbps: 0,
                    current_framerate: 0,
                    current_vbv_bits: 0,
                    current_max_frame_bytes: 0,
                    current_min_qp: -1,
                    current_max_qp: -1,
                };
                let rc = unsafe { nv::nvenc_native_get_telemetry(self.codec, &mut raw) };
                if rc == 0 {
                    Some(EncoderTelemetry {
                        frames_encoded: raw.frames_encoded,
                        idr_count: raw.idr_count,
                        reconfig_count: raw.reconfig_count,
                        last_encode_us: raw.last_encode_us,
                        last_convert_us: raw.last_convert_us,
                        avg_encode_us: raw.avg_encode_us,
                        last_frame_bytes: raw.last_frame_bytes,
                        last_frame_qp: raw.last_frame_qp,
                        last_frame_satd: raw.last_frame_satd,
                        last_frame_is_key: raw.last_frame_is_key != 0,
                        current_bitrate_kbps: raw.current_bitrate_kbps,
                        current_framerate: raw.current_framerate,
                        current_vbv_bits: raw.current_vbv_bits,
                        current_max_frame_bytes: raw.current_max_frame_bytes,
                        current_min_qp: if raw.current_min_qp >= 0 {
                            Some(raw.current_min_qp as u8)
                        } else {
                            None
                        },
                        current_max_qp: if raw.current_max_qp >= 0 {
                            Some(raw.current_max_qp as u8)
                        } else {
                            None
                        },
                    })
                } else {
                    None
                }
            }
            #[cfg(windows)]
            EncoderBackend::AmfNative => {
                let mut raw = amf::AmfNativeTelemetry {
                    frames_encoded: 0,
                    idr_count: 0,
                    reconfig_count: 0,
                    last_encode_us: 0,
                    last_convert_us: 0,
                    avg_encode_us: 0,
                    last_frame_bytes: 0,
                    last_frame_qp: 0,
                    last_frame_satd: 0,
                    last_frame_is_key: 0,
                    current_bitrate_kbps: 0,
                    current_framerate: 0,
                    current_vbv_bits: 0,
                    current_max_frame_bytes: 0,
                    current_min_qp: -1,
                    current_max_qp: -1,
                };
                let rc = unsafe { amf::amf_enc_native_get_telemetry(self.codec, &mut raw) };
                if rc == 0 {
                    Some(EncoderTelemetry {
                        frames_encoded: raw.frames_encoded,
                        idr_count: raw.idr_count,
                        reconfig_count: raw.reconfig_count,
                        last_encode_us: raw.last_encode_us,
                        last_convert_us: raw.last_convert_us,
                        avg_encode_us: raw.avg_encode_us,
                        last_frame_bytes: raw.last_frame_bytes,
                        last_frame_qp: raw.last_frame_qp,
                        last_frame_satd: raw.last_frame_satd,
                        last_frame_is_key: raw.last_frame_is_key != 0,
                        current_bitrate_kbps: raw.current_bitrate_kbps,
                        current_framerate: raw.current_framerate,
                        current_vbv_bits: raw.current_vbv_bits,
                        current_max_frame_bytes: raw.current_max_frame_bytes,
                        current_min_qp: if raw.current_min_qp >= 0 {
                            Some(raw.current_min_qp as u8)
                        } else {
                            None
                        },
                        current_max_qp: if raw.current_max_qp >= 0 {
                            Some(raw.current_max_qp as u8)
                        } else {
                            None
                        },
                    })
                } else {
                    None
                }
            }
            #[cfg(windows)]
            EncoderBackend::QsvNative => {
                let mut raw = mfx::QsvNativeTelemetry {
                    frames_encoded: 0,
                    idr_count: 0,
                    reconfig_count: 0,
                    last_encode_us: 0,
                    last_convert_us: 0,
                    avg_encode_us: 0,
                    last_frame_bytes: 0,
                    last_frame_qp: 0,
                    last_frame_satd: 0,
                    last_frame_is_key: 0,
                    current_bitrate_kbps: 0,
                    current_framerate: 0,
                    current_vbv_bits: 0,
                    current_max_frame_bytes: 0,
                    current_min_qp: -1,
                    current_max_qp: -1,
                };
                let rc = unsafe { mfx::qsv_enc_native_get_telemetry(self.codec, &mut raw) };
                if rc == 0 {
                    Some(EncoderTelemetry {
                        frames_encoded: raw.frames_encoded,
                        idr_count: raw.idr_count,
                        reconfig_count: raw.reconfig_count,
                        last_encode_us: raw.last_encode_us,
                        last_convert_us: raw.last_convert_us,
                        avg_encode_us: raw.avg_encode_us,
                        last_frame_bytes: raw.last_frame_bytes,
                        last_frame_qp: raw.last_frame_qp,
                        last_frame_satd: raw.last_frame_satd,
                        last_frame_is_key: raw.last_frame_is_key != 0,
                        current_bitrate_kbps: raw.current_bitrate_kbps,
                        current_framerate: raw.current_framerate,
                        current_vbv_bits: raw.current_vbv_bits,
                        current_max_frame_bytes: raw.current_max_frame_bytes,
                        current_min_qp: if raw.current_min_qp >= 0 {
                            Some(raw.current_min_qp as u8)
                        } else {
                            None
                        },
                        current_max_qp: if raw.current_max_qp >= 0 {
                            Some(raw.current_max_qp as u8)
                        } else {
                            None
                        },
                    })
                } else {
                    None
                }
            }
            EncoderBackend::Ffmpeg => None,
        }
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe {
            match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_destroy_encoder(self.codec),
                #[cfg(windows)]
                EncoderBackend::AmfNative => amf::amf_enc_native_destroy_encoder(self.codec),
                #[cfg(windows)]
                EncoderBackend::QsvNative => mfx::qsv_enc_native_destroy_encoder(self.codec),
                EncoderBackend::Ffmpeg => {
                    let _ = ffmpeg::ffmpeg_vram_destroy_encoder(self.codec);
                }
            }
            self.codec = std::ptr::null_mut();
            let _ = Box::from_raw(self.frames);
            trace!("Encoder dropped");
        }
    }
}

pub struct EncodeFrame {
    pub data: Vec<u8>,
    pub pts: i64,
    pub key: i32,
}

impl Display for EncodeFrame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "encode len:{}, key:{}", self.data.len(), self.key)
    }
}

pub fn available(d: DynamicContext) -> Vec<FeatureContext> {
    use log::debug;

    let mut outputs = Vec::<FeatureContext>::new();
    let mut exclude_luid_formats = Vec::<(i64, i32)>::new();

    #[cfg(windows)]
    let mut need_ffmpeg_fallback = false;
    #[cfg(not(windows))]
    let need_ffmpeg_fallback = true;

    #[cfg(windows)]
    {
        use crate::common::DataFormat::{AV1, H264, H265};

        let nv_disabled = std::env::var("SOLUNAR_DISABLE_NVENC_NATIVE")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let amf_disabled = std::env::var("SOLUNAR_DISABLE_AMF_NATIVE")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let qsv_disabled = std::env::var("SOLUNAR_DISABLE_QSV_NATIVE")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);

        let adapters = crate::common::enum_dxgi_adapters();
        if adapters.is_empty() {
            need_ffmpeg_fallback = true;
        }
        let w = if d.width > 0 { d.width } else { 1280 };
        let h = if d.height > 0 { d.height } else { 720 };
        let kbps = if d.kbitrate > 0 { d.kbitrate } else { 5000 };
        let fps = if d.framerate > 0 { d.framerate } else { 60 };
        let gop = if d.gop > 0 { d.gop } else { crate::common::MAX_GOP as i32 };

        for (luid, vendor) in adapters {
            let vendor_disabled = match vendor {
                NV => nv_disabled,
                AMF => amf_disabled,
                MFX => qsv_disabled,
                _ => true,
            };
            if vendor_disabled {
                need_ffmpeg_fallback = true;
                continue;
            }
            for fmt in [H264, H265, AV1] {
                let ok = unsafe {
                    match vendor {
                        NV => {
                            let enc = nv::nvenc_native_new_encoder(
                                std::ptr::null_mut(),
                                luid,
                                fmt as i32,
                                w,
                                h,
                                kbps,
                                fps,
                                gop,
                                0,
                            );
                            if !enc.is_null() {
                                nv::nvenc_native_destroy_encoder(enc);
                                true
                            } else {
                                false
                            }
                        }
                        AMF => {
                            let enc = amf::amf_enc_native_new_encoder(
                                std::ptr::null_mut(),
                                luid,
                                fmt as i32,
                                w,
                                h,
                                kbps,
                                fps,
                                gop,
                                0,
                            );
                            if !enc.is_null() {
                                amf::amf_enc_native_destroy_encoder(enc);
                                true
                            } else {
                                false
                            }
                        }
                        MFX => {
                            let enc = mfx::qsv_enc_native_new_encoder(
                                std::ptr::null_mut(),
                                luid,
                                fmt as i32,
                                w,
                                h,
                                kbps,
                                fps,
                                gop,
                                0,
                            );
                            if !enc.is_null() {
                                mfx::qsv_enc_native_destroy_encoder(enc);
                                true
                            } else {
                                false
                            }
                        }
                        _ => false,
                    }
                };
                if ok {
                    info!(
                        "Native VRAM encoder available: vendor={:?}, luid={}, format={:?}",
                        vendor, luid, fmt
                    );
                    exclude_luid_formats.push((luid, fmt as i32));
                    outputs.push(FeatureContext {
                        driver: FFMPEG,
                        vendor: vendor.clone(),
                        data_format: fmt,
                        luid,
                    });
                } else {
                    debug!(
                        "Native VRAM encoder probe skipped/unsupported: vendor={:?}, luid={}, format={:?}",
                        vendor, luid, fmt
                    );
                }
            }
        }
    }

    if !need_ffmpeg_fallback {
        return outputs;
    }

    let mut natives: Vec<_> = vec![];
    natives.append(
        &mut ffmpeg::possible_support_encoders()
            .drain(..)
            .map(|n| (FFMPEG, n))
            .collect(),
    );
    let inputs: Vec<EncodeContext> = natives
        .drain(..)
        .map(|(driver, n)| EncodeContext {
            f: FeatureContext {
                driver: driver.clone(),
                vendor: driver, // Initially set vendor same as driver, will be updated by test results
                data_format: n.format,
                luid: 0,
            },
            d,
        })
        .collect();

    for input in inputs {
        debug!(
            "Testing vram encoder (FFmpeg fallback): driver={:?}, format={:?}",
            input.f.driver, input.f.data_format
        );

        let mut luids: Vec<i64> = vec![0; crate::vram::MAX_ADATERS];
        let mut vendors: Vec<i32> = vec![0; crate::vram::MAX_ADATERS];
        let mut desc_count: i32 = 0;

        let (excluded_luids, exclude_formats): (Vec<i64>, Vec<i32>) = exclude_luid_formats
            .iter()
            .map(|(luid, format)| (*luid, *format))
            .unzip();

        let result = unsafe {
            ffmpeg::ffmpeg_vram_test_encode(
                luids.as_mut_ptr(),
                vendors.as_mut_ptr(),
                luids.len() as _,
                &mut desc_count,
                input.f.data_format as i32,
                input.d.width,
                input.d.height,
                input.d.kbitrate,
                input.d.framerate,
                input.d.gop,
                excluded_luids.as_ptr(),
                exclude_formats.as_ptr(),
                exclude_luid_formats.len() as i32,
            )
        };

        if result == 0 {
            if desc_count as usize <= luids.len() {
                debug!(
                    "vram encoder test passed: driver={:?}, adapters={}",
                    input.f.driver, desc_count
                );
                for i in 0..desc_count as usize {
                    let mut f = input.f.clone();
                    f.luid = luids[i];
                    f.vendor = match vendors[i] {
                        0 => NV,
                        1 => AMF,
                        2 => MFX,
                        _ => {
                            log::error!(
                                "Unexpected vendor value encountered: {}. Skipping.",
                                vendors[i]
                            );
                            continue;
                        }
                    };
                    exclude_luid_formats.push((luids[i], f.data_format as i32));
                    outputs.push(f);
                }
            }
        } else {
            debug!(
                "vram encoder test failed: driver={:?}, error={}",
                input.f.driver, result
            );
        }
    }

    outputs
}
