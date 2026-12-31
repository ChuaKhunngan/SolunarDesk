# `solunar-hwcodec` (`hwcodec` v1.2.0)

Native, zero-copy GPU hardware video encode/decode engine for **SolunarDesk**.

`solunar-hwcodec` removes FFmpeg from the hot path on **both** Windows (encode + decode) and macOS (HEVC/H.264 encode + decode), binding directly to vendor SDKs and OS graphics pipelines (**NVIDIA NVENC 12.1 + CUVID NVDEC**, **AMD AMF SDK v1.5.3**, **Intel oneVPL v2.18.0**, and **Apple VideoToolbox + Metal**). FFmpeg paths are retained strictly for macOS hardware AV1 decode (M3+) and automatic last-resort fallbacks.

---

## 1. Real-World Measured Throughput — ~97% of Bare-Metal Silicon Ceiling

Removing FFmpeg wrappers and CPU staging copies lets a single mid-range mobile GPU saturate **~97% of NVIDIA's published bare-metal Ada NVENC P1 silicon throughput** — *end-to-end*, over the network, with **10-bit HDR10** and **Post-Quantum E2E encryption** active.

> [!IMPORTANT]
> **Not a wired single-display lab run — Dual Wi-Fi + Dual-Display**: During this capture, the Windows host (**RTX 4060 Laptop GPU**) was **simultaneously driving its physical `2560×1600` internal panel** while rendering, capturing, and streaming a separate `SolunarVDD 0.6.11.0` virtual display to an **Apple M1 Pro** MacBook Pro — over **Dual Wi-Fi** (**both** host and viewer on Wi-Fi, with **no wired Ethernet** on either end). Peak single-display / wired-Ethernet throughput is even higher.

### Reproducible Test Environment

| Component | Exact Configuration |
| :--- | :--- |
| **Host (Controlled)** | Windows x64 Laptop · **NVIDIA GeForce RTX 4060 Laptop GPU** (single Ada NVENC ASIC, Discrete GPU / MUX direct mode) · Physical `2560×1600` display active simultaneously + `SolunarVDD 0.6.11.0` virtual display |
| **Viewer (Controller)** | MacBook Pro · **Apple M1 Pro** · 16 GB Unified Memory · 120 Hz ProMotion XDR display · `VideoToolbox` direct `CVPixelBuffer` (`fourcc='x420'`) → `Metal` zero-copy renderer |
| **Network** | **Dual Wi-Fi** direct LAN P2P (`path=LAN`, `direct=true`) — **both host and viewer on Wi-Fi (not wired Ethernet)** · macOS `en0` Wi-Fi 6 (802.11ax) · `Solunar Pulse v1.8.0` (`SLNP v2.0` wire protocol + `NIST FIPS 203 X25519+ML-KEM-768` PQC E2E encryption) |
| **Stream Profile** | `SolunarDesk v0.7.0` (`solunar-hwcodec 1.1.0`) · `Cinema CFR` · `HEVC (H.265)` 10-bit HDR10 (`P010` / `x420`) · `1000 Mbps` cap · `480 Hz` target · `Solunar-Phase 2.0` closed-loop pacing |

### Live End-to-End Throughput vs. Cited Silicon & Community Benchmarks

