use super::{AudioPlaybackConfig, AudioPlaybackRecovery, AudioPlaybackWriter};
use std::sync::{atomic::Ordering, Arc};

const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: usize = 2;
const ACTIVE_FRAME: [f32; CHANNELS] = [0.8, -0.8];
const OPPOSITE_ACTIVE_FRAME: [f32; CHANNELS] = [-0.8, 0.8];
const ACTIVE_FRAMES: usize = 300;
const SILENT_FRAMES: usize = 300;
const TRANSITION_FRAMES: usize =
    SAMPLE_RATE as usize * super::UNDERRUN_DECLICK_MS / super::MILLISECONDS_PER_SECOND;
const MAX_SAMPLE_STEP: f32 = 0.01;

#[test]
fn writing_audio_observes_discard_and_drains_lock_free() {
    const INPUT: [f32; 4] = [0.1, 0.2, 0.3, 0.4];
    const GENERATION: usize = 7;
    let (mut prod, cons) = ringbuf::HeapRb::new(INPUT.len()).split();
    let pending_skip = Arc::new(super::AtomicUsize::new(0));
    let generation = Arc::new(super::AtomicUsize::new(0));
    let config = AudioPlaybackConfig {
        sample_rate: SAMPLE_RATE,
        channels: CHANNELS,
    };
    let mut writer =
        AudioPlaybackWriter::new_with_prefill_ms(config, cons, pending_skip, generation.clone(), 0)
            .unwrap();
    prod.push_slice(&INPUT);
    generation.store(GENERATION, Ordering::Release);
    let mut output = [0.0_f32; INPUT.len()];

    crate::audio_resampler::allocation_tests::assert_no_allocations(|| {
        writer.write_output(&mut output);
    });

    assert_eq!(writer.buffered_input, INPUT);
    assert_eq!(writer.observed_discontinuity_generation, GENERATION);
    assert_eq!(prod.len(), 0);
}

fn maximum_sample_step(samples: &[f32]) -> f32 {
    samples
        .windows(CHANNELS + 1)
        .map(|window| (window[CHANNELS] - window[0]).abs())
        .fold(0.0, f32::max)
}

#[test]
fn smooths_underflow_and_explicit_audio_discontinuities() {
    for explicit_discontinuity in [false, true] {
        let config = AudioPlaybackConfig {
            sample_rate: SAMPLE_RATE,
            channels: CHANNELS,
        };
        let mut recovery = AudioPlaybackRecovery::new(config).unwrap();
        let mut output = Vec::new();
        for _ in 0..ACTIVE_FRAMES {
            output.extend_from_slice(recovery.process_frame(Some(&ACTIVE_FRAME)).unwrap());
        }
        let transition_end = TRANSITION_FRAMES * CHANNELS;
        assert_eq!(
            &output[transition_end - CHANNELS..transition_end],
            ACTIVE_FRAME.as_slice(),
            "explicit_discontinuity={explicit_discontinuity}"
        );
        let resumed_frame = if explicit_discontinuity {
            recovery.begin_discontinuity();
            &OPPOSITE_ACTIVE_FRAME
        } else {
            for _ in 0..SILENT_FRAMES {
                output.extend_from_slice(recovery.process_frame(None).unwrap());
            }
            &ACTIVE_FRAME
        };
        for _ in 0..ACTIVE_FRAMES {
            output.extend_from_slice(recovery.process_frame(Some(resumed_frame)).unwrap());
        }
        let maximum = maximum_sample_step(&output);
        assert!(
            maximum <= MAX_SAMPLE_STEP,
            "step {maximum} exceeded {MAX_SAMPLE_STEP}, explicit={explicit_discontinuity}"
        );
        assert_eq!(
            &output[output.len() - CHANNELS..],
            resumed_frame,
            "explicit_discontinuity={explicit_discontinuity}"
        );
    }
}

