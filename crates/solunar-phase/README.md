# Solunar-Phase 2.0 (`solunar-phase` v2.0.0)

**Solunar-Phase 2.0** is SolunarDesk's pure-Rust, zero-dependency, end-to-end human-perceptual convex optimization controller. It unifies **SLNP v2.0** (network congestion + hardware codec control) and **AFP** (Adaptive Frame Pacing) into a single strictly convex control system that jointly optimizes **motion-to-photon responsiveness**, **VSync cadence continuity (zero judder)**, **spatial sharpness**, and **10-bit tonal fidelity** across `60 / 120 / 240 / 480 Hz` panels and `2 Mbps` WAN to `1000 Mbps` 2.5GbE LAN links.

- **Zero External Dependencies**: Pure Rust (`[dependencies]` is empty in [`Cargo.toml`](Cargo.toml)).
- **Zero Heap Allocations in the Hot Path**: `432 B` RAM on Client (`~282 ns/frame`), `216 B` RAM on Host (`~56 ns/frame`), `< 0.014%` of a single CPU core even at `480 Hz`.
- **Zero Extra UDP Packets**: Piggybacks a compact **22-byte `ClientPhaseFeedback`** payload onto SLNP v2.0's existing 4 Hz `PKT_PONG` probe (`88 B/s` / `0.70 kbps`).

> **Related Modules:**
> - **Transport Layer (`PKT_PONG` 4 Hz feedback carrier & BBRv3 envelope)**: [`crates/solunar-pulse/README.md`](../solunar-pulse/README.md)
> - **Hardware Codec Pipeline (`EncoderControlParams` / `DecoderControlParams` target)**: [`crates/solunar-hwcodec/README.md`](../solunar-hwcodec/README.md)
> - **Multi-Display Virtual Canvas**: [`flutter/lib/solunar/canvas/README.md`](../../flutter/lib/solunar/canvas/README.md)

---

## 1. Split Dual-End Architecture & Wire Telemetry

Putting a unified controller on only one machine would suffer `1 RTT + feedback interval` staleness. In [`src/split.rs`](src/split.rs), Solunar-Phase 2.0 decomposes cleanly into two coupled, zero-allocation loops:

| Component | Side | Footprint & Hot-Path Cost | Local 0 ms Inputs | Control Outputs |
| :--- | :--- | :--- | :--- | :--- |
| **`ClientPhasePacer`** | Client (Viewer) | `432 B` RAM, `~282 ns/frame`, `0` heap allocs | `capture_ts_us`, `client_ready_ts_us`, `decode_us`, `render_us`, `vsync_period_us`, `vsync_phase_err_us`, `missed_vsync`, local `InputActivity` | `pacing_buffer_us` ($B_k^*$), `max_display_delay` (`0` or `1`), VFR Zone-0 wakeup, and **22-byte 4 Hz `ClientPhaseFeedback`** |
| **`HostPhaseController`** | Host (Encoder) | `216 B` RAM, `~56 ns/frame`, `0` heap allocs | `encode_us`, `host_convert_us`, `frame_bytes`, `frame_qp`, `frame_satd`, `is_key`, SLNP `net_rtt_us` / `link_bw_kbps` / `slnp_target_kbps` / `loss_permille` / `net_queue_us`, forwarded input + delayed 4 Hz feedback | `target_bitrate_kbps` ($R_k^*$), `target_fps`, `vbv_window_ms`, `max_frame_bytes`, `min_qp` / `max_qp`, and Smith-Predictor `capture_phase_shift_us` |

- **Host Solve Rate-Limiting (`DEFAULT_HOST_SOLVE_INTERVAL_US = 16,500 µs`)**: Per-frame telemetry filters run in `< 60 ns`; the convex bitrate solver caps at **60 Hz** to avoid redundant solves at `120 / 240 / 480 Hz`, while waking **immediately** on `is_key`, VFR idle wakeup, `net_queue_us > 2,000 µs`, or `loss_permille >= 5`.

### 1.1 `ClientPhaseFeedback` Wire Format (`22 Bytes @ 4 Hz = 88 B/s`)

Piggybacked onto SLNP v2.0 `PKT_PONG` (`PONG_FLAG_PHASE_FEEDBACK = 1 << 0`) every `250 ms` (`DEFAULT_FEEDBACK_INTERVAL_US = 250,000 µs`):

