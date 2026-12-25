# 原生 GPU 编解码控制与硬件遥测接口规范（SLNP / 自适应帧步调预留）

本文档定义 SolunarDesk 为上层 **自适应帧步调（Adaptive Frame Pacing）** 与 **飞控级 SLNP 闭环反馈模块** 预留的统一编解码控制与硬件遥测接口规范，以及现代 NVIDIA / AMD / Intel 三大厂商显卡跨系列/跨档位回退策略。

> **架构原则**：上层反馈模块只依赖厂商无关的 Rust 接口（`scrap` / `solunar-hwcodec`），不感知底层是 NVIDIA、AMD 还是 Intel。NVIDIA（NVENC 12.1 / CUVID）、AMD（AMF v1.5.3）与 Intel（oneVPL / libvpl v2.18.0）三家原生管线均已对齐实现同一套数据结构与 trait 方法。

---

## 1. 分层架构与代码位置

| 层级 | 模块 / 文件 | 职责 |
| --- | --- | --- |
| **上层消费方（规划中）** | 自适应帧步调 + SLNP 控制器 | 读取逐帧硬件遥测，结合网络 RTT/丢包/带宽与显示 VSync 节拍，原子下发码率/帧率/VBV/QP/IDR/解码延迟策略 |
| **会话抽象层** | `libs/scrap/src/common/codec.rs`<br>`libs/scrap/src/common/vram.rs` | `EncoderApi` trait、`VRamEncoder`、`VRamDecoder`、`scrap::codec::Decoder` |
| **硬件抽象层（厂商无关）** | `crates/solunar-hwcodec/src/vram/control.rs`<br>`crates/solunar-hwcodec/src/vram/encode.rs`<br>`crates/solunar-hwcodec/src/vram/decode.rs` | 统一数据结构 `EncoderControlParams`、`EncoderTelemetry`、`DecoderControlParams`、`DecoderTelemetry` 及跨厂商后端路由 |
| **厂商原生 FFI 层（NVIDIA）** | `crates/solunar-hwcodec/cpp/nv/nv_ffi.h`<br>`crates/solunar-hwcodec/cpp/nv/nvenc_native.cpp`<br>`crates/solunar-hwcodec/cpp/nv/nvdec_native.cpp` | 原生 D3D11 + NVENC 12.1 编码、原生 D3D11 + CUDA + CUVID + PTX 解码与硬件计数器采集 |
| **厂商原生 FFI 层（AMD）** | `crates/solunar-hwcodec/cpp/amf/amf_ffi.h`<br>`crates/solunar-hwcodec/cpp/amf/amf_enc_native.cpp`<br>`crates/solunar-hwcodec/cpp/amf/amf_dec_native.cpp` | 原生 D3D11 + AMF v1.5.3 编码与解码、硬件 `STATISTICS_FEEDBACK` 遥测与 D3D11 纹理环直写零拷贝 |
| **厂商原生 FFI 层（Intel）** | `crates/solunar-hwcodec/cpp/mfx/mfx_ffi.h`<br>`crates/solunar-hwcodec/cpp/mfx/qsv_vpl_common.h`<br>`crates/solunar-hwcodec/cpp/mfx/qsv_enc_native.cpp`<br>`crates/solunar-hwcodec/cpp/mfx/qsv_dec_native.cpp` | 原生 D3D11 + Intel oneVPL（`libvpl v2.18.0`）动态运行时加载、零拷贝 `D3D11FrameAllocator` 编码与解码 |

---

## 2. 编码侧接口规范

### 2.1 运行期控制参数 `EncoderControlParams`

定义位置：`crates/solunar-hwcodec/src/vram/control.rs`（已在 `scrap::vram` 重导出）。

所有字段均为可选/增量语义，调用方可在单次原子硬件重配中同时更新任意子集，避免多次硬件重配造成的管线抖动。

