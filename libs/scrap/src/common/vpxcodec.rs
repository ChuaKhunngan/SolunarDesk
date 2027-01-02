// https://github.com/astraw/vpx-encode
// https://github.com/astraw/env-libvpx-sys
// https://github.com/rust-av/vpx-rs/blob/master/src/decoder.rs
// https://github.com/chromium/chromium/blob/e7b24573bc2e06fed4749dd6b6abfce67f29052f/media/video/vpx_video_encoder.cc#L522

use hbb_common::anyhow::{anyhow, Context};
use hbb_common::log;
use hbb_common::ResultType;
use base::message_proto::{Chroma, EncodedVideoFrame, EncodedVideoFrames, VideoFrame};

use crate::codec::{base_bitrate, codec_thread_num, EncoderApi};
use crate::{EncodeInput, EncodeYuvFormat, GoogleImage, Pixfmt, STRIDE_ALIGN};

use super::vpx::{vp8e_enc_control_id::*, vpx_codec_err_t::*, *};
use crate::{generate_call_macro, generate_call_ptr_macro, Error, Result};
use hbb_common::bytes::Bytes;
use std::os::raw::{c_int, c_uint};
use std::{ptr, slice};

generate_call_macro!(call_vpx, false);
generate_call_macro!(call_vpx_allow_err, true);
generate_call_ptr_macro!(call_vpx_ptr);

#[derive(Debug)]
pub struct VpxNoOutput;

impl std::fmt::Display for VpxNoOutput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("no valid frame")
    }
}

impl std::error::Error for VpxNoOutput {}

#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub enum VpxVideoCodecId {
    VP8,
    VP9,
}

impl Default for VpxVideoCodecId {
    fn default() -> VpxVideoCodecId {
        VpxVideoCodecId::VP9
    }
}

pub struct VpxEncoder {
    ctx: vpx_codec_ctx_t,
    width: usize,
    height: usize,
    id: VpxVideoCodecId,
    i444: bool,
    yuvfmt: EncodeYuvFormat,
    max_bitrate_kbps: Option<u32>,
}

pub struct VpxDecoder {
    ctx: vpx_codec_ctx_t,
}