| Stack / Reference | Hardware & Workload | Resolution & Format | Sustained FPS | Pixel Throughput | Latency / Pacing Notes | Source |
| :--- | :--- | :--- | :---: | :---: | :--- | :--- |
| ⚡ **SolunarDesk `v0.7.0` (`solunar-hwcodec 1.1.0`)** | **RTX 4060 Laptop** *(2.5K physical + `SolunarVDD`)* → **Apple M1 Pro** *(Dual Wi-Fi)* | **`3840×2400`** *(16:10 4K+, 9.22 MP)* · **10-bit HDR10 HEVC** + **PQC** | **230.9 fps** median *(250.0 peak)* | **2.13 GPix/s** *(≈ **256 fps** @ 16:9 4K)* | `arr_p50 = 2.88 ms`, 120 Hz `del_p50/p95 = 8.33/9.20 ms` | [Sanitized live log](benchmarks/rtx4060_m1pro_dualwifi_20261228.log) (`134` windows) |
| ⚡ **SolunarDesk `v0.7.0` (`solunar-hwcodec 1.1.0`)** | **RTX 4060 Laptop** *(2.5K physical + `SolunarVDD`)* → **Apple M1 Pro** *(Dual Wi-Fi)* | **`2560×1600`** *(16:10 2.5K, 4.10 MP)* · **10-bit HDR10 HEVC** + **PQC** | **475.7 fps** median *(488.1 peak)* | **1.95 GPix/s** | `arr_p50/p95 = 1.81/3.00 ms`, `jit = 1.29 ms`, `39/48` zero repeats | [Sanitized live log](benchmarks/rtx4060_m1pro_dualwifi_20261228.log) (`48` windows) |
| 📐 **NVIDIA Ada NVENC Bare-Metal Ceiling** *(Reference)* | Single Ada NVENC ASIC *(offline synthetic P1, no capture/net/decode)* | `1920×1080` · 8-bit 4:2:0 HEVC | `1,055 fps` *(synthetic P1)* | **2.19 GPix/s** *(theoretical max)* | Offline encode only (no capture, HDR, encryption, or network) | [NVIDIA NVENC App Note summary](https://liveapi.com/blog/nvenc/) |
| 🌙 **Moonlight Host (Rubylight / Butterpollo)** *(Community)* | Native Radeon compute host vs. Sunshine FFmpeg AMF wrapper | `5120×1440` *(7.37 MP, -20% vs 3840×2400)* · HEVC 150 Mbps | `220 fps` *(240 requested)* | **1.62 GPix/s** | Capture-to-send `42.7 ms` (8-frame queue) → `11.1 ms` (2-frame cap) | [r/MoonlightStreaming (Oct 2026)](https://www.reddit.com/r/MoonlightStreaming/comments/1wz55kl/meet_butterpollo_i_built_a_free_moonlight_host/) |
| 🏢 **Commercial Remote Desktops** *(UU / Sunlogin / ToDesk)* | Paid VIP tiers (e.g., i9-13900K + RTX 4080 4K design / Gigabit LAN) | Up to `4K @ 144–240` *(claimed UI cap; 4:4:4/HDR often paywalled)* | Typically `60–144 fps` *(1080p@30 free)* | `≤ 1.19 GPix/s` *(4K@144 cap)* | LAN ~`10.2 ms` (UU); 4K design ~`41–59 ms` (Sunlogin / ToDesk) | [iFeng Tech (Oct/Dec 2026)](https://tech.ifeng.com/c/8yjjdo4yGTN), [Sina Finance (Sep 2026)](https://finance.sina.com.cn/roll/2026-09-10/doc-inirinus8627040.shtml) |

> [!NOTE]
> External rows are cited directly from their published hardware and test methodologies for transparent context (not apples-to-apples identical GPUs). What stands out for `solunar-hwcodec` is **silicon efficiency under real-world constraints**: sustaining **2.13 GPix/s** in **10-bit HDR10** (`3840×2400`, +11.1% more pixels than 16:9 4K) and **476 fps** (`2.08 ms` frame budget, `1.29 ms` median jitter) from a **mobile RTX 4060 (with its physical 2.5K panel active) to an Apple M1 Pro over Dual Wi-Fi (no Ethernet)** proves the native D3D11 + VideoToolbox pipeline introduces virtually zero CPU staging or lock overhead.

---

## 2. Architecture & Native Backends

### Windows (Native 3-Vendor D3D11 Zero-Copy VRAM Pipeline)

| GPU Vendor | Native Zero-Copy Encode | Native Zero-Copy Decode | Capabilities & Highlights |
| :--- | :--- | :--- | :--- |
| **NVIDIA** (`Driver::NV`) | D3D11 + **NVENC 12.1** (`cpp/nv/nvenc_native.cpp`) | D3D11 + **CUDA / CUVID NVDEC** (`cpp/nv/nvdec_native.cpp`) | H.264 / H.265 / AV1, 8-bit `NV12`, 10-bit `P010` SDR &amp; PQ HDR10, **8-bit &amp; 10-bit CUDA–D3D11 Interop `4:4:4`** (`cuda_d3d11_interop.cpp`), zero-copy `FP16 → PQ10` with exact BT.2087 D65 matrix &amp; VUI chroma siting, per-frame `QP` &amp; `SATD` telemetry |
| **AMD** (`Driver::AMF`) | D3D11 + **AMF SDK v1.5.3** (`cpp/amf/amf_enc_native.cpp`) | D3D11 + **AMF SDK v1.5.3** (`cpp/amf/amf_dec_native.cpp`) | H.264 / H.265 / AV1, 8-bit `NV12`, 10-bit `P010` SDR &amp; PQ HDR10, atomic dynamic bitrate / FPS / VBV / QP / IDR &amp; telemetry, hardened NV12 decode (`SURFACE_COPY` disabled, fatal `QueryOutput`/pool-stall error propagation) |
| **Intel** (`Driver::MFX`) | D3D11 + **oneVPL v2.18.0** (`cpp/mfx/qsv_enc_native.cpp`) | D3D11 + **oneVPL v2.18.0** (`cpp/mfx/qsv_dec_native.cpp`) | H.264 / H.265 / AV1, 8-bit `NV12`, 10-bit `P010` SDR &amp; PQ HDR10, 4-step runtime reset ladder, telemetry |

- **Hybrid-GPU, Virtual Display Hygiene &amp; 3-Tier SSOT Capability Probe (`cpp/common/platform/win/win.cpp`)**:
  - `query_adapter_is_uma(luid)` detects D3D12 UMA integrated GPUs so wired iGPUs keep same-GPU zero-copy without unnecessary cross-adapter transfers.
  - `is_physical_render_adapter(luid)` filters out Indirect Display / virtual display proxy adapters (`SolunarVDD`, `usbmmidd`, `ParsecVDA`) and software WARP adapters via D3DKMT while preserving multiple identical physical GPUs.
  - 3-tier SSOT capability probing verifies real 1-frame D3D11 NVENC/decoder support (including 10-bit and 4:4:4) and drives the viewer/host hardware matrix UI directly, with automatic GPU-switch cache eviction.

### macOS (Apple Silicon — Hardware-Agnostic M1–M6+ &amp; Future Generations)

- **Zero-Copy Async Encode (`cpp/common/platform/mac/vt_zero_copy_encode.mm`)**: Callback-driven async-push **VideoToolbox (`VT_ZC`)** directly ingesting `ScreenCaptureKit` `IOSurfaceRef` handles (`kMaxInFlightFrames = 6`, `kMaxReadyQueueFrames = 12`). Supports `H.264` High and `HEVC` Main / Main10 / **10-bit 4:4:4** (`8-bit`, `10-bit SDR`, `P010 HDR10`) with explicit `sRGB / BT.709`, `Display P3`, and `BT.2020 PQ` / full-range NCLC color metadata tagging, plus recreate-storm protection under dynamic `min_qp` updates.
- **Decoupled Native Zero-Copy Decode (`cpp/common/platform/mac/vt_zero_copy_decode.mm`)**: Hardware-agnostic native `VTDecompressionSession` decoder for `HEVC` and `H.264` that completely bypasses FFmpeg on the decode hot path:
  - Parses Annex-B NALUs (3-byte/4-byte start codes, SEI/HDR10 metadata) into AVCC/HVCC `CMSampleBuffer`s with zero per-frame heap allocations and synchronous zero-reorder decode.
  - Requests an explicit whitelist of uncompressed Metal-compatible `IOSurface` formats (`'420v'`, `'420f'`, `'x420'`, `'xf20'`, `'444v'`, `'444f'`, `'x444'`, `'xf44'`) so VideoToolbox delivers direct zero-copy `CVPixelBuffer`s to Metal across all Apple Silicon generations without falling back to Apple Lossless Compressed (`'&8v0'`/`'&xv0'`) formats.
  - Reuses the live `VTDecompressionSession` via `VTDecompressionSessionCanAcceptFormatDescription` across benign SPS/PPS/VUI changes (such as NVENC dynamic bitrate/QP updates) and includes an automatic `VTPixelTransferSession` 32BGRA GPU fallback for any future unrecognized pixel format.
  - Hardware `AV1` decode (M3+) continues to pass direct `CVPixelBuffer`s to Metal via FFmpeg VideoToolbox.
- **Live 3-Tier Hardware Probing (`cpp/common/platform/mac/mac.mm`)**: `query_macos_hardware_profile()` enumerates live Metal devices (`MTLCopyAllDevices`) and executes genuine per-direction VideoToolbox runtime probes (`H.264`, `HEVC`, `AV1`, `HDR10`, `8-bit`/`10-bit`, `4:4:4` encode &amp; decode).

### Linux

- `VA-API` / `NVENC` / `NVDEC` via FFmpeg RAM fallback (`cpp/common/platform/linux/`). Native `PipeWire` / `DMA-BUF` zero-copy support is planned for `v1.x`.

---

## 3. Parameterization & API Reference

### 3.1 Initialization Contexts (`src/vram/mod.rs`, `src/vram/encode.rs`)

| Struct / Field | Type | Description &amp; Contract |
| :--- | :--- | :--- |
| `FeatureContext.driver` | `Driver` | Requested driver backend (`NV`, `AMF`, `MFX`, `FFMPEG`) |
| `FeatureContext.vendor` | `Driver` | Physical GPU vendor (`NV` = `0x10DE`, `AMF` = `0x1002`, `MFX` = `0x8086`) |
| `FeatureContext.luid` | `i64` | Windows DXGI adapter LUID |
| `FeatureContext.data_format` | `DataFormat` | `H264`, `H265`, `VP8`, `VP9`, `AV1` |
| `DynamicContext.device` | `Option<*mut c_void>` | Optional shared `ID3D11Device*` (**Safety Contract**: caller MUST enable `ID3D10Multithread::SetMultithreadProtected(TRUE)` and keep the COM object alive for the encoder/decoder lifetime) |
| `DynamicContext.width / height` | `i32` | Even pixel dimensions (`width % 2 == 0 && height % 2 == 0`) |
| `DynamicContext.kbitrate` | `i32` | Initial target bitrate in `kbps` (up to `1,000,000` kbps) |
| `DynamicContext.framerate` | `i32` | Target framerate in `fps` (up to `480` fps) |
| `DynamicContext.gop` | `i32` | Keyframe interval in frames (`MAX_GOP = 0x7FFFFFFF` for infinite GOP + on-demand IDR) |
| `Encoder::new_with_mode` flags | `bool × 3` | Packed bitmask: `i444` (`bit 0 = 1`), `hdr10` (`bit 1 = 2`), `sdr10` (`bit 2 = 4`) |

### 3.2 Closed-Loop Runtime Control (`solunar-phase 2.0.0` Contract — `src/vram/control.rs`)

Upper-layer controllers (`Solunar-Phase 2.0` + `SLNP`) atomically adjust encoder and decoder behavior via `Encoder::set_runtime_params(&EncoderControlParams)` and `Decoder::apply_control(&DecoderControlParams)` without tearing down the GPU pipeline.

#### `EncoderControlParams`

| Field | Type | Range / Semantics |
| :--- | :--- | :--- |
| `kbitrate` | `Option<i32>` | `Some(> 0)` updates target bitrate (`kbps`); `None` keeps current |
| `framerate` | `Option<i32>` | `Some(> 0)` updates target framerate (`fps`); `None` keeps current |
| `vbv_window_ms` | `Option<i32>` | `Some(> 0)`: explicit VBV duration (`ms`, e.g. `16 ms` ≈ 1 frame @ 60 fps); `Some(0)`: auto low-latency (~1.5 frames); `None`: unchanged |
| `max_frame_bytes` | `Option<Option<u32>>` | `Some(Some(bytes))`: enable per-frame byte ceiling; `Some(None)`: clear cap; `None`: unchanged |
| `min_qp` | `Option<Option<u8>>` | `Some(Some(0..=51))`: enable minimum QP floor; `Some(None)`: disable floor; `None`: unchanged |
| `max_qp` | `Option<Option<u8>>` | `Some(Some(1..=51))`: enable maximum QP ceiling; `Some(None)`: disable ceiling; `None`: unchanged |
| `force_idr` | `bool` | `true`: emit an immediate IDR keyframe with inline SPS/PPS on the next frame (hot IDR, zero encoder teardown) |

#### `DecoderControlParams`

| Field | Type | Range / Semantics |
| :--- | :--- | :--- |
| `max_display_delay` | `Option<u32>` | `0..=8` frames (`0` = immediate zero-latency display) |
| `flush` | `bool` | `true`: drain and emit any buffered frames in the hardware DPB |

### 3.3 Per-Frame Hardware Telemetry (`src/vram/control.rs`)

Queried via `Encoder::telemetry() -> Option<EncoderTelemetry>` and `Decoder::telemetry() -> Option<DecoderTelemetry>`:

| `EncoderTelemetry` Field | Unit / Type | Meaning |
| :--- | :---: | :--- |
| `frames_encoded` / `idr_count` / `reconfig_count` | `u64` | Cumulative frame, IDR, and live reconfiguration counters |
| `last_encode_us` / `avg_encode_us` | `µs` (`u32`) | Most recent &amp; EWMA hardware encode + bitstream lock duration |
| `last_convert_us` | `µs` (`u32`) | GPU color/scale conversion time (e.g., HLSL `FP16 → P010`) |
| `last_frame_bytes` / `last_frame_is_key` | `u32` / `bool` | Encoded frame size and IDR flag |
| `last_frame_qp` / `last_frame_satd` | `u32` | Hardware-reported average QP &amp; spatial complexity SATD (`NV_ENC_LOCK_BITSTREAM`) |
| `current_bitrate_kbps` / `current_framerate` | `i32` | Active hardware rate-control target |
| `current_vbv_bits` / `current_max_frame_bytes` | `u32` | Active VBV buffer size and frame byte ceiling |
| `current_min_qp` / `current_max_qp` | `Option<u8>` | Active hardware QP bounds |

| `DecoderTelemetry` Field | Unit / Type | Meaning |
| :--- | :---: | :--- |
| `frames_decoded` / `reconfig_count` / `error_count` | `u64` | Cumulative decode, format-change reconfig, and error counters |
| `last_decode_us` / `last_convert_us` / `avg_decode_us` | `µs` (`u32`) | Hardware parse/decode, GPU YUV→BGRA interop, and EWMA total duration |
| `width` / `height` / `bit_depth` / `chroma_format` | `i32` | Active decoded geometry, bit depth (`8`/`10`), chroma (`1` = 4:2:0, `3` = 4:4:4) |
| `is_hdr10` / `direct_interop` | `bool` | Active BT.2020 PQ HDR10 flag &amp; zero-copy direct output ring status |
| `dpb_surfaces` / `max_display_delay` | `i32` / `u32` | Allocated DPB surface count and active display delay setting |

### 3.4 macOS `VT_ZC` Encode &amp; Decode C-ABI (`vt_zero_copy_encode.mm` &amp; `vt_zero_copy_decode.mm`)

| Function | Key Parameters &amp; Behavior |
| :--- | :--- |
| `solunar_vt_zc_create` | `(is_hevc, width, height, fps [1..480], gop, kbs, is_10bit, is_hdr10, is_p3)` — creates a hardware-required `VTCompressionSession` with `RealTime=true`, `AllowFrameReordering=false`, `PrioritizeEncodingSpeedOverQuality=true`, and NCLC color tagging |
| `solunar_vt_zc_set_async_sink` | Registers callback-driven push sink so completed Annex-B packets emit immediately from `VtZcOutputCallback` without capture-tick clumping |
| `solunar_vt_zc_encode_iosurface` | Zero-copy `IOSurfaceRef` submission (`0` = emitted in pull mode, `1` = async warmup/EAGAIN, `2` = submitted to async push sink, `< 0` = error/`OSStatus`) |
| `solunar_vt_zc_set_rate_control` | `(avg_kbs, peak_kbs, fps, vbv_window_ms, min_qp, max_qp)` — applies `AverageBitRate`, `ExpectedFrameRate`, `MinAllowedFrameQP` / `MaxAllowedFrameQP`, and VBV-scaled `DataRateLimits` (`100–500 ms` sliding window with `1.20×–1.75×` peak headroom) without triggering `kVTEncodeInfo_FrameDropped` |
| `solunar_vt_zc_dec_create` | `(is_hevc, cb)` — initializes a decoupled native `VTDecompressionSession` decoder with uncompressed zero-copy pixel-format whitelist (`420v`/`420f`/`x420`/`xf20`/`444v`/`444f`/`x444`/`xf44`) |
| `solunar_vt_zc_dec_decode` | `(handle, data, length, obj)` — parses Annex-B NALUs, reuses the live VT session via `VTDecompressionSessionCanAcceptFormatDescription` when compatible, and emits retained zero-copy `CVPixelBufferRef` handles via `cb` |
| `solunar_vt_zc_dec_destroy` | `(handle)` — invalidates and releases `VTDecompressionSession`, format description, and fallback transfer pool |

### 3.5 Runtime Environment Switches (A/B Benchmarking &amp; Debugging)

All native Windows backends are enabled by default. Set any of the following to `1` or `true` to bypass the native SDK path and force the legacy FFmpeg VRAM fallback for A/B testing:

| Environment Variable | Effect |
| :--- | :--- |
| `SOLUNAR_DISABLE_NVENC_NATIVE=1` | Disables native D3D11 + NVENC 12.1 encoder |
| `SOLUNAR_DISABLE_NVDEC_NATIVE=1` | Disables native D3D11 + CUVID NVDEC decoder |
| `SOLUNAR_DISABLE_AMF_NATIVE=1` | Disables native D3D11 + AMD AMF v1.5.3 encoder &amp; decoder |
| `SOLUNAR_DISABLE_QSV_NATIVE=1` | Disables native D3D11 + Intel oneVPL v2.18.0 encoder &amp; decoder |

---

## 4. Bundled SDKs &amp; System Requirements

- **NVIDIA (Windows)**: Driver `531+` (bundled headers: `Video_Codec_SDK_12.1.14` / `nv-codec-headers_n12.1.14.0`, dynamic runtime loading via `nvEncodeAPI64.dll` / `nvcuvid.dll` / `nvcuda.dll`)
- **AMD (Windows)**: Adrenalin `23.1.2+` (bundled headers: `AMF_v1.5.3`, dynamic runtime loading via `amfrt64.dll`)
- **Intel (Windows)**: Intel Graphics Driver with oneVPL runtime `v2.18.0` (`libvpl`)
- **Apple Silicon (macOS)**: macOS `12.3+` (`ScreenCaptureKit` + `VideoToolbox` + `Metal`); macOS `15+` for native `P010` HDR10 capture

---

## 5. Copyright, License &amp; Benchmark Attribution

- **Copyright &amp; License**: Copyright © 2026 **SolunarDesk** (`ChuaKhunngan/SolunarDesk`) Contributors. Distributed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)** — see the repository [`LICENCE`](../../LICENCE) for full terms.
- **Upstream Provenance**: Early crate scaffolding and legacy FFmpeg fallback wrappers evolved from upstream **RustDesk `hwcodec`**; the native 3-vendor D3D11 zero-copy backends (**NVENC 12.1 + CUVID**, **AMD AMF v1.5.3**, **Intel oneVPL v2.18.0**), **CUDA–D3D11 `4:4:4`** interop, macOS **ScreenCaptureKit / `VT_ZC`** async zero-copy pipeline, closed-loop runtime control &amp; hardware telemetry (`src/vram/control.rs`), and documentation are original works of **SolunarDesk Contributors (2026)**.
- **Original Benchmark Data &amp; Telemetry Logs**: The reproducible test configuration, throughput measurements, and sanitized telemetry log ([`benchmarks/rtx4060_m1pro_dualwifi_20261228.log`](benchmarks/rtx4060_m1pro_dualwifi_20261228.log)) were captured and authored by the SolunarDesk project. When citing or reproducing these results, please attribute **SolunarDesk (`solunar-hwcodec`)** with a link to this document and the underlying sanitized log.
- **Third-Party References &amp; SDKs**: Cited external benchmark figures remain the property of their respective authors and publications. Bundled third-party SDK headers under `externals/` (**NVIDIA Video Codec SDK / `nv-codec-headers`**, **AMD AMF SDK**, **Intel oneVPL**) remain subject to their respective upstream licenses.