```rust
pub struct EncoderControlParams {
    /// 目标码率（kbps）：Some(>0) 更新；None 保持当前值
    pub kbitrate: Option<i32>,
    /// 目标帧率（fps）：Some(>0) 更新；None 保持当前值
    pub framerate: Option<i32>,
    /// VBV 缓冲时间窗（毫秒）：
    /// - Some(ms) (ms > 0)：显式 VBV 窗口（如 16ms 约等于 60fps 下 1 帧）
    /// - Some(0)：自动超低延迟窗口（约 1.5 帧，下限 160 kbit）
    /// - None：保持当前值
    pub vbv_window_ms: Option<i32>,
    /// 单帧 / VBV 字节上限（bytes）：
    /// - Some(Some(bytes))：启用上限（与 VBV 窗口取较小值）
    /// - Some(None)：清除上限
    /// - None：保持当前值
    pub max_frame_bytes: Option<Option<u32>>,
    /// 最小 QP 下限（0..=51，防止静态/简单画面过度吃码率）：
    /// - Some(Some(qp))：启用
    /// - Some(None)：关闭
    /// - None：保持当前值
    pub min_qp: Option<Option<u8>>,
    /// 最大 QP 上限（1..=51，保证最低画质底线）：
    /// - Some(Some(qp))：启用
    /// - Some(None)：关闭
    /// - None：保持当前值
    pub max_qp: Option<Option<u8>>,
    /// 是否强制下一帧输出带内联 SPS/PPS 的 IDR 关键帧
    pub force_idr: bool,
}
```

### 2.2 编码硬件遥测 `EncoderTelemetry`

```rust
pub struct EncoderTelemetry {
    pub frames_encoded: u64,        // 累计编码帧数
    pub idr_count: u64,             // 累计 IDR/I 关键帧数
    pub reconfig_count: u64,        // 累计无损热切次数
    pub last_encode_us: u32,        // 最近一帧硬件编码 + bitstream lock 耗时（微秒）
    pub last_convert_us: u32,       // 最近一帧 D3D11 色域/缩放转换耗时（微秒）
    pub avg_encode_us: u32,         // last_encode_us 的指数滑动平均（EMA α=0.1，微秒）
    pub last_frame_bytes: u32,      // 最近一帧编码输出字节数
    pub last_frame_qp: u32,         // 硬件回报帧均 QP（NVENC frameAvgQP / AMF STATISTICS_FEEDBACK；Intel oneVPL 不暴露，为 0）
    pub last_frame_satd: u32,       // 硬件回报画面复杂度 SATD/SAD（NVENC frameSatd / AMF STATISTICS_FEEDBACK；Intel oneVPL 不暴露，为 0）
    pub last_frame_is_key: bool,    // 最近一帧是否为 IDR/I 帧
    pub current_bitrate_kbps: i32,  // 当前生效码率（kbps）
    pub current_framerate: i32,     // 当前生效帧率（fps）
    pub current_vbv_bits: u32,      // 当前生效 VBV 缓冲大小（bits）
    pub current_max_frame_bytes: u32, // 当前生效单帧上限（0 表示未限制）
    pub current_min_qp: Option<u8>, // 当前生效最小 QP
    pub current_max_qp: Option<u8>, // 当前生效最大 QP
}
```

### 2.3 调用入口（`scrap::codec::EncoderApi` & `hwcodec::vram::Encoder`）

- `encoder.force_idr() -> ResultType<()>`：仅标记下一帧输出 IDR + SPS/PPS，零重配开销。
- `encoder.apply_runtime_control(&EncoderControlParams) -> ResultType<()>`：单次原子热切（无额外 IDR，实测 `0.067–0.149 ms`）；若全部参数与当前一致则直接 no-op 返回 `Ok(())`。
- `encoder.telemetry() -> Option<EncoderTelemetry>`：无锁读取最新一帧的硬件遥测快照（在编码回调触发前已更新完毕，因此上层可在 `encode_to_message()` 返回后立刻读取当帧数据）。

### 2.4 C FFI 映射（`nv_ffi.h` / `amf_ffi.h` / `mfx_ffi.h`）