#[test]
fn pending_skip_applies_lock_free_with_declick() {
    let samples = ACTIVE_FRAMES * CHANNELS;
    let (mut prod, cons) = ringbuf::HeapRb::new(samples * 2).split();
    let pending_skip = Arc::new(super::AtomicUsize::new(0));
    let generation = Arc::new(super::AtomicUsize::new(0));
    let config = AudioPlaybackConfig {
        sample_rate: SAMPLE_RATE,
        channels: CHANNELS,
    };
    let mut writer =
        AudioPlaybackWriter::new_with_prefill_ms(config, cons, pending_skip.clone(), generation.clone(), 0)
            .unwrap();
    prod.push_slice(&ACTIVE_FRAME.repeat(ACTIVE_FRAMES));
    let mut output = vec![0.0; samples];
    writer.write_output(&mut output);
    assert_eq!(&output[samples - CHANNELS..], &ACTIVE_FRAME);

    // Queue ACTIVE_FRAME followed by OPPOSITE_ACTIVE_FRAME, then request skipping the first block.
    prod.push_slice(&ACTIVE_FRAME.repeat(ACTIVE_FRAMES));
    prod.push_slice(&OPPOSITE_ACTIVE_FRAME.repeat(ACTIVE_FRAMES));
    pending_skip.fetch_add(samples, Ordering::Release);
    generation.fetch_add(1, Ordering::Release);

    crate::audio_resampler::allocation_tests::assert_no_allocations(|| {
        writer.write_output(&mut output);
    });

    assert!(writer.status.ready.load(Ordering::Acquire));
    assert_eq!(writer.observed_discontinuity_generation, 1);
    assert!(maximum_sample_step(&output) <= MAX_SAMPLE_STEP);
    assert_eq!(&output[samples - CHANNELS..], &OPPOSITE_ACTIVE_FRAME);
    assert_eq!(prod.len(), 0);
}

#[test]
fn prefill_cushion_waits_before_drain_and_rebuffers_after_underrun() {
    // 30 ms at 48 kHz stereo = 1440 frames = 2880 samples
    let capacity = SAMPLE_RATE as usize * CHANNELS; // 1 second ring buffer
    let (mut prod, cons) = ringbuf::HeapRb::new(capacity).split();
    let pending_skip = Arc::new(super::AtomicUsize::new(0));
    let generation = Arc::new(super::AtomicUsize::new(0));
    let config = AudioPlaybackConfig {
        sample_rate: SAMPLE_RATE,
        channels: CHANNELS,
    };
    assert_eq!(super::DEFAULT_PREFILL_MS, 0);
    let mut writer =
        AudioPlaybackWriter::new_with_prefill_ms(config, cons, pending_skip, generation, 30)
            .unwrap();

    // Push only 10 ms (480 frames) — below the 30 ms prefill threshold.
    let ten_ms_frames = SAMPLE_RATE as usize / 100;
    prod.push_slice(&ACTIVE_FRAME.repeat(ten_ms_frames));
    let mut cb_out = vec![0.0_f32; 256 * CHANNELS];
    crate::audio_resampler::allocation_tests::assert_no_allocations(|| {
        writer.write_output(&mut cb_out);
    });
    // Still priming: output stays silent and samples remain buffered.
    assert!(cb_out.iter().all(|&s| s == 0.0));
    assert_eq!(prod.len(), ten_ms_frames * CHANNELS);

    // Push another 25 ms (total 35 ms >= 30 ms prefill) -> playback starts smoothly.
    prod.push_slice(&ACTIVE_FRAME.repeat(ten_ms_frames * 2 + ten_ms_frames / 2));
    writer.write_output(&mut cb_out);
    assert!(cb_out.iter().any(|&s| s != 0.0));
    assert_eq!(writer.status.underruns.load(Ordering::Relaxed), 0);

    // Drain until underrun occurs -> writer re-enters priming and records 1 underrun.
    while prod.len() > 0 {
        writer.write_output(&mut cb_out);
    }
    writer.write_output(&mut cb_out);
    assert!(writer.status.underruns.load(Ordering::Relaxed) >= 1);

    // Pushing a single 5 ms packet after underrun stays in priming instead of oscillating.
    let five_ms_frames = SAMPLE_RATE as usize / 200;
    prod.push_slice(&ACTIVE_FRAME.repeat(five_ms_frames));
    writer.write_output(&mut cb_out);
    assert_eq!(prod.len(), five_ms_frames * CHANNELS);
}
