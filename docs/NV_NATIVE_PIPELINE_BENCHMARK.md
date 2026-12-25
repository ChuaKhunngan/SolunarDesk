# NVIDIA 原生零拷贝管线（NVENC 12.1 + NVDEC/CUVID）实测基准报告

- **测试日期**：2026-12-25
- **基准代码版本**：`e3d58ce`（`feat(nv): add native D3D11+CUVID zero-copy NVDEC and SLNP runtime control/telemetry APIs`）
- **测试主机**：`T6A`（Windows 11，Optimus 双显卡混合架构）
  - **独立显卡**：`NVIDIA GeForce RTX 4060 Laptop GPU`（Session 1 `luid=65259`）
  - **集成显卡**：`AMD Radeon(TM) Graphics`
- **运行会话**：Windows 交互桌面会话 Session 1（`console`，确认 `direct_interop=true` 真零拷贝）
- **测试套件**：`crates/solunar-hwcodec/examples/nvenc_ab_bench.rs`（`cargo build --release --example nvenc_ab_bench`，5 项全自动回归 + A/B 对比）

---

## 1. 核心结论摘要

1. **热路径彻底脱离 FFmpeg**：编码侧采用原生 `D3D11 + NVENC 12.1`（`nvenc_native.cpp`），解码侧采用原生 `D3D11 + CUDA + CUVID + 嵌入式 PTX 6.0`（`nvdec_native.cpp`），FFmpeg 仅降级保留为兜底回退。
2. **解码延迟与抖动大幅领先**：2560×1600 @ 120fps（80 Mbps）下，原生 NVDEC 相比 FFmpeg VRAM 解码：
   - **H.265 10-bit SDR**：均值提速 **3.6×**（`2.83ms` vs `10.16ms`），p99 降低 **5.2×**（`4.77ms` vs `24.84ms`），帧间抖动 p99 降低 **7.6×**（`2.44ms` vs `18.55ms`）。
   - **H.265 8-bit SDR**：均值提速 **3.8×**（`2.75ms` vs `10.39ms`），p99 降低 **4.3×**（`5.76ms` vs `24.73ms`），帧间抖动 p99 降低 **4.3×**（`4.15ms` vs `17.80ms`）。
3. **编码延迟更低、毛刺收敛、控码精准**：
   - 2560×1600 @ 120fps（80 Mbps）编码均值降低 **18%–20%**，H.265 8-bit 最大毛刺从 `15.87ms` 收敛到 `7.57ms`（**-52%**）。
   - 动态码率/帧率热切（`10 → 50 → 100@120 → 300@120 → 20 Mbps`）误差 `<0.8%`、切参耗时 `0.067–0.149ms`、零额外 IDR；同场景 FFmpeg 在 120fps 档位严重超发（`132.54 / 397.76 Mbps`）。
4. **真机联调体感反馈（主控 + 被控）**：
   - **被控端（4K 120fps + 虚拟屏）**：相比 `0.6.11` 历史版本，Video Encode 占用从 `~80%` 降至 `50%–60%`，且 4K 120fps 稳帧不掉速。
   - **主控端（超低码率 + VFR）**：在 5 Mbps 乃至自动降码到 **3.1 Mbps（VFR）** 时依然保持极高的静态与动态清晰度，画面稳定性显著优于旧管线。

---

## 2. Part 1：全格式原生编解闭环矩阵（1920×1080 @ 60fps，每项 30 帧）

| 格式配置 | 编码均帧大小 | 重复帧大小 | 关键帧 NAL 类型 | 原生 NVDEC | 解码帧数 | 解码输出属性 | 零拷贝互操作 | 平均解码耗时 | 结果 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `H265_SDR10_420` | `51.1 KB` | `18,936 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `10-bit / 4:2:0 / hdr10=false` | `direct=true` | `4,360 us` | PASS |
| `H265_SDR8_420` | `50.8 KB` | `18,364 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `8-bit / 4:2:0 / hdr10=false` | `direct=true` | `3,995 us` | PASS |
| `H265_HDR10_420` | `51.4 KB` | `22,685 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `10-bit / 4:2:0 / hdr10=true` | `direct=true` | `4,388 us` | PASS |
| `H265_444_10BIT` | `51.3 KB` | `25,107 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `10-bit / 4:4:4 / hdr10=false` | `direct=true` | `5,923 us` | PASS |
| `H265_444_8BIT` | `51.2 KB` | `21,802 B` | `[32, 33, 34, 19]` | `true` | `30/30` | `8-bit / 4:4:4 / hdr10=false` | `direct=true` | `4,942 us` | PASS |
| `H264_SDR8_420` | `51.3 KB` | `22,301 B` | `[7, 8, 5]` | `true` | `30/30` | `8-bit / 4:2:0 / hdr10=false` | `direct=true` | `4,322 us` | PASS |
| `H264_444_8BIT` | `89.1 KB` | `3,147 B` | `[7, 8, 5]` | N/A（硬件不支持） | — | Ada NVDEC `bIsSupported=0`（走上层软解回退） | — | — | PASS（编码） |
| `AV1_SDR10_420` | `52.6 KB` | `38,665 B` | OBU | `true` | `30/30` | `10-bit / 4:2:0 / hdr10=false` | `direct=true` | `5,124 us` | PASS |
| `AV1_SDR8_420` | `53.0 KB` | `40,768 B` | OBU | `true` | `30/30` | `8-bit / 4:2:0 / hdr10=false` | `direct=true` | `4,695 us` | PASS |