impl EncoderApi for VpxEncoder {
    fn new(cfg: crate::codec::EncoderCfg, i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        match cfg {
            crate::codec::EncoderCfg::VPX(config) => {
                let i = match config.codec {
                    VpxVideoCodecId::VP8 => call_vpx_ptr!(vpx_codec_vp8_cx()),
                    VpxVideoCodecId::VP9 => call_vpx_ptr!(vpx_codec_vp9_cx()),
                };
                let mut c = unsafe { std::mem::MaybeUninit::zeroed().assume_init() };
                call_vpx!(vpx_codec_enc_config_default(i, &mut c, 0));

                // https://www.webmproject.org/docs/encoder-parameters/
                // default: c.rc_min_quantizer = 0, c.rc_max_quantizer = 63
                // try rc_resize_allowed later

                c.g_w = config.width;
                c.g_h = config.height;
                c.g_timebase.num = 1;
                c.g_timebase.den = 1000; // Output timestamp precision
                c.g_pass = vpx_enc_pass::VPX_RC_ONE_PASS;
                c.g_lag_in_frames = 0; // Zero lookahead for realtime low-latency streaming
                c.rc_undershoot_pct = 95;
                // Disable encoder-side frame dropping so dragging windows or high-motion
                // scenes never get artificially throttled down to ~30fps in VP8/VP9/I444.
                c.rc_dropframe_thresh = 0;
                c.g_threads = codec_thread_num(32) as _;
                c.g_error_resilient = VPX_ERROR_RESILIENT_DEFAULT;
                // https://developers.google.com/media/vp9/bitrate-modes/
                // Constant Bitrate mode (CBR) is recommended for live streaming with VP9.
                c.rc_end_usage = vpx_rc_mode::VPX_CBR;
                if let Some(keyframe_interval) = config.keyframe_interval {
                    c.kf_min_dist = 0;
                    c.kf_max_dist = keyframe_interval as _;
                } else {
                    c.kf_mode = vpx_kf_mode::VPX_KF_DISABLED; // reduce bandwidth a lot
                }

                let (q_min, q_max) = Self::calc_q_values(config.quality);
                c.rc_min_quantizer = q_min;
                c.rc_max_quantizer = q_max;
                let mut target_br =
                    Self::bitrate(config.width as _, config.height as _, config.quality);
                if let Some(cap) = config.max_bitrate_kbps {
                    target_br = target_br.min(cap).max(100);
                }
                c.rc_target_bitrate = target_br;
                // https://chromium.googlesource.com/webm/libvpx/+/refs/heads/main/vp9/common/vp9_enums.h#29
                // https://chromium.googlesource.com/webm/libvpx/+/refs/heads/main/vp8/vp8_cx_iface.c#282
                c.g_profile = if i444 && config.codec == VpxVideoCodecId::VP9 {
                    1
                } else {
                    0
                };

                let mut ctx = Default::default();
                call_vpx!(vpx_codec_enc_init_ver(
                    &mut ctx,
                    i,
                    &c,
                    0,
                    VPX_ENCODER_ABI_VERSION as _
                ));

                if config.codec == VpxVideoCodecId::VP9 {
                    // Use maximum realtime speed (9 in modern libvpx; fall back to 8 if unsupported).
                    let cpu_used_err =
                        unsafe { vpx_codec_control_(&mut ctx, VP8E_SET_CPUUSED as _, 9 as c_int) };
                    if cpu_used_err != VPX_CODEC_OK {
                        call_vpx!(vpx_codec_control_(&mut ctx, VP8E_SET_CPUUSED as _, 8 as c_int));
                    }
                    // Enable row-level multi-threading + 2D tile grid so multi-core CPUs
                    // (especially Apple Silicon in 4K I444) saturate all encoder & decoder threads.
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_ROW_MT as _,
                        1 as c_int
                    ));
                    let tile_cols = ((config.width / 256).max(1) as f64)
                        .log2()
                        .floor()
                        .clamp(0.0, 6.0) as c_int;
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_TILE_COLUMNS as _,
                        tile_cols
                    ));
                    let tile_rows: c_int = if config.height >= 1440 {
                        2
                    } else if config.height >= 720 {
                        1
                    } else {
                        0
                    };
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_TILE_ROWS as _,
                        tile_rows
                    ));
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_FRAME_PARALLEL_DECODING as _,
                        1 as c_int
                    ));
                    // Screen-sharing realtime tuning (WebRTC-aligned).
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_TUNE_CONTENT as _,
                        vp9e_tune_content::VP9E_CONTENT_SCREEN as c_int
                    ));
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_AQ_MODE as _,
                        3 as c_int
                    ));
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP9E_SET_NOISE_SENSITIVITY as _,
                        0 as c_int
                    ));
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP8E_SET_STATIC_THRESHOLD as _,
                        1 as c_int
                    ));
                    call_vpx_allow_err!(vpx_codec_control_(
                        &mut ctx,
                        VP8E_SET_ENABLEAUTOALTREF as _,
                        0 as c_int
                    ));
                } else if config.codec == VpxVideoCodecId::VP8 {
                    // https://github.com/webmproject/libvpx/blob/972149cafeb71d6f08df89e91a0130d6a38c4b15/vpx/vp8cx.h#L172
                    // https://groups.google.com/a/webmproject.org/g/webm-discuss/c/DJhSrmfQ61M
                    call_vpx!(vpx_codec_control_(&mut ctx, VP8E_SET_CPUUSED as _, 12,));
                }

                Ok(Self {
                    ctx,
                    width: config.width as _,
                    height: config.height as _,
                    id: config.codec,
                    i444,
                    yuvfmt: Self::get_yuvfmt(config.width, config.height, i444),
                    max_bitrate_kbps: config.max_bitrate_kbps,
                })
            }
            _ => Err(anyhow!("encoder type mismatch")),
        }
    }

    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut frames = Vec::new();
        for ref frame in self
            .encode(ms, input.yuv()?, STRIDE_ALIGN)
            .with_context(|| "Failed to encode")?
        {
            frames.push(VpxEncoder::create_frame(frame));
        }
        // With g_lag_in_frames = 0 + VPX_DL_REALTIME, encode() emits packets synchronously.
        // Only flush if encode() produced no output so we skip a redundant FFI call per frame.
        if frames.is_empty() {
            for ref frame in self.flush().with_context(|| "Failed to flush")? {
                frames.push(VpxEncoder::create_frame(frame));
            }
        }

        if frames.len() > 0 {
            Ok(VpxEncoder::create_video_frame(self.id, frames))
        } else {
            Err(VpxNoOutput.into())
        }
    }

    fn yuvfmt(&self) -> crate::EncodeYuvFormat {
        self.yuvfmt.clone()
    }

    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        false
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let mut c = unsafe { *self.ctx.config.enc.to_owned() };
        let (q_min, q_max) = Self::calc_q_values(ratio);
        c.rc_min_quantizer = q_min;
        c.rc_max_quantizer = q_max;
        let mut target_br = Self::bitrate(self.width as _, self.height as _, ratio);
        if let Some(cap) = self.max_bitrate_kbps {
            target_br = target_br.min(cap).max(100);
        }
        c.rc_target_bitrate = target_br;
        call_vpx!(vpx_codec_enc_config_set(&mut self.ctx, &c));
        Ok(())
    }

    fn set_max_bitrate_kbps(&mut self, max_bitrate_kbps: Option<u32>) {
        self.max_bitrate_kbps = max_bitrate_kbps;
        if let Some(cap) = max_bitrate_kbps {
            let mut c = unsafe { *self.ctx.config.enc.to_owned() };
            if c.rc_target_bitrate > cap {
                c.rc_target_bitrate = cap.max(100);
                let _ = unsafe { vpx_codec_enc_config_set(&mut self.ctx, &c) };
            }
        }
    }

    #[cfg(any(feature = "vram", feature = "hwcodec"))]
    fn apply_runtime_control(
        &mut self,
        params: &crate::codec::EncoderControlParams,
    ) -> ResultType<()> {
        let mut c = unsafe { *self.ctx.config.enc.to_owned() };
        if let Some(br) = params.kbitrate {
            let mut target_br = (br.max(100)) as u32;
            if let Some(cap) = self.max_bitrate_kbps {
                target_br = target_br.min(cap).max(100);
            }
            c.rc_target_bitrate = target_br;
        }
        if let Some(min_q_opt) = params.min_qp {
            if let Some(q) = min_q_opt {
                c.rc_min_quantizer = ((q as u32) * 63 / 51).clamp(0, 62);
            }
        }
        if let Some(max_q_opt) = params.max_qp {
            if let Some(q) = max_q_opt {
                c.rc_max_quantizer = ((q as u32) * 63 / 51).clamp(c.rc_min_quantizer.max(4), 63);
            }
        }
        call_vpx!(vpx_codec_enc_config_set(&mut self.ctx, &c));
        Ok(())
    }

    fn bitrate(&self) -> u32 {
        let c = unsafe { *self.ctx.config.enc.to_owned() };
        c.rc_target_bitrate
    }

    fn support_changing_quality(&self) -> bool {
        true
    }

    fn latency_free(&self) -> bool {
        true
    }

    fn is_hardware(&self) -> bool {
        false
    }

    fn disable(&self) {}
}