| Offset | Size | Field (Little-Endian) | Description |
| :---: | :---: | :--- | :--- |
| `0..2` | `2 B` | `feedback_seq: u16` | Monotonic sequence number for duplicate/out-of-order rejection and Smith-Predictor epoching |
| `2..4` | `2 B` | `smoothed_phase_err_us: i16` | Outlier-rejected EWMA VSync phase error (`±30,000 µs`) |
| `4..8` | `4 B` | `cvar_jitter_us: u32` | Client-measured $\text{CVaR}_{95}$ tail arrival jitter (µs) |
| `8..12` | `4 B` | `decode_render_us: u32` | Client EWMA hardware decode + GPU render latency (µs) |
| `12..16` | `4 B` | `vsync_period_us: u32` | Client display VSync period (`1,800..33,333 µs`, `30–540 Hz`) |
| `16..20` | `4 B` | `pacing_buffer_us: u32` | Active client pacing cushion $B_k^*$ (µs) |
| `20` | `1 B` | `interact_prob_q8: u8` | Quantized client 0 ms interaction probability (`0..255`) |
| `21` | `1 B` | `missed_vsync_count: u8` | VSync misses observed in the current 4 Hz window |

---

## 2. Mathematical Formulation & Core Engines

### 2.1 Coupled Strictly Convex Subproblems

Both subproblems are strictly convex 1D objectives minimized via fixed-iteration **golden-section search** (`20` iterations on Host, `18` iterations on Client) with zero heap allocations:

1. **Bitrate & Codec Convex Subproblem (`HostPhaseController::solve_bitrate_convex`)**:
   Minimizes over $R \in [R_{\min}, R_{\max}]$:
   $$J_R(R) = w_Q \frac{R_{\text{rd}}}{R} + w_{\Delta Q,\text{eff}} \left(\frac{R - R_{k-1}}{R_{\text{ref}}}\right)^2 + w_{\text{queue}} \left(0.015 \, \hat{Q}(R)^2 + 9.0 \, \max\left(0, \frac{R}{C_{\text{wall}}} - 0.92\right)^2\right) + 4.5 \, w_C \, \max\left(0, \frac{R_{\text{color}} - R}{R_{\text{color}}}\right)^2$$
   - Unifies user bitrate ceiling (up to `1,000,000 kbps`), SLNP BBRv3 `slnp_target_kbps`, and Lyapunov queue-drain bounds — **zero hardcoded 60 Mbps cap**.
   - Scales physical rate-distortion demand with resolution, refresh rate (`(fps / 60)^0.65`), 10-bit depth (`1.25×`), live `frame_qp`, and hardware `SATD` (with automatic `frame_bytes` complexity proxy when `SATD == 0`, e.g., Intel oneVPL).

2. **Pacing Buffer Convex Subproblem (`ClientPhasePacer::solve_pacing_buffer_convex`)**:
   Minimizes over $B \in [\text{lo}, \text{hi}] \subseteq [0, B_{\max}]$ (bounded by asymmetric wall-clock slew limits: grow `≤ 22 ms/s`, shrink `≤ 28..98 ms/s`):
   $$J_B(B) = w_L \left(0.16 \, \tilde{B} + 0.28 \, \tilde{B}^2\right) + 3.0 \, w_J \left(\frac{\max(0, J_{\text{core}} - B)}{D_J}\right)^2 + 3.0 \, w_{\text{tail}} m_{\text{miss}} \left(\frac{\max(0, J_{\text{target}} - B)}{D_J}\right)^2 + 1.5 \left(\frac{B - B_{k-1}}{D_J}\right)^2$$
   - Latency is normalized in **absolute human perceptual time** ($\tilde{B} = B / 16.667\text{ ms}$), while judder and tail-risk scale with $D_J = 0.65 \, T_{\text{vsync}} + 0.35 \cdot 16.667\text{ ms}$, making behavior physically consistent across `60 / 120 / 240 / 480 Hz`.
   - **VFR Zone-0 Idle Wakeup**: When `FpsMode::Vfr` observes an idle gap `> max(4 * T_vsync, 65 ms)`, the pacing cushion collapses immediately to `0 µs` for instant first-frame wakeup while allowing a `2.4×` wakeup frame byte budget and freezing phase/overshoot estimators on the gap frame.

