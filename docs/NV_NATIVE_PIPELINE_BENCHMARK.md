# NVIDIA Native Zero-Copy Pipeline (NVENC 12.1 + NVDEC/CUVID) Benchmark Report

- **Test Date**: 2026-12-25
- **Baseline Commit**: `e3d58ce` (`feat(nv): add native D3D11+CUVID zero-copy NVDEC and SLNP runtime control/telemetry APIs`)
- **Test Host**: `T6A` (Windows 11, Optimus hybrid dual-GPU architecture)
  - **Discrete GPU**: `NVIDIA GeForce RTX 4060 Laptop GPU` (Session 1 `luid=65259`)
  - **Integrated GPU**: `AMD Radeon(TM) Graphics`
- **Execution Session**: Windows interactive desktop Session 1 (`console`, verified `direct_interop=true` true zero-copy)
- **Benchmark Suite**: `crates/solunar-hwcodec/examples/nvenc_ab_bench.rs` (`cargo build --release --example nvenc_ab_bench`, 5 automated regression + A/B comparison tests)

---

## 1. Executive Summary

1. **Hot Path Completely Decoupled from FFmpeg**: Encoding runs natively on `D3D11 + NVENC 12.1` (`nvenc_native.cpp`), and decoding runs natively on `D3D11 + CUDA + CUVID + embedded PTX 6.0` (`nvdec_native.cpp`). FFmpeg is retained solely as a fallback path.
2. **Dramatically Lower Decode Latency & Jitter**: At `2560×1600 @ 120fps` (`80 Mbps`), native NVDEC significantly outperforms FFmpeg VRAM decode:
   - **H.265 10-bit SDR**: **3.6×** faster mean (`2.83ms` vs `10.16ms`), **5.2×** lower p99 (`4.77ms` vs `24.84ms`), and **7.6×** lower p99 inter-frame jitter (`2.44ms` vs `18.55ms`).
   - **H.265 8-bit SDR**: **3.8×** faster mean (`2.75ms` vs `10.39ms`), **4.3×** lower p99 (`5.76ms` vs `24.73ms`), and **4.3×** lower p99 inter-frame jitter (`4.15ms` vs `17.80ms`).
3. **Lower Encode Latency, Tighter Spikes, & Accurate Rate Control**:
   - At `2560×1600 @ 120fps` (`80 Mbps`), mean encode latency drops by **18%–20%**, and H.265 8-bit max latency spikes tighten from `15.87ms` down to `7.57ms` (**-52%**).
   - Dynamic bitrate/framerate hot-switching (`10 → 50 → 100@120 → 300@120 → 20 Mbps`) holds within `<0.8%` error, reconfigures in `0.067–0.149ms`, and emits zero extra IDRs; under the same test, FFmpeg severely overshoots at 120fps tiers (`132.54 / 397.76 Mbps`).
4. **Real-World End-to-End Streaming Results (Viewer + Host)**:
   - **Host (`4K 120fps` + Virtual Display)**: Compared against `v0.6.11`, GPU Video Encode utilization dropped from `~80%` to `50%–60%`, sustaining locked `4K 120fps` without frame drops.
   - **Viewer (Ultra-Low Bitrate + VFR)**: Maintains crisp static and motion clarity even at `5 Mbps` and down to auto-scaled **`3.1 Mbps` (VFR)**, with noticeably higher visual stability than the legacy pipeline.

---

## 2. Part 1: Full-Format Native Encode/Decode Loopback Matrix (`1920×1080 @ 60fps`, 30 frames each)

