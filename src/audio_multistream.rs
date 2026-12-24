//! Safe Opus Multistream (5.1 / 7.1 surround) encoder/decoder & ITU-R BS.775-1
//! stereo downmixer backed by the already-linked `libopus` C library.
//!
//! Channel layout follows RFC 7845 / Vorbis channel mapping family 1:
//! - 5.1 (6ch): `[FL, FC, FR, RL, RR, LFE]` -> `streams=4, coupled=2, mapping=[0, 4, 1, 2, 3, 5]`
//! - 7.1 (8ch): `[FL, FC, FR, SL, SR, RL, RR, LFE]` -> `streams=5, coupled=3, mapping=[0, 6, 1, 2, 3, 4, 5, 7]`

use std::ffi::{c_int, c_uchar, c_void};

const OPUS_OK: c_int = 0;
const OPUS_APPLICATION_AUDIO: c_int = 2049;
const OPUS_SET_BITRATE_REQUEST: c_int = 4002;
const OPUS_SET_SIGNAL_REQUEST: c_int = 4024;
const OPUS_SIGNAL_MUSIC: c_int = 3002;

extern "C" {
    fn opus_multistream_encoder_create(
        fs: i32,
        channels: c_int,
        streams: c_int,
        coupled_streams: c_int,
        mapping: *const c_uchar,
        application: c_int,
        error: *mut c_int,
    ) -> *mut c_void;

    fn opus_multistream_encode_float(
        st: *mut c_void,
        pcm: *const f32,
        frame_size: c_int,
        data: *mut c_uchar,
        max_data_bytes: i32,
    ) -> i32;

    fn opus_multistream_encoder_ctl(st: *mut c_void, request: c_int, ...) -> c_int;
    fn opus_multistream_encoder_destroy(st: *mut c_void);

    fn opus_multistream_decoder_create(
        fs: i32,
        channels: c_int,
        streams: c_int,
        coupled_streams: c_int,
        mapping: *const c_uchar,
        error: *mut c_int,
    ) -> *mut c_void;

    fn opus_multistream_decode_float(
        st: *mut c_void,
        data: *const c_uchar,
        len: i32,
        pcm: *mut f32,
        frame_size: c_int,
        decode_fec: c_int,
    ) -> c_int;

    fn opus_multistream_decoder_destroy(st: *mut c_void);
}

#[derive(Clone, Copy, Debug)]
struct SurroundLayout {
    channels: usize,
    streams: c_int,
    coupled_streams: c_int,
    mapping: &'static [u8],
}

fn surround_layout(channels: usize) -> Option<SurroundLayout> {
    match channels {
        6 => Some(SurroundLayout {
            channels: 6,
            streams: 4,
            coupled_streams: 2,
            mapping: &[0, 4, 1, 2, 3, 5],
        }),
        8 => Some(SurroundLayout {
            channels: 8,
            streams: 5,
            coupled_streams: 3,
            mapping: &[0, 6, 1, 2, 3, 4, 5, 7],
        }),
        _ => None,
    }
}

pub struct OpusMultistreamEncoder {
    ptr: *mut c_void,
    channels: usize,
}

unsafe impl Send for OpusMultistreamEncoder {}