### 2.2 Supporting Control Primitives

- **NTP-Free Relative Clock Sync ([`src/clock.rs`](src/clock.rs) — `ClockSyncTracker`)**: Anchors on the Min-OWD lower envelope to separate true transit/encode jitter from host–client oscillator skew (tracks bounded linear drift within `±150 ppm` over a sliding window without NTP).
- **Online Empirical $\text{CVaR}_{95}$ Tail-Jitter Estimator ([`src/cvar.rs`](src/cvar.rs) — `OnlineCvarEstimator<64>`)**: Uses stack-allocated $O(N)$ `select_nth_unstable_by` (zero heap alloc) to compute the expected mean of the worst `5%` jitter tail with asymmetric envelope smoothing (fast attack `0.35`, slow decay `0.05`). Unlike standard deviation or raw VaR quantiles, $\text{CVaR}_{95}$ is strictly convex and captures heavy-tailed AWDL/Wi-Fi stalls smoothly.
- **Continuous Intent Simplex & HVS Masking ([`src/intent.rs`](src/intent.rs) — `IntentAndHvsEngine`)**: Continuously tracks `(interact, media, static_view)` summing strictly to `1.0` via asymmetric attack/release exponential dynamics, paired with HVS motion/scene-cut masking $M_k \in [0, 1]$ (`~130 ms` post-saccadic visual recovery) so violent pans temporarily relax spatial QP to protect zero-judder VSync cadence.
- **Session-Scoped Online Link Learner ([`src/learner.rs`](src/learner.rs) — `SessionLinkLearner`)**: Bridges the medium timescale (seconds to minutes) using continuous frame-rate-invariant `exp(-dt / tau)` dynamics (zero step counters, destroyed automatically on disconnect):
  - Emits a continuous `LinkTrustRegion` (`headroom_cap ∈ [0.82, 1.00]`, optional upward slew cap down to `+8%/s`, optional `trust_ceiling_kbps`).
  - Anchors `wall_kbps` strictly to exogenous `slnp_target_kbps` (never recursively to `prev_bitrate_kbps`), preventing positive-feedback bitrate ratcheting on healthy links.
  - Absorbs periodic `220 ms` macOS AWDL scans without pinning strong Wi-Fi, while accelerating forgetting (`tau_forget`: `20 s → 1.8 s`) on confirmed weak-to-strong regime shifts.
- **Smith-Predictor VSync Phase-Lock PLL (`HostPhaseController::on_client_feedback`)**: Subtracts already-applied `in_flight_shift_us` from delayed 4 Hz `smoothed_phase_err_us` to prevent WAN double-correction oscillation, metering nudges smoothly per frame (`≤ min(0.08 * T_vsync, 900 µs)`) and freezing safely if feedback goes stale (`> 800 ms`).

---

## 3. Scene Policy Parameter Matrix

Defined in [`src/types.rs`](src/types.rs) and [`src/split.rs`](src/split.rs), `ScenePolicy` shapes base perceptual weights, VBV windows, QP bounds, pacing ceilings, and input ODE dynamics without breaking convexity:

| Scene Policy | Bitrate / Weak-Net Behavior | VBV Window | `min_qp` / `max_qp` | Client Pacing Ceiling | Input Attack / Release (`τ`) |
| :--- | :--- | :---: | :---: | :--- | :---: |
| **`Office`** | Hard **`5 Mbps`** bandwidth-saving ceiling even on Gigabit LAN | `12–50 ms` | `18` / `28` (`+10` HVS scroll/drag) | `min(max_buf, max(3·T_vsync, 12 ms))` | `50 ms` / `1.20 s` |
| **`Balanced`** *(Cinema)* | Full SLNP envelope; desensitizes brief 1–2 event touches (`pause/volume`) so steady buffer does not collapse | **`40–65 ms`** *(wide)* | **`13`** / `26–44` | **`min(max_buf, max(4·T_vsync, 16 ms))`** | `120–350 ms` / `0.45 s` |
| **`Editing`** | Prefers **shedding FPS** over blurring text or 10-bit banding when bitrate drops below sharpness floor (`16M × px × bit`) | `12–50 ms` | **`8`** / **`20–24`** *(strict)* | `min(max_buf, max(3·T_vsync, 12 ms))` | `60 ms` / `1.00 s` |
| **`Gaming`** | Full SLNP envelope (up to `1000 Mbps`); locks into ultra-low latency across brief input pauses | **`6–16 ms`** *(short)* | `15–18` / `26–44` | **`min(1.5·T_vsync, 18 ms)`**; active input `≤ min(0.45·T_vsync, 7 ms)` | **`25 ms`** / **`4.50 s`** |

