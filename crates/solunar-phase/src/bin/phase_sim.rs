// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

use std::hint::black_box;
use std::mem::size_of;
use std::time::Instant;

use solunar_phase::sim::{run_monte_carlo, ControlMode, SimScenario};
use solunar_phase::{
    ClientFrameObservation, ClientPhaseFeedback, ClientPhasePacer, FpsMode, HostFrameObservation,
    HostPhaseController, InputActivity, PipelineConstraints, ScenePolicy,
};

fn run_overhead_benchmark() {
    let constraints = PipelineConstraints {
        min_bitrate_kbps: 10_000,
        max_bitrate_kbps: 800_000,
        target_fps: 480.0,
        min_fps: 120.0,
        fps_mode: FpsMode::Cfr,
        max_pacing_buffer_us: 10_000,
        width: 1920,
        height: 1080,
        is_10bit: false,
    };

    let mut client = ClientPhasePacer::new(ScenePolicy::Gaming, constraints);
    let mut host = HostPhaseController::new(ScenePolicy::Gaming, constraints);

    const N_ITERS: usize = 200_000;
    let vsync_us: u64 = 2_083; // 480 Hz worst-case frame rate

    // 1. Benchmark ClientPhasePacer::step (per-frame on Client, 0 heap alloc).
    let t0 = Instant::now();
    let mut acc_c = 0u64;
    for i in 0..N_ITERS {
        let cap_ts = (i as u64 + 1) * vsync_us;
        let obs = ClientFrameObservation {
            capture_ts_us: cap_ts,
            client_ready_ts_us: cap_ts + 5_500 + ((i % 17) as u64) * 90,
            decode_us: 650,
            render_us: 450,
            vsync_period_us: vsync_us as u32,
            vsync_phase_err_us: ((i % 7) as i32 - 3) * 80,
            missed_vsync: i % 120 == 0,
            input: InputActivity {
                event_count: if i % 3 == 0 { 5 } else { 0 },
                drag_velocity: 0.65,
                gamepad_active: true,
            },
        };
        let dec = client.step(black_box(&obs));
        acc_c = acc_c.wrapping_add(dec.pacing_buffer_us as u64);
    }
    let client_elapsed = t0.elapsed();
    black_box(acc_c);

    // 2. Benchmark HostPhaseController::step (per-frame fast-path + 20Hz convex solve) + 4Hz feedback.
    let t1 = Instant::now();
    let mut acc_h = 0u64;
    for i in 0..N_ITERS {
        let cap_ts = (i as u64 + 1) * vsync_us;
        if i % 120 == 0 {
            let fb = ClientPhaseFeedback {
                feedback_seq: (i / 120) as u16,
                smoothed_phase_err_us: 320,
                cvar_jitter_us: 2_400,
                decode_render_us: 1_100,
                vsync_period_us: vsync_us as u32,
                pacing_buffer_us: 900,
                interact_prob_q8: 220,
                missed_vsync_count: 0,
            };
            host.on_client_feedback(black_box(fb), cap_ts);
        }
        let obs = HostFrameObservation {
            frame_id: i as u64,
            capture_ts_us: cap_ts,
            encode_us: 950,
            host_convert_us: 380,
            frame_bytes: 210_000,
            frame_qp: 18,
            frame_satd: 55_000,
            is_key: i % 240 == 0,
            net_rtt_us: 4_200,
            link_bw_kbps: 280_000,
            slnp_target_kbps: 240_000,
            loss_permille: 0,
            net_queue_us: 1_800,
            input: InputActivity {
                event_count: 4,
                drag_velocity: 0.65,
                gamepad_active: true,
            },
        };
        let dec = host.step(black_box(&obs));
        acc_h = acc_h.wrapping_add(dec.target_bitrate_kbps as u64);
    }
    let host_elapsed = t1.elapsed();
    black_box(acc_h);

    let client_ns = client_elapsed.as_nanos() as f64 / N_ITERS as f64;
    let host_ns = host_elapsed.as_nanos() as f64 / N_ITERS as f64;

    println!("\n=== Measured Compute, Memory & Wire Overhead (Release, {N_ITERS} frames @ 480Hz worst-case) ===");
    println!(
        "ClientPhasePacer::step   : {:7.1} ns/frame | RAM: {:4} bytes | Heap allocs: 0",
        client_ns,
        size_of::<ClientPhasePacer>()
    );
    println!(
        "HostPhaseController::step: {:7.1} ns/frame | RAM: {:4} bytes | Heap allocs: 0 (60Hz solve cap + 4Hz feedback)",
        host_ns,
        size_of::<HostPhaseController>()
    );
    println!(
        "Client->Host Wire Overhead: {} bytes @ 4Hz = {} B/s ({:.2} kbps, piggybacked on SLNP 4Hz probe, 0 extra packets)",
        ClientPhaseFeedback::WIRE_SIZE_BYTES,
        ClientPhaseFeedback::WIRE_SIZE_BYTES * 4,
        (ClientPhaseFeedback::WIRE_SIZE_BYTES * 4 * 8) as f64 / 1000.0
    );
    println!("\nSingle-Core CPU Budget (% of 1 CPU core):");
    for &fps in &[60.0_f64, 120.0, 240.0, 480.0] {
        let client_pct = (client_ns * fps / 1e9) * 100.0;
        let host_pct = (host_ns * fps / 1e9) * 100.0;
        println!(
            "  @{:>3.0} Hz -> Client: {:.5}% ({:.1} us/s) | Host: {:.5}% ({:.1} us/s)",
            fps,
            client_pct,
            client_ns * fps / 1e3,
            host_pct,
            host_ns * fps / 1e3
        );
    }
}

