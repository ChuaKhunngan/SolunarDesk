import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../backend/backend_models.dart';
import '../backend/mock_solunar_backend.dart';
import '../backend/solunar_backend.dart';

enum AppView { home, remote, terminal, files, settings }

enum HomeTab { recent, favorites }

enum SettingsTab { general, security, network, display, about }

enum FpsMode { vfr, cfr }

enum StreamPreset { office, balanced, editing, gaming }

class PeerDevice {
  const PeerDevice({
    required this.id,
    required this.name,
    required this.os,
    required this.online,
    required this.latency,
    required this.lastSeen,
    required this.gradient,
    this.isRecent = false,
    this.isFavorite = false,
  });

  final String id;
  final String name;
  final String os;
  final bool online;
  final String latency;
  final String lastSeen;
  final List<Color> gradient;
  final bool isRecent;
  final bool isFavorite;
}

class FileEntry {
  FileEntry({
    required this.name,
    required this.isFolder,
    required this.size,
    required this.date,
    this.selected = false,
  });

  final String name;
  final bool isFolder;
  final String size;
  final String date;
  bool selected;
}

class TransferTask {
  TransferTask({
    required this.name,
    required this.direction,
    required this.progress,
    required this.sizeLabel,
    this.paused = false,
  });

  final String name;
  final String direction;
  final double progress;
  final String sizeLabel;
  bool paused;
}

class ChatMessage {
  const ChatMessage({required this.text, required this.isLocal});
  final String text;
  final bool isLocal;
}

/// Decoupled application state — currently backed by mock data,
/// designed to bind cleanly to Rust backend FFI streams/commands.
class SolunarAppState extends ChangeNotifier {
  static const _windowChannel = MethodChannel('solunar/window');

  final SolunarBackend backend;
  VideoFrameSurface activeVideoSurface = const VideoFrameSurface();
  TelemetrySnapshot? latestTelemetry;
  StreamSubscription<TelemetrySnapshot>? _telemetrySub;
  Timer? _livePollTimer;

  /// Real backend runtime status (-1 connecting, 0 offline, 1 ready).
  int serverConnectStatus = 0;
  String kernelLabel = '内置内核 soluna-transport v0.1.0';
  bool isLiveBackend = false;

  SolunarAppState({SolunarBackend? backend})
      : backend = backend ?? MockSolunarBackend() {
    isLiveBackend = this.backend.isSupported(BackendFeature.remoteDesktop);
    if (isLiveBackend) {
      remoteTabOpen = false;
      terminalTabOpen = false;
      filesTabOpen = false;
      localId = '读取中...';
      _oneTimePw = '------';
      devices = [];
      idServerAddr = '';
      relayServerAddr = '';
      apiServerAddr = '';
      serverPublicKey = '';
    } else {
      _oneTimePw = _generateOtp();
    }
    _windowChannel.setMethodCallHandler((call) async {
      if (call.method == 'onFullScreenChanged' && call.arguments is bool) {
        final nativeFs = call.arguments as bool;
        if (!nativeFs && isRemoteFullscreen) {
          isRemoteFullscreen = false;
          notifyListeners();
        }
      }
    });
    _initBackend();
  }

