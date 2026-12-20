import 'dart:async';
import 'backend_models.dart';

/// Abstract backend contract for SolunarDesk.
///
/// Design principle for incremental migration:
/// - Every method provides a safe default returning [BackendResult.unimplemented].
/// - Subclasses (such as [RustSolunarBackend]) only need to override the pipelines
///   that are ready and list them in [supportedFeatures].
/// - UI buttons bound to unsupported features remain visible with a "未生效" badge
///   and never crash when clicked.
abstract class SolunarBackend {
  /// Human-readable backend name (e.g., "Mock Backend", "Solunar Rust Core").
  String get backendName;

  /// Features currently implemented and active in this backend.
  Set<BackendFeature> get supportedFeatures => const {};

  bool isSupported(BackendFeature feature) =>
      supportedFeatures.contains(feature);

  // ---------------------------------------------------------------------------
  // 1. Lifecycle & Local Host Control
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> initialize() async => const BackendResult.ok();

  Future<void> dispose() async {}

  Future<BackendResult<HostIdentity>> getHostIdentity() async =>
      const BackendResult.unimplemented('本机设备标识');

  Future<BackendResult<void>> setAllowControl(bool enabled) async =>
      const BackendResult.unimplemented('允许被控开关');

  Future<BackendResult<String>> regenerateDeviceId() async =>
      const BackendResult.unimplemented('修改本机设备 ID');

  Future<BackendResult<String>> refreshOneTimePassword({
    required int length,
    required bool numericOnly,
  }) async =>
      const BackendResult.unimplemented('一次性密码刷新');

  Future<BackendResult<void>> setPermanentPassword(String password) async =>
      const BackendResult.unimplemented('固定密码设置');

  // ---------------------------------------------------------------------------
  // 2. Network & Hot-Swappable Transport
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> applyNetworkConfig(
    NetworkConfigPayload config,
  ) async =>
      const BackendResult.unimplemented('网络模块与传输配置');

  // ---------------------------------------------------------------------------
  // 3. Remote Session, Video Texture & Telemetry
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> preparePeerConnection({
    required String peerId,
    required String password,
    bool rememberPassword = true,
  }) async =>
      const BackendResult.ok();

  Future<BackendResult<VideoFrameSurface>> connectRemoteDesktop({
    required String peerId,
    required String password,
    bool rememberPassword = true,
    String mode = 'control',
  }) async =>
      const BackendResult.unimplemented('远程桌面连接');

  Future<BackendResult<void>> disconnectRemoteDesktop() async =>
      const BackendResult.unimplemented('断开远程会话');

  Future<BackendResult<void>> updateStreamConfig(
    StreamConfigPayload config,
  ) async =>
      const BackendResult.unimplemented('串流画质与帧率调节');

  Stream<TelemetrySnapshot> get telemetryStream => const Stream.empty();

  Future<BackendResult<void>> switchRemoteDisplay(int displayIndex) async =>
      const BackendResult.unimplemented('远程显示器切换');

  Future<BackendResult<void>> createVirtualDisplay() async =>
      const BackendResult.unimplemented('创建虚拟显示器');

  Future<BackendResult<void>> setPrivacyMode(bool enabled) async =>
      const BackendResult.unimplemented('隐私模式');

  Future<BackendResult<void>> setRemoteAudioMuted(bool muted) async =>
      const BackendResult.unimplemented('远程音频静音');

  Future<BackendResult<void>> takeRemoteScreenshot() async =>
      const BackendResult.unimplemented('远程截屏');

  Future<BackendResult<void>> setSessionRecording(bool recording) async =>
      const BackendResult.unimplemented('会话录屏');

  // ---------------------------------------------------------------------------
  // 4. Input, Remote Actions, Chat & WoL
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> setMouseLock(bool enabled) async =>
      const BackendResult.unimplemented('相对鼠标锁定');

  Future<BackendResult<void>> setGamepadPassthrough(bool enabled) async =>
      const BackendResult.unimplemented('手柄透传');

  Future<BackendResult<void>> triggerRemoteAction(String actionKey) async =>
      const BackendResult.unimplemented('远程快捷操作');

  Future<BackendResult<void>> sendChatMessage(String text) async =>
      const BackendResult.unimplemented('会话聊天');

  Future<BackendResult<void>> startVoiceCall() async =>
      const BackendResult.unimplemented('语音通话');

  Future<BackendResult<void>> sendWakeOnLan(String peerId) async =>
      const BackendResult.unimplemented('局域网唤醒 (WoL)');

  // ---------------------------------------------------------------------------
  // 5. File Transfer & Remote Terminal
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> enqueueFileTransfer({
    required List<String> paths,
    required bool toRemote,
  }) async =>
      const BackendResult.unimplemented('文件传输');

  Future<BackendResult<List<String>>> runTerminalCommand(
    String command,
  ) async =>
      const BackendResult.unimplemented('远程终端');

  // ---------------------------------------------------------------------------
  // 6. Settings Persistence & Net Kernel
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> syncSetting(String key, Object value) async =>
      const BackendResult.unimplemented('设置项同步');

  Future<String?> readSetting(String key) async => null;

  /// Propagates the given L4 per-peer stream defaults to all saved peers so
  /// previously connected devices pick up the user's updated scene/stream config.
  Future<BackendResult<int>> applyStreamDefaultsToAllPeers(
    Map<String, String> peerOptions,
  ) async =>
      const BackendResult.ok(0);

  bool isAutoStartDaemonInstalled() => false;

  Future<BackendResult<void>> setAutoStartDaemon(bool enable) async =>
      const BackendResult.unimplemented('开机自启服务');

  Future<BackendResult<void>> restartBackendService() async =>
      const BackendResult.unimplemented('重启后台服务');

  Future<BackendResult<void>> openLocalLogDirectory() async =>
      const BackendResult.unimplemented('打开本地日志目录');

  Future<BackendResult<Map<String, dynamic>>> reloadNetPlugin(
    String pluginPath,
  ) async =>
      const BackendResult.unimplemented('热重载网络内核');

  // ---------------------------------------------------------------------------
  // 7. Platform Permissions, Portable Install & GitHub Updates
  // ---------------------------------------------------------------------------

  Future<BackendResult<void>> performSystemNoticeAction(
    SystemNoticeKind kind,
  ) async =>
      const BackendResult.unimplemented('系统权限与安装引导');

  bool get isMsixPackaged => false;

  Future<BackendResult<UpdateReleaseInfo?>> checkForUpdates({
    required String currentVersion,
  }) async =>
      const BackendResult.ok(null);

  Future<BackendResult<String>> downloadAndInstallUpdate(
    UpdateReleaseInfo info, {
    void Function(double progress, int receivedBytes, int totalBytes)? onProgress,
  }) async =>
      const BackendResult.unimplemented();

  Future<void> openExternalUrl(String url) async {}

  Future<bool> peerHasSavedPassword(String peerId) async => false;

  Future<BackendResult<void>> forgetPeerPassword(String peerId) async =>
      const BackendResult.unimplemented('清除已保存密码');

  Future<BackendResult<void>> removeRecentPeer(String peerId) async =>
      const BackendResult.unimplemented('移除最近记录');

  Future<BackendResult<bool>> toggleFavoritePeer(String peerId) async =>
      const BackendResult.unimplemented('收藏设备');

  /// Optional live runtime snapshot (real server status, real peers, net kernel).
  /// Returns null in pure mock mode.
  Future<LiveRuntimeSnapshot?> fetchLiveSnapshot() async => null;
}
