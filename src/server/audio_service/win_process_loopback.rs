//! Windows 10 2004+ WASAPI Process Loopback capture (`VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK`).
//!
//! Unlike standard endpoint loopback (`AUDCLNT_STREAMFLAGS_LOOPBACK` on a render device),
//! Process Loopback captures the software mix of all other processes *before* the endpoint's
//! master mute/volume stage. This allows SolunarDesk's "Mute Remote Speakers" toggle to mute
//! the host's physical speakers via `IAudioEndpointVolume::SetMute(true)` while still streaming
//! full-volume, crystal-clear system audio to the remote controller.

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
    mem::{size_of, ManuallyDrop},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Condvar, Mutex,
    },
    thread::{self, JoinHandle},
    time::Duration,
};
use windows::{
    core::{implement, Interface, Ref},
    Win32::{
        Foundation::{CloseHandle, HANDLE, WAIT_OBJECT_0},
        Media::Audio::{
            ActivateAudioInterfaceAsync, IActivateAudioInterfaceAsyncOperation,
            IActivateAudioInterfaceCompletionHandler, IActivateAudioInterfaceCompletionHandler_Impl,
            IAudioCaptureClient, IAudioClient, AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM, AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
            AUDCLNT_STREAMFLAGS_LOOPBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
            AUDIOCLIENT_ACTIVATION_PARAMS, AUDIOCLIENT_ACTIVATION_PARAMS_0,
            AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK, AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS,
            PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE,
            VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, WAVEFORMATEX,
        },
        System::{
            Com::{
                CoInitializeEx, CoUninitialize, IAgileObject, IAgileObject_Impl,
                StructuredStorage::{
                    PROPVARIANT, PROPVARIANT_0, PROPVARIANT_0_0, PROPVARIANT_0_0_0,
                },
                BLOB, COINIT_MULTITHREADED,
            },
            Threading::{CreateEventW, GetCurrentProcessId, WaitForSingleObject},
            Variant::VT_BLOB,
        },
    },
};

const WAVE_FORMAT_IEEE_FLOAT: u16 = 3;
const LOOPBACK_SAMPLE_RATE: u32 = 48_000;
const LOOPBACK_CHANNELS: u16 = 2;
/// 10 ms per capture packet at 48 kHz stereo = 480 frames = 960 f32 samples.
const PACKET_SAMPLES: usize = (LOOPBACK_SAMPLE_RATE as usize / 100) * LOOPBACK_CHANNELS as usize;
/// 5 ms ultra-low-latency Gaming mode packet at 48 kHz stereo = 240 frames = 480 f32 samples.
const GAMING_PACKET_SAMPLES: usize = PACKET_SAMPLES / 2;

static PROCESS_LOOPBACK_DISABLED: AtomicBool = AtomicBool::new(false);

#[implement(IActivateAudioInterfaceCompletionHandler, IAgileObject)]
struct ActivationHandler {
    state: Arc<(Mutex<Option<windows::core::Result<IAudioClient>>>, Condvar)>,
    /// Keeps the heap-allocated `AUDIOCLIENT_ACTIVATION_PARAMS` alive for the
    /// entire lifetime of the async COM activation (even if our wait times out).
    _params: Box<AUDIOCLIENT_ACTIVATION_PARAMS>,
}

impl IAgileObject_Impl for ActivationHandler_Impl {}

impl IActivateAudioInterfaceCompletionHandler_Impl for ActivationHandler_Impl {
    fn ActivateCompleted(
        &self,
        activateoperation: Ref<'_, IActivateAudioInterfaceAsyncOperation>,
    ) -> windows::core::Result<()> {
        let res = unsafe {
            match activateoperation.as_ref() {
                Some(op) => {
                    let mut hr = windows::core::HRESULT(0);
                    let mut unk = None;
                    op.GetActivateResult(&mut hr, &mut unk).and_then(|_| {
                        hr.ok()?;
                        unk.ok_or_else(|| {
                            windows::core::Error::from(windows::Win32::Foundation::E_POINTER)
                        })?
                        .cast::<IAudioClient>()
                    })
                }
                None => Err(windows::core::Error::from(
                    windows::Win32::Foundation::E_POINTER,
                )),
            }
        };
        let (lock, cvar) = &*self.state;
        if let Ok(mut guard) = lock.lock() {
            *guard = Some(res);
            cvar.notify_all();
        }
        Ok(())
    }
}