- **NVIDIA (NVENC 12.1)**：`nvenc_native_force_idr` / `nvenc_native_set_runtime_params` / `nvenc_native_get_telemetry`
- **AMD (AMF v1.5.3)**：`amf_enc_native_force_idr` / `amf_enc_native_set_runtime_params` / `amf_enc_native_get_telemetry` / `amf_enc_native_encode_repeat`
- **Intel (oneVPL / libvpl v2.18.0)**：`qsv_enc_native_force_idr` / `qsv_enc_native_set_runtime_params` / `qsv_enc_native_get_telemetry` / `qsv_enc_native_encode_repeat`
  - 三家统一 sentinel 值：`kbitrate/framerate = 0` 保持；`vbv_window_ms = -1` 保持、`0` 自动、`>0` 显式 ms；`max_frame_bytes = 0` 保持、`-1` 清除、`>0` 启用；`min_qp/max_qp = -1` 保持、`-2` 关闭、`0..=51` 启用；EMA 统一 `α = 0.1`。
  - AMD 硬件遥测通过 `AMF_VIDEO_ENCODER*_STATISTICS_FEEDBACK` 采集帧均 QP 与 SATD/SAD；Intel 编码侧通过 `MFXVideoENCODE_Reset` 执行原子热切（含 QP 边界自动剥离重试）；因 Intel oneVPL `mfxBitstream` 不暴露逐帧 QP/SATD，上层 SLNP 控制器应对 `last_frame_qp == 0` 做自适应降级处理（仅依赖 `last_frame_bytes`、`last_encode_us` 与码率/网络反馈）。

---

## 3. 解码侧接口规范

### 3.1 运行期控制参数 `DecoderControlParams`

```rust
pub struct DecoderControlParams {
    /// 最大显示缓冲深度（帧数，范围 0..=8）：
    /// - Some(0)：零延迟即解即显（默认，适合极低延迟交互）
    /// - Some(1..=8)：允许小幅缓冲以吸收剧烈网络/采集抖动
    /// - None：保持当前值
    pub max_display_delay: Option<u32>,
    /// 是否立即冲刷硬件解码器中残留的缓冲帧
    pub flush: bool,
}
```

### 3.2 解码硬件遥测 `DecoderTelemetry`

```rust
pub struct DecoderTelemetry {
    pub frames_decoded: u64,        // 累计解码输出帧数
    pub reconfig_count: u64,        // 累计序列热重建/重配次数
    pub error_count: u64,           // 累计解码错误次数
    pub last_decode_us: u32,        // 最近一帧解析 + 硬件解码 + surface map 耗时（微秒）
    pub last_convert_us: u32,       // 最近一帧 GPU YUV->BGRA + D3D11 互操作拷贝耗时（微秒）
    pub avg_decode_us: u32,         // 总解码+转换耗时的 EMA（α=0.1，微秒）
    pub width: i32,                 // 当前显示宽度
    pub height: i32,                // 当前显示高度
    pub bit_depth: i32,             // 实际位深（8 或 10）
    pub chroma_format: i32,         // 实际色度采样（1 = 4:2:0，3 = 4:4:4）
    pub is_hdr10: bool,             // 是否为 BT.2020 + SMPTE ST 2084 PQ (HDR10)
    pub dpb_surfaces: i32,          // 当前分配的 DPB 表面数量
    pub max_display_delay: u32,     // 当前生效的最大显示延迟帧数
    pub direct_interop: bool,       // true 表示 D3D11 纹理环直写零拷贝生效
}
```

### 3.3 调用入口（`scrap::codec::Decoder` & `VRamDecoder` & `hwcodec::vram::Decoder`）

- `decoder.vram_telemetry() -> Option<DecoderTelemetry>`
- `decoder.set_vram_max_display_delay(max_delay: u32) -> ResultType<()>`
- `decoder.vram_flush() -> ResultType<()>`
- `decoder.apply_vram_control(&DecoderControlParams) -> ResultType<()>`
- `decoder.is_native_vram() -> bool`（厂商无关，NVIDIA / AMD / Intel 任一原生解码器生效均返回 `true`）
- `vram_decoder.flush() -> ResultType<Vec<VRamDecoderImage>>`
- `vram_decoder.apply_control(&DecoderControlParams) -> ResultType<Vec<VRamDecoderImage>>`

### 3.4 C FFI 映射（`nv_ffi.h` / `amf_ffi.h` / `mfx_ffi.h`）