impl VpxEncoder {
    pub fn encode<'a>(&'a mut self, pts: i64, data: &[u8], stride_align: usize) -> Result<EncodeFrames<'a>> {
        let bpp = if self.i444 { 24 } else { 12 };
        if data.len() < self.width * self.height * bpp / 8 {
            return Err(Error::FailedCall("len not enough".to_string()));
        }
        let fmt = if self.i444 {
            vpx_img_fmt::VPX_IMG_FMT_I444
        } else {
            vpx_img_fmt::VPX_IMG_FMT_I420
        };

        let mut image = Default::default();
        call_vpx_ptr!(vpx_img_wrap(
            &mut image,
            fmt,
            self.width as _,
            self.height as _,
            stride_align as _,
            data.as_ptr() as _,
        ));

        call_vpx!(vpx_codec_encode(
            &mut self.ctx,
            &image,
            pts as _,
            1, // Duration
            0, // Flags
            VPX_DL_REALTIME as _,
        ));

        Ok(EncodeFrames {
            ctx: &mut self.ctx,
            iter: ptr::null(),
        })
    }

    /// Notify the encoder to return any pending packets
    pub fn flush<'a>(&'a mut self) -> Result<EncodeFrames<'a>> {
        call_vpx!(vpx_codec_encode(
            &mut self.ctx,
            ptr::null(),
            -1, // PTS
            1,  // Duration
            0,  // Flags
            VPX_DL_REALTIME as _,
        ));

        Ok(EncodeFrames {
            ctx: &mut self.ctx,
            iter: ptr::null(),
        })
    }

    #[inline]
    pub fn create_video_frame(
        codec_id: VpxVideoCodecId,
        frames: Vec<EncodedVideoFrame>,
    ) -> VideoFrame {
        let mut vf = VideoFrame::new();
        let vpxs = EncodedVideoFrames {
            frames: frames.into(),
            ..Default::default()
        };
        match codec_id {
            VpxVideoCodecId::VP8 => vf.set_vp8s(vpxs),
            VpxVideoCodecId::VP9 => vf.set_vp9s(vpxs),
        }
        vf
    }

    #[inline]
    fn create_frame(frame: &EncodeFrame) -> EncodedVideoFrame {
        EncodedVideoFrame {
            data: Bytes::from(frame.data.to_vec()),
            key: frame.key,
            pts: frame.pts,
            ..Default::default()
        }
    }

    fn bitrate(width: u32, height: u32, ratio: f32) -> u32 {
        let bitrate = base_bitrate(width, height) as f32;
        (bitrate * ratio) as u32
    }

    #[inline]
    fn calc_q_values(ratio: f32) -> (u32, u32) {
        let b = (ratio * 100.0) as u32;
        let b = std::cmp::min(b, 200);
        let q_min1 = 36;
        let q_min2 = 0;
        let q_max1 = 56;
        let q_max2 = 37;

        let t = b as f32 / 200.0;

        let mut q_min: u32 = ((1.0 - t) * q_min1 as f32 + t * q_min2 as f32).round() as u32;
        let mut q_max = ((1.0 - t) * q_max1 as f32 + t * q_max2 as f32).round() as u32;

        q_min = q_min.clamp(q_min2, q_min1);
        q_max = q_max.clamp(q_max2, q_max1);

        (q_min, q_max)
    }

    fn get_yuvfmt(width: u32, height: u32, i444: bool) -> EncodeYuvFormat {
        let mut img = Default::default();
        let fmt = if i444 {
            vpx_img_fmt::VPX_IMG_FMT_I444
        } else {
            vpx_img_fmt::VPX_IMG_FMT_I420
        };
        unsafe {
            vpx_img_wrap(
                &mut img,
                fmt,
                width as _,
                height as _,
                crate::STRIDE_ALIGN as _,
                0x1 as _,
            );
        }
        let pixfmt = if i444 { Pixfmt::I444 } else { Pixfmt::I420 };
        EncodeYuvFormat {
            pixfmt,
            w: img.w as _,
            h: img.h as _,
            stride: img.stride.map(|s| s as usize).to_vec(),
            u: img.planes[1] as usize - img.planes[0] as usize,
            v: img.planes[2] as usize - img.planes[0] as usize,
        }
    }
}

