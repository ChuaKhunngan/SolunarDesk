// both soundio and cpal use wasapi on windows and coreaudio on mac, they do not support loopback.
// libpulseaudio support loopback because pulseaudio is a standalone audio service with some
// configuration, but need to install the library and start the service on OS, not a good choice.
// windows: https://docs.microsoft.com/en-us/windows/win32/coreaudio/loopback-recording
// mac: https://github.com/mattingalls/Soundflower
// https://docs.microsoft.com/en-us/windows/win32/api/audioclient/nn-audioclient-iaudioclient
// https://github.com/ExistentialAudio/BlackHole

// if pactl not work, please run
// sudo apt-get --purge --reinstall install pulseaudio
// https://askubuntu.com/questions/403416/how-to-listen-live-sounds-from-input-from-external-sound-card
// https://wiki.debian.org/audio-loopback
// https://github.com/krruzic/pulsectl

use super::*;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
use hbb_common::anyhow::anyhow;
#[cfg(any(target_os = "linux", target_os = "android"))]
use magnum_opus::Application::LowDelay;
use magnum_opus::{Channels::*, Encoder};
use std::sync::atomic::{AtomicBool, Ordering};

pub const NAME: &'static str = "audio";
pub const AUDIO_DATA_SIZE_U8: usize = 960 * 4; // 10ms in 48000 stereo
static RESTARTING: AtomicBool = AtomicBool::new(false);

lazy_static::lazy_static! {
    static ref VOICE_CALL_INPUT_DEVICE: Arc::<Mutex::<Option<String>>> = Default::default();
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
pub fn new() -> GenericService {
    let svc = EmptyExtraFieldService::new(NAME.to_owned(), true);
    GenericService::repeat::<cpal_impl::State, _, _>(&svc.clone(), 33, cpal_impl::run);
    svc.sp
}

#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn new() -> GenericService {
    let svc = EmptyExtraFieldService::new(NAME.to_owned(), true);
    GenericService::run(&svc.clone(), pa_impl::run);
    svc.sp
}

#[inline]
pub fn get_voice_call_input_device() -> Option<String> {
    VOICE_CALL_INPUT_DEVICE.lock().unwrap().clone()
}

#[inline]
pub fn set_voice_call_input_device(device: Option<String>, set_if_present: bool) {
    if !set_if_present && VOICE_CALL_INPUT_DEVICE.lock().unwrap().is_some() {
        return;
    }

    if *VOICE_CALL_INPUT_DEVICE.lock().unwrap() == device {
        return;
    }
    *VOICE_CALL_INPUT_DEVICE.lock().unwrap() = device;
    restart();
}

#[inline]
fn get_audio_input() -> String {
    VOICE_CALL_INPUT_DEVICE
        .lock()
        .unwrap()
        .clone()
        .unwrap_or(Config::get_option("audio-input"))
}

pub fn restart() {
    log::info!("restart the audio service, freezing now...");
    if RESTARTING.load(Ordering::SeqCst) {
        return;
    }
    RESTARTING.store(true, Ordering::SeqCst);
}

#[cfg(any(target_os = "linux", target_os = "android"))]
mod pa_impl {
    use super::*;

    /// Reading the sample bytes back as `f32` needs a 4-byte aligned pointer.
    /// Returns an aligned copy only when `data` is not already aligned; `None`
    /// means the caller can reinterpret `data` where it is, with no copy.
    fn align_to_32_if_needed(data: &[u8]) -> Option<hbb_common::mem::AlignedU8Vec> {
        if (data.as_ptr() as usize & 3) == 0 {
            return None;
        }
        let mut buf = hbb_common::mem::aligned_u8_vec(data.len(), 4);
        buf.extend_from_slice(data);
        Some(buf)
    }