---

## 3. Part 2：编码 A/B 延迟与抖动对比（2560×1600 @ 120fps，600 帧，80 Mbps）

| 模式 | 后端 | mean | p50 | p95 | p99 | max | jitter p99 | 实测码率 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **H.265 10-bit SDR** | `nvenc_native` | **5.83 ms** | **5.83 ms** | **6.88 ms** | **7.26 ms** | **7.75 ms** | **2.13 ms** | `79.2 Mbps` |
| **H.265 10-bit SDR** | `ffmpeg_vram` | `7.29 ms` | `7.30 ms` | `8.47 ms` | `8.84 ms` | `9.42 ms` | `2.22 ms` | `79.5 Mbps` |
| **H.265 8-bit SDR** | `nvenc_native` | **5.70 ms** | **5.74 ms** | **6.78 ms** | **7.17 ms** | **7.57 ms** | **2.06 ms** | `79.6 Mbps` |
| **H.265 8-bit SDR** | `ffmpeg_vram` | `6.97 ms` | `6.95 ms` | `8.47 ms` | `9.03 ms` | `15.87 ms` | `3.04 ms` | `79.6 Mbps` |

---

## 4. Part 3：动态码率与帧率热切对比（2560×1600，H.265 10-bit SDR）

| 目标阶段 | `nvenc_native` 实测码率 | `nvenc_native` 误差 | `nvenc_native` 切参耗时 | 额外 IDR | `ffmpeg_vram` 实测码率 |
| --- | --- | --- | --- | --- | --- |
| `10 Mbps @ 60fps` | `10.09 Mbps` | `+0.9%` | — | `0` | 正常 |
| `50 Mbps @ 60fps` | `49.61 Mbps` | `-0.8%` | `0.067–0.149 ms` | `0` | 正常 |
| `100 Mbps @ 120fps` | `99.53 Mbps` | `-0.5%` | `0.067–0.149 ms` | `0` | `132.54 Mbps`（严重超发） |
| `300 Mbps @ 120fps` | `299.99 Mbps` | `0.0%` | `0.067–0.149 ms` | `0` | `397.76 Mbps`（严重超发） |
| `20 Mbps @ 60fps` | `19.94 Mbps` | `-0.3%` | `0.067–0.149 ms` | `0` | 正常 |

---

## 5. Part 4：解码 A/B 延迟与抖动对比（2560×1600 @ 120fps，600 帧，80 Mbps）

| 模式 | 后端 | `direct_interop` | mean | p50 | p95 | p99 | max | jitter p99 | 解码帧数 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **H.265 10-bit SDR** | `nvdec_native` | `true` | **2.83 ms** | **2.87 ms** | **4.07 ms** | **4.77 ms** | **5.51 ms** | **2.44 ms** | `600/600` |
| **H.265 10-bit SDR** | `ffmpeg_vram` | — | `10.16 ms` | `8.17 ms` | `19.55 ms` | `24.84 ms` | `29.46 ms` | `18.55 ms` | `600/600` |
| **H.265 8-bit SDR** | `nvdec_native` | `true` | **2.75 ms** | **2.83 ms** | **4.40 ms** | **5.76 ms** | **6.04 ms** | **4.15 ms** | `600/600` |
| **H.265 8-bit SDR** | `ffmpeg_vram` | — | `10.39 ms` | `8.29 ms` | `18.71 ms` | `24.73 ms` | `28.79 ms` | `17.80 ms` | `600/600` |

---

## 6. Part 5：运行期控制与硬件遥测回归（SLNP / 自适应帧步调预留接口）

- **编码基线遥测（第 5 帧）**：`frames=5, idrs=1, last_enc=3369 us, conv=30 us, qp=30, satd=5955049, bytes=40421`。
- **`force_idr()` 即时关键帧**：`got_idr=true, idr_count=2, last_is_key=true`。
- **原子热切 `set_runtime_params()`**：一次调用完成码率/帧率/VBV/单帧上限/QP 上下限更新，`reconfig_count=1, bitrate=45000 kbps, fps=120, vbv_bits=480000, max_bytes=60000, qp_bounds=(Some(14), Some(36))`。
- **解码控制与遥测**：`frames=12, errors=0, mid_delay=2, final_delay=0, direct_interop=true, last_dec=1187 us, conv=625 us`。

---

## 7. 复现方式

在配备 NVIDIA 显卡的 Windows 交互桌面会话（Session 1）中执行：

```powershell
cargo run --release --manifest-path crates/solunar-hwcodec/Cargo.toml --features vram --example nvenc_ab_bench
```

> 注意：在 Windows Session 0（例如非交互式 SSH 服务会话）中运行时，WDDM 会阻止 `cuGraphicsD3D11RegisterResource` 跨上下文注册，此时 `nvdec_native` 会自动降级到 `HostStaging` 路径以保证功能可用；要测得真零拷贝（`direct_interop=true`）性能，需在交互式桌面会话执行。