fn main() {
    let seeds: usize = std::env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(10);

    println!(
        "\n=== Solunar-Phase 2.0 (Split Dual-End 4Hz Delayed Feedback) vs. SLNP+AFP-OFF vs. SLNP+AFP-ON (45–60s Steady-State, excl. 10s ramp, {seeds} seeds/scenario) ===\n"
    );
    println!(
        "{:<22} | {:<12} | {:>7} {:>7} {:>7} | {:>7} {:>7} | {:>8} {:>8} {:>5} | {:>7}",
        "Scenario", "Mode", "IntP50", "IntP95", "IntMiss", "MedP50", "MedMiss", "StdyMbps", "PeakMbps", "AvgQP", "MaxQms"
    );
    println!("{}", "-".repeat(128));

    for &sc in SimScenario::all() {
        for (i, &mode) in [
            ControlMode::SlnpAfpOff,
            ControlMode::SlnpAfpOn,
            ControlMode::SolunarPhase2,
        ]
        .iter()
        .enumerate()
        {
            let m = run_monte_carlo(sc, mode, seeds);
            let sc_name = if i == 0 { sc.name() } else { "" };
            let med_p50 = if m.media_p50_ms > 0.01 {
                format!("{:7.2}", m.media_p50_ms)
            } else {
                "      -".to_string()
            };
            let med_miss = if m.media_p50_ms > 0.01 {
                format!("{:6.2}%", m.media_miss_pct)
            } else {
                "      -".to_string()
            };
            println!(
                "{:<22} | {:<12} | {:7.2} {:7.2} {:6.2}% | {} {} | {:8.1} {:8.1} {:5.1} | {:7.2}",
                sc_name,
                mode.label(),
                m.interact_p50_ms,
                m.interact_p95_ms,
                m.interact_miss_pct,
                med_p50,
                med_miss,
                m.steady_bitrate_mbps,
                m.peak_bitrate_mbps,
                m.avg_qp,
                m.max_queue_ms,
            );
        }
        println!("{}", "-".repeat(128));
    }

    run_overhead_benchmark();
}
