use hbb_common::{log, thiserror};
use std::sync::{
    atomic::{AtomicBool, AtomicUsize, Ordering},
    Arc,
};

pub(super) const UNDERRUN_DECLICK_MS: usize = 5;
/// Default jitter-buffer prefill cushion (ms).
/// Kept at 0 so Gaming 5 ms Opus LowDelay frames and post-silence Zero-Gate
/// wake-ups play immediately with zero artificial latency; LANE_AUDIO 1-RTT NACK
/// and the 5 ms declick crossfade handle transient gaps cleanly.
pub(super) const DEFAULT_PREFILL_MS: usize = 0;
pub(super) const AUDIO_PLAYBACK_LOG_INTERVAL: std::time::Duration =
    std::time::Duration::from_secs(5);
const MILLISECONDS_PER_SECOND: usize = 1_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct AudioPlaybackConfig {
    pub sample_rate: u32,
    pub channels: usize,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub(super) enum AudioPlaybackError {
    #[error(
        "invalid audio playback configuration: sample_rate={}, channels={}",
        .0.sample_rate, .0.channels
    )]
    InvalidConfig(AudioPlaybackConfig),
    #[error("audio playback frame has {samples} samples for {channels} channels")]
    IncompleteFrame { samples: usize, channels: usize },
    #[error("audio playback transition frame count overflow")]
    FrameCountOverflow,
}

pub(super) struct AudioPlaybackRecovery {
    channels: usize,
    transition_frames: usize,
    transition_frame: usize,
    had_input: bool,
    transition_start: Vec<f32>,
    output_frame: Vec<f32>,
}

pub(super) struct AudioPlaybackStatus {
    pub(super) ready: AtomicBool,
    pub(super) underruns: AtomicUsize,
}

impl Default for AudioPlaybackStatus {
    fn default() -> Self {
        Self {
            ready: AtomicBool::new(false),
            underruns: AtomicUsize::new(0),
        }
    }
}

impl AudioPlaybackStatus {
    #[inline]
    pub(super) fn report_errors(&self) {
        // Lock-free SPSC ring buffer eliminates mutex contention and poisoning by construction.
        let count = self.underruns.swap(0, Ordering::Relaxed);
        if count > 0 {
            hbb_common::throttled_log!(
                AUDIO_PLAYBACK_LOG_INTERVAL,
                debug,
                "Audio playback underrun/rebuffer count={count} (rebuilding {}ms jitter cushion)",
                DEFAULT_PREFILL_MS
            );
        }
    }
}

pub(super) struct AudioPlaybackWriter {
    consumer: ringbuf::HeapConsumer<f32>,
    pending_skip: Arc<AtomicUsize>,
    discontinuity_generation: Arc<AtomicUsize>,
    observed_discontinuity_generation: usize,
    buffered_input: Vec<f32>,
    recovery: AudioPlaybackRecovery,
    prefill_samples: usize,
    priming: bool,
    pub(super) status: Arc<AudioPlaybackStatus>,
}

impl AudioPlaybackWriter {
    pub(super) fn new(
        config: AudioPlaybackConfig,
        consumer: ringbuf::HeapConsumer<f32>,
        pending_skip: Arc<AtomicUsize>,
        discontinuity_generation: Arc<AtomicUsize>,
    ) -> Result<Self, AudioPlaybackError> {
        Self::new_with_prefill_ms(
            config,
            consumer,
            pending_skip,
            discontinuity_generation,
            DEFAULT_PREFILL_MS,
        )
    }

    pub(super) fn new_with_prefill_ms(
        config: AudioPlaybackConfig,
        consumer: ringbuf::HeapConsumer<f32>,
        pending_skip: Arc<AtomicUsize>,
        discontinuity_generation: Arc<AtomicUsize>,
        prefill_ms: usize,
    ) -> Result<Self, AudioPlaybackError> {
        let recovery = AudioPlaybackRecovery::new(config)?;
        let buffer_capacity = consumer.capacity();
        let observed_discontinuity_generation = discontinuity_generation.load(Ordering::Acquire);
        let ch = config.channels;
        let max_prefill = (buffer_capacity / 4 / ch) * ch;
        let raw_prefill = ((config.sample_rate as usize)
            .saturating_mul(prefill_ms)
            / MILLISECONDS_PER_SECOND)
            .saturating_mul(ch);
        let prefill_samples = raw_prefill.min(max_prefill);
        Ok(Self {
            consumer,
            pending_skip,
            discontinuity_generation,
            observed_discontinuity_generation,
            buffered_input: vec![0.0; buffer_capacity],
            recovery,
            prefill_samples,
            priming: prefill_samples > 0,
            status: Default::default(),
        })
    }