pub(super) struct ProcessLoopbackStream {
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl Drop for ProcessLoopbackStream {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

impl StreamTrait for ProcessLoopbackStream {
    fn play(&self) -> Result<(), cpal::PlayStreamError> {
        Ok(())
    }

    fn pause(&self) -> Result<(), cpal::PauseStreamError> {
        self.stop.store(true, Ordering::SeqCst);
        Ok(())
    }
}

pub(super) fn try_start_process_loopback(
    sp: &super::GenericService,
) -> ResultType<(
    Box<dyn StreamTrait>,
    u32,
    u16,
    CaptureEncoderWorker,
    CaptureErrorHandler,
)> {
    if PROCESS_LOOPBACK_DISABLED.load(Ordering::Relaxed) {
        bail!("Windows Process Loopback disabled after earlier failure");
    }
    let encoder_config = CaptureEncoderConfig {
        sample_rate: LOOPBACK_SAMPLE_RATE,
        encode_channel: Channels::Stereo,
        max_packet_samples: PACKET_SAMPLES * 4,
    };
    let (sender, encoder_worker) = start_capture_encoder(encoder_config, sp.clone())?;
    let errors = CaptureErrorHandler::default();
    let stop = Arc::new(AtomicBool::new(false));

    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<ResultType<()>>();
    let stop_clone = stop.clone();
    let errors_clone = errors.clone();

    let worker = thread::Builder::new()
        .name("win-proc-loopback".into())
        .spawn(move || {
            run_process_loopback_thread(sender, stop_clone, errors_clone, ready_tx);
        })
        .map_err(|e| anyhow!("Failed to spawn process loopback thread: {e}"))?;

    match ready_rx.recv_timeout(Duration::from_secs(2)) {
        Ok(Ok(())) => {
            log::info!(
                "Windows Process Loopback active ({}Hz {}ch, host speaker mute isolated)",
                LOOPBACK_SAMPLE_RATE,
                LOOPBACK_CHANNELS
            );
            Ok((
                Box::new(ProcessLoopbackStream {
                    stop,
                    worker: Some(worker),
                }),
                LOOPBACK_SAMPLE_RATE,
                LOOPBACK_CHANNELS,
                encoder_worker,
                errors,
            ))
        }
        Ok(Err(err)) => {
            PROCESS_LOOPBACK_DISABLED.store(true, Ordering::Relaxed);
            stop.store(true, Ordering::SeqCst);
            let _ = worker.join();
            Err(err)
        }
        Err(_) => {
            PROCESS_LOOPBACK_DISABLED.store(true, Ordering::Relaxed);
            stop.store(true, Ordering::SeqCst);
            bail!("Timed out initializing Windows Process Loopback")
        }
    }
}

fn activate_process_loopback_client() -> ResultType<IAudioClient> {
    unsafe {
        let mut params = Box::new(AUDIOCLIENT_ACTIVATION_PARAMS {
            ActivationType: AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
            Anonymous: AUDIOCLIENT_ACTIVATION_PARAMS_0 {
                ProcessLoopbackParams: AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS {
                    TargetProcessId: GetCurrentProcessId(),
                    ProcessLoopbackMode: PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE,
                },
            },
        });
        let params_ptr = (&mut *params as *mut AUDIOCLIENT_ACTIVATION_PARAMS) as *mut u8;

        // CRITICAL: Wrap PROPVARIANT in ManuallyDrop so its Drop impl does NOT
        // call PropVariantClear -> CoTaskMemFree(pBlobData) on our Rust-owned
        // Box pointer (which otherwise triggers 0xc0000374 STATUS_HEAP_CORRUPTION).
        let prop = ManuallyDrop::new(PROPVARIANT {
            Anonymous: PROPVARIANT_0 {
                Anonymous: ManuallyDrop::new(PROPVARIANT_0_0 {
                    vt: VT_BLOB,
                    wReserved1: 0,
                    wReserved2: 0,
                    wReserved3: 0,
                    Anonymous: PROPVARIANT_0_0_0 {
                        blob: BLOB {
                            cbSize: size_of::<AUDIOCLIENT_ACTIVATION_PARAMS>() as u32,
                            pBlobData: params_ptr,
                        },
                    },
                }),
            },
        });

        let state = Arc::new((Mutex::new(None), Condvar::new()));
        let handler: IActivateAudioInterfaceCompletionHandler = ActivationHandler {
            state: state.clone(),
            _params: params,
        }
        .into();

        let _op = ActivateAudioInterfaceAsync(
            VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
            &IAudioClient::IID,
            Some(&*prop),
            &handler,
        )
        .map_err(|e| anyhow!("ActivateAudioInterfaceAsync failed: {e}"))?;

        let (lock, cvar) = &*state;
        let guard = lock.lock().unwrap();
        let (mut guard, timeout) = cvar
            .wait_timeout_while(guard, Duration::from_millis(1500), |s| s.is_none())
            .unwrap();
        if timeout.timed_out() {
            bail!("ActivateAudioInterfaceAsync timed out");
        }
        guard
            .take()
            .unwrap()
            .map_err(|e| anyhow!("Process loopback activation result error: {e}"))
    }
}

fn run_process_loopback_thread(
    mut sender: CapturePcmSender,
    stop: Arc<AtomicBool>,
    errors: CaptureErrorHandler,
    ready_tx: std::sync::mpsc::Sender<ResultType<()>>,
) {
    unsafe {
        let hr = CoInitializeEx(None, COINIT_MULTITHREADED);
        let should_uninit = hr.is_ok();

        let setup = (|| -> ResultType<(IAudioClient, IAudioCaptureClient, HANDLE)> {
            let client = activate_process_loopback_client()?;
            let wfx = WAVEFORMATEX {
                wFormatTag: WAVE_FORMAT_IEEE_FLOAT,
                nChannels: LOOPBACK_CHANNELS,
                nSamplesPerSec: LOOPBACK_SAMPLE_RATE,
                nAvgBytesPerSec: LOOPBACK_SAMPLE_RATE * (LOOPBACK_CHANNELS as u32) * 4,
                nBlockAlign: LOOPBACK_CHANNELS * 4,
                wBitsPerSample: 32,
                cbSize: 0,
            };
            let flags = AUDCLNT_STREAMFLAGS_LOOPBACK
                | AUDCLNT_STREAMFLAGS_EVENTCALLBACK
                | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
            // 20 ms buffer duration (in 100-ns units)
            client
                .Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 200_000, 0, &wfx, None)
                .map_err(|e| anyhow!("IAudioClient::Initialize failed: {e}"))?;
            let event = CreateEventW(None, false, false, None)
                .map_err(|e| anyhow!("CreateEventW failed: {e}"))?;
            client
                .SetEventHandle(event)
                .map_err(|e| anyhow!("IAudioClient::SetEventHandle failed: {e}"))?;
            let capture: IAudioCaptureClient = client
                .GetService()
                .map_err(|e| anyhow!("IAudioClient::GetService(IAudioCaptureClient) failed: {e}"))?;
            client
                .Start()
                .map_err(|e| anyhow!("IAudioClient::Start failed: {e}"))?;
            Ok((client, capture, event))
        })();

        let (client, capture, event) = match setup {
            Ok(v) => {
                let _ = ready_tx.send(Ok(()));
                v
            }
            Err(err) => {
                let _ = ready_tx.send(Err(err));
                if should_uninit {
                    CoUninitialize();
                }
                return;
            }
        };

        let mut pending: Vec<f32> = Vec::with_capacity(PACKET_SAMPLES * 2);
        let mut silence_buf: Vec<f32> = Vec::new();

        while !stop.load(Ordering::Relaxed) {
            let wait = WaitForSingleObject(event, 50);
            if stop.load(Ordering::Relaxed) {
                break;
            }
            if wait != WAIT_OBJECT_0 {
                continue;
            }
            loop {
                let next_frames = match capture.GetNextPacketSize() {
                    Ok(n) => n,
                    Err(err) => {
                        log::warn!("Process loopback GetNextPacketSize failed: {err}");
                        errors.handle(cpal::StreamError::DeviceNotAvailable);
                        stop.store(true, Ordering::SeqCst);
                        break;
                    }
                };
                if next_frames == 0 {
                    break;
                }
                let mut data_ptr: *mut u8 = std::ptr::null_mut();
                let mut frames_read: u32 = 0;
                let mut flags: u32 = 0;
                if let Err(err) = capture.GetBuffer(
                    &mut data_ptr,
                    &mut frames_read,
                    &mut flags,
                    None,
                    None,
                ) {
                    log::warn!("Process loopback GetBuffer failed: {err}");
                    errors.handle(cpal::StreamError::DeviceNotAvailable);
                    stop.store(true, Ordering::SeqCst);
                    break;
                }
                let sample_count = (frames_read as usize) * (LOOPBACK_CHANNELS as usize);
                if sample_count > 0 {
                    if (flags & (AUDCLNT_BUFFERFLAGS_SILENT.0 as u32)) != 0 || data_ptr.is_null() {
                        if silence_buf.len() < sample_count {
                            silence_buf.resize(sample_count, 0.0);
                        }
                        pending.extend_from_slice(&silence_buf[..sample_count]);
                    } else {
                        let slice =
                            std::slice::from_raw_parts(data_ptr as *const f32, sample_count);
                        pending.extend_from_slice(slice);
                    }
                }
                let _ = capture.ReleaseBuffer(frames_read);

                let chunk_samples = crate::server::video_service::VIDEO_QOS
                    .try_lock()
                    .map(|q| {
                        if q.effective_scene_policy() == crate::server::video_qos::ScenePolicy::Gaming {
                            GAMING_PACKET_SAMPLES
                        } else {
                            PACKET_SAMPLES
                        }
                    })
                    .unwrap_or(PACKET_SAMPLES);
                while pending.len() >= chunk_samples {
                    sender.submit(&pending[..chunk_samples]);
                    pending.drain(..chunk_samples);
                }
            }
        }

        let _ = client.Stop();
        let _ = CloseHandle(event);
        if should_uninit {
            CoUninitialize();
        }
    }
}