- **NVIDIA (CUVID)**：`nvdec_native_flush` / `nvdec_native_set_max_display_delay` / `nvdec_native_get_telemetry`
- **AMD (AMF v1.5.3)**：`amf_dec_native_flush` / `amf_dec_native_set_max_display_delay` / `amf_dec_native_get_telemetry`
- **Intel (oneVPL / libvpl v2.18.0)**：`qsv_dec_native_flush` / `qsv_dec_native_set_max_display_delay` / `qsv_dec_native_get_telemetry`
- **特殊返回码约定**：`nvdec_native_decode` / `amf_dec_native_decode` / `qsv_dec_native_decode` 返回 `-2` 表示缺少序列头/参考帧（如丢包或切屏后收到 P 帧），上层 `scrap::codec::Decoder`（覆盖 H.264 / H.265 / AV1 全格式）会**保持 VRAM 零拷贝解码器存活**并节流请求远端发送 IDR，避免误杀硬解管线。

---

## 4. 现代 NVIDIA 跨系列回退矩阵（高端至入门级全覆盖）

覆盖现代全系 NVIDIA GPU（Turing GTX 16 / RTX 20、Ampere RTX 30、Ada RTX 40、Blackwell RTX 50，含桌面端与笔记本 Optimus 混合显卡），确保任何档位差异均**平滑降级或回退，不报错退出**。

### 4.1 编码侧多级回退链

| 场景 / 档位差异 | 触发条件 | 自动处理与回退路径 |
| --- | --- | --- |
| **编码格式不支持（如 RTX 20/30 无 AV1 编码）** | `CheckCodecSupported()` 返回 `false` | `nvenc_native` 干净返回 `null` → 协商层不暴露该编码 / 回退 H.265 或 H.264 |
| **10-bit / 4:4:4 能力差异（如 GTX 1650/1660 或 OEM 驱动拒收 `ABGR10`/`ARGB`/`P010`）** | `nvEncInitializeEncoder` / `CreateTexture2D` / `nvEncRegisterResource` 失败 | **原生 NVENC 内部能力阶梯自动降级**（重开干净会话）：<br>HEVC 10-bit 4:4:4 → 8-bit 4:4:4 → 10-bit 4:2:0 → 8-bit 4:2:0；<br>HEVC/AV1 10-bit SDR → 8-bit SDR；<br>H.264 4:4:4 → 8-bit 4:2:0（始终留在零拷贝原生路径） |
| **HDR10 不可用** | GPU/编解码不支持 10-bit 或 `hdr10` 初始化失败 | 不静默伪装成 SDR；`nvenc_native` 返回失败 → `VRamEncoder` 锁存 `HDR10_ENCODE_UNSUPPORTED` 并平滑回退到 8-bit SDR |
| **Preset / Tuning 拒收（旧驱动或特殊 SKU）** | `nvEncGetEncodePresetConfigEx` 失败 | 预设阶梯回退：`P1/ULL` → `P1/LL` → `P3/ULL` → `P4/LL` |
| **动态切参拒收 QP 上下限（如部分 AV1 CBR 档位）** | `nvEncReconfigureEncoder` 带 `enableMinQP/MaxQP` 失败 | 自动去掉 QP 边界重试 `nvEncReconfigureEncoder`，确保码率与帧率热切绝不中断 |
| **分辨率超限 / 驱动版本低于 NVENC 12.1 / 会话数受限** | 分辨率越界或 `nvEncOpenEncodeSessionEx` 失败 | `hwcodec::vram::Encoder` 自动回退到 FFmpeg VRAM → `scrap` 回退到 HwRam / 软件编码 |
| **笔记本 Optimus 跨卡采集（核显连屏 + 独显编码）** | 输入纹理属于另一块 D3D11 设备 | 优先 `OpenSharedResource` 跨设备共享句柄；若跨卡不支持则自动退回 staging 拷贝上传 |

### 4.2 解码侧多级回退链