impl Drop for VpxEncoder {
    fn drop(&mut self) {
        unsafe {
            let result = vpx_codec_destroy(&mut self.ctx);
            if result != VPX_CODEC_OK {
                panic!("failed to destroy vpx codec");
            }
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct EncodeFrame<'a> {
    /// Compressed data.
    pub data: &'a [u8],
    /// Whether the frame is a keyframe.
    pub key: bool,
    /// Presentation timestamp (in timebase units).
    pub pts: i64,
}

#[derive(Clone, Copy, Debug)]
pub struct VpxEncoderConfig {
    /// The width (in pixels).
    pub width: c_uint,
    /// The height (in pixels).
    pub height: c_uint,
    /// The bitrate ratio
    pub quality: f32,
    /// The codec
    pub codec: VpxVideoCodecId,
    /// keyframe interval
    pub keyframe_interval: Option<usize>,
    /// Optional hard bitrate cap in kbps (synced from user bitrate slider).
    pub max_bitrate_kbps: Option<u32>,
}

#[derive(Clone, Copy, Debug)]
pub struct VpxDecoderConfig {
    pub codec: VpxVideoCodecId,
}

pub struct EncodeFrames<'a> {
    ctx: &'a mut vpx_codec_ctx_t,
    iter: vpx_codec_iter_t,
}

impl<'a> Iterator for EncodeFrames<'a> {
    type Item = EncodeFrame<'a>;
    fn next(&mut self) -> Option<Self::Item> {
        loop {
            unsafe {
                let pkt = vpx_codec_get_cx_data(self.ctx, &mut self.iter);
                if pkt.is_null() {
                    return None;
                } else if (*pkt).kind == vpx_codec_cx_pkt_kind::VPX_CODEC_CX_FRAME_PKT {
                    let f = &(*pkt).data.frame;
                    return Some(Self::Item {
                        data: slice::from_raw_parts(f.buf as _, f.sz as _),
                        key: (f.flags & VPX_FRAME_IS_KEY) != 0,
                        pts: f.pts,
                    });
                } else {
                    // Ignore the packet.
                }
            }
        }
    }
}

impl VpxDecoder {
    /// Create a new decoder
    ///
    /// # Errors
    ///
    /// The function may fail if the underlying libvpx does not provide
    /// the VP9 decoder.
    pub fn new(config: VpxDecoderConfig) -> Result<Self> {
        // This is sound because `vpx_codec_ctx` is a repr(C) struct without any field that can
        // cause UB if uninitialized.
        let i = match config.codec {
            VpxVideoCodecId::VP8 => call_vpx_ptr!(vpx_codec_vp8_dx()),
            VpxVideoCodecId::VP9 => call_vpx_ptr!(vpx_codec_vp9_dx()),
        };
        let mut ctx = Default::default();
        let cfg = vpx_codec_dec_cfg_t {
            threads: codec_thread_num(16) as _,
            w: 0,
            h: 0,
        };
        /*
        unsafe {
            println!("{}", vpx_codec_get_caps(i));
        }
        */
        call_vpx!(vpx_codec_dec_init_ver(
            &mut ctx,
            i,
            &cfg,
            0,
            VPX_DECODER_ABI_VERSION as _,
        ));
        Ok(Self { ctx })
    }