---

## 4. Reproducible Simulation & Overhead Benchmarks (`phase-sim`)

> **Methodology & Self-Contained Reproduction**: All charts and tables below are generated directly by the built-in deterministic physics simulator and release overhead harness ([`src/bin/phase_sim.rs`](src/bin/phase_sim.rs), [`src/sim.rs`](src/sim.rs)) on an **Apple M1 Pro** (`cargo run --release --manifest-path crates/solunar-phase/Cargo.toml --bin phase-sim 10`). Because `solunar-phase` has **zero external dependencies** and requires no `tools/` scripts, anyone with standard Rust/Cargo can reproduce these results offline. Each scenario runs `45–60 s` steady-state (excluding `10 s` ramp) averaged across **10 random seeds**, comparing **SLNP + AFP-OFF**, **SLNP + AFP-ON**, and **Solunar-Phase 2.0** (Split Dual-End with realistic delayed 4 Hz feedback).

### 4.1 Multi-Angle Visual Summary

| Interactive Motion-to-Photon Tail Latency (p95) | Passive Media Cadence Continuity (VSync Miss %) |
| :---: | :---: |
| ![Interactive p95 Latency](../../docs/charts/phase-interactive-p95.svg) | ![Media VSync Miss Rate](../../docs/charts/phase-media-smoothness.svg) |

| Peak Network Queue Bloat (Max Queue, ms) | Ultra-High-Refresh LAN (800M) & Single-Core CPU Budget |
| :---: | :---: |
| ![Peak Network Queue Stability](../../docs/charts/phase-queue-stability.svg) | ![LAN p95 and CPU Overhead](../../docs/charts/phase-lan-and-overhead.svg) |

### 4.2 Full 13-Scenario Monte Carlo Table (`10 seeds/scenario`)