    fn read_buffer(&mut self, requested_samples: usize) -> usize {
        let channels = self.recovery.channels;
        let to_skip = self.pending_skip.swap(0, Ordering::AcqRel);
        if to_skip > 0 {
            let aligned_skip = (to_skip / channels) * channels;
            if aligned_skip > 0 {
                self.consumer.skip(aligned_skip);
            }
            self.recovery.begin_discontinuity();
        }
        let generation = self.discontinuity_generation.load(Ordering::Acquire);
        let samples = self.consumer.len().min(requested_samples) / channels * channels;
        let read = self.consumer.pop_slice(&mut self.buffered_input[..samples]);
        if generation != self.observed_discontinuity_generation {
            self.recovery.begin_discontinuity();
            self.observed_discontinuity_generation = generation;
        }
        read
    }

    pub(super) fn write_output<T>(&mut self, output: &mut [T])
    where
        T: cpal::Sample + cpal::FromSample<f32>,
    {
        self.status.ready.store(true, Ordering::Release);
        let requested_samples = output.len().min(self.buffered_input.len());
        let channel_count = self.recovery.channels;
        let output_frames = output.len() / channel_count;
        let available_frames = if self.priming {
            if self.consumer.len() >= self.prefill_samples {
                self.priming = false;
                self.read_buffer(requested_samples) / channel_count
            } else {
                0
            }
        } else {
            let frames = self.read_buffer(requested_samples) / channel_count;
            if frames < output_frames && self.prefill_samples > 0 {
                self.priming = true;
                self.status.underruns.fetch_add(1, Ordering::Relaxed);
            }
            frames
        };
        for (frame_index, output_frame) in output.chunks_mut(channel_count).enumerate() {
            let input = if frame_index < available_frames {
                let start = frame_index * channel_count;
                Some(&self.buffered_input[start..start + channel_count])
            } else {
                None
            };
            match self.recovery.process_frame(input) {
                Ok(recovered) => {
                    for (output, sample) in output_frame.iter_mut().zip(recovered) {
                        *output = T::from_sample(*sample);
                    }
                }
                Err(error) => {
                    log::error!("Failed to recover audio underflow: {error}");
                    output_frame.fill(T::from_sample(0.0));
                }
            }
        }
    }
}

impl AudioPlaybackRecovery {
    pub(super) fn new(config: AudioPlaybackConfig) -> Result<Self, AudioPlaybackError> {
        if config.sample_rate == 0 || config.channels == 0 {
            return Err(AudioPlaybackError::InvalidConfig(config));
        }
        let transition_frames = (config.sample_rate as usize)
            .checked_mul(UNDERRUN_DECLICK_MS)
            .ok_or(AudioPlaybackError::FrameCountOverflow)?
            / MILLISECONDS_PER_SECOND;
        if transition_frames == 0 {
            return Err(AudioPlaybackError::InvalidConfig(config));
        }
        Ok(Self {
            channels: config.channels,
            transition_frames,
            transition_frame: transition_frames,
            had_input: false,
            transition_start: vec![0.0; config.channels],
            output_frame: vec![0.0; config.channels],
        })
    }

    pub(super) fn process_frame(
        &mut self,
        input: Option<&[f32]>,
    ) -> Result<&[f32], AudioPlaybackError> {
        if input.is_some_and(|frame| frame.len() != self.channels) {
            return Err(AudioPlaybackError::IncompleteFrame {
                samples: input.map_or(0, <[f32]>::len),
                channels: self.channels,
            });
        }
        self.begin_transition(input.is_some());
        let target_weight = self.advance_transition();
        for channel in 0..self.channels {
            let target = input.map_or(0.0, |frame| frame[channel]);
            self.output_frame[channel] =
                self.transition_start[channel] * (1.0 - target_weight) + target * target_weight;
        }
        Ok(&self.output_frame)
    }

    pub(super) fn begin_discontinuity(&mut self) {
        self.transition_start.copy_from_slice(&self.output_frame);
        self.transition_frame = 0;
    }

    fn begin_transition(&mut self, has_input: bool) {
        if has_input == self.had_input {
            return;
        }
        self.transition_start.copy_from_slice(&self.output_frame);
        self.transition_frame = 0;
        self.had_input = has_input;
    }

    fn advance_transition(&mut self) -> f32 {
        if self.transition_frame >= self.transition_frames {
            return 1.0;
        }
        self.transition_frame += 1;
        self.transition_frame as f32 / self.transition_frames as f32
    }
}

#[cfg(test)]
#[path = "audio_playback_tests.rs"]
mod tests;
