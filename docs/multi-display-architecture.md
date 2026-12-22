# SolunarDesk 多屏与超宽画布架构备忘（v0.6.11+）

> 记录日期：2026-12-22  
> 分支：`feat/v0.6.11`  
> 上层独立编排模块：**`SolunarCanvas`**（`solunar-canvas` v1.0.0，与网络模块 `SolunarPulse`、虚拟屏模块 `SolunarVDD` 并列独立演进与版本化）

## 1. 跨平台全组合矩阵（Win↔Win / Mac↔Mac / Win↔Mac / Mac↔Win）

**`SolunarCanvas`** 从第一天起完全平台无关，不绑定任何单一图形 API。现代四组合共享同一套上层契约、系统拓扑协议、编码边界与编排逻辑，仅在最底层的渲染/拓扑适配器处按 OS 分流：

| 层次 | 统一契约（Dart / Rust） | macOS 实现 | Windows 实现 |
|---|---|---|---|
| **1. 系统显示真值** | `solunar/displays`（真实像素、系统摆放、Hz、旋转、主屏、HDR/色域） | `NSScreen` + `CGDisplayBounds` + `CGDisplayCopyDisplayMode` + `EDR`（已落地） | `EnumDisplayMonitors` + `QueryDisplayConfig` + `AdvancedColorInfo`（已预留字段与通道） |
| **2. 原生多屏直出** | `CanvasRenderBackendAdapter`（按窗口句柄隔离 + `uvRect` 裁切 + 按屏 HDR/SDR） | `CAMetalLayer` per `NSWindow`（已落地） | `DirectComposition` + `IDXGISwapChain4` per `HWND` + D3D11 `uvRect`（已预留适配器契约） |
| **3. 主从步调** | 指定主屏独占自适应步调队列；副屏零拷贝共享帧按自身 VSync 呈现 | `SolunarFramePacer`（`CVDisplayLink`） | `SolunarWinPacer`（`IDXGIOutput::WaitForVBlank`） |
| **4. 输入路由** | 按窗口隔离的 `RawInputBridge` + `remoteDesktopRect` | `SolunarRawInputBridge` per `NSWindow`（已落地） | `org.solunar.solunardesk/host` per `HWND`（已预留） |
| **5. 硬件编码边界** | `CanvasEncoderConstraints`（H.264 4096 / HEVC·AV1 8192 / 超限自动 `tilePackedCrop` 2×2） | VideoToolbox | NVENC / AMF / QuickSync |

## 2. 架构红线：保护中段稳定管线，只做首尾解耦

为避免多屏拆分、异构分辨率/刷新率/旋转/HDR 破坏已调稳的编解码协商、自适应步调与回退机制，**严禁改动 Rust 中段传输/QoS/编解码回退逻辑**。所有多屏能力通过 4 层稳定地基 + 顶层 **`SolunarCanvas`** 统一编排实现：

1. **Layer 1 · 系统显示真值层（`canvas_topology.dart`）**
   - 统一描述 `physicalWidth × physicalHeight`、`scaleFactor`、`refreshRateHz`、`rotationDegrees`、`supportsHdr`、`maxEdr` / `maxLuminanceNits`、`colorSpace`、`backendHint`。
2. **Layer 2 · 编排契约层（`canvas_plan.dart`）**
   - 纯不可变数据结构 `CanvasPlan`，统一表达：
     - `single`（默认 1:1 零开销基线）
     - `multiStream`（多路独立流）
     - `singleCanvasCrop`（单画布 UV 裁切）
     - `tilePackedCrop`（预留：总宽超 8192px 如三联 4K 时自动 `2×2` 瓦片打包）
3. **Layer 3 · 跨平台渲染后端适配层（`canvas_backend.dart`）**
   - 通过 `CanvasRenderBackendAdapter` 统一抽象 `metalDirect`（macOS）、`d3d11DirectComposition`（Windows）、`vulkan` 与 `flutterTexture` 回退。
   - macOS 端 `SolunarMetalDirectRenderer` 已拆为按 `NSWindow` 隔离的多表面，原生支持 `uvRect` 裁切（CAS 锐化严格钳位防渗色）及按屏 HDR/SDR 自动分流。
4. **Layer 4 · 按窗口隔离的输入路由层（`SolunarRawInputBridge`）**
   - 按窗口句柄独立维护 `videoRect`、远端原点与分辨率，隔离多屏点击与顶部悬浮栏热区。

## 3. 演进路线（`SolunarCanvas` 版本规划）

- **`solunar-canvas` v1.0.0（当前跨平台底座）**：
  - 全平台拓扑与契约模型（含旋转、HDR/nits、色域、编码边界、2×2 瓦片模式预留）、`CanvasRenderBackendAdapter` 抽象、macOS 多表面 Metal 直出 + `solunar/displays` 真值通道、按窗口独立 `SolunarRawInputBridge`。
- **`solunar-canvas` v1.1.0（下一步）**：
  - 切屏逻辑与可视化编排弹窗全面接入 `SolunarCanvas`（真实物理像素 + 系统摆放真值 + 指定主屏 + 极简副屏悬浮栏）。
  - 补齐 Windows 端 `solunar/displays` 原生实现与 `solunar_win_hdr_direct` 多 `HWND` / `uvRect` 改造。
- **`solunar-canvas` v1.2.0（杀手锏阶段）**：
  - 接入 `singleCanvasCrop` / `tilePackedCrop` 单画布直出裁切 + **SolunarVDD** 一键虚拟带鱼屏/三联屏联动预设。