| 场景 / 档位差异 | 触发条件 | 自动处理与回退路径 |
| --- | --- | --- |
| **编解码硬件不支持（如 RTX 20 / GTX 16 无 AV1 硬解）** | `Init()` 中 `cuvidGetDecoderCaps` 返回 `bIsSupported=0` | `nvdec_native` 返回 `null` → 自动回退 FFmpeg VRAM → `HwRamDecoder` → 软件解码（AV1 走 `AomDecoder`） |
| **流内能力超限（如任意 N 卡收到 H.264 4:4:4，或超过 4096×4096 H.264 上限）** | `HandleSequence()` 校验 `caps.bIsSupported` 或 `capsMaxW/H` 失败 | 首帧关键帧立即返回错误 → `scrap::codec::Decoder` 无缝切换至 `HwRamDecoder` → `HwRamDecoder::new_soft` 软解并请求 IDR |
| **16-bit 输出表面掩码不支持** | `caps.nOutputFormatMask` 不包含 `P016` / `YUV444_16Bit` | 自动降级到 `NV12` / `YUV444` 表面格式继续硬件解码 |
| **入门级 4GB/6GB 显存卡（如 RTX 3050 Laptop / GTX 1650）高分 10-bit/4:4:4 显存紧张** | `cuvidCreateDecoder` 首次分配失败（如 OOM） | 自动收缩 `ulMaxWidth/Height` 至精确码流尺寸并将 DPB 表面数收紧至 `min+2` 重试；若仍失败再以 `cudaVideoCreate_Default` 做最终重试 |
| **Optimus 混合显卡 CUDA 设备解析** | `cuD3D11GetDevice` 返回失败 | 通过 `cuDeviceGetLuid` 精确匹配 DXGI `AdapterLuid`，最终兜底 `cuDeviceGet(0)` |
| **D3D11-CUDA 互操作受限（跨卡 / 特殊驱动 / Windows Session 0）** | `cuGraphicsD3D11RegisterResource` 失败 | 三层互操作自动降级：`Direct`（直写纹理环零拷贝）→ `StagingVram`（非共享显存中转 + `CopyResource`）→ `HostStaging`（`cuMemcpyDtoHAsync` + `UpdateSubresource`） |
| **丢包 / 切屏缺少参考帧** | `HandleDecode` 无有效解码器 | 返回 `-2` → 保持原生 NVDEC 存活，节流请求 IDR 恢复画面，不降级硬解 |

---

## 5. 现代 AMD 跨系列回退矩阵（AMF v1.5.3，RDNA / RDNA2 / RDNA3 / RDNA4 独显与核显全覆盖）

锚定官方 **AMD AMF SDK v1.5.3**（MIT 许可，向后兼容全系现代 Adrenalin 驱动），覆盖 RDNA（RX 5000）、RDNA2（RX 6000 / Ryzen 6000+ APU）、RDNA3（RX 7000 / Ryzen 7000/8000 APU）与 RDNA4（RX 9000），确保高端独显到轻薄本核显均平滑降级、不报错退出。

### 5.1 编码侧多级回退链（`amf_enc_native.cpp`）

| 场景 / 档位差异 | 触发条件 | 自动处理与回退路径 |
| --- | --- | --- |
| **编解码不支持（如 RDNA/RDNA2 无 AV1 编码，部分 APU 无 AV1）** | `CreateComponent(AMFVideoEncoder_AV1)` 返回 `AMF_NOT_SUPPORTED` | `amf_enc_native` 干净返回 `null` → 协商层回退 H.265 / H.264，不报错退出 |
| **Usage 档位拒收（不同驱动或入门级 APU）** | `Init()` 在 `ULTRA_LOW_LATENCY` 下失败 | 三级 Usage 自动阶梯回退：`ULTRA_LOW_LATENCY` → `LOW_LATENCY` → `TRANSCODING` |
| **10-bit SDR 不支持（旧版 RDNA 或入门 SKU）** | 10-bit `P010` 表面初始化或 `CreateTexture2D` 失败 | 自动降级为 8-bit `NV12` 并重开干净 AMF 组件，始终留在原生零拷贝路径 |
| **HDR10 不可用** | GPU/编解码不支持 10-bit 或 HDR10 `P010` 初始化失败 | 不静默伪装成 SDR；返回失败交由 `VRamEncoder` 锁存 `HDR10_ENCODE_UNSUPPORTED` 并平滑回退 8-bit SDR |
| **4:4:4 硬件编码不支持** | VCN 硬件原生仅支持 4:2:0（`NV12`/`P010`） | 入口显式拒绝 4:4:4 请求，由上层透明回退 4:2:0，不产生错误色度 |
| **跨卡采集（混合显卡笔记本）** | 输入纹理属于另一块 D3D11 设备 | 优先 `IDXGIResource::GetSharedHandle` → `OpenSharedResource` 跨卡零拷贝；不支持时自动退回 D3D11 Staging 上传 |
| **环境开关 / 极端驱动异常** | `SOLUNAR_DISABLE_AMF_NATIVE=1` 或 `amfrt64.dll` 不可用 | `hwcodec::vram::Encoder` 自动回退至 FFmpeg VRAM → `scrap` 回退 HwRam / 软编 |