    #[tokio::main(flavor = "current_thread")]
    pub async fn run(sp: EmptyExtraFieldService) -> ResultType<()> {
        hbb_common::sleep(0.1).await; // one moment to wait for _pa ipc
        RESTARTING.store(false, Ordering::SeqCst);
        // The `_pa` ipc is served by the cm, which is not started at a login
        // screen, so connecting there fails and logs an error every second.
        // Wait here instead; audio starts once a user logs in. Poll slowly,
        // `is_prelogin` spawns a process on every call.
        #[cfg(target_os = "linux")]
        while crate::platform::is_prelogin() {
            if !sp.ok() {
                return Ok(());
            }
            hbb_common::sleep(3.).await;
        }
        #[cfg(target_os = "linux")]
        let mut stream = crate::ipc::connect(1000, "_pa").await?;
        let mut encoder = AudioEncoder::new(
            RawAudioEncoder::new(crate::platform::PA_SAMPLE_RATE, 2)?,
            crate::platform::PA_SAMPLE_RATE,
            2,
        );
        #[cfg(target_os = "linux")]
        allow_err!(
            stream
                .send(&crate::ipc::Data::Config((
                    "audio-input".to_owned(),
                    Some(super::get_audio_input())
                )))
                .await
        );
        #[cfg(target_os = "linux")]
        let zero_audio_frame: Vec<f32> = vec![0.; AUDIO_DATA_SIZE_U8 / 4];
        #[cfg(target_os = "android")]
        let mut android_data = vec![];
        while sp.ok() && !RESTARTING.load(Ordering::SeqCst) {
            sp.snapshot(|sps| {
                sps.send(create_format_msg(crate::platform::PA_SAMPLE_RATE, 2));
                Ok(())
            })?;

            #[cfg(target_os = "linux")]
            {
                // The `_pa` peer closing surfaces as `Err` here. Dropping it left the loop polling
                // a dead socket -- one 0-byte read per poll, ready at once and never `Pending` --
                // which burned a full core for the rest of the process lifetime.
                let data = stream.next_raw().await?;
                if data.len() == 0 {
                    send_f32(&zero_audio_frame, &mut encoder, &sp);
                    continue;
                }

                if data.len() != AUDIO_DATA_SIZE_U8 {
                    continue;
                }

                let data: Vec<u8> = data.into();
                let aligned = align_to_32_if_needed(&data);
                let bytes = aligned.as_deref().unwrap_or(&data[..]);
                // SAFETY: `bytes` is 4-byte aligned (either checked above or freshly
                // allocated with align 4), and only whole f32s are read from it.
                let data = unsafe {
                    std::slice::from_raw_parts::<f32>(bytes.as_ptr() as _, bytes.len() / 4)
                };
                send_f32(data, &mut encoder, &sp);
            }

            #[cfg(target_os = "android")]
            if scrap::android::ffi::get_audio_raw(&mut android_data, &mut vec![]).is_some() {
                // Keep `android_data` as the reusable receive buffer: overwriting it with
                // an exact-capacity aligned buffer only made the next `get_audio_raw`
                // reallocate it, which dropped the alignment again.
                let aligned = align_to_32_if_needed(&android_data);
                let bytes = aligned.as_deref().unwrap_or(&android_data[..]);
                // SAFETY: `bytes` is 4-byte aligned (either checked above or freshly
                // allocated with align 4), and only whole f32s are read from it.
                let data = unsafe {
                    std::slice::from_raw_parts::<f32>(bytes.as_ptr() as _, bytes.len() / 4)
                };
                send_f32(data, &mut encoder, &sp);
            } else {
                hbb_common::sleep(0.1).await;
            }
        }
        Ok(())
    }
}