    /// Feed some compressed data to the encoder
    ///
    /// The `data` slice is sent to the decoder
    ///
    /// It matches a call to `vpx_codec_decode`.
    pub fn decode<'a>(&'a mut self, data: &[u8]) -> Result<DecodeFrames<'a>> {
        call_vpx!(vpx_codec_decode(
            &mut self.ctx,
            data.as_ptr(),
            data.len() as _,
            ptr::null_mut(),
            0,
        ));

        Ok(DecodeFrames {
            ctx: &mut self.ctx,
            iter: ptr::null(),
        })
    }

    /// Notify the decoder to return any pending frame
    pub fn flush<'a>(&'a mut self) -> Result<DecodeFrames<'a>> {
        call_vpx!(vpx_codec_decode(
            &mut self.ctx,
            ptr::null(),
            0,
            ptr::null_mut(),
            0
        ));
        Ok(DecodeFrames {
            ctx: &mut self.ctx,
            iter: ptr::null(),
        })
    }
}

impl Drop for VpxDecoder {
    fn drop(&mut self) {
        unsafe {
            let result = vpx_codec_destroy(&mut self.ctx);
            if result != VPX_CODEC_OK {
                panic!("failed to destroy vpx codec");
            }
        }
    }
}

pub struct DecodeFrames<'a> {
    ctx: &'a mut vpx_codec_ctx_t,
    iter: vpx_codec_iter_t,
}

impl<'a> Iterator for DecodeFrames<'a> {
    type Item = Image;
    fn next(&mut self) -> Option<Self::Item> {
        let img = unsafe { vpx_codec_get_frame(self.ctx, &mut self.iter) };
        if img.is_null() {
            return None;
        } else {
            return Some(Image(img));
        }
    }
}