### 5.2 解码侧多级回退链（`amf_dec_native.cpp`）

| 场景 / 档位差异 | 触发条件 | 自动处理与回退路径 |
| --- | --- | --- |
| **编解码硬件不支持（如 RDNA1 无 AV1 硬解）** | `CreateComponent(AMFVideoDecoderHW_AV1)` 返回不支持 | `amf_dec_native` 返回 `null` → 自动回退 FFmpeg VRAM → `HwRamDecoder` → 软解 |
| **HEVC 10-bit Main10 防 8-bit 截断** | 提前以 `NV12` 初始化会导致 AMF 截断 10-bit 码流 | 延迟到首个码流包解析 Annex-B HEVC SPS `general_profile_idc`（2 = Main10 / 4 = RExt），直接以 `AMF_SURFACE_P010` 初始化；运行期若 8-bit ↔ 10-bit 切换则自动热重建 |
| **低显存 / 核显共享内存紧张** | 默认 `SURFACE_POOL_SIZE=12` 初始化失败 | 表面池自动阶梯收缩：`12` → `8` → `0`（由驱动自定）重试 |
| **丢包 / 切屏缺少参考帧** | 首包非 IDR 或无有效解码器 | 返回 `-2` → 保持原生 AMF 解码器存活并节流请求 IDR 恢复画面 |

---

## 6. 现代 Intel 跨系列回退矩阵（oneVPL / libvpl v2.18.0，Gen12 Xe / Arc / Core Ultra 全覆盖）

锚定官方 **Intel oneVPL (`libvpl v2.18.0`)**（MIT 许可，完全移除旧版 `MediaSDK 22.5.4`），采用纯动态运行时加载（通过 `cfgmgr32.dll` 扫描 `VEN_8086` 显示设备的 DriverStore 加载 `libmfx64-gen.dll`，并兼容 `libmfxhw64.dll`，与 vcpkg `libmfx.lib` 零符号冲突），搭配自研 `D3D11FrameAllocator` 实现 `ID3D11Texture2D`（NV12 / P010）全链路显存零拷贝。覆盖 Gen12 Xe 核显（11/12/13/14 代酷睿）、Core Ultra（Meteor Lake / Arrow Lake / Lunar Lake）与 Arc 独显（Alchemist A 系列 / Battlemage B 系列）。

### 6.1 编码侧多级回退链（`qsv_enc_native.cpp`）

| 场景 / 档位差异 | 触发条件 | 自动处理与回退路径 |
| --- | --- | --- |
| **编解码不支持（如 11/12/13 代核显无 AV1 硬件编码）** | `MFXVideoENCODE_Init` 返回 `MFX_ERR_UNSUPPORTED` | `qsv_enc_native` 干净返回 `null` → 协商层回退 H.265 / H.264，不报错退出 |
| **LowPower / TargetUsage 档位差异（入门核显 vs Arc 独显）** | `Init` 在当前组合失败 | 四级阶梯自动回退：`LowPower=ON + BEST_SPEED` → `LowPower=ON + BALANCED` → `LowPower=OFF + BEST_SPEED` → 最小化扩展缓冲配置 |
| **10-bit SDR 不支持** | `P010` 10-bit 表面初始化失败 | 自动降级为 8-bit `NV12` 重建干净编码会话，始终留在原生零拷贝路径 |
| **HDR10 不可用** | GPU/编解码不支持 10-bit 或 HDR10 `mfxExtVideoSignalInfo` 初始化失败 | 不静默伪装成 SDR；返回失败交由 `VRamEncoder` 锁存 `HDR10_ENCODE_UNSUPPORTED` 并平滑回退 8-bit SDR |
| **动态切参拒收 QP 上下限** | `MFXVideoENCODE_Reset` 带 `mfxExtCodingOption2` QP 边界失败 | 自动剥离 QP 边界后重试 `MFXVideoENCODE_Reset`，确保码率/帧率热切绝不中断 |
| **4:4:4 硬件编码不支持** | 入口显式检查 4:4:4 请求 | 返回不支持交由上层透明回退 4:2:0，不产生错误色度 |
| **跨卡采集（混合显卡笔记本）** | 输入纹理属于另一块 D3D11 设备 | 优先 `IDXGIResource::GetSharedHandle` → `OpenSharedResource` 跨卡零拷贝；不支持时自动退回 D3D11 Staging 上传 |
| **环境开关 / 驱动运行时缺失** | `SOLUNAR_DISABLE_QSV_NATIVE=1` 或未加载到 oneVPL GPU 运行时 | `hwcodec::vram::Encoder` 自动回退至 FFmpeg VRAM → `scrap` 回退 HwRam / 软编 |

