import 'dart:math';
import 'backend_models.dart';
import 'solunar_backend.dart';

/// In-memory mock backend used for pure UI prototyping & layout verification.
/// All features are reported as supported so the full UI stays interactive.
class MockSolunarBackend extends SolunarBackend {
  @override
  String get backendName => 'Mock Backend (UI Demo)';

  @override
  Set<BackendFeature> get supportedFeatures => BackendFeature.values.toSet();

  @override
  Future<BackendResult<void>> setAllowControl(bool enabled) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<String>> refreshOneTimePassword({
    required int length,
    required bool numericOnly,
  }) async {
    final chars = numericOnly
        ? '0123456789'
        : 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final r = Random();
    final pw = List.generate(length, (_) => chars[r.nextInt(chars.length)]).join();
    return BackendResult.ok(pw);
  }

  @override
  Future<BackendResult<void>> setPermanentPassword(String password) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> applyNetworkConfig(
    NetworkConfigPayload config,
  ) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<VideoFrameSurface>> connectRemoteDesktop({
    required String peerId,
    required String password,
    bool rememberPassword = true,
    String mode = 'control',
  }) async =>
      const BackendResult.ok(VideoFrameSurface());

  @override
  Future<BackendResult<void>> disconnectRemoteDesktop() async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> updateStreamConfig(
    StreamConfigPayload config,
  ) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> switchRemoteDisplay(int displayIndex) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> createVirtualDisplay() async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> setPrivacyMode(bool enabled) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> setRemoteAudioMuted(bool muted) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> takeRemoteScreenshot() async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> setSessionRecording(bool recording) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> setMouseLock(bool enabled) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> setGamepadPassthrough(bool enabled) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> triggerRemoteAction(String actionKey) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> sendChatMessage(String text) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> startVoiceCall() async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> sendWakeOnLan(String peerId) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<void>> enqueueFileTransfer({
    required List<String> paths,
    required bool toRemote,
  }) async =>
      const BackendResult.ok();

  @override
  Future<BackendResult<List<String>>> runTerminalCommand(
    String command,
  ) async {
    if (command == 'uptime') {
      return const BackendResult.ok([
        ' 23:12:04 up 48 days, 14:53, 1 user, load average: 0.05, 0.08, 0.08',
      ]);
    }
    if (command == 'df -h') {
      return const BackendResult.ok([
        'Filesystem      Size  Used Avail Use% Mounted on',
        '/dev/nvme0n1p2  468G  142G  302G  32% /',
      ]);
    }
    if (command == 'free -h') {
      return const BackendResult.ok([
        'Mem: 31Gi total · 6.4Gi used · 24Gi available',
      ]);
    }
    if (command.startsWith('systemctl status')) {
      return const BackendResult.ok([
        '● rustdesk-hbbs.service - Active: active (running) · QUIC relay ready',
      ]);
    }
    if (command == 'ls') {
      return const BackendResult.ok([
        'configs   logs   docker-compose.yml   solunar-node.toml',
      ]);
    }
    return BackendResult.ok(['[demo] 已执行: $command']);
  }

  @override
  Future<BackendResult<void>> syncSetting(String key, Object value) async =>
      const BackendResult.ok();
}
