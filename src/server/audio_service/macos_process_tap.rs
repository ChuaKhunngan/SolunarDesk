//! macOS 14.2+ CoreAudio Process Tap (`AudioHardwareCreateProcessTap`) loopback capture.
//!
//! Captures the global system audio mix before the output endpoint's mute/volume
//! stage so muting the Mac host's speakers still streams full-volume audio to the
//! remote controller. Dynamically resolved at runtime via `dlsym` in `macos.mm`
//! so older macOS versions fall back cleanly to standard CoreAudio/cpal capture.

use super::audio_capture_error::CaptureErrorHandler;
use super::audio_capture_queue::{
    start_capture_encoder, CaptureEncoderConfig, CaptureEncoderWorker, CapturePcmSender,
};
use cpal::traits::StreamTrait;
use hbb_common::{
    anyhow::{anyhow, bail},
    log, ResultType,
};
use magnum_opus::Channels;
use std::{
    ffi::c_void,
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
};

const TAP_SAMPLE_RATE: u32 = 48_000;
const TAP_CHANNELS: u16 = 2;
const PACKET_SAMPLES: usize = (TAP_SAMPLE_RATE as usize / 100) * TAP_CHANNELS as usize;

static MACOS_PROCESS_TAP_DISABLED: AtomicBool = AtomicBool::new(false);

type PcmCallback = extern "C" fn(ctx: *mut c_void, samples: *const f32, sample_count: usize);

extern "C" {
    fn MacStartProcessAudioTap(
        cb: PcmCallback,
        ctx: *mut c_void,
        out_sample_rate: *mut u32,
        out_channels: *mut u16,
    ) -> *mut c_void;
    fn MacStopProcessAudioTap(handle: *mut c_void);
}

struct TapCallbackCtx {
    sender: Mutex<CapturePcmSender>,
    pending: Mutex<Vec<f32>>,
}

extern "C" fn on_tap_pcm(ctx: *mut c_void, samples: *const f32, sample_count: usize) {
    if ctx.is_null() || samples.is_null() || sample_count == 0 {
        return;
    }
    unsafe {
        let state = &*(ctx as *const TapCallbackCtx);
        let slice = std::slice::from_raw_parts(samples, sample_count);
        if let (Ok(mut pending), Ok(mut sender)) = (state.pending.lock(), state.sender.lock()) {
            pending.extend_from_slice(slice);
            while pending.len() >= PACKET_SAMPLES {
                sender.submit(&pending[..PACKET_SAMPLES]);
                pending.drain(..PACKET_SAMPLES);
            }
        }
    }
}

pub(super) struct MacProcessTapStream {
    handle: *mut c_void,
    ctx: *mut TapCallbackCtx,
}

unsafe impl Send for MacProcessTapStream {}
unsafe impl Sync for MacProcessTapStream {}

impl Drop for MacProcessTapStream {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                MacStopProcessAudioTap(self.handle);
            }
            self.handle = std::ptr::null_mut();
        }
        if !self.ctx.is_null() {
            unsafe {
                drop(Box::from_raw(self.ctx));
            }
            self.ctx = std::ptr::null_mut();
        }
    }
}

impl StreamTrait for MacProcessTapStream {
    fn play(&self) -> Result<(), cpal::PlayStreamError> {
        Ok(())
    }

    fn pause(&self) -> Result<(), cpal::PauseStreamError> {
        Ok(())
    }
}

pub(super) fn try_start_macos_process_tap(
    sp: &super::GenericService,
) -> ResultType<(
    Box<dyn StreamTrait>,
    u32,
    u16,
    CaptureEncoderWorker,
    CaptureErrorHandler,
)> {
    if MACOS_PROCESS_TAP_DISABLED.load(Ordering::Relaxed) {
        bail!("macOS CoreAudio Process Tap disabled after earlier failure");
    }
    let encoder_config = CaptureEncoderConfig {
        sample_rate: TAP_SAMPLE_RATE,
        encode_channel: Channels::Stereo,
        max_packet_samples: PACKET_SAMPLES * 4,
    };
    let (sender, encoder_worker) = start_capture_encoder(encoder_config, sp.clone())?;
    let errors = CaptureErrorHandler::default();
    let ctx = Box::into_raw(Box::new(TapCallbackCtx {
        sender: Mutex::new(sender),
        pending: Mutex::new(Vec::with_capacity(PACKET_SAMPLES * 2)),
    }));

    let mut actual_sr: u32 = TAP_SAMPLE_RATE;
    let mut actual_ch: u16 = TAP_CHANNELS;
    let handle = unsafe {
        MacStartProcessAudioTap(on_tap_pcm, ctx as *mut c_void, &mut actual_sr, &mut actual_ch)
    };
    if handle.is_null() {
        unsafe {
            drop(Box::from_raw(ctx));
        }
        MACOS_PROCESS_TAP_DISABLED.store(true, Ordering::Relaxed);
        return Err(anyhow!(
            "macOS 14.2+ CoreAudio Process Tap unavailable on this host"
        ));
    }

    log::info!(
        "macOS CoreAudio Process Tap active ({}Hz {}ch, host speaker mute isolated)",
        actual_sr,
        actual_ch
    );
    Ok((
        Box::new(MacProcessTapStream { handle, ctx }),
        actual_sr,
        actual_ch,
        encoder_worker,
        errors,
    ))
}
