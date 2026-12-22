# SolunarDesk 多屏与超宽画布架构备忘（v0.6.11+）

> 记录日期：2026-12-22  
> 分支：`feat/v0.6.11`  
> 上层独立编排模块：**`SolunarStage`**（`solunar-stage` v1.0.0，与网络模块 `SolunarPulse`、虚拟屏模块 `SolunarVDD` 并列独立演进与版本化）

## 1. 架构红线：保护中段稳定管线，只做首尾解耦

为避免多屏拆分、异构分辨率/刷新率/HDR 破坏已调稳的编解码协商、自适应步调与回退机制，**严禁改动 Rust 中段传输/QoS/编解码回退逻辑**。所有多屏能力通过 4 层稳定地基 + 顶层 **`SolunarStage`** 统一编排实现：

1. **Layer 1 · 系统显示真值层（`SolunarDisplayTopologyProvider` / `stage_topology.dart`）**
   - 直接读取操作系统原生显示器拓扑（macOS `NSScreen` + `CGDisplayBounds` + `CGDisplayCopyDisplayMode` + `maximumPotentialExtendedDynamicRangeColorComponentValue`；后续 Windows 对齐 `QueryDisplayConfig`）。
   - 提供真实物理像素、系统物理摆放坐标、缩放倍率、刷新率（Hz）、是否主屏、是否支持 HDR/EDR。
2. **Layer 2 · 编排契约层（`StageCanvasPlan` / `stage_plan.dart`）**
   - 纯不可变数据结构，统一表达 `single`（默认 1:1 零开销基线）、`multiStream`（多路独立流）与 `singleCanvasCrop`（单画布 UV 裁切）。
   - 记录指定主屏（`primaryLocalDisplayId`）与每块本地屏对应的 `(uvRect, remoteDesktopRect, isPrimaryPacer)`。
3. **Layer 3 · 多表面 Metal 直出与步调层（`SolunarMetalDirectRenderer`）**
   - 彻底拆除单窗口全局单例，改为按 `NSWindow`（`ObjectIdentifier`）隔离的多表面表（`SurfaceEntry`），主窗口与所有副屏窗口各自挂载独立 `SolunarMetalDirectView`。
   - Shader 原生支持 `uvRect` 归一化裁切（默认 `(0, 0, 1, 1)`，单屏路径与旧版完全等价；CAS 锐化邻域采样严格钳位在 `uvRect` 内，不跨屏渗色）。
   - **按屏自动 HDR/SDR 分流**：同一份 10-bit PQ 帧在 XDR/HDR 屏上走 `rgba16Float` 真 HDR 直出，在非 HDR 外接屏上自动走 `solunar_p010_pq_tonemap_fs` 软肩色调映射转 SDR。
   - **主从步调策略**：指定主屏独占 `SolunarFramePacer` 自适应步调队列（100% 保主屏手感）；副屏零拷贝共享 `CVPixelBuffer` 按需独立呈现，不阻塞主屏。
4. **Layer 4 · 按窗口隔离的输入路由层（`SolunarRawInputBridge`）**
   - 按 `NSWindow` 独立维护 `videoRect`、远端原点与分辨率，天然隔离多屏点击与顶部悬浮窗热区。

## 2. 场景彻底解耦：小窗模式 vs 全屏模式

### 2.1 小窗模式（Windowed Mode）—— 多屏分标签，绝不弹子窗口
- 单开关 `多屏分标签显示`；共享同一 `RemotePage` / `FFI` 实例，点击顶部标签秒切（0ms、不重连、无黑屏）。

### 2.2 全屏模式（Fullscreen Mode）—— 极简单开关 + 独占画布语义
- 单开关 `全屏使用多台显示器`：进入全屏且开启时，默认授权 SolunarDesk 接管参与显示的物理屏幕画布。
- 当前悬浮栏所在屏点选哪个远端屏就显示哪个，其余远端屏按顺序排到剩余物理屏；排不下不显示。

### 2.3 全屏可视化编排（由 `SolunarStage` 统一驱动）
- 按系统真实物理像素与摆放坐标绘制本机显示器槽位，支持指定主显示器（作为步调主屏）。
- 支持 `1:1` 映射、`N:1` 拼入超宽带鱼屏，以及未来 `1:N` 虚拟带鱼屏（SolunarVDD）拆成多联屏。

## 3. 演进路线（`SolunarStage` 版本规划）

- **`solunar-stage` v1.0.0（当前底座）**：
  - 原生 `solunar/displays` 真值采集、多表面 Metal 直出（含 `uvRect` 裁切 + 按屏 HDR/SDR 自动分流）、按窗口独立 `SolunarRawInputBridge`、`SolunarStage` 独立编排器与契约模型。
- **`solunar-stage` v1.1.0（下一步）**：
  - 将切屏逻辑与显示器编排弹窗全面接入 `SolunarStage`（使用真实物理像素与系统摆放真值、支持指定主屏、优化文案与副屏极简悬浮栏）。
- **`solunar-stage` v1.2.0（杀手锏阶段）**：
  - 接入 `singleCanvasCrop` 单画布直出裁切 + SolunarVDD 一键虚拟带鱼屏/三联屏联动预设。
