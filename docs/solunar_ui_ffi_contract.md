# SolunarDesk 后端管线接入契约 (FFI Handoff Spec)

本文档用于前端 Flutter 壳层（`~/Dev/SolunarDesk`）与 Rust 后端（基于 RustDesk 1.5.5 魔改网络层 + 信号采集层）之间的渐进式对接。

---

## 1. 接入原则：允许「空按钮 / 未生效」渐进迁移

前端已内置完整的渐进接入机制，迁移期间**不需要一次性实现全部功能，也不会因为空按钮报错或崩溃**：

- **接口层**：`lib/backend/solunar_backend.dart`
  - 所有后端方法都有默认实现，直接返回 `BackendResult.unimplemented('xxx')`。
- **功能点亮表**：`lib/backend/backend_models.dart` → `enum BackendFeature`
  - 后端实现类 `lib/backend/rust_solunar_backend.dart` 通过 `Set<BackendFeature> get supportedFeatures` 声明当前已生效的功能。
  - **未在 `supportedFeatures` 里的功能**：UI 按钮可通过 `SolunarButton(unimplemented: !state.isFeatureEnabled(BackendFeature.xxx))` 自动显示 **`未生效`** 角标；点击后通过 `state.runBackendAction(...)` 安全弹出 `「xxx」暂未生效` 提示，不崩溃、不破坏页面布局。
- **一键切换入口**：`lib/main.dart`
  ```dart
  // 开发 UI 时：
  runApp(SolunarDeskApp(backend: MockSolunarBackend()));
  // 切换接入 Rust 后端时（一行切换）：
  runApp(SolunarDeskApp(backend: RustSolunarBackend()));
  ```

---

## 2. 六大管线与推荐迁移顺序

### Phase 1：本机身份、被控开关与网络热切换
对应 `BackendFeature`：`hostAcceptControl`, `oneTimePassword`, `permanentPassword`, `networkHotSwap`, `customServerConfig`

| Flutter 侧调用 (`SolunarBackend`) | Rust FFI 预期行为 |
|---|---|
| `initialize()` | 初始化 Rust runtime、日志、配置文件路径与设备 ID |
| `getHostIdentity()` | 返回 `HostIdentity { deviceId, oneTimePassword, allowControl }` |
| `setAllowControl(bool)` | 启动/暂停本机被控监听服务 |
| `refreshOneTimePassword(length, numericOnly)` | 重新生成并返回一次性密码 |
| `setPermanentPassword(password)` | 保存/更新固定密码哈希 |
| `applyNetworkConfig(NetworkConfigPayload)` | 热切换传输模块（**`quic` 为自动模式第 1 推荐默认模块**，其次 `rustdesk` / `plugin`）及 ID/Relay/Key/Proxy 参数 |

### Phase 2：远程桌面连接、零拷贝纹理与 4 阶段遥测
对应 `BackendFeature`：`remoteDesktop`, `videoTexture`

| Flutter 侧调用 / 流 | Rust FFI + 原生纹理预期行为 |
|---|---|
| `connectRemoteDesktop(peerId, password)` | 建立会话并注册平台外接纹理，返回 `VideoFrameSurface(textureId, width, height)` |
| `disconnectRemoteDesktop()` | 释放会话与纹理资源 |
| `telemetryStream` | 每 500ms~1s 推送 `TelemetrySnapshot`（采集/编码/网络/解码 4 阶段耗时、实时 FPS、丢帧率、码率、分辨率、编码器） |

> **视频渲染约定（关键性能点）**：  
> 不要把解码帧拷贝成 Dart `Uint8List`！macOS 走 `FlutterTexture` + Metal `CVPixelBuffer`（VideoToolbox 硬解零拷贝），Windows 走 D3D11 `FlutterDesktopGpuSurfaceDescriptor`。前端拿到 `textureId` 后直接在 `RemoteView` 中渲染 `Texture(textureId: surface.textureId!)`；`textureId == null` 时自动回退到当前 Mock 画布。

### Phase 3：VFR / CFR 帧率模式、画质与多屏控制
对应 `BackendFeature`：`vfrCfrSwitch`, `hdr10`, `chroma444`, `multiDisplay`, `virtualDisplay`

- `updateStreamConfig(StreamConfigPayload)`：
  - `fpsMode`: `'vfr'`（RustDesk 按需省流帧率）或 `'cfr'`（Moonlight 恒定推流帧率）
  - `targetFps`: `30 | 60 | 120 | 144`
  - `maxBitrateMbps`: `5..150`
  - `codec`: `'auto' | 'av1' | 'h265' | 'vp9' | 'h264'`
  - `hdr10`, `chroma444`: 布尔开关
- `switchRemoteDisplay(int displayIndex)` / `createVirtualDisplay()`

### Phase 4：音频、隐私模式、截屏、录屏与键鼠手柄
对应 `BackendFeature`：`audioStream`, `privacyMode`, `screenshot`, `screenRecording`, `mouseLock`, `gamepadPassthrough`, `remoteActions`, `wakeOnLan`

- `setRemoteAudioMuted(bool)`
- `setPrivacyMode(bool)`（被控端物理黑屏）
- `takeRemoteScreenshot()` / `setSessionRecording(bool)`
- `setMouseLock(bool)`（FPS/游戏相对鼠标模式） / `setGamepadPassthrough(bool)`
- `triggerRemoteAction(String actionKey)`（如 `ctrl_alt_del`, `lock_screen`, `swap_control`, `restart_peer`）
- `sendWakeOnLan(String peerId)`

### Phase 5：文件传输与远程终端
对应 `BackendFeature`：`fileTransfer`, `remoteTerminal`, `sessionChat`, `voiceCall`, `tcpTunnel`, `cameraView`

- `enqueueFileTransfer(paths, toRemote)`
- `runTerminalCommand(command)`（后续可扩展为 PTY 字节流 `Stream<Uint8List>`）
- `sendChatMessage(text)` / `startVoiceCall()`

### Phase 6：设置项持久化
- `syncSetting(String key, Object value)`：将「常规 / 安全 / 显示」中的开关项写入本地配置文件。

---

## 3. 原生窗口通道（已就绪，勿覆盖）
- `macos/Runner/MainFlutterWindow.swift` 已注册 `MethodChannel("solunar/window")`：
  - `setFullScreen(bool)` / `isFullScreen()`
  - 回调 `onFullScreenChanged(bool)`
- 后端集成 `flutter_rust_bridge` 时保留该通道即可，主控全屏与 `Esc` / `Ctrl+Cmd+F` 快捷键会继续正常工作。

---

## 4. 目录结构速览
```text
lib/
├── main.dart                         # 入口（一行切换 Mock / Rust 后端）
├── backend/
│   ├── backend_models.dart           # FFI 对齐的数据模型与 BackendFeature 枚举
│   ├── solunar_backend.dart          # 抽象接口（全方法默认返回 unimplemented）
│   ├── mock_solunar_backend.dart     # 当前 UI 演示用 Mock 实现
│   └── rust_solunar_backend.dart     # Rust FFI 实现骨架（按功能逐步点亮）
├── state/app_state.dart              # 状态管理（已注入 backend + runBackendAction）
├── theme/solunar_theme.dart          # Lunar / Solar 双主题 Token
├── views/                            # Home / Remote / Terminal / Files / Settings
└── widgets/                          # Titlebar / Sidebar / Modals / CommonWidgets (含未生效标签)
```
