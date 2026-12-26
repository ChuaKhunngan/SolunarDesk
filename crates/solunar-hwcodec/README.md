# solunar-hwcodec (`hwcodec` v1.0.0)

Native GPU zero-copy hardware video encode/decode engine for **SolunarDesk**, with unified 3-vendor Windows D3D11 backends, macOS VideoToolbox + Metal live hardware probing, and **`solunar-cadence` v1.0.0** (SLNP × AFP closed-loop codec control & telemetry API).

## Architecture & Backends

### Windows (Native D3D11 Zero-Copy VRAM Pipeline)

| GPU Vendor | Native Zero-Copy Encode | Native Zero-Copy Decode | Runtime Control & Telemetry (`solunar-cadence 1.0.0`) |
| :--- | :--- | :--- | :--- |
| **NVIDIA** | Native D3D11 + **NVENC 12.1** (`nvenc_native.cpp`) | Native D3D11 + **CUVID NVDEC** (`nvdec_native.cpp`) | Dynamic bitrate / FPS / VBV / QP / IDR + per-frame `encode_us` / `QP` / `SATD` / `decode_us` |
| **AMD** | Native D3D11 + **AMF SDK v1.5.3** (`amf_enc_native.cpp`) | Native D3D11 + **AMF SDK v1.5.3** (`amf_dec_native.cpp`) | Dynamic bitrate / FPS / VBV / QP / IDR + per-frame telemetry |
| **Intel** | Native D3D11 + **oneVPL v2.18.0** (`qsv_enc_native.cpp`) | Native D3D11 + **oneVPL v2.18.0** (`qsv_dec_native.cpp`) | Dynamic bitrate / FPS / IDR + 4-step runtime reset ladder + telemetry |

- Supports **H.264**, **H.265 (HEVC)**, **AV1**, **10-bit `P010` SDR / PQ HDR10**, and **CUDA–D3D11 `4:4:4`** zero-copy paths.
- Legacy FFmpeg HWRAM paths are retained strictly as fallback when VRAM zero-copy is unavailable.

### macOS (Apple Silicon)

- **Encode**: Callback-driven async-push zero-copy **VideoToolbox (`VT_ZC`)** from `ScreenCaptureKit` `IOSurface` (`H.264`, `HEVC` 8-bit / 10-bit SDR / `P010` HDR10, explicit `sRGB` / `Display P3` / `BT.2020 PQ` NCLC tagging).
- **Decode**: Native **VideoToolbox** hardware decode (`H.264`, `HEVC`, `AV1` on M3+, `4:4:4` zero-copy `CVPixelBuffer` → Metal).
- **Dynamic Hardware Probing**: Live GPU enumeration via Metal (`MTLCopyAllDevices`) and live VideoToolbox codec/profile capability queries (`mac.mm`).

### Linux

| GPU | Backend |
| :--- | :--- |
| Intel / AMD / NVIDIA | VA-API / NVENC / NVDEC (FFmpeg RAM fallback) |

## System Requirements

- **NVIDIA (Windows)**: Driver 531+ (NVENC SDK 12.1+)
- **AMD (Windows)**: Adrenalin 23.1.2+ (AMF SDK v1.5.3)
- **Intel (Windows)**: Intel Graphics Driver with oneVPL runtime (v2.18.0)
- **Apple Silicon (macOS)**: macOS 12.3+ (`ScreenCaptureKit` + VideoToolbox + Metal); macOS 15+ for native `P010` HDR10 capture