impl OpusMultistreamEncoder {
    pub fn new(sample_rate: u32, channels: usize, bitrate_bps: i32) -> Result<Self, String> {
        let layout = surround_layout(channels)
            .ok_or_else(|| format!("unsupported surround channel count: {channels}"))?;
        let mut err: c_int = 0;
        let ptr = unsafe {
            opus_multistream_encoder_create(
                sample_rate as i32,
                layout.channels as c_int,
                layout.streams,
                layout.coupled_streams,
                layout.mapping.as_ptr(),
                OPUS_APPLICATION_AUDIO,
                &mut err,
            )
        };
        if ptr.is_null() || err != OPUS_OK {
            return Err(format!(
                "opus_multistream_encoder_create failed (ch={channels}, err={err})"
            ));
        }
        unsafe {
            let _ = opus_multistream_encoder_ctl(ptr, OPUS_SET_BITRATE_REQUEST, bitrate_bps as c_int);
            let _ = opus_multistream_encoder_ctl(ptr, OPUS_SET_SIGNAL_REQUEST, OPUS_SIGNAL_MUSIC);
        }
        Ok(Self { ptr, channels })
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    pub fn set_bitrate(&mut self, bitrate_bps: i32) -> Result<(), String> {
        let err = unsafe {
            opus_multistream_encoder_ctl(self.ptr, OPUS_SET_BITRATE_REQUEST, bitrate_bps as c_int)
        };
        if err != OPUS_OK {
            return Err(format!("opus_multistream_encoder_ctl(SET_BITRATE) failed: {err}"));
        }
        Ok(())
    }

    pub fn encode_float(&mut self, pcm: &[f32], output: &mut [u8]) -> Result<usize, String> {
        if pcm.len() % self.channels != 0 {
            return Err(format!(
                "PCM slice length {} not divisible by {} channels",
                pcm.len(),
                self.channels
            ));
        }
        let frame_size = (pcm.len() / self.channels) as c_int;
        let encoded = unsafe {
            opus_multistream_encode_float(
                self.ptr,
                pcm.as_ptr(),
                frame_size,
                output.as_mut_ptr(),
                output.len() as i32,
            )
        };
        if encoded < 0 {
            return Err(format!("opus_multistream_encode_float failed: {encoded}"));
        }
        Ok(encoded as usize)
    }
}

impl Drop for OpusMultistreamEncoder {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { opus_multistream_encoder_destroy(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

pub struct OpusMultistreamDecoder {
    ptr: *mut c_void,
    channels: usize,
}

unsafe impl Send for OpusMultistreamDecoder {}

impl OpusMultistreamDecoder {
    pub fn new(sample_rate: u32, channels: usize) -> Result<Self, String> {
        let layout = surround_layout(channels)
            .ok_or_else(|| format!("unsupported surround channel count: {channels}"))?;
        let mut err: c_int = 0;
        let ptr = unsafe {
            opus_multistream_decoder_create(
                sample_rate as i32,
                layout.channels as c_int,
                layout.streams,
                layout.coupled_streams,
                layout.mapping.as_ptr(),
                &mut err,
            )
        };
        if ptr.is_null() || err != OPUS_OK {
            return Err(format!(
                "opus_multistream_decoder_create failed (ch={channels}, err={err})"
            ));
        }
        Ok(Self { ptr, channels })
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    /// Decodes a multistream Opus packet into interleaved `f32` PCM (`output`).
    /// Returns the number of decoded samples **per channel**.
    pub fn decode_float(&mut self, input: &[u8], output: &mut [f32]) -> Result<usize, String> {
        let max_frame_size = (output.len() / self.channels) as c_int;
        if max_frame_size <= 0 {
            return Err("output PCM buffer too small".into());
        }
        let decoded = unsafe {
            opus_multistream_decode_float(
                self.ptr,
                input.as_ptr(),
                input.len() as i32,
                output.as_mut_ptr(),
                max_frame_size,
                0,
            )
        };
        if decoded < 0 {
            return Err(format!("opus_multistream_decode_float failed: {decoded}"));
        }
        Ok(decoded as usize)
    }
}

impl Drop for OpusMultistreamDecoder {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { opus_multistream_decoder_destroy(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

/// ITU-R BS.775-1 compliant surround (5.1 / 7.1) -> Stereo (2ch) downmixer
/// with -3dB center/surround fold-down and soft clipping guard.
pub fn downmix_to_stereo(src: &[f32], src_channels: usize, dst: &mut Vec<f32>) {
    dst.clear();
    if src_channels == 0 || src.is_empty() {
        return;
    }
    if src_channels == 2 {
        dst.extend_from_slice(src);
        return;
    }
    if src_channels == 1 {
        dst.reserve(src.len() * 2);
        for &s in src {
            dst.push(s);
            dst.push(s);
        }
        return;
    }
    const INV_SQRT2: f32 = std::f32::consts::FRAC_1_SQRT_2; // -3 dB
    const LFE_GAIN: f32 = 0.5; // -6 dB
    let frames = src.len() / src_channels;
    dst.reserve(frames * 2);
    for frame in src.chunks_exact(src_channels) {
        let (l, r) = match src_channels {
            // Vorbis 5.1: [FL, FC, FR, RL, RR, LFE]
            6 => {
                let fl = frame[0];
                let fc = frame[1];
                let fr = frame[2];
                let rl = frame[3];
                let rr = frame[4];
                let lfe = frame[5];
                let left = fl + fc * INV_SQRT2 + rl * INV_SQRT2 + lfe * LFE_GAIN;
                let right = fr + fc * INV_SQRT2 + rr * INV_SQRT2 + lfe * LFE_GAIN;
                (left, right)
            }
            // Vorbis 7.1: [FL, FC, FR, SL, SR, RL, RR, LFE]
            8 => {
                let fl = frame[0];
                let fc = frame[1];
                let fr = frame[2];
                let sl = frame[3];
                let sr = frame[4];
                let rl = frame[5];
                let rr = frame[6];
                let lfe = frame[7];
                let left = fl + fc * INV_SQRT2 + (sl + rl) * (INV_SQRT2 * 0.7071) + lfe * LFE_GAIN;
                let right = fr + fc * INV_SQRT2 + (sr + rr) * (INV_SQRT2 * 0.7071) + lfe * LFE_GAIN;
                (left, right)
            }
            _ => (frame[0], frame.get(1).copied().unwrap_or(frame[0])),
        };
        dst.push(l.clamp(-1.0, 1.0));
        dst.push(r.clamp(-1.0, 1.0));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opus_multistream_51_and_71_roundtrip() {
        for &(ch, bitrate) in &[(6usize, 384_000), (8usize, 512_000)] {
            let mut enc = OpusMultistreamEncoder::new(48_000, ch, bitrate).unwrap();
            let mut dec = OpusMultistreamDecoder::new(48_000, ch).unwrap();
            let frame_size = 480; // 10ms @ 48kHz
            let mut pcm_in = vec![0.0f32; frame_size * ch];
            for i in 0..frame_size {
                let s = (2.0 * std::f32::consts::PI * 440.0 * i as f32 / 48_000.0).sin() * 0.4;
                for c in 0..ch {
                    pcm_in[i * ch + c] = s;
                }
            }
            let mut packet = vec![0u8; 4000];
            let n = enc.encode_float(&pcm_in, &mut packet).unwrap();
            assert!(n > 0);
            let mut pcm_out = vec![0.0f32; frame_size * ch];
            let decoded_frames = dec.decode_float(&packet[..n], &mut pcm_out).unwrap();
            assert_eq!(decoded_frames, frame_size);
        }
    }

    #[test]
    fn surround_downmix_to_stereo_preserves_bounds() {
        let frame_51 = [0.6f32, 0.5, 0.2, 0.4, 0.3, 0.4];
        let mut stereo = Vec::new();
        downmix_to_stereo(&frame_51, 6, &mut stereo);
        assert_eq!(stereo.len(), 2);
        assert!(stereo[0] <= 1.0 && stereo[0] > 0.8);
        assert!(stereo[1] <= 1.0 && stereo[1] > 0.5);

        let frame_71 = [0.5f32, 0.4, 0.5, 0.3, 0.3, 0.2, 0.2, 0.3];
        downmix_to_stereo(&frame_71, 8, &mut stereo);
        assert_eq!(stereo.len(), 2);
        assert!((stereo[0] - stereo[1]).abs() < 1e-5);
    }
}
