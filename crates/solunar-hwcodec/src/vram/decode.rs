// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

use crate::{
    common::{DataFormat::*, Driver::*},
    ffmpeg::init_av_log,
    vram::{ffmpeg, DecodeContext, DecoderControlParams, DecoderTelemetry},
};
#[cfg(windows)]
use crate::vram::{amf, mfx, nv};
use log::{info, trace, warn};
use std::ffi::c_void;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DecoderBackend {
    #[cfg(windows)]
    NvdecNative,
    #[cfg(windows)]
    AmfNative,
    #[cfg(windows)]
    QsvNative,
    Ffmpeg,
}

pub struct Decoder {
    backend: DecoderBackend,
    codec: *mut c_void,
    frames: *mut Vec<DecodeFrame>,
    pub ctx: DecodeContext,
}

unsafe impl Send for Decoder {}
unsafe impl Sync for Decoder {}

extern "C" {
    fn hwcodec_get_d3d11_texture_width_height(
        texture: *mut c_void,
        width: *mut i32,
        height: *mut i32,
    );
}

impl Decoder {
    pub fn new(ctx: DecodeContext) -> Result<Self, ()> {
        init_av_log();
        if ctx.driver != FFMPEG && ctx.driver != NV && ctx.driver != AMF && ctx.driver != MFX {
            return Err(());
        }

        #[cfg(windows)]
        {
            // Primary path on Windows NVIDIA GPUs: native D3D11 + CUDA + CUVID zero-copy
            // decoder (H.264 / H.265 / AV1, 8-bit NV12 / 10-bit P016 SDR & HDR10 / 4:4:4,
            // zero FFmpeg on the hot path). Set SOLUNAR_DISABLE_NVDEC_NATIVE=1 for A/B
            // comparison or debugging; FFmpeg remains strictly as last-resort fallback.
            let nv_native_disabled = std::env::var("SOLUNAR_DISABLE_NVDEC_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !nv_native_disabled && (ctx.vendor == NV || ctx.driver == NV) {
                unsafe {
                    let codec = nv::nvdec_native_new_decoder(
                        ctx.device.unwrap_or(std::ptr::null_mut()),
                        ctx.luid,
                        ctx.data_format as i32,
                    );
                    if !codec.is_null() {
                        info!(
                            "VRam Decoder using native NVDEC (fmt={:?}, luid={})",
                            ctx.data_format, ctx.luid
                        );
                        return Ok(Self {
                            backend: DecoderBackend::NvdecNative,
                            codec,
                            frames: Box::into_raw(Box::new(Vec::<DecodeFrame>::new())),
                            ctx,
                        });
                    }
                    warn!(
                        "Native NVDEC init failed (fmt={:?}, luid={}); falling back to FFmpeg",
                        ctx.data_format, ctx.luid
                    );
                }
            }

            // Primary path on Windows AMD GPUs: native D3D11 + AMF v1.5.3 zero-copy decoder
            // (H.264 / H.265 / AV1, 8-bit NV12 / 10-bit P010 SDR & HDR10).
            let amf_native_disabled = std::env::var("SOLUNAR_DISABLE_AMF_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !amf_native_disabled && (ctx.vendor == AMF || ctx.driver == AMF) {
                unsafe {
                    let codec = amf::amf_dec_native_new_decoder(
                        ctx.device.unwrap_or(std::ptr::null_mut()),
                        ctx.luid,
                        ctx.data_format as i32,
                    );
                    if !codec.is_null() {
                        info!(
                            "VRam Decoder using native AMF v1.5.3 (fmt={:?}, luid={})",
                            ctx.data_format, ctx.luid
                        );
                        return Ok(Self {
                            backend: DecoderBackend::AmfNative,
                            codec,
                            frames: Box::into_raw(Box::new(Vec::<DecodeFrame>::new())),
                            ctx,
                        });
                    }
                    warn!(
                        "Native AMF decoder init failed (fmt={:?}, luid={}); falling back to FFmpeg",
                        ctx.data_format, ctx.luid
                    );
                }
            }

            // Primary path on Windows Intel GPUs: native D3D11 + Intel oneVPL (libvpl v2.18.0)
            // zero-copy decoder (H.264 / H.265 / AV1, 8-bit NV12 / 10-bit P010 SDR & HDR10).
            let qsv_native_disabled = std::env::var("SOLUNAR_DISABLE_QSV_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !qsv_native_disabled && (ctx.vendor == MFX || ctx.driver == MFX) {
                unsafe {
                    let codec = mfx::qsv_dec_native_new_decoder(
                        ctx.device.unwrap_or(std::ptr::null_mut()),
                        ctx.luid,
                        ctx.data_format as i32,
                    );
                    if !codec.is_null() {
                        info!(
                            "VRam Decoder using native Intel oneVPL (fmt={:?}, luid={})",
                            ctx.data_format, ctx.luid
                        );
                        return Ok(Self {
                            backend: DecoderBackend::QsvNative,
                            codec,
                            frames: Box::into_raw(Box::new(Vec::<DecodeFrame>::new())),
                            ctx,
                        });
                    }
                    warn!(
                        "Native Intel oneVPL decoder init failed (fmt={:?}, luid={}); falling back to FFmpeg",
                        ctx.data_format, ctx.luid
                    );
                }
            }
        }

        unsafe {
            let codec = ffmpeg::ffmpeg_vram_new_decoder(
                ctx.device.unwrap_or(std::ptr::null_mut()),
                ctx.luid,
                ctx.data_format as i32,
            );
            if codec.is_null() {
                return Err(());
            }
            Ok(Self {
                backend: DecoderBackend::Ffmpeg,
                codec,
                frames: Box::into_raw(Box::new(Vec::<DecodeFrame>::new())),
                ctx,
            })
        }
    }