| Scenario | Mode | Int p50 (ms) | Int p95 (ms) | Int Miss | Med p50 (ms) | Med Miss | Steady / Peak (Mbps) | Avg QP | Max Queue (ms) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`4k120_lan_800M_clean`** | SLNP+AFP-OFF | 17.96 | 18.43 | 3.40% | 17.99 | 2.64% | 800.0 / 800.0 | 12.5 | 0.00 |
| | SLNP+AFP-ON | 22.06 | 22.42 | 0.05% | 22.09 | 0.01% | 800.0 / 800.0 | 12.5 | 0.00 |
| | **Phase 2.0** | **16.13** | **16.88** | **0.00%** | **17.58** | **0.02%** | **800.0 / 800.0** | 12.5 | **0.00** |
| **`1080p480_lan_800M_cln`** | SLNP+AFP-OFF | 5.86 | 6.73 | 7.55% | — | — | 800.0 / 800.0 | 12.0 | 0.00 |
| | SLNP+AFP-ON | 6.92 | 7.50 | 0.02% | — | — | 800.0 / 800.0 | 12.0 | 0.00 |
| | **Phase 2.0** | **5.63** | **5.68** | **0.00%** | — | — | **800.0 / 800.0** | 12.0 | **0.00** |
| **`4k120_lan_1000M_gpu`** | SLNP+AFP-OFF | 18.87 | 22.27 | 10.79% | 20.29 | 9.95% | 1000.0 / 1000.0 | 12.0 | 1.45 |
| | SLNP+AFP-ON | 22.81 | 23.95 | 1.41% | 22.88 | 0.47% | 1000.0 / 1000.0 | 12.0 | 1.45 |
| | **Phase 2.0** | **18.39** | **20.84** | 3.76% | **21.44** | **0.26%** | **999.9 / 1000.0** | 12.0 | **1.16** |
| **`1080p60_cfr_wifi_mix`** | SLNP+AFP-OFF | 49.94 | 96.62 | 14.75% | 54.77 | 18.25% | 54.3 / 60.0 | 17.2 | 231.57 |
| | SLNP+AFP-ON | 58.16 | 99.91 | 5.84% | 61.46 | 12.11% | 54.3 / 60.0 | 17.2 | 231.57 |
| | **Phase 2.0** | **40.68** | **55.50** | 12.16% | **55.88** | **0.99%** | 52.3 / 59.9 | 17.6 | **18.67** |
| **`1080p60_vfr_wifi_off`** | SLNP+AFP-OFF | 46.33 | 192.84 | 22.21% | — | — | 51.6 / 60.0 | 15.6 | 245.30 |
| | SLNP+AFP-ON | 61.27 | 192.84 | 16.90% | — | — | 51.6 / 60.0 | 15.6 | 245.30 |
| | **Phase 2.0** | **26.13** | **26.96** | **2.20%** | — | — | **5.0 / 5.0** *(Office cap)* | 28.4 | **0.00** |
| **`1080p120_cfr_mac_vt`** | SLNP+AFP-OFF | 39.89 | 89.01 | 23.49% | 42.06 | 24.42% | 66.3 / 77.6 | 18.6 | 201.70 |
| | SLNP+AFP-ON | 40.72 | 89.01 | 17.78% | 42.14 | 19.70% | 66.3 / 77.6 | 18.6 | 201.70 |
| | **Phase 2.0** | **26.38** | **34.82** | 26.11% | **35.58** | **2.44%** | 64.0 / 79.7 | 19.0 | **12.46** |
| **`1080p120_cfr_game`** | SLNP+AFP-OFF | 37.18 | 97.13 | 24.52% | — | — | 68.1 / 82.1 | 17.4 | 208.13 |
| | SLNP+AFP-ON | 37.27 | 97.13 | 18.00% | — | — | 68.1 / 82.1 | 17.4 | 208.13 |
| | **Phase 2.0** | **24.76** | **33.15** | 19.18% | — | — | 65.2 / 82.2 | 17.7 | **10.17** |
| **`1080p240_w6e_800M`** | SLNP+AFP-OFF | 24.44 | 100.26 | 30.84% | — | — | 164.6 / 198.3 | 15.0 | 182.09 |
| | SLNP+AFP-ON | 25.24 | 100.28 | 25.74% | — | — | 164.6 / 198.3 | 15.0 | 182.09 |
| | **Phase 2.0** | **16.50** | **20.77** | 32.02% | — | — | **171.1 / 204.3** | 14.8 | **8.59** |
| **`4k60_cfr_wifi_800M`** | SLNP+AFP-OFF | 62.24 | 99.09 | 15.84% | 60.47 | 16.22% | 85.4 / 100.5 | 22.4 | 204.34 |
| | SLNP+AFP-ON | 62.59 | 99.09 | 9.45% | 62.35 | 11.33% | 85.4 / 100.5 | 22.4 | 204.34 |
| | **Phase 2.0** | **42.02** | **58.81** | 37.88% | **59.82** | **1.43%** | 79.7 / 108.1 | 23.1 | **23.02** |
| **`4k60_vfr_wifi_edit`** | SLNP+AFP-OFF | 51.90 | 288.43 | 31.36% | — | — | 89.4 / 150.0 | 21.6 | 266.46 |
| | SLNP+AFP-ON | 76.66 | 288.43 | 28.47% | — | — | 89.4 / 150.0 | 21.6 | 266.46 |
| | **Phase 2.0** | **41.33** | **58.00** | 29.09% | — | — | **92.0 / 109.8** | 21.4 | **23.21** |
| **`4k120_w6e_800M_gpu`** | SLNP+AFP-OFF | 37.40 | 93.55 | 24.11% | — | — | 210.9 / 252.6 | 20.0 | 185.33 |
| | SLNP+AFP-ON | 37.55 | 93.55 | 18.05% | — | — | 210.9 / 252.6 | 20.0 | 185.33 |
| | **Phase 2.0** | **25.03** | **33.44** | 34.06% | — | — | **212.0 / 269.9** | 20.1 | **11.89** |
| **`1440p60_wan_35M_24ms`** | SLNP+AFP-OFF | 68.82 | 150.23 | 18.06% | 68.48 | 16.78% | 27.2 / 32.4 | 24.2 | 208.52 |
| | SLNP+AFP-ON | 73.74 | 150.23 | 12.71% | 70.33 | 12.43% | 27.2 / 32.4 | 24.2 | 208.52 |
| | **Phase 2.0** | **48.61** | **65.33** | 38.27% | **65.20** | **1.32%** | 25.2 / 34.5 | 25.0 | **21.93** |
| **`1080p60_onevpl_wifi`** | SLNP+AFP-OFF | 50.86 | 69.15 | 12.98% | 55.75 | 17.92% | 54.0 / 60.0 | 17.3 | 237.11 |
| | SLNP+AFP-ON | 57.58 | 75.88 | 4.37% | 60.81 | 12.76% | 54.0 / 60.0 | 17.3 | 237.11 |
| | **Phase 2.0** | **41.07** | **56.77** | 9.53% | **56.23** | **1.08%** | 52.0 / 59.9 | 17.6 | **18.97** |