### 6.2 解码侧多级回退链（`qsv_dec_native.cpp`）

| 场景 / 档位差异 | 触发条件 | 自动处理与回退路径 |
| --- | --- | --- |
| **编解码硬件不支持** | `MFXVideoDECODE_Init` 返回不支持 | `qsv_dec_native` 返回 `null` → 自动回退 FFmpeg VRAM → `HwRamDecoder` → 软解 |
| **8-bit / 10-bit / HDR10 自动探测与热切** | 首包延迟调用 `MFXVideoDECODE_DecodeHeader` + `mfxExtVideoSignalInfo` | 自动识别 NV12 vs P010 及 BT.2020/PQ HDR10；流内触发 `MFX_WRN_VIDEO_PARAM_CHANGED` / `MFX_ERR_INCOMPATIBLE_VIDEO_PARAM` 时自动热重建解码器与表面池 |
| **零拷贝 D3D11 输出** | `D3D11FrameAllocator` 分配真实 `ID3D11Texture2D` | 解码后直接通过 `D3D11VideoProcessor` 输出至 4 槽位 BGRA8 纹理环（`direct_interop = true`） |
| **丢包 / 切屏缺少参考帧** | 首包非 IDR 或 `DecodeHeader` 尚未完成初始化 | 返回 `-2` → 保持原生 QSV 解码器存活并节流请求 IDR 恢复画面 |

---

## 7. 三家统一收口与能力探测（零 FFmpeg 热路径）

1. **原生能力探测（零 FFmpeg）**：
   - Windows 下 `hwcodec::vram::encode::available()` 与 `hwcodec::vram::decode::available()` 均通过只读 DXGI 枚举（`hwcodec_enum_dxgi_adapters`，零 D3D11 设备创建、自动过滤 WARP/软件适配器）列出全部硬件 GPU，并直接调用对应厂商原生初始化入口（`nvenc_native`/`amf_enc_native`/`qsv_enc_native` 与 `nvdec_native`/`amf_dec_native`/`qsv_dec_native`）按 `[H264, H265, AV1]` 探测可用能力。
   - FFmpeg 探测仅在显式设置 `SOLUNAR_DISABLE_*_NATIVE=1` 或未枚举到硬件适配器时作为兜底触发。
2. **AV1 全链路 VRAM 接入**：
   - `scrap::codec::Encoder::set_fallback` 支持 `DataFormat::AV1`。
   - `scrap::codec::Decoder` 完整接入 `av1_vram: Option<VRamDecoder>`，包含原生零拷贝解码、`-2` 缺参考帧保活请求 IDR、瞬时错误重试及失败自动无缝回退 `HwRamDecoder`/`AomDecoder`，且 `vram_telemetry` / `set_vram_max_display_delay` / `is_native_vram` / `vram_flush` / `apply_vram_control` 全量覆盖 AV1。
3. **三家实机验证汇总**：
   - **NVIDIA**（T6A `RTX 4060 Laptop GPU`）：NVENC 12.1 + CUVID 编码/解码（含 H.264 / H.265 / AV1、8-bit / 10-bit / HDR10 / 4:4:4）及 SLNP 控制遥测全项通过。
   - **AMD**（T6A `AMD Radeon(TM) Graphics`）：AMF v1.5.3 编码/解码矩阵（H.265 8-bit/SDR10/HDR10、H.264 8-bit，AV1 干净跳过）及 SLNP 控制遥测（含硬件 QP/SATD）全项通过。
   - **Intel**（无头实机 `Intel(R) UHD Graphics 770`，独显零干扰）：oneVPL `libvpl v2.18.0` 编码/解码矩阵（H.265 8-bit/SDR10/HDR10、H.264 8-bit，AV1 干净跳过）及 SLNP 控制遥测全项通过。