    pub fn is_native_nvdec(&self) -> bool {
        #[cfg(windows)]
        {
            return self.backend == DecoderBackend::NvdecNative;
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn is_native_amf(&self) -> bool {
        #[cfg(windows)]
        {
            return self.backend == DecoderBackend::AmfNative;
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn is_native_qsv(&self) -> bool {
        #[cfg(windows)]
        {
            return self.backend == DecoderBackend::QsvNative;
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn is_native_vram(&self) -> bool {
        #[cfg(windows)]
        {
            return !matches!(self.backend, DecoderBackend::Ffmpeg);
        }
        #[cfg(not(windows))]
        {
            false
        }
    }

    pub fn decode(&mut self, packet: &[u8]) -> Result<&mut Vec<DecodeFrame>, i32> {
        unsafe {
            (&mut *self.frames).clear();
            let ret = match self.backend {
                #[cfg(windows)]
                DecoderBackend::NvdecNative => nv::nvdec_native_decode(
                    self.codec,
                    packet.as_ptr(),
                    packet.len() as i32,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
                #[cfg(windows)]
                DecoderBackend::AmfNative => amf::amf_dec_native_decode(
                    self.codec,
                    packet.as_ptr(),
                    packet.len() as i32,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
                #[cfg(windows)]
                DecoderBackend::QsvNative => mfx::qsv_dec_native_decode(
                    self.codec,
                    packet.as_ptr(),
                    packet.len() as i32,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
                DecoderBackend::Ffmpeg => ffmpeg::ffmpeg_vram_decode(
                    self.codec,
                    packet.as_ptr() as _,
                    packet.len() as _,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
            };

            if ret != 0 {
                Err(ret)
            } else {
                Ok(&mut *self.frames)
            }
        }
    }

    /// Flush any buffered frames in the hardware decoder.
    pub fn flush(&mut self) -> Result<&mut Vec<DecodeFrame>, i32> {
        unsafe {
            (&mut *self.frames).clear();
            let ret = match self.backend {
                #[cfg(windows)]
                DecoderBackend::NvdecNative => nv::nvdec_native_flush(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
                #[cfg(windows)]
                DecoderBackend::AmfNative => amf::amf_dec_native_flush(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
                #[cfg(windows)]
                DecoderBackend::QsvNative => mfx::qsv_dec_native_flush(
                    self.codec,
                    Some(Self::callback),
                    self.frames as *mut _ as *mut c_void,
                ),
                DecoderBackend::Ffmpeg => 0,
            };
            if ret != 0 {
                Err(ret)
            } else {
                Ok(&mut *self.frames)
            }
        }
    }

    /// Configure maximum display delay in frames (0 = immediate zero-latency display).
    pub fn set_max_display_delay(&mut self, max_delay: u32) -> Result<(), i32> {
        let rc = match self.backend {
            #[cfg(windows)]
            DecoderBackend::NvdecNative => unsafe {
                nv::nvdec_native_set_max_display_delay(self.codec, max_delay)
            },
            #[cfg(windows)]
            DecoderBackend::AmfNative => unsafe {
                amf::amf_dec_native_set_max_display_delay(self.codec, max_delay)
            },
            #[cfg(windows)]
            DecoderBackend::QsvNative => unsafe {
                mfx::qsv_dec_native_set_max_display_delay(self.codec, max_delay)
            },
            DecoderBackend::Ffmpeg => 0,
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    /// Apply runtime decoder control parameters (reserved for upper-layer pacing / SLNP).
    pub fn apply_control(
        &mut self,
        params: &DecoderControlParams,
    ) -> Result<&mut Vec<DecodeFrame>, i32> {
        if let Some(delay) = params.max_display_delay {
            self.set_max_display_delay(delay)?;
        }
        if params.flush {
            self.flush()
        } else {
            unsafe {
                (&mut *self.frames).clear();
                Ok(&mut *self.frames)
            }
        }
    }

    /// Query the latest hardware decoder telemetry snapshot.
    pub fn telemetry(&self) -> Option<DecoderTelemetry> {
        match self.backend {
            #[cfg(windows)]
            DecoderBackend::NvdecNative => {
                let mut raw = nv::NvdecNativeTelemetry {
                    frames_decoded: 0,
                    reconfig_count: 0,
                    error_count: 0,
                    last_decode_us: 0,
                    last_convert_us: 0,
                    avg_decode_us: 0,
                    width: 0,
                    height: 0,
                    bit_depth: 0,
                    chroma_format: 0,
                    is_hdr10: 0,
                    dpb_surfaces: 0,
                    max_display_delay: 0,
                    direct_interop: 0,
                };
                let rc = unsafe { nv::nvdec_native_get_telemetry(self.codec, &mut raw) };
                if rc == 0 {
                    Some(DecoderTelemetry {
                        frames_decoded: raw.frames_decoded,
                        reconfig_count: raw.reconfig_count,
                        error_count: raw.error_count,
                        last_decode_us: raw.last_decode_us,
                        last_convert_us: raw.last_convert_us,
                        avg_decode_us: raw.avg_decode_us,
                        width: raw.width,
                        height: raw.height,
                        bit_depth: raw.bit_depth,
                        chroma_format: raw.chroma_format,
                        is_hdr10: raw.is_hdr10 != 0,
                        dpb_surfaces: raw.dpb_surfaces,
                        max_display_delay: raw.max_display_delay,
                        direct_interop: raw.direct_interop != 0,
                    })
                } else {
                    None
                }
            }
            #[cfg(windows)]
            DecoderBackend::AmfNative => {
                let mut raw = amf::AmfNativeDecTelemetry {
                    frames_decoded: 0,
                    reconfig_count: 0,
                    error_count: 0,
                    last_decode_us: 0,
                    last_convert_us: 0,
                    avg_decode_us: 0,
                    width: 0,
                    height: 0,
                    bit_depth: 0,
                    chroma_format: 0,
                    is_hdr10: 0,
                    dpb_surfaces: 0,
                    max_display_delay: 0,
                    direct_interop: 0,
                };
                let rc = unsafe { amf::amf_dec_native_get_telemetry(self.codec, &mut raw) };
                if rc == 0 {
                    Some(DecoderTelemetry {
                        frames_decoded: raw.frames_decoded,
                        reconfig_count: raw.reconfig_count,
                        error_count: raw.error_count,
                        last_decode_us: raw.last_decode_us,
                        last_convert_us: raw.last_convert_us,
                        avg_decode_us: raw.avg_decode_us,
                        width: raw.width,
                        height: raw.height,
                        bit_depth: raw.bit_depth,
                        chroma_format: raw.chroma_format,
                        is_hdr10: raw.is_hdr10 != 0,
                        dpb_surfaces: raw.dpb_surfaces,
                        max_display_delay: raw.max_display_delay,
                        direct_interop: raw.direct_interop != 0,
                    })
                } else {
                    None
                }
            }
            #[cfg(windows)]
            DecoderBackend::QsvNative => {
                let mut raw = mfx::QsvNativeDecTelemetry {
                    frames_decoded: 0,
                    reconfig_count: 0,
                    error_count: 0,
                    last_decode_us: 0,
                    last_convert_us: 0,
                    avg_decode_us: 0,
                    width: 0,
                    height: 0,
                    bit_depth: 0,
                    chroma_format: 0,
                    is_hdr10: 0,
                    dpb_surfaces: 0,
                    max_display_delay: 0,
                    direct_interop: 0,
                };
                let rc = unsafe { mfx::qsv_dec_native_get_telemetry(self.codec, &mut raw) };
                if rc == 0 {
                    Some(DecoderTelemetry {
                        frames_decoded: raw.frames_decoded,
                        reconfig_count: raw.reconfig_count,
                        error_count: raw.error_count,
                        last_decode_us: raw.last_decode_us,
                        last_convert_us: raw.last_convert_us,
                        avg_decode_us: raw.avg_decode_us,
                        width: raw.width,
                        height: raw.height,
                        bit_depth: raw.bit_depth,
                        chroma_format: raw.chroma_format,
                        is_hdr10: raw.is_hdr10 != 0,
                        dpb_surfaces: raw.dpb_surfaces,
                        max_display_delay: raw.max_display_delay,
                        direct_interop: raw.direct_interop != 0,
                    })
                } else {
                    None
                }
            }
            DecoderBackend::Ffmpeg => None,
        }
    }

    unsafe extern "C" fn callback(texture: *mut c_void, obj: *const c_void) {
        let frames = &mut *(obj as *mut Vec<DecodeFrame>);
        let mut width = 0;
        let mut height = 0;
        hwcodec_get_d3d11_texture_width_height(texture, &mut width, &mut height);

        let frame = DecodeFrame {
            texture,
            width,
            height,
        };
        frames.push(frame);
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe {
            match self.backend {
                #[cfg(windows)]
                DecoderBackend::NvdecNative => nv::nvdec_native_destroy_decoder(self.codec),
                #[cfg(windows)]
                DecoderBackend::AmfNative => amf::amf_dec_native_destroy_decoder(self.codec),
                #[cfg(windows)]
                DecoderBackend::QsvNative => mfx::qsv_dec_native_destroy_decoder(self.codec),
                DecoderBackend::Ffmpeg => {
                    let _ = ffmpeg::ffmpeg_vram_destroy_decoder(self.codec);
                }
            }
            self.codec = std::ptr::null_mut();
            let _ = Box::from_raw(self.frames);
            trace!("Decoder dropped");
        }
    }
}

pub struct DecodeFrame {
    pub texture: *mut c_void,
    pub width: i32,
    pub height: i32,
}

pub fn available() -> Vec<DecodeContext> {
    use log::debug;

    let mut outputs = Vec::<DecodeContext>::new();
    let mut exclude_luid_formats = Vec::<(i64, i32)>::new();

    #[cfg(windows)]
    let mut need_ffmpeg_fallback = false;
    #[cfg(not(windows))]
    let need_ffmpeg_fallback = true;

    #[cfg(windows)]
    {
        let nv_disabled = std::env::var("SOLUNAR_DISABLE_NVDEC_NATIVE")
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
                            let dec = nv::nvdec_native_new_decoder(
                                std::ptr::null_mut(),
                                luid,
                                fmt as i32,
                            );
                            if !dec.is_null() {
                                nv::nvdec_native_destroy_decoder(dec);
                                true
                            } else {
                                false
                            }
                        }
                        AMF => {
                            let dec = amf::amf_dec_native_new_decoder(
                                std::ptr::null_mut(),
                                luid,
                                fmt as i32,
                            );
                            if !dec.is_null() {
                                amf::amf_dec_native_destroy_decoder(dec);
                                true
                            } else {
                                false
                            }
                        }
                        MFX => {
                            let dec = mfx::qsv_dec_native_new_decoder(
                                std::ptr::null_mut(),
                                luid,
                                fmt as i32,
                            );
                            if !dec.is_null() {
                                mfx::qsv_dec_native_destroy_decoder(dec);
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
                        "Native VRAM decoder available: vendor={:?}, luid={}, format={:?}",
                        vendor, luid, fmt
                    );
                    exclude_luid_formats.push((luid, fmt as i32));
                    outputs.push(DecodeContext {
                        device: None,
                        driver: FFMPEG,
                        vendor: vendor.clone(),
                        data_format: fmt,
                        luid,
                    });
                } else {
                    debug!(
                        "Native VRAM decoder probe skipped/unsupported: vendor={:?}, luid={}, format={:?}",
                        vendor, luid, fmt
                    );
                }
            }
        }
    }

    if !need_ffmpeg_fallback {
        return outputs;
    }

    let mut codecs: Vec<_> = vec![];
    codecs.append(
        &mut ffmpeg::possible_support_decoders()
            .drain(..)
            .map(|n| (FFMPEG, n))
            .collect(),
    );

    let inputs: Vec<DecodeContext> = codecs
        .drain(..)
        .map(|(driver, n)| DecodeContext {
            device: None,
            driver: driver.clone(),
            vendor: driver, // Initially set vendor same as driver, will be updated by test results
            data_format: n.data_format,
            luid: 0,
        })
        .collect();

    let buf264 = &crate::common::DATA_H264_720P[..];
    let buf265 = &crate::common::DATA_H265_720P[..];

    for input in inputs {
        debug!(
            "Testing vram decoder (FFmpeg fallback): driver={:?}, format={:?}",
            input.driver, input.data_format
        );

        let mut luids: Vec<i64> = vec![0; crate::vram::MAX_ADATERS];
        let mut vendors: Vec<i32> = vec![0; crate::vram::MAX_ADATERS];
        let mut desc_count: i32 = 0;

        let data = match input.data_format {
            H264 => buf264,
            H265 => buf265,
            _ => {
                debug!("Unsupported data format: {:?}, skipping", input.data_format);
                continue;
            }
        };

        let (excluded_luids, exclude_formats): (Vec<i64>, Vec<i32>) = exclude_luid_formats
            .iter()
            .map(|(luid, format)| (*luid, *format))
            .unzip();

        let result = unsafe {
            ffmpeg::ffmpeg_vram_test_decode(
                luids.as_mut_ptr(),
                vendors.as_mut_ptr(),
                luids.len() as _,
                &mut desc_count,
                input.data_format as i32,
                data.as_ptr() as *mut u8,
                data.len() as _,
                excluded_luids.as_ptr(),
                exclude_formats.as_ptr(),
                exclude_luid_formats.len() as i32,
            )
        };

        if result == 0 {
            if desc_count as usize <= luids.len() {
                debug!(
                    "vram decoder test passed: driver={:?}, adapters={}",
                    input.driver, desc_count
                );
                for i in 0..desc_count as usize {
                    let mut input = input.clone();
                    input.luid = luids[i];
                    input.vendor = match vendors[i] {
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
                    exclude_luid_formats.push((luids[i], input.data_format as i32));
                    outputs.push(input);
                }
            }
        } else {
            debug!(
                "vram decoder test failed: driver={:?}, error={}",
                input.driver, result
            );
        }
    }

    outputs
}