### 4.3 Measured Compute, Memory & Wire Overhead (`200,000` Frames @ `480 Hz` Release)

| Refresh Rate | Client `ClientPhasePacer::step` (`282.4 ns/frame`, `432 B` RAM) | Host `HostPhaseController::step` (`55.9 ns/frame`, `216 B` RAM) | Wire Feedback (`22 B @ 4 Hz`) |
| :---: | :---: | :---: | :---: |
| **`60 Hz`** | `0.00169%` of 1 CPU core (`16.9 µs/s`) | `0.00034%` of 1 CPU core (`3.4 µs/s`) | `88 B/s` (`0.70 kbps`, `0` extra pkts) |
| **`120 Hz`** | `0.00339%` of 1 CPU core (`33.9 µs/s`) | `0.00067%` of 1 CPU core (`6.7 µs/s`) | `88 B/s` (`0.70 kbps`, `0` extra pkts) |
| **`240 Hz`** | `0.00678%` of 1 CPU core (`67.8 µs/s`) | `0.00134%` of 1 CPU core (`13.4 µs/s`) | `88 B/s` (`0.70 kbps`, `0` extra pkts) |
| **`480 Hz`** | **`0.01356%`** of 1 CPU core (`135.6 µs/s`) | **`0.00268%`** of 1 CPU core (`26.8 µs/s`) | `88 B/s` (`0.70 kbps`, `0` extra pkts) |

Run the simulator and unit test suite locally:

```bash
# Run the 13-scenario Monte Carlo simulation & release overhead benchmark
cargo run --release --manifest-path crates/solunar-phase/Cargo.toml --bin phase-sim 10

# Run unit tests (split controller, SessionLinkLearner, AWDL/ratchet guards, scene policies, C-ABI)
cargo test --manifest-path crates/solunar-phase/Cargo.toml
```

---

## 5. Zero-Allocation C-ABI Integration (`src/ffi.rs`)

Native display pacers bind directly to `ClientPhasePacer` without Dart/Flutter FFI round-trips (`GetProcAddress` on Windows `solunar_win_pacer.cpp`; `dlsym(RTLD_DEFAULT, ...)` on macOS `MainFlutterWindow.swift`):

- `solunar_phase_pacer_new(cfg: *const SolunarPhaseConfigC) -> *mut ClientPhasePacer`
- `solunar_phase_pacer_update_config(ptr: *mut ClientPhasePacer, cfg: *const SolunarPhaseConfigC) -> i32` *(updates scene/resolution/FPS/VFR live without resetting CVaR or clock-sync filters)*
- `solunar_phase_pacer_step(ptr: *mut ClientPhasePacer, obs: *const SolunarPhaseClientObsC, out: *mut SolunarPhaseClientDecisionC) -> i32`
- `solunar_phase_pacer_free(ptr: *mut ClientPhasePacer)`

---

## 6. Copyright, License & Attribution

- **Original Crate**: `crates/solunar-phase` (`Solunar-Phase 2.0`, split convex perceptual optimizer, `ClockSyncTracker`, `OnlineCvarEstimator`, `IntentAndHvsEngine`, `SessionLinkLearner`, C-ABI pacer bindings, and `phase-sim` simulator) is original work developed for SolunarDesk with zero third-party crate dependencies.
- **Copyright**: Copyright © 2026 SolunarDesk (`ChuaKhunngan/SolunarDesk`) Contributors.
- **License**: Distributed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)**. See [`../../LICENSE`](../../LICENSE) for the full license text.