// https://chromium.googlesource.com/webm/libvpx/+/bali/vpx/src/vpx_image.c
pub struct Image(*mut vpx_image_t);
impl Image {
    #[inline]
    pub fn new() -> Self {
        Self(std::ptr::null_mut())
    }

    #[inline]
    pub fn is_null(&self) -> bool {
        self.0.is_null()
    }

    #[inline]
    pub fn format(&self) -> vpx_img_fmt_t {
        // VPX_IMG_FMT_I420
        self.inner().fmt
    }

    #[inline]
    pub fn inner(&self) -> &vpx_image_t {
        unsafe { &*self.0 }
    }
}

impl GoogleImage for Image {
    #[inline]
    fn width(&self) -> usize {
        self.inner().d_w as _
    }

    #[inline]
    fn height(&self) -> usize {
        self.inner().d_h as _
    }

    #[inline]
    fn stride(&self) -> Vec<i32> {
        self.inner().stride.iter().map(|x| *x as i32).collect()
    }

    #[inline]
    fn planes(&self) -> Vec<*mut u8> {
        self.inner().planes.iter().map(|p| *p as *mut u8).collect()
    }

    fn chroma(&self) -> Chroma {
        match self.inner().fmt {
            vpx_img_fmt::VPX_IMG_FMT_I444 => Chroma::I444,
            _ => Chroma::I420,
        }
    }
}

impl Drop for Image {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { vpx_img_free(self.0) };
        }
    }
}

unsafe impl Send for vpx_codec_ctx_t {}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codec::{codec_thread_num, EncoderApi, EncoderCfg};
    use crate::{ImageFormat, ImageRgb};

    #[test]
    fn vp9_i444_multithread_encode_decode_roundtrip() {
        let threads = codec_thread_num(32);
        let cpus = num_cpus::get();
        if cpus >= 8 {
            assert!(
                threads >= cpus - 2,
                "expected multi-core threads on {cpus}-core machine, got {threads}"
            );
        }

        let (w, h) = (1920u32, 1080u32);
        let mut enc = VpxEncoder::new(
            EncoderCfg::VPX(VpxEncoderConfig {
                width: w,
                height: h,
                quality: 1.0,
                codec: VpxVideoCodecId::VP9,
                keyframe_interval: None,
                max_bitrate_kbps: None,
            }),
            true,
        )
        .expect("VpxEncoder VP9 I444 init should succeed");
        let mut dec = VpxDecoder::new(VpxDecoderConfig {
            codec: VpxVideoCodecId::VP9,
        })
        .expect("VpxDecoder VP9 init should succeed");

        let yuvfmt = enc.yuvfmt();
        assert_eq!(yuvfmt.pixfmt, Pixfmt::I444);
        let plane_sz = yuvfmt.h * yuvfmt.stride[0];
        let mut yuv = vec![128u8; yuvfmt.v + plane_sz + 64];
        for row in 0..yuvfmt.h {
            let y_off = row * yuvfmt.stride[0];
            for col in 0..yuvfmt.w {
                yuv[y_off + col] = ((row + col) & 0xff) as u8;
            }
        }

        let mut rgb = ImageRgb::new(ImageFormat::ARGB, 1);
        for i in 0..3 {
            let vf = enc
                .encode_to_message(EncodeInput::YUV(&yuv), i * 16)
                .expect("encode_to_message should produce frame");
            let vp9s = match vf.union {
                Some(base::message_proto::video_frame::Union::Vp9s(v)) => v,
                other => panic!("expected Vp9s, got {other:?}"),
            };
            assert!(!vp9s.frames.is_empty());
            let mut decoded = None;
            for f in &vp9s.frames {
                for img in dec.decode(&f.data).expect("decode should succeed") {
                    decoded = Some(img);
                }
            }
            let img = decoded.expect("decoder should yield a frame synchronously");
            assert_eq!(img.chroma(), Chroma::I444);
            assert_eq!(img.width(), w as usize);
            assert_eq!(img.height(), h as usize);
            img.to(&mut rgb);
            assert_eq!(rgb.w, w as usize);
            assert_eq!(rgb.h, h as usize);
            assert_eq!(rgb.raw.len(), (w * h * 4) as usize);
        }
    }
}
