use crate::{
    common::Driver::*,
    ffmpeg::init_av_log,
    vram::{ffmpeg, DynamicContext, EncodeContext, FeatureContext},
};
#[cfg(windows)]
use crate::vram::nv;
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
        if ctx.f.driver != FFMPEG && ctx.f.driver != NV {
            return Err(());
        }
        let flags = (if i444 { 1 } else { 0 })
            | (if hdr10 { 2 } else { 0 })
            | (if sdr10 { 4 } else { 0 });

        // Primary path on Windows NVIDIA GPUs: native D3D11 + NVENC 12.1 zero-copy encoder
        // (no FFmpeg in the hot path). Set SOLUNAR_DISABLE_NVENC_NATIVE=1 for A/B comparison
        // or debugging; FFmpeg remains strictly as last-resort fallback if native init fails.
        #[cfg(windows)]
        {
            let native_disabled = std::env::var("SOLUNAR_DISABLE_NVENC_NATIVE")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            if !native_disabled && (ctx.f.vendor == NV || ctx.f.driver == NV) {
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
                EncoderBackend::Ffmpeg => ffmpeg::ffmpeg_vram_set_framerate(self.codec, framerate),
            };
            match rc {
                0 => Ok(()),
                err => Err(err),
            }
        }
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe {
            match self.backend {
                #[cfg(windows)]
                EncoderBackend::NvencNative => nv::nvenc_native_destroy_encoder(self.codec),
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

    let mut outputs = Vec::<EncodeContext>::new();
    let mut exclude_luid_formats = Vec::<(i64, i32)>::new();

    for input in inputs {
        debug!(
            "Testing vram encoder: driver={:?}, format={:?}",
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
                    let mut input = input.clone();
                    input.f.luid = luids[i];
                    input.f.vendor = match vendors[i] {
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
                    exclude_luid_formats.push((luids[i], input.f.data_format as i32));
                    outputs.push(input);
                }
            }
        } else {
            debug!(
                "vram encoder test failed: driver={:?}, error={}",
                input.f.driver, result
            );
        }
    }

    let result: Vec<_> = outputs.drain(..).map(|e| e.f).collect();
    result
}