  Future<void> _initBackend() async {
    await backend.initialize();
    await _syncFromBackend();
    if (isLiveBackend) {
      _livePollTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _syncFromBackend(),
      );
    }
    _telemetrySub = backend.telemetryStream.listen((snapshot) {
      latestTelemetry = snapshot;
      notifyListeners();
    });
  }

  Future<void> _syncFromBackend() async {
    bool changed = false;
    final idRes = await backend.getHostIdentity();
    if (idRes.isOk && idRes.data != null) {
      final info = idRes.data!;
      if (info.deviceId.isNotEmpty && info.deviceId != localId) {
        localId = info.deviceId;
        changed = true;
      }
      if (info.oneTimePassword.isNotEmpty &&
          info.oneTimePassword != _oneTimePw) {
        _oneTimePw = info.oneTimePassword;
        changed = true;
      }
      if (info.allowControl != allowControl) {
        allowControl = info.allowControl;
        changed = true;
      }
    }
    final live = await backend.fetchLiveSnapshot();
    if (live != null) {
      if (live.connectStatus != serverConnectStatus) {
        serverConnectStatus = live.connectStatus;
        changed = true;
      }
      if (live.kernelLabel != kernelLabel) {
        kernelLabel = live.kernelLabel;
        changed = true;
      }
      if (live.idServer != idServerAddr) {
        idServerAddr = live.idServer;
        changed = true;
      }
      if (live.relayServer != relayServerAddr) {
        relayServerAddr = live.relayServer;
        changed = true;
      }
      if (live.apiServer != apiServerAddr) {
        apiServerAddr = live.apiServer;
        changed = true;
      }
      if (live.publicKey != serverPublicKey) {
        serverPublicKey = live.publicKey;
        changed = true;
      }
      final nextDevices = live.peers.map((p) {
        final osLower = p.os.toLowerCase();
        final gradient = osLower.contains('mac')
            ? const [Color(0xFF1B2345), Color(0xFF2E2052), Color(0xFF3F2D42)]
            : osLower.contains('win')
                ? const [Color(0xFF102642), Color(0xFF164266), Color(0xFF1D5A73)]
                : const [Color(0xFF142723), Color(0xFF1D3D34), Color(0xFF2B3C30)];
        return PeerDevice(
          id: p.id,
          name: p.name,
          os: p.os,
          online: p.online,
          latency: p.online ? '在线' : '离线',
          lastSeen: p.isFavorite ? '已收藏' : '最近连接',
          gradient: gradient,
          isRecent: p.isRecent,
          isFavorite: p.isFavorite,
        );
      }).toList();
      devices = nextDevices;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// Returns true if the current backend supports [feature].
  /// UI controls can pass `unimplemented: !state.isFeatureEnabled(...)`.
  bool isFeatureEnabled(BackendFeature feature) => backend.isSupported(feature);

  /// Runs a backend pipeline command and gracefully surfaces a "未生效" toast
  /// when the feature is not yet wired up in the active backend.
  Future<bool> runBackendAction(
    BackendFeature feature,
    String label,
    Future<BackendResult<void>> Function() action,
  ) async {
    if (!backend.isSupported(feature)) {
      showToast('「$label」暂未生效');
      return false;
    }
    final res = await action();
    if (res.isUnimplemented) {
      showToast(res.message ?? '「$label」暂未生效');
      return false;
    }
    if (res.isError) {
      showToast(res.message ?? '「$label」执行失败');
      return false;
    }
    return true;
  }

  @override
  void dispose() {
    _livePollTimer?.cancel();
    _telemetrySub?.cancel();
    backend.dispose();
    super.dispose();
  }

  // Theme & Navigation
  bool isDark = true;
  AppView currentView = AppView.home;
  HomeTab homeTab = HomeTab.recent;
  SettingsTab settingsTab = SettingsTab.general;
  bool isListView = false;

  // Open topbar session tabs
  bool remoteTabOpen = true;
  bool terminalTabOpen = true;
  bool filesTabOpen = true;

  // Local Host Card & Sidebar Dual Switches
  String localId = '482 910 374';
  bool allowControl = true;
  bool autoNetworkMode = true;
  bool pwVisible = false;
  int otpLength = 6;
  bool otpNumericOnly = false;
  late String _oneTimePw;
  String get oneTimePw => _oneTimePw;

  // General Settings
  String appLanguage = '简体中文';
  bool hwCodecEnabled = true;
  String audioOutputDevice = '系统默认输出';
  bool autoRecordSession = false;
  final Map<String, bool> generalOtherOptions = {
    '关闭多个标签页前确认': true,
    '允许远程工具栏停靠到任意窗口边缘': false,
    '自适应码率': true,
    '在新标签页中打开连接': true,
    '端口转发复用同一连接': true,
    '使用纹理渲染': false,
    '启动时检查软件更新': true,
    '启用 TCP 打洞': true,
    '启用 UDP 打洞': true,
    '启用 IPv6 P2P 连接': true,
    '启用 WebRTC P2P 连接': false,
    '在会话之间同步剪贴板': false,
    '主控会话期间保持屏幕常亮': true,
    '连接结束时询问备注': false,
    '在主工具栏显示显示器切换按钮': false,
  };

  // Network Settings (bidirectionally synced with autoNetworkMode)
  String activeNetModule = 'quic'; // quic (recommended) | rustdesk | plugin
  String idServerAddr = 'id.solunar.internal:21116';
  String relayServerAddr = 'relay.solunar.internal:21117';
  String apiServerAddr = '';
  String serverPublicKey = 'solunar_ed25519_key';
  String proxyAddr = '';
  bool netUseWebSocket = false;
  bool netInsecureTls = false;
  bool netDisableUdp = false;

  // Security Settings
  String permPreset = 'custom'; // custom | full | view
  String acceptSessionMode = '通过密码或点击接受会话';
  String pwMode = 'both'; // otp | permanent | both
  bool enable2fa = false;
  final Map<String, bool> securityPerms = {
    '允许键盘与鼠标': true,
    '允许剪贴板': true,
    '允许文件传输': true,
    '允许音频': true,
    '允许摄像头': true,
    '允许终端': true,
    '允许 TCP 隧道': true,
    '允许远程重启': true,
    '允许录制会话': true,
    '允许隐私模式': true,
    '允许远程修改配置': false,
  };
  final Map<String, bool> securityExtra = {
    '禁止局域网发现': false,
    '允许直接 IP 访问': false,
    '启用 IP 白名单': false,
    '启用 ID 白名单': false,
    '用户无操作时自动关闭接入会话': false,
    '接入会话期间保持屏幕常亮': true,
  };

  // Display Settings
  String defaultViewStyle = '原始比例';
  String defaultScrollStyle = 'ScrollAuto';
  String defaultQuality = '均衡';
  String defaultFpsModeSetting = '随场景自动';
  String defaultCodec = 'Auto';
  double trackpadSpeed = 100;
  String keyboardMode = 'Map mode（键位映射）';
  final Map<String, bool> displayOtherOptions = {
    '仅查看模式': false,
    '在工具栏显示显示器': false,
    '折叠工具栏': false,
    '显示远程光标': false,
    '跟随远程光标': false,
    '跟随远程窗口焦点': false,
    '缩放光标': false,
    '显示画质监控': false,
    '静音': false,
    '允许文件复制粘贴': true,
    '禁用剪贴板': false,
    '会话结束后锁定屏幕': false,
    '隐私模式': false,
    '真彩色 (4:4:4)': false,
    '反转鼠标滚轮': false,
    '交换鼠标左右键': false,
    '以独立窗口显示各显示器': false,
    '使用所有显示器进行远程会话': false,
    '断开连接时保留终端会话': false,
    '允许终端应用复制到剪贴板': false,
  };

  // Remote Session (Moonlight + RustDesk)
  String activePeerName = 'Mac Studio · 主剪辑机';
  StreamPreset streamPreset = StreamPreset.balanced;
  FpsMode fpsMode = FpsMode.vfr;
  int targetFps = 60;
  int maxBitrateMbps = 25;
  String sessionCodec = '自动';
  String sessionScale = '自适应';
  bool showPerfOverlay = true;
  bool hdr10Enabled = false;
  bool chroma444Enabled = false;
  bool privacyMode = false;
  bool remoteAudioMuted = false;
  bool recording = false;
  bool hudCompact = false;
  bool isRemoteFullscreen = false;
  bool mouseLockEnabled = false;
  bool gamepadPassthrough = true;

  // Toast feedback
  String? toastMessage;
  int _toastToken = 0;

  // Devices
  List<PeerDevice> devices = [
    PeerDevice(
      id: '719 304 821',
      name: 'Mac Studio · 主剪辑机',
      os: 'macOS',
      online: true,
      latency: '14ms',
      lastSeen: '刚刚连接',
      gradient: [Color(0xFF1B2345), Color(0xFF2E2052), Color(0xFF3F2D42)],
      isRecent: true,
      isFavorite: true,
    ),
    PeerDevice(
      id: '528 914 063',
      name: 'Win11 · 渲染节点 01',
      os: 'Windows',
      online: true,
      latency: '9ms',
      lastSeen: '2 小时前',
      gradient: [Color(0xFF102642), Color(0xFF164266), Color(0xFF1D5A73)],
      isRecent: true,
      isFavorite: true,
    ),
    PeerDevice(
      id: '891 440 219',
      name: 'Ubuntu · 生产网关',
      os: 'Linux',
      online: true,
      latency: '26ms',
      lastSeen: '昨天 21:40',
      gradient: [Color(0xFF142723), Color(0xFF1D3D34), Color(0xFF2B3C30)],
      isRecent: true,
    ),
    PeerDevice(
      id: '604 118 920',
      name: 'MacBook Pro 16',
      os: 'macOS',
      online: true,
      latency: '6ms',
      lastSeen: '局域网直连',
      gradient: [Color(0xFF1B2345), Color(0xFF2E2052), Color(0xFF3F2D42)],
      isFavorite: true,
    ),
    PeerDevice(
      id: '339 782 510',
      name: 'Win11 · 客厅主机',
      os: 'Windows',
      online: false,
      latency: '离线',
      lastSeen: '3 天前',
      gradient: [Color(0xFF181C26), Color(0xFF202532)],
      isRecent: true,
    ),
  ];

  // Files & Transfer Queue
  final List<FileEntry> localFiles = [
    FileEntry(name: 'SolunarUI', isFolder: true, size: '—', date: '今天 19:40'),
    FileEntry(
      name: 'Solunar_Intro_ProRes.mov',
      isFolder: false,
      size: '2.0 GB',
      date: '今天 18:40',
      selected: true,
    ),
    FileEntry(name: 'UI_Design_Tokens.json', isFolder: false, size: '48 KB', date: '今天 17:05'),
    FileEntry(name: 'AppIcon_1024.png', isFolder: false, size: '1.4 MB', date: '12月07日'),
  ];

  final List<FileEntry> remoteFiles = [
    FileEntry(name: 'Exports_Final', isFolder: true, size: '—', date: '今天 19:00'),
    FileEntry(name: 'Scene_01_Lighting.blend', isFolder: false, size: '486 MB', date: '今天 16:20'),
    FileEntry(name: 'render_log.txt', isFolder: false, size: '94 KB', date: '今天 19:10'),
  ];

  final List<TransferTask> transferQueue = [
    TransferTask(
      name: 'Solunar_Intro_ProRes.mov',
      direction: '上传 → 远程',
      progress: 0.68,
      sizeLabel: '1.36 / 2.00 GB',
    ),
  ];

  // Terminal
  final List<String> terminalTabs = ['bash · ~', 'journalctl · 日志'];
  int activeTerminalTab = 0;
  final List<String> terminalLines = [
    'kyle@ubuntu-gateway:~\$ systemctl status rustdesk-hbbs',
    '● rustdesk-hbbs.service - SolunarDesk ID Rendezvous Server',
    '   Active: active (running) · QUIC relay ready · Peers online: 6',
    '',
    'kyle@ubuntu-gateway:~\$ uptime',
    ' 23:08:14 up 48 days, 14:49, 1 user, load average: 0.06, 0.09, 0.08',
  ];

  // Session Chat
  final List<ChatMessage> chatMessages = [
    const ChatMessage(text: '这边屏幕已经就绪，随时可以开始。', isLocal: false),
    const ChatMessage(text: '收到，我先连过去看下日志。', isLocal: true),
  ];

  List<PeerDevice> get visibleDevices => devices
      .where((d) => homeTab == HomeTab.recent ? d.isRecent : d.isFavorite)
      .toList();

  int get liveVfrFps => max(8, (targetFps * 0.3).round());

  String get hudMetricSummary => fpsMode == FpsMode.vfr
      ? 'VFR $liveVfrFps/${targetFps}fps · 14ms'
      : 'CFR ${targetFps}fps · 14ms';

  String get perfOverlaySummary {
    final color = chroma444Enabled
        ? 'H.265 4:4:4'
        : (hdr10Enabled ? 'H.265 10-bit' : 'H.265 8-bit');
    final fpsText = fpsMode == FpsMode.vfr
        ? 'VFR $liveVfrFps/$targetFps fps'
        : 'CFR $targetFps fps';
    return '$fpsText · 14.2ms E2E · $color · $maxBitrateMbps Mbps · 0.0% loss';
  }

  void showToast(String msg) {
    toastMessage = msg;
    final token = ++_toastToken;
    notifyListeners();
    Future.delayed(const Duration(milliseconds: 2200), () {
      if (_toastToken == token) {
        toastMessage = null;
        notifyListeners();
      }
    });
  }

  void toggleTheme() {
    isDark = !isDark;
    notifyListeners();
  }

  void setThemeDark(bool dark) {
    isDark = dark;
    notifyListeners();
  }

  void setView(AppView view, {SettingsTab? targetSettings}) {
    if (view != AppView.remote && isRemoteFullscreen) {
      setRemoteFullscreen(false, notifyToast: false);
    }
    currentView = view;
    if (view == AppView.remote) remoteTabOpen = true;
    if (view == AppView.terminal) terminalTabOpen = true;
    if (view == AppView.files) filesTabOpen = true;
    if (view == AppView.settings && targetSettings != null) {
      settingsTab = targetSettings;
    }
    notifyListeners();
  }

  Future<void> setRemoteFullscreen(
    bool fullscreen, {
    bool notifyToast = true,
  }) async {
    if (isRemoteFullscreen == fullscreen) return;
    isRemoteFullscreen = fullscreen;
    if (notifyToast) {
      showToast(fullscreen ? '已进入全屏控制（按 Esc 退出）' : '已退出全屏模式');
    } else {
      notifyListeners();
    }
    try {
      await _windowChannel.invokeMethod('setFullScreen', fullscreen);
    } catch (_) {
      // Fallback gracefully to in-app immersive fullscreen when channel is unavailable
    }
  }

  Future<void> toggleRemoteFullscreen() =>
      setRemoteFullscreen(!isRemoteFullscreen);

  void closeSessionTab(AppView view) {
    if (view == AppView.remote && isRemoteFullscreen) {
      setRemoteFullscreen(false, notifyToast: false);
    }
    if (view == AppView.remote) remoteTabOpen = false;
    if (view == AppView.terminal) terminalTabOpen = false;
    if (view == AppView.files) filesTabOpen = false;
    if (currentView == view) currentView = AppView.home;
    showToast('已关闭会话标签');
  }

  void setHomeTab(HomeTab tab) {
    homeTab = tab;
    notifyListeners();
  }

  void toggleListView() {
    isListView = !isListView;
    notifyListeners();
  }

  void setSettingsTab(SettingsTab tab) {
    settingsTab = tab;
    notifyListeners();
  }

  void setAllowControl(bool value) {
    allowControl = value;
    showToast(value ? '已开启允许被控' : '已暂停本机被控');
    backend.setAllowControl(value);
  }

  void setAutoNetworkMode(bool value, {bool notify = true}) {
    autoNetworkMode = value;
    if (value) {
      activeNetModule = 'quic';
      netUseWebSocket = false;
      netInsecureTls = false;
      netDisableUdp = false;
    }
    _pushNetworkConfig();
    if (notify) {
      showToast(value ? '已开启自动模式：已应用推荐网络模块 (Solunar QUIC)' : '已关闭自动模式：可自由调整网络参数');
    } else {
      notifyListeners();
    }
  }

  void selectNetModule(String modId, String modName) {
    activeNetModule = modId;
    if (autoNetworkMode && modId != 'quic') {
      autoNetworkMode = false;
      showToast('已热切换至 $modName（自动模式已关闭）');
    } else {
      showToast('已热切换网络模块：$modName');
    }
    _pushNetworkConfig();
  }

  void setNetOption({bool? ws, bool? tls, bool? noUdp}) {
    if (ws != null) netUseWebSocket = ws;
    if (tls != null) netInsecureTls = tls;
    if (noUdp != null) netDisableUdp = noUdp;
    if (autoNetworkMode) {
      autoNetworkMode = false;
      showToast('已切换为手动网络配置（自动模式已关闭）');
    } else {
      notifyListeners();
    }
    _pushNetworkConfig();
  }

  void applyServerConfig({
    required String idServer,
    required String relayServer,
    required String apiServer,
    required String publicKey,
  }) {
    idServerAddr = idServer.trim();
    relayServerAddr = relayServer.trim();
    apiServerAddr = apiServer.trim();
    serverPublicKey = publicKey.trim();
    _pushNetworkConfig();
    showToast('服务器配置已保存并热重连');
  }

  void _pushNetworkConfig() {
    if (!backend.isSupported(BackendFeature.networkHotSwap)) return;
    backend.applyNetworkConfig(
      NetworkConfigPayload(
        autoMode: autoNetworkMode,
        activeModuleId: activeNetModule,
        idServer: idServerAddr,
        relayServer: relayServerAddr,
        apiServer: apiServerAddr,
        publicKey: serverPublicKey,
        proxyAddr: proxyAddr,
        useWebSocket: netUseWebSocket,
        insecureTls: netInsecureTls,
        disableUdp: netDisableUdp,
      ),
    );
  }

  Future<void> connectToPeer(String peerId, {String password = ''}) async {
    if (backend.isSupported(BackendFeature.remoteDesktop)) {
      final res = await backend.connectRemoteDesktop(
        peerId: peerId,
        password: password,
      );
      if (res.isError) {
        showToast(res.message ?? '连接失败');
        return;
      }
      if (res.data != null) {
        activeVideoSurface = res.data!;
      }
      showToast('正在连接 $peerId ...');
      notifyListeners();
      return;
    }
    setView(AppView.remote);
  }

  void togglePwVisible() {
    pwVisible = !pwVisible;
    notifyListeners();
  }

  void refreshOtp() {
    if (backend.isSupported(BackendFeature.oneTimePassword)) {
      backend
          .refreshOneTimePassword(
            length: otpLength,
            numericOnly: otpNumericOnly,
          )
          .then((res) {
        if (res.isOk && res.data != null && res.data!.isNotEmpty) {
          _oneTimePw = res.data!;
          showToast('已刷新一次性密码');
        } else if (res.isError) {
          showToast(res.message ?? '刷新密码失败');
        }
      });
      return;
    }
    _oneTimePw = _generateOtp();
    showToast('已刷新一次性密码');
  }

  void setOtpLength(int len) {
    otpLength = len;
    _oneTimePw = _generateOtp();
    showToast('一次性密码长度已设为 $len 位');
  }

  void setOtpNumericOnly(bool val) {
    otpNumericOnly = val;
    _oneTimePw = _generateOtp();
    showToast(val ? '已切换为纯数字一次性密码' : '已切换为字母数字组合密码');
  }

  String _generateOtp() {
    final chars = otpNumericOnly
        ? '0123456789'
        : 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final r = Random();
    return List.generate(otpLength, (_) => chars[r.nextInt(chars.length)]).join();
  }

  void setPermPreset(String preset) {
    permPreset = preset;
    if (preset == 'full') {
      for (final k in securityPerms.keys) {
        securityPerms[k] = true;
      }
      showToast('已切换为完全控制权限');
    } else if (preset == 'view') {
      for (final k in securityPerms.keys) {
        securityPerms[k] = false;
      }
      showToast('已切换为仅查看屏幕模式');
    } else {
      notifyListeners();
    }
  }

  void toggleSecurityPerm(String key, bool val) {
    securityPerms[key] = val;
    permPreset = 'custom';
    notifyListeners();
  }

  void applyStreamPreset(StreamPreset preset) {
    streamPreset = preset;
    switch (preset) {
      case StreamPreset.office:
        fpsMode = FpsMode.vfr;
        targetFps = 30;
        maxBitrateMbps = 10;
        hdr10Enabled = false;
        chroma444Enabled = false;
        showToast('已切换「办公节能」：VFR · 30fps · 10Mbps');
      case StreamPreset.balanced:
        fpsMode = FpsMode.vfr;
        targetFps = 60;
        maxBitrateMbps = 25;
        hdr10Enabled = false;
        chroma444Enabled = false;
        showToast('已切换「均衡」：VFR · 60fps · 25Mbps');
      case StreamPreset.editing:
        fpsMode = FpsMode.cfr;
        targetFps = 60;
        maxBitrateMbps = 60;
        hdr10Enabled = true;
        chroma444Enabled = true;
        showToast('已切换「剪辑 4:4:4」：CFR · 60fps · 60Mbps');
      case StreamPreset.gaming:
        fpsMode = FpsMode.cfr;
        targetFps = 120;
        maxBitrateMbps = 40;
        hdr10Enabled = true;
        chroma444Enabled = false;
        showToast('已切换「游戏低延迟」：CFR · 120fps · 40Mbps');
    }
  }

  void setFpsMode(FpsMode mode) {
    fpsMode = mode;
    showToast(mode == FpsMode.vfr
        ? '已切换为可变帧率 (VFR · 省流模式)'
        : '已切换为固定帧率 (CFR · 恒定推流)');
  }

  void setTargetFps(int fps) {
    targetFps = fps;
    notifyListeners();
  }

  void setMaxBitrate(int mbps) {
    maxBitrateMbps = mbps;
    notifyListeners();
  }

  void sendChatMessage(String text) {
    final t = text.trim();
    if (t.isEmpty) return;
    chatMessages.add(ChatMessage(text: t, isLocal: true));
    notifyListeners();
  }

  void runTerminalCommand(String raw) {
    final cmd = raw.trim();
    if (cmd.isEmpty) return;
    if (cmd == 'clear') {
      terminalLines.clear();
      notifyListeners();
      return;
    }
    terminalLines.add('kyle@ubuntu-gateway:~\$ $cmd');
    if (cmd == 'uptime') {
      terminalLines.add(' 23:12:04 up 48 days, 14:53, 1 user, load average: 0.05, 0.08, 0.08');
    } else if (cmd == 'df -h') {
      terminalLines.add('Filesystem      Size  Used Avail Use% Mounted on');
      terminalLines.add('/dev/nvme0n1p2  468G  142G  302G  32% /');
    } else if (cmd == 'free -h') {
      terminalLines.add('Mem: 31Gi total · 6.4Gi used · 24Gi available');
    } else if (cmd.startsWith('systemctl status')) {
      terminalLines.add('● rustdesk-hbbs.service - Active: active (running) · QUIC relay ready');
    } else if (cmd == 'ls') {
      terminalLines.add('configs   logs   docker-compose.yml   solunar-node.toml');
    } else {
      terminalLines.add('[demo] 已执行: $cmd');
    }
    notifyListeners();
  }

  void addTerminalTab() {
    terminalTabs.add('bash #${terminalTabs.length + 1}');
    activeTerminalTab = terminalTabs.length - 1;
    showToast('已新建 Shell 标签');
  }

  void enqueueSelectedFiles({required bool toRemote}) {
    final src = toRemote ? localFiles : remoteFiles;
    final selected = src.where((f) => f.selected).toList();
    if (selected.isEmpty) {
      showToast('请先选中要传输的文件或文件夹');
      return;
    }
    final dir = toRemote ? '上传 → 远程' : '下载 ← 本机';
    for (final f in selected) {
      transferQueue.insert(
        0,
        TransferTask(
          name: f.name,
          direction: dir,
          progress: 0.22,
          sizeLabel: f.isFolder ? '目录' : f.size,
        ),
      );
    }
    showToast('已将 ${selected.length} 项加入$dir队列');
  }
}