| Format Profile | Mean Encoded Frame | Repeat Frame Size | Keyframe NAL Types | Native NVDEC | Decoded Frames | Decoded Output Properties | Zero-Copy Interop | Mean Decode Time | Result |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `H265_SDR10_420` | `51.1 KB` | `18,936 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `10-bit / 4:2:0 / hdr10=false` | `direct=true` | `4,360 us` | PASS |
| `H265_SDR8_420` | `50.8 KB` | `18,364 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `8-bit / 4:2:0 / hdr10=false` | `direct=true` | `3,995 us` | PASS |
| `H265_HDR10_420` | `51.4 KB` | `22,685 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `10-bit / 4:2:0 / hdr10=true` | `direct=true` | `4,388 us` | PASS |
| `H265_444_10BIT` | `51.3 KB` | `25,107 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `10-bit / 4:4:4 / hdr10=false` | `direct=true` | `5,923 us` | PASS |
| `H265_444_8BIT` | `51.2 KB` | `21,802 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `8-bit / 4:4:4 / hdr10=false` | `direct=true` | `4,942 us` | PASS |
| `H264_SDR8_420` | `51.3 KB` | `22,301 B` | `[7, 8, 5]` | `true` | `30/30` | `8-bit / 4:2:0 / hdr10=false` | `direct=true` | `4,322 us` | PASS |
| `H264_444_8BIT` | `89.1 KB` | `3,147 B` | `[7, 8, 5]` | N/A (HW unsupported) | — | Ada NVDEC `bIsSupported=0` (falls back to upper-layer SW decode) | — | — | PASS (Encode) |
| `AV1_SDR10_420` | `52.6 KB` | `38,665 B` | OBU | `true` | `30/30` | `10-bit / 4:2:0 / hdr10=false` | `direct=true` | `5,124 us` | PASS |
| `AV1_SDR8_420` | `53.0 KB` | `40,768 B` | OBU | `true` | `30/30` | `8-bit / 4:2:0 / hdr10=false` | `direct=true` | `4,695 us` | PASS |

---

## 3. Part 2: Encode A/B Latency & Jitter Comparison (`2560×1600 @ 120fps`, 600 frames, `80 Mbps`)

| Mode | Backend | mean | p50 | p95 | p99 | max | jitter p99 | Measured Bitrate |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **H.265 10-bit SDR** | `nvenc_native` | **5.83 ms** | **5.83 ms** | **6.88 ms** | **7.26 ms** | **7.75 ms** | **2.13 ms** | `79.2 Mbps` |
| **H.265 10-bit SDR** | `ffmpeg_vram` | `7.29 ms` | `7.30 ms` | `8.47 ms` | `8.84 ms` | `9.42 ms` | `2.22 ms` | `79.5 Mbps` |
| **H.265 8-bit SDR** | `nvenc_native` | **5.70 ms** | **5.74 ms** | **6.78 ms** | **7.17 ms** | **7.57 ms** | **2.06 ms** | `79.6 Mbps` |
| **H.265 8-bit SDR** | `ffmpeg_vram` | `6.97 ms` | `6.95 ms` | `8.47 ms` | `9.03 ms` | `15.87 ms` | `3.04 ms` | `79.6 Mbps` |

---

## 4. Part 3: Dynamic Bitrate & Framerate Hot-Switch (`2560×1600`, H.265 10-bit SDR)

| Target Stage | `nvenc_native` Measured Bitrate | `nvenc_native` Error | `nvenc_native` Reconfig Time | Extra IDRs | `ffmpeg_vram` Measured Bitrate |
| --- | --- | --- | --- | --- | --- |
| `10 Mbps @ 60fps` | `10.09 Mbps` | `+0.9%` | — | `0` | Normal |
| `50 Mbps @ 60fps` | `49.61 Mbps` | `-0.8%` | `0.067–0.149 ms` | `0` | Normal |
| `100 Mbps @ 120fps` | `99.53 Mbps` | `-0.5%` | `0.067–0.149 ms` | `0` | `132.54 Mbps` (severe overshoot) |
| `300 Mbps @ 120fps` | `299.99 Mbps` | `0.0%` | `0.067–0.149 ms` | `0` | `397.76 Mbps` (severe overshoot) |
| `20 Mbps @ 60fps` | `19.94 Mbps` | `-0.3%` | `0.067–0.149 ms` | `0` | Normal |

---

## 5. Part 4: Decode A/B Latency & Jitter Comparison (`2560×1600 @ 120fps`, 600 frames, `80 Mbps`)

| Mode | Backend | `direct_interop` | mean | p50 | p95 | p99 | max | jitter p99 | Decoded Frames |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **H.265 10-bit SDR** | `nvdec_native` | `true` | **2.83 ms** | **2.87 ms** | **4.07 ms** | **4.77 ms** | **5.51 ms** | **2.44 ms** | `600/600` |
| **H.265 10-bit SDR** | `ffmpeg_vram` | — | `10.16 ms` | `8.17 ms` | `19.55 ms` | `24.84 ms` | `29.46 ms` | `18.55 ms` | `600/600` |
| **H.265 8-bit SDR** | `nvdec_native` | `true` | **2.75 ms** | **2.83 ms** | **4.40 ms** | **5.76 ms** | **6.04 ms** | **4.15 ms** | `600/600` |
| **H.265 8-bit SDR** | `ffmpeg_vram` | — | `10.39 ms` | `8.29 ms` | `18.71 ms` | `24.73 ms` | `28.79 ms` | `17.80 ms` | `600/600` |

---

## 6. Part 5: Runtime Control & Hardware Telemetry Regression (SLNP / Adaptive Frame Pacing APIs)

- **Baseline Encode Telemetry (Frame 5)**: `frames=5, idrs=1, last_enc=3369 us, conv=30 us, qp=30, satd=5955049, bytes=40421`.
- **Immediate Keyframe via `force_idr()`**: `got_idr=true, idr_count=2, last_is_key=true`.
- **Atomic Hot-Reconfiguration via `set_runtime_params()`**: Updates bitrate, framerate, VBV window, max frame bytes, and QP bounds in a single call — `reconfig_count=1, bitrate=45000 kbps, fps=120, vbv_bits=480000, max_bytes=60000, qp_bounds=(Some(14), Some(36))`.
- **Decode Control & Telemetry**: `frames=12, errors=0, mid_delay=2, final_delay=0, direct_interop=true, last_dec=1187 us, conv=625 us`.

---

## 7. Reproduction

Run inside a Windows interactive desktop session (Session 1) on a machine equipped with an NVIDIA GPU:

```powershell
cargo run --release --manifest-path crates/solunar-hwcodec/Cargo.toml --features vram --example nvenc_ab_bench
```

> **Note**: When executed in Windows Session 0 (e.g., a non-interactive SSH service session), WDDM blocks cross-context `cuGraphicsD3D11RegisterResource` registration; `nvdec_native` automatically falls back to the `HostStaging` path to preserve functionality. To measure true zero-copy (`direct_interop=true`) performance, run the benchmark inside an interactive desktop session.