#[inline]
#[cfg(feature = "screencapturekit")]
pub fn is_screen_capture_kit_available() -> bool {
    cpal::available_hosts()
        .iter()
        .any(|host| *host == cpal::HostId::ScreenCaptureKit)
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
mod audio_capture;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
mod audio_capture_error;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
mod audio_capture_queue;
#[cfg(windows)]
mod win_process_loopback;
#[cfg(target_os = "macos")]
mod macos_process_tap;

#[cfg(not(any(target_os = "linux", target_os = "android")))]
mod cpal_impl {
    use self::service::{Reset, ServiceSwap};
    use super::audio_capture_error::CaptureErrorHandler;
    use super::*;
    use cpal::{
        traits::{DeviceTrait, HostTrait, StreamTrait},
        Device, Host, InputCallbackInfo, SupportedStreamConfig,
    };

    lazy_static::lazy_static! {
        static ref HOST: Host = cpal::default_host();
    }

    const AUDIO_PACKETS_PER_SECOND: usize = 100;

    #[cfg(feature = "screencapturekit")]
    lazy_static::lazy_static! {
        static ref HOST_SCREEN_CAPTURE_KIT: Result<Host, cpal::HostUnavailable> = cpal::host_from_id(cpal::HostId::ScreenCaptureKit);
    }

    #[derive(Default)]
    pub struct State {
        stream: Option<ActiveCaptureStream>,
    }

    struct ActiveCaptureStream {
        stream: Option<Box<dyn StreamTrait>>,
        format: Arc<Message>,
        _encoder_worker: audio_capture_queue::CaptureEncoderWorker,
        errors: CaptureErrorHandler,
    }

    impl Drop for ActiveCaptureStream {
        fn drop(&mut self) {
            self.stream.take();
        }
    }

    impl super::service::Reset for State {
        fn reset(&mut self) {
            self.stream.take();
        }
    }

    fn run_restart(sp: EmptyExtraFieldService, state: &mut State) -> ResultType<()> {
        state.reset();
        sp.snapshot(|_sps: ServiceSwap<_>| Ok(()))?;
        match &state.stream {
            None => {
                state.stream = Some(play(&sp)?);
            }
            _ => {}
        }
        if let Some(stream) = &state.stream {
            sp.send_shared(stream.format.clone());
            #[cfg(target_os = "macos")]
            log::info!("Audio capture stream recreated; replacement format sent");
        }
        RESTARTING.store(false, Ordering::SeqCst);
        Ok(())
    }

    fn run_serv_snapshot(sp: EmptyExtraFieldService, state: &mut State) -> ResultType<()> {
        sp.snapshot(|sps| {
            match &state.stream {
                None => {
                    state.stream = Some(play(&sp)?);
                }
                _ => {}
            }
            if let Some(stream) = &state.stream {
                sps.send_shared(stream.format.clone());
            }
            Ok(())
        })?;
        Ok(())
    }

    pub fn run(sp: EmptyExtraFieldService, state: &mut State) -> ResultType<()> {
        if let Some(stream) = &state.stream {
            if stream.errors.needs_restart() {
                // Recreate on the service thread, outside the capture callbacks.
                log::warn!("Recreating audio capture stream after an error");
                super::restart();
            }
        }
        if !RESTARTING.load(Ordering::SeqCst) {
            run_serv_snapshot(sp, state)
        } else {
            run_restart(sp, state)
        }
    }

    /// Lightweight automatic gain control + soft limiter for voice call microphone capture.
    /// Boosts quiet raw mic input toward normal media listening levels while preventing
    /// clipping on loud peaks and avoiding background-noise pumping during silence.
    struct VoiceCallAgc {
        gain: f32,
        buffer: Vec<f32>,
    }

    impl VoiceCallAgc {
        const TARGET_RMS: f32 = 0.14; // ~-17 dBFS RMS (peaks around -6..-2 dBFS)
        const NOISE_FLOOR_RMS: f32 = 0.002; // ~-54 dBFS; hold gain during silence
        const INITIAL_GAIN: f32 = 3.5; // ~+11 dB so first syllable is immediately audible
        const MIN_GAIN: f32 = 1.0;
        const MAX_GAIN: f32 = 8.0; // up to +18 dB boost
        const ATTACK_ALPHA: f32 = 0.25; // fast pull-down on loud speech (~40 ms)
        const RELEASE_ALPHA: f32 = 0.04; // smooth boost on quiet speech (~250 ms)
        const LIMIT_KNEE: f32 = 0.75;
        const LIMIT_HEADROOM: f32 = 0.23; // saturates asymptotically at 0.98

        fn new(capacity: usize) -> Self {
            Self {
                gain: Self::INITIAL_GAIN,
                buffer: Vec::with_capacity(capacity),
            }
        }

        fn process(&mut self, input: &[f32]) -> &[f32] {
            self.buffer.clear();
            if input.is_empty() {
                return &self.buffer;
            }
            let sum_sq: f32 = input.iter().map(|&s| s * s).sum();
            let rms = (sum_sq / input.len() as f32).sqrt();
            if rms >= Self::NOISE_FLOOR_RMS {
                let desired = (Self::TARGET_RMS / rms).clamp(Self::MIN_GAIN, Self::MAX_GAIN);
                let alpha = if desired < self.gain {
                    Self::ATTACK_ALPHA
                } else {
                    Self::RELEASE_ALPHA
                };
                self.gain += alpha * (desired - self.gain);
            }
            let g = self.gain;
            self.buffer.clear();
            self.buffer.extend(input.iter().map(|&s| {
                let boosted = s * g;
                let mag = boosted.abs();
                if mag <= Self::LIMIT_KNEE {
                    boosted
                } else {
                    let limited =
                        Self::LIMIT_KNEE + Self::LIMIT_HEADROOM * ((mag - Self::LIMIT_KNEE) / Self::LIMIT_HEADROOM).tanh();
                    limited.copysign(boosted)
                }
            }));
            &self.buffer
        }
    }

    #[derive(Clone, Copy)]
    struct CaptureFrameProcessorConfig {
        input_rate: u32,
        output_rate: u32,
        device_channel: u16,
        encode_channel: u16,
        voice_call_gain: bool,
    }

    struct CaptureFrameProcessor {
        config: CaptureFrameProcessorConfig,
        resampler: Option<crate::audio_resampler::FixedFrameAudioResampler>,
        sender: audio_capture_queue::CapturePcmSender,
        rechannel_buffer: Vec<f32>,
        voice_agc: Option<VoiceCallAgc>,
    }

    struct CaptureStreamOutput {
        sender: audio_capture_queue::CapturePcmSender,
        sample_rate: u32,
        encode_channel: u16,
        voice_call_gain: bool,
    }

    impl CaptureFrameProcessor {
        fn new(
            config: CaptureFrameProcessorConfig,
            sender: audio_capture_queue::CapturePcmSender,
        ) -> ResultType<Self> {
            let resampler = if config.input_rate == config.output_rate {
                None
            } else {
                let output_frames = config.output_rate as usize / AUDIO_PACKETS_PER_SECOND;
                Some(crate::audio_resampler::FixedFrameAudioResampler::new(
                    crate::audio_resampler::AudioResamplerConfig {
                        input_rate: config.input_rate,
                        output_rate: config.output_rate,
                        channels: config.device_channel,
                    },
                    output_frames,
                )?)
            };
            let packet_cap = capture_packet_layout(config.output_rate, config.encode_channel)?.1;
            let voice_agc = if config.voice_call_gain {
                Some(VoiceCallAgc::new(packet_cap))
            } else {
                None
            };
            Ok(Self {
                config,
                resampler,
                sender,
                rechannel_buffer: Vec::with_capacity(packet_cap),
                voice_agc,
            })
        }

        fn process(&mut self, data: &[f32]) -> ResultType<()> {
            let config = self.config;
            let sender = &mut self.sender;
            let rechannel_buffer = &mut self.rechannel_buffer;
            let voice_agc = &mut self.voice_agc;
            let mut send_packet = |packet: &[f32]| {
                let packet = audio_capture::rechannel_to(
                    packet,
                    config.device_channel,
                    config.encode_channel,
                    rechannel_buffer,
                );
                let packet = match voice_agc.as_mut() {
                    Some(agc) => agc.process(packet),
                    None => packet,
                };
                sender.submit(packet);
            };
            if let Some(resampler) = self.resampler.as_mut() {
                resampler.process_with(data, send_packet).with_context(|| {
                    format!(
                        "Failed to resample captured audio from {} Hz to {} Hz",
                        config.input_rate, config.output_rate
                    )
                })?;
            } else {
                send_packet(data);
            }
            Ok(())
        }
    }

    fn capture_packet_layout(sample_rate: u32, channels: u16) -> ResultType<(usize, usize)> {
        if sample_rate < AUDIO_PACKETS_PER_SECOND as u32 || channels == 0 {
            bail!("Invalid audio capture layout: sample_rate={sample_rate}, channels={channels}");
        }
        let frames = sample_rate as usize / AUDIO_PACKETS_PER_SECOND;
        let samples = frames.checked_mul(channels as usize).with_context(|| {
            format!(
                "Audio capture frame size overflow: sample_rate={sample_rate}, channels={channels}"
            )
        })?;
        Ok((frames, samples))
    }

    #[cfg(feature = "screencapturekit")]
    fn get_device() -> ResultType<(Device, SupportedStreamConfig)> {
        let audio_input = super::get_audio_input();
        if !audio_input.is_empty() {
            return get_audio_input(&audio_input);
        }
        if !is_screen_capture_kit_available() {
            return get_audio_input("");
        }
        let device = HOST_SCREEN_CAPTURE_KIT
            .as_ref()?
            .default_input_device()
            .with_context(|| "Failed to get default input device for loopback")?;
        let format = device
            .default_input_config()
            .map_err(|e| anyhow!(e))
            .with_context(|| "Failed to get input output format")?;
        log::info!("Default input format: {:?}", format);
        Ok((device, format))
    }

    #[cfg(windows)]
    fn get_device() -> ResultType<(Device, SupportedStreamConfig)> {
        let audio_input = super::get_audio_input();
        if !audio_input.is_empty() {
            return get_audio_input(&audio_input);
        }
        // The pinned CPAL uses event-driven WASAPI loopback here. Windows versions
        // before Windows 10 1703 do not signal capture events, so system audio does
        // not work on Win7. #16095 kept the same CPAL revision and loopback path;
        // this limitation predates that PR.
        // Ordinary microphone input is supported on Win7 and uses the branch above.
        // #16095 added its callback-to-encoder wake dependency; see CapturePcmSender::wake
        // for the new scheduling risk, whose audible impact on Win7 is unmeasured.
        // https://learn.microsoft.com/en-us/windows/win32/coreaudio/loopback-recording
        // https://learn.microsoft.com/en-us/windows/win32/coreaudio/capturesharedeventdriven
        let device = HOST
            .default_output_device()
            .with_context(|| "Failed to get default output device for loopback")?;
        log::info!(
            "Default output device: {}",
            device.name().unwrap_or("".to_owned())
        );
        let format = device
            .default_output_config()
            .map_err(|e| anyhow!(e))
            .with_context(|| "Failed to get default output format")?;
        log::info!("Default output format: {:?}", format);
        Ok((device, format))
    }

    #[cfg(not(any(windows, feature = "screencapturekit")))]
    fn get_device() -> ResultType<(Device, SupportedStreamConfig)> {
        let audio_input = super::get_audio_input();
        get_audio_input(&audio_input)
    }

    fn get_audio_input(audio_input: &str) -> ResultType<(Device, SupportedStreamConfig)> {
        let mut device = None;
        #[cfg(feature = "screencapturekit")]
        if !audio_input.is_empty() && is_screen_capture_kit_available() {
            for d in HOST_SCREEN_CAPTURE_KIT
                .as_ref()?
                .devices()
                .with_context(|| "Failed to get audio devices")?
            {
                if d.name().unwrap_or("".to_owned()) == audio_input {
                    device = Some(d);
                    break;
                }
            }
        }
        if device.is_none() && !audio_input.is_empty() {
            for d in HOST
                .input_devices()
                .with_context(|| "Failed to get audio devices")?
            {
                if d.name().unwrap_or("".to_owned()) == audio_input {
                    device = Some(d);
                    break;
                }
            }
        }
        let device = device.unwrap_or(
            HOST.default_input_device()
                .with_context(|| "Failed to get default input device for loopback")?,
        );
        log::info!("Input device: {}", device.name().unwrap_or("".to_owned()));
        let format = device
            .default_input_config()
            .map_err(|e| anyhow!(e))
            .with_context(|| "Failed to get default input format")?;
        log::info!("Default input format: {:?}", format);
        Ok((device, format))
    }

    fn select_encode_channels(device_channels: u16, requested_channels: u16) -> u16 {
        if requested_channels >= 8 && device_channels >= 8 {
            8
        } else if requested_channels >= 6 && device_channels >= 6 {
            6
        } else if device_channels > 1 {
            2
        } else {
            1
        }
    }

    fn play(sp: &GenericService) -> ResultType<ActiveCaptureStream> {
        use cpal::SampleFormat::*;
        let desired_mode = super::get_audio_channel_mode();
        let wants_surround = desired_mode.channels() >= 6;
        // When 5.1/7.1 surround is explicitly requested, check if the host's active audio
        // endpoint exposes >= 6 channels (e.g. HDMI AVR, 5.1/7.1 DAC, or virtual 7.1 device).
        // If it does, capture directly via CPAL for discrete multichannel Opus Multistream;
        // if the host only has a stereo endpoint, keep the stereo Process Loopback/Tap path
        // (preserving speaker-mute isolation) and gracefully fall back to 2ch HD stereo.
        let surround_device = if wants_surround {
            match get_device() {
                Ok((dev, cfg)) if cfg.channels() >= 6 => Some((dev, cfg)),
                Ok((_, cfg)) => {
                    log::info!(
                        "Surround {:?} requested, but host capture endpoint has {}ch; falling back to 2ch HD stereo",
                        desired_mode,
                        cfg.channels()
                    );
                    None
                }
                Err(err) => {
                    log::debug!("Surround endpoint probe failed ({err:#}); falling back to default capture");
                    None
                }
            }
        } else {
            None
        };
        if surround_device.is_none() {
            #[cfg(windows)]
            if super::get_audio_input().is_empty() {
                match super::win_process_loopback::try_start_process_loopback(sp) {
                    Ok((stream, sample_rate, channels, encoder_worker, errors)) => {
                        return Ok(ActiveCaptureStream {
                            stream: Some(stream),
                            format: Arc::new(create_format_msg(sample_rate, channels as _)),
                            _encoder_worker: encoder_worker,
                            errors,
                        });
                    }
                    Err(err) => {
                        log::warn!(
                            "Windows Process Loopback unavailable ({err:#}), falling back to standard WASAPI loopback"
                        );
                    }
                }
            }
            #[cfg(target_os = "macos")]
            if super::get_audio_input().is_empty() {
                match super::macos_process_tap::try_start_macos_process_tap(sp) {
                    Ok((stream, sample_rate, channels, encoder_worker, errors)) => {
                        return Ok(ActiveCaptureStream {
                            stream: Some(stream),
                            format: Arc::new(create_format_msg(sample_rate, channels as _)),
                            _encoder_worker: encoder_worker,
                            errors,
                        });
                    }
                    Err(err) => {
                        log::warn!(
                            "macOS CoreAudio Process Tap unavailable ({err:#}), falling back to standard audio capture"
                        );
                    }
                }
            }
        }
        let (device, config) = match surround_device {
            Some(pair) => pair,
            None => get_device()?,
        };
        let sp = sp.clone();
        // Sample rate must be one of 8000, 12000, 16000, 24000, or 48000.
        let sample_rate_0 = config.sample_rate().0;
        let sample_rate = if sample_rate_0 < 12000 {
            8000
        } else if sample_rate_0 < 16000 {
            12000
        } else if sample_rate_0 < 24000 {
            16000
        } else if sample_rate_0 < 48000 {
            24000
        } else {
            48000
        };
        let ch = select_encode_channels(config.channels(), desired_mode.channels());
        if ch >= 6 {
            log::info!(
                "Surround Opus Multistream capture active: {}Hz {}ch (device={}ch, mode={:?})",
                sample_rate,
                ch,
                config.channels(),
                desired_mode
            );
        }
        let max_channels = config.channels().max(ch);
        let (_, max_packet_samples) = capture_packet_layout(sample_rate, max_channels)?;
        let encoder_config = audio_capture_queue::CaptureEncoderConfig {
            sample_rate,
            encode_channel: ch,
            max_packet_samples,
        };
        let (sender, encoder_worker) =
            audio_capture_queue::start_capture_encoder(encoder_config, sp)?;
        let voice_call_gain = super::get_voice_call_input_device().is_some();
        if voice_call_gain {
            log::info!("Voice call AGC enabled for microphone capture");
        }
        let output = CaptureStreamOutput {
            sender,
            sample_rate,
            encode_channel: ch,
            voice_call_gain,
        };
        let (stream, errors) = match config.sample_format() {
            I8 => build_input_stream::<i8>(device, &config, output)?,
            I16 => build_input_stream::<i16>(device, &config, output)?,
            I32 => build_input_stream::<i32>(device, &config, output)?,
            I64 => build_input_stream::<i64>(device, &config, output)?,
            U8 => build_input_stream::<u8>(device, &config, output)?,
            U16 => build_input_stream::<u16>(device, &config, output)?,
            U32 => build_input_stream::<u32>(device, &config, output)?,
            U64 => build_input_stream::<u64>(device, &config, output)?,
            F32 => build_input_stream::<f32>(device, &config, output)?,
            F64 => build_input_stream::<f64>(device, &config, output)?,
            f => bail!("unsupported audio format: {:?}", f),
        };
        stream.play()?;
        #[cfg(target_os = "macos")]
        log::info!("Audio capture start call succeeded");
        Ok(ActiveCaptureStream {
            stream: Some(Box::new(stream)),
            format: Arc::new(create_format_msg(sample_rate, ch as _)),
            _encoder_worker: encoder_worker,
            errors,
        })
    }

    fn convert_input_samples<T>(data: &[T]) -> impl Iterator<Item = f32> + '_
    where
        T: cpal::SizedSample,
        f32: cpal::FromSample<T>,
    {
        data.iter()
            .map(|sample| <f32 as cpal::FromSample<T>>::from_sample_(*sample))
    }

    #[cfg(target_os = "macos")]
    fn log_capture_startup<T>(
        data: &[T],
        received_samples: bool,
        received_signal: bool,
    ) -> (bool, bool)
    where
        T: cpal::SizedSample,
        f32: cpal::FromSample<T>,
    {
        // Starting capture does not guarantee sample delivery or audible data.
        if !received_samples && !data.is_empty() {
            log::info!(
                "Audio capture received first PCM block: {} samples",
                data.len()
            );
        }
        let has_signal = received_signal
            || convert_input_samples(data).any(|sample| sample.is_finite() && sample != 0.0);
        if !received_signal && has_signal {
            log::info!("Audio capture received first nonzero PCM");
        }
        (received_samples || !data.is_empty(), has_signal)
    }

    fn build_input_stream<T>(
        device: cpal::Device,
        config: &cpal::SupportedStreamConfig,
        output: CaptureStreamOutput,
    ) -> ResultType<(cpal::Stream, CaptureErrorHandler)>
    where
        T: cpal::SizedSample,
        f32: cpal::FromSample<T>,
    {
        let errors = CaptureErrorHandler::default();
        let callback_errors = errors.clone();
        let err_fn = move |err| callback_errors.handle(err);
        let processor_errors = errors.clone();
        #[cfg(target_os = "macos")]
        let (mut received_samples, mut received_signal) = (false, false);
        let sample_rate_0 = config.sample_rate().0;
        log::debug!("Audio sample rate : {}", output.sample_rate);
        let device_channel = config.channels();
        let (_, capture_frame_samples) = capture_packet_layout(sample_rate_0, device_channel)?;
        let mut frame = audio_capture::CaptureFrameBuffer::new(capture_frame_samples)?;
        let processor_config = CaptureFrameProcessorConfig {
            input_rate: sample_rate_0,
            output_rate: output.sample_rate,
            device_channel,
            encode_channel: output.encode_channel as _,
            voice_call_gain: output.voice_call_gain,
        };
        let mut processor = CaptureFrameProcessor::new(processor_config, output.sender)?;
        let timeout = None;
        let stream = device.build_input_stream(
            &config.config(),
            move |data: &[T], _: &InputCallbackInfo| {
                if processor_errors.needs_restart() {
                    return;
                }
                #[cfg(target_os = "macos")]
                {
                    (received_samples, received_signal) =
                        log_capture_startup(data, received_samples, received_signal);
                }
                frame.process(convert_input_samples(data), |frame| {
                    processor_errors.process_frame(|| processor.process(frame));
                });
            },
            err_fn,
            timeout,
        )?;
        Ok((stream, errors))
    }

    #[cfg(test)]
    mod tests {
        use super::VoiceCallAgc;

        #[test]
        fn voice_call_agc_boosts_quiet_speech() {
            let mut agc = VoiceCallAgc::new(480);
            let quiet = vec![0.02_f32; 480];
            let mut last_rms = 0.0;
            for _ in 0..50 {
                let out = agc.process(&quiet);
                let sum_sq: f32 = out.iter().map(|&s| s * s).sum();
                last_rms = (sum_sq / out.len() as f32).sqrt();
            }
            assert!(
                last_rms > 0.10 && last_rms < 0.18,
                "expected boosted RMS near target 0.14, got {last_rms}"
            );
        }

        #[test]
        fn voice_call_agc_soft_limits_loud_peaks() {
            let mut agc = VoiceCallAgc::new(480);
            let loud = vec![0.9_f32; 480];
            let out = agc.process(&loud);
            for &s in out {
                assert!(s.is_finite() && s.abs() < 1.0, "sample clipped: {s}");
            }
        }

        #[test]
        fn voice_call_agc_holds_gain_on_silence() {
            let mut agc = VoiceCallAgc::new(480);
            let initial_gain = agc.gain;
            let silence = vec![0.0001_f32; 480];
            for _ in 0..20 {
                let _ = agc.process(&silence);
            }
            assert!((agc.gain - initial_gain).abs() < 1e-6);
        }
    }
}

fn create_format_msg(sample_rate: u32, channels: u16) -> Message {
    let format = AudioFormat {
        sample_rate,
        channels: channels as _,
        ..Default::default()
    };
    let mut misc = Misc::new();
    misc.set_audio_format(format);
    let mut msg = Message::new();
    msg.set_misc(misc);
    msg
}

// Use a per-encoder counter for the Noise(Zero) Gate Attack Time.
// every audio data length is set to 480
// MAX_AUDIO_ZERO_COUNT=800 is similar as Gate Attack Time 3~5s(Linux) || 6~8s(Windows)
const MAX_AUDIO_ZERO_COUNT: u16 = 800;

static AUDIO_CHANNEL_MODE: std::sync::atomic::AtomicU8 =
    std::sync::atomic::AtomicU8::new(solunar_transport::audio_mode::AudioChannelMode::StereoStandard as u8);

pub fn set_audio_channel_mode(mode: solunar_transport::audio_mode::AudioChannelMode) {
    let prev_raw = AUDIO_CHANNEL_MODE.swap(mode as u8, std::sync::atomic::Ordering::Relaxed);
    if prev_raw != mode as u8 {
        let prev_mode = solunar_transport::audio_mode::AudioChannelMode::from_wire(prev_raw as u64);
        log::info!(
            "Audio channel mode updated: {:?} ({}ch, {} kbps)",
            mode,
            mode.channels(),
            mode.target_bitrate_bps() / 1000
        );
        if prev_mode.channels() != mode.channels() {
            restart();
        }
    }
}

pub fn get_audio_channel_mode() -> solunar_transport::audio_mode::AudioChannelMode {
    solunar_transport::audio_mode::AudioChannelMode::from_wire(
        AUDIO_CHANNEL_MODE.load(std::sync::atomic::Ordering::Relaxed) as u64,
    )
}

pub(super) enum RawAudioEncoder {
    Standard(Encoder),
    Multistream(crate::audio_multistream::OpusMultistreamEncoder),
}

impl RawAudioEncoder {
    pub(super) fn new(sample_rate: u32, channels: u16) -> ResultType<Self> {
        match channels {
            1 => Ok(Self::Standard(Encoder::new(
                sample_rate,
                Mono,
                magnum_opus::Application::LowDelay,
            )?)),
            2 => Ok(Self::Standard(Encoder::new(
                sample_rate,
                Stereo,
                magnum_opus::Application::LowDelay,
            )?)),
            6 => Ok(Self::Multistream(
                crate::audio_multistream::OpusMultistreamEncoder::new(sample_rate, 6, 384_000)
                    .map_err(|e| hbb_common::anyhow::anyhow!(e))?,
            )),
            8 => Ok(Self::Multistream(
                crate::audio_multistream::OpusMultistreamEncoder::new(sample_rate, 8, 512_000)
                    .map_err(|e| hbb_common::anyhow::anyhow!(e))?,
            )),
            _ => bail!("Unsupported Opus encode channel count: {channels}"),
        }
    }
}

struct AudioEncoder {
    encoder: RawAudioEncoder,
    sample_rate: u32,
    channels: usize,
    zero_count: u16,
    applied_bitrate: i32,
    encode_buf: Vec<u8>,
}

impl AudioEncoder {
    fn target_bitrate_for_channels(channels: usize) -> i32 {
        match channels {
            6 => 384_000,
            8 => 512_000,
            _ => get_audio_channel_mode().target_bitrate_bps().min(192_000),
        }
    }

    fn new(mut encoder: RawAudioEncoder, sample_rate: u32, channels: u16) -> Self {
        let ch = channels.max(1) as usize;
        let target_bps = Self::target_bitrate_for_channels(ch);
        match &mut encoder {
            RawAudioEncoder::Standard(enc) => {
                let _ = enc.set_bitrate(magnum_opus::Bitrate::Bits(target_bps));
            }
            RawAudioEncoder::Multistream(enc) => {
                let _ = enc.set_bitrate(target_bps);
            }
        }
        Self {
            encoder,
            sample_rate,
            channels: ch,
            zero_count: 0,
            applied_bitrate: target_bps,
            encode_buf: vec![0u8; 4096 * ch.max(2) / 2],
        }
    }

    fn sync_bitrate(&mut self) {
        let target_bps = Self::target_bitrate_for_channels(self.channels);
        if target_bps != self.applied_bitrate {
            let ok = match &mut self.encoder {
                RawAudioEncoder::Standard(enc) => {
                    enc.set_bitrate(magnum_opus::Bitrate::Bits(target_bps)).is_ok()
                }
                RawAudioEncoder::Multistream(enc) => enc.set_bitrate(target_bps).is_ok(),
            };
            if ok {
                self.applied_bitrate = target_bps;
            }
        }
    }

    fn encode_float(&mut self, pcm: &[f32]) -> ResultType<Vec<u8>> {
        match &mut self.encoder {
            RawAudioEncoder::Standard(enc) => {
                enc.encode_vec_float(pcm, pcm.len() * 6).map_err(Into::into)
            }
            RawAudioEncoder::Multistream(enc) => {
                let needed = (pcm.len() * 6).max(4096);
                if self.encode_buf.len() < needed {
                    self.encode_buf.resize(needed, 0);
                }
                let n = enc
                    .encode_float(pcm, &mut self.encode_buf)
                    .map_err(|e| hbb_common::anyhow::anyhow!(e))?;
                Ok(self.encode_buf[..n].to_vec())
            }
        }
    }

    fn gaming_5ms_samples(&self) -> usize {
        (self.sample_rate as usize / 200) * self.channels
    }

    fn should_encode(&mut self, data: &[f32]) -> bool {
        if data.iter().filter(|x| **x != 0.).next().is_some() {
            self.zero_count = 0;
        } else if self.zero_count > MAX_AUDIO_ZERO_COUNT {
            if self.zero_count == MAX_AUDIO_ZERO_COUNT + 1 {
                log::debug!("Audio Zero Gate Attack");
                self.zero_count += 1;
            }
            return false;
        } else {
            self.zero_count += 1;
        }
        true
    }
}

fn send_f32(data: &[f32], encoder: &mut AudioEncoder, sp: &GenericService) {
    if !encoder.should_encode(data) {
        return;
    }
    encoder.sync_bitrate();
    #[cfg(target_os = "android")]
    {
        // the permitted opus data size are 120, 240, 480, 960, 1920, and 2880
        // if data size is bigger than BATCH_SIZE, AND is an integer multiple of BATCH_SIZE
        // then upload in batches
        const BATCH_SIZE: usize = 960;
        let input_size = data.len();
        if input_size > BATCH_SIZE && input_size % BATCH_SIZE == 0 {
            let n = input_size / BATCH_SIZE;
            for i in 0..n {
                match encoder.encode_float(&data[i * BATCH_SIZE..(i + 1) * BATCH_SIZE]) {
                    Ok(data) => {
                        let mut msg_out = Message::new();
                        msg_out.set_audio_frame(AudioFrame {
                            data: data.into(),
                            ..Default::default()
                        });
                        sp.send(msg_out);
                    }
                    Err(error) => log::warn!("Failed to encode audio frame: {error:?}"),
                }
            }
        } else {
            log::debug!("invalid audio data size:{} ", input_size);
            return;
        }
    }

    #[cfg(not(target_os = "android"))]
    {
        // Gaming Low-Latency mode: emit 5 ms Opus LowDelay sub-frames (240 frames/ch at 48 kHz:
        // 480 samples for 2ch, 1440 for 5.1, 1920 for 7.1) over Priority-1 LANE_AUDIO.
        let gaming_5ms_samples = encoder.gaming_5ms_samples();
        let is_gaming = super::video_service::VIDEO_QOS
            .try_lock()
            .map(|q| q.effective_scene_policy() == super::video_qos::ScenePolicy::Gaming)
            .unwrap_or(false);
        if is_gaming
            && gaming_5ms_samples > 0
            && data.len() > gaming_5ms_samples
            && data.len() % gaming_5ms_samples == 0
        {
            for chunk in data.chunks_exact(gaming_5ms_samples) {
                match encoder.encode_float(chunk) {
                    Ok(encoded) => {
                        let mut msg_out = Message::new();
                        msg_out.set_audio_frame(AudioFrame {
                            data: encoded.into(),
                            ..Default::default()
                        });
                        sp.send(msg_out);
                    }
                    Err(error) => log::warn!("Failed to encode 5ms gaming audio frame: {error:?}"),
                }
            }
            return;
        }
        match encoder.encode_float(data) {
            Ok(data) => {
                let mut msg_out = Message::new();
                msg_out.set_audio_frame(AudioFrame {
                    data: data.into(),
                    ..Default::default()
                });
                sp.send(msg_out);
            }
            Err(error) => log::warn!("Failed to encode audio frame: {error:?}"),
        }
    }
}
