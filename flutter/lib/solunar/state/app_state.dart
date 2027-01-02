import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:window_manager/window_manager.dart';
import '../backend/backend_models.dart';
import '../backend/mock_solunar_backend.dart';
import '../backend/solunar_backend.dart';
import '../i18n/solunar_i18n.dart';
import '../services/solunar_display_layout_manager.dart';
import '../services/solunar_ssh_service.dart';
import 'settings_registry.dart';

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
    this.hasSavedPassword = false,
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
  final bool hasSavedPassword;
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

class SolunarSessionTab {
  const SolunarSessionTab({
    required this.key,
    required this.peerId,
    required this.peerName,
    required this.mode,
    this.password,
    this.terminalId = 1,
    this.displayIndex,
    this.sshProfile,
    this.sshConnection,
  });

  final String key;
  final String peerId;
  final String peerName;

  /// 'control' | 'file' | 'terminal' | 'camera' | 'ssh_terminal' | 'sftp'
  final String mode;
  final String? password;
  final int terminalId;

  /// Non-null when windowed multi-display tab splitting is active for this peer.
  final int? displayIndex;

  /// Non-null for persistent SSH Terminal / SFTP tabs.
  final SshConnectionProfile? sshProfile;
  final SolunarSshConnection? sshConnection;

  String get tabDisplayLabel => displayIndex != null
      ? '$peerName · ${st('屏')} ${displayIndex! + 1}'
      : peerName;
}

/// Decoupled application state — currently backed by mock data,
/// designed to bind cleanly to Rust backend FFI streams/commands.
class SolunarAppState extends ChangeNotifier {
  static const _windowChannel = MethodChannel('solunar/window');
  static const _hostChannel = MethodChannel('org.solunar.solunardesk/host');

  final SolunarBackend backend;
  VideoFrameSurface activeVideoSurface = const VideoFrameSurface();
  TelemetrySnapshot? latestTelemetry;
  StreamSubscription<TelemetrySnapshot>? _telemetrySub;
  Timer? _livePollTimer;

  static const String _fallbackAppVersion = '1.0.1';
  static String _resolvedAppVersion = '';

  static String get appVersion {
    if (_resolvedAppVersion.isNotEmpty) return _resolvedAppVersion;
    final globalVer = version.trim().split('+').first.trim();
    if (globalVer.isNotEmpty) return globalVer;
    return _fallbackAppVersion;
  }

  Future<void> _resolveAppVersion() async {
    String candidate = version.trim();
    if (candidate.isEmpty) {
      try {
        candidate = (await PackageInfo.fromPlatform()).version.trim();
      } catch (_) {}
    }
    if (candidate.isEmpty && isLiveBackend) {
      try {
        candidate = (await bind.mainGetVersion()).trim();
      } catch (_) {}
    }
    final clean = candidate.split('+').first.trim();
    if (clean.isNotEmpty && clean != _resolvedAppVersion) {
      _resolvedAppVersion = clean;
      notifyListeners();
    }
  }

  /// Real backend runtime status (-1 connecting, 0 offline, 1 ready).
  int serverConnectStatus = 0;
  String kernelLabel = '内置内核 solunar-pulse';
  bool isLiveBackend = false;

  /// Unified single-window embedded session tabs (live backend).
  final List<SolunarSessionTab> openSessions = [];
  String? activeSessionKey;
  int _nextTerminalId = 1;
  int _nextSshSessionId = 1;

  SolunarSessionTab? get activeSession {
    if (activeSessionKey == null) return null;
    for (final s in openSessions) {
      if (s.key == activeSessionKey) return s;
    }
    return null;
  }

  bool get hasActiveEmbeddedSession => isLiveBackend && activeSession != null;

  /// Active platform permission / portable-install notice (macOS / Windows).
  SystemNotice? _rawSystemNotice;
  final Set<SystemNoticeKind> _dismissedNotices = {};
  SystemNotice? get activeSystemNotice {
    final n = _rawSystemNotice;
    if (n == null) return null;
    if (n.dismissible && _dismissedNotices.contains(n.kind)) return null;
    return n;
  }

  bool get isMsixPackaged => backend.isMsixPackaged;

  /// GitHub Releases update state (strictly ChuaKhunngan/SolunarDesk).
  UpdateReleaseInfo? availableUpdate;
  bool updatePillDismissed = false;
  bool checkingUpdates = false;
  bool downloadingUpdate = false;
  double updateDownloadProgress = 0.0;
  String updateDownloadStatus = '';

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
        if (SolunarDisplayLayoutManager.instance.isRelocatingMainWindow) {
          return;
        }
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
    await _resolveAppVersion();
    await _syncFromBackend();
    if (isLiveBackend) {
      await _loadPersistedSettings();
      if (!isMsixPackaged && (generalOtherOptions['启动时检查软件更新'] ?? true)) {
        unawaited(checkForUpdates(manual: false));
      }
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

  static const Map<String, ({String key, bool defaultTrue})> _generalOptionKeys = {
    '允许远程工具栏停靠到任意窗口边缘': (key: 'allow-multi-edge-toolbar-dock', defaultTrue: false),
    '折叠工具栏时自动贴边隐藏': (key: 'allow-toolbar-collapse-edge-hide', defaultTrue: false),
    '自适应码率': (key: 'enable-abr', defaultTrue: true),
    '端口转发复用同一连接': (key: 'enable-port-forward-mux', defaultTrue: true),
    '使用纹理渲染': (key: 'use-texture-render', defaultTrue: true),
    '启动时检查软件更新': (key: 'enable-check-update', defaultTrue: true),
    '启用 TCP 打洞': (key: 'enable-tcp-punch', defaultTrue: true),
    '启用 UDP 打洞': (key: 'enable-udp-punch', defaultTrue: true),
    '启用 IPv6 P2P 连接': (key: 'enable-ipv6-punch', defaultTrue: true),
    '启用 WebRTC P2P 连接': (key: 'enable-webrtc', defaultTrue: false),
    '在会话之间同步剪贴板': (key: 'allow-sync-clipboard-between-sessions', defaultTrue: false),
    '主控会话期间保持屏幕常亮': (key: 'keep-awake-during-outgoing-sessions', defaultTrue: true),
    '连接结束时询问备注': (key: 'allow-ask-for-note', defaultTrue: false),
    '在主工具栏显示显示器切换按钮': (key: 'allow-monitor-switch-main-toolbar', defaultTrue: false),
  };

  static const Map<String, ({String key, bool defaultTrue})> _securityPermKeys = {
    '允许键盘与鼠标': (key: 'enable-keyboard', defaultTrue: true),
    '允许剪贴板': (key: 'enable-clipboard', defaultTrue: true),
    '允许文件传输': (key: 'enable-file-transfer', defaultTrue: true),
    '允许音频': (key: 'enable-audio', defaultTrue: true),
    '允许摄像头': (key: 'enable-camera', defaultTrue: true),
    '允许终端': (key: 'enable-terminal', defaultTrue: true),
    '允许 TCP 隧道': (key: 'enable-tunnel', defaultTrue: true),
    '允许远程重启': (key: 'enable-remote-restart', defaultTrue: true),
    '允许录制会话': (key: 'enable-record-session', defaultTrue: true),
    '允许隐私模式': (key: 'enable-privacy-mode', defaultTrue: true),
    '允许远程修改配置': (key: 'allow-remote-config-modification', defaultTrue: false),
  };

  static const Map<String, ({String key, bool defaultTrue, bool inverted})>
      _securityExtraKeys = {
    '禁止局域网发现': (key: 'enable-lan-discovery', defaultTrue: true, inverted: true),
    '允许直接 IP 访问': (key: 'direct-server', defaultTrue: true, inverted: false),
    '用户无操作时自动关闭接入会话': (
      key: 'allow-auto-disconnect',
      defaultTrue: false,
      inverted: false
    ),
    '接入会话期间保持屏幕常亮': (
      key: 'keep-awake-during-incoming-sessions',
      defaultTrue: true,
      inverted: false
    ),
  };

  static const Map<String, ({String key, bool defaultTrue})> _displayOptionKeys = {
    '仅查看模式': (key: 'view_only', defaultTrue: false),
    '折叠工具栏': (key: 'collapse_toolbar', defaultTrue: false),
    '显示远程光标': (key: 'show_remote_cursor', defaultTrue: false),
    '跟随远程光标': (key: 'follow_remote_cursor', defaultTrue: false),
    '跟随远程窗口焦点': (key: 'follow_remote_window', defaultTrue: false),
    '缩放光标': (key: 'zoom-cursor', defaultTrue: false),
    '显示画质监控': (key: 'show_quality_monitor', defaultTrue: false),
    '静音': (key: 'disable_audio', defaultTrue: false),
    '允许文件复制粘贴': (key: 'enable-file-copy-paste', defaultTrue: true),
    '禁用剪贴板': (key: 'disable_clipboard', defaultTrue: false),
    '会话结束后锁定屏幕': (key: 'lock_after_session_end', defaultTrue: false),
    '隐私模式': (key: 'privacy_mode', defaultTrue: false),
    '真彩色 (4:4:4)': (key: 'i444', defaultTrue: false),
    '反转鼠标滚轮': (key: 'reverse_mouse_wheel', defaultTrue: false),
    '交换鼠标左右键': (key: 'swap-left-right-mouse', defaultTrue: false),
    '以独立窗口显示各显示器': (
      key: 'displays_as_individual_windows',
      defaultTrue: false
    ),
    '使用所有显示器进行远程会话': (
      key: 'use_all_my_displays_for_the_remote_session',
      defaultTrue: false
    ),
    '连接时自动进入全屏': (
      key: 'solunar-auto-fullscreen-on-connect',
      defaultTrue: false
    ),
    '全屏原生键鼠直通 (Raw Input)': (
      key: 'solunar-raw-fullscreen-input',
      defaultTrue: true
    ),
    '断开连接时保留终端会话': (key: 'terminal-persistent', defaultTrue: false),
    '允许终端应用复制到剪贴板': (
      key: 'allow-terminal-clipboard-write',
      defaultTrue: false
    ),
  };

  static bool _decodeBoolOption(String? raw, {required bool defaultTrue}) {
    if (raw == null || raw.isEmpty) return defaultTrue;
    return raw == 'Y' || raw == 'true' || raw == '1';
  }

  static String _encodeBoolOption(bool value, {required bool defaultTrue}) {
    if (defaultTrue) return value ? 'Y' : 'N';
    return value ? 'Y' : '';
  }

  Future<void> _loadPersistedSettings() async {
    Future<void> readMap(
      Map<String, bool> target,
      Map<String, ({String key, bool defaultTrue})> mapping,
    ) async {
      for (final entry in mapping.entries) {
        final raw = await backend.readSetting(entry.value.key);
        if (raw != null) {
          target[entry.key] = _decodeBoolOption(
            raw,
            defaultTrue: entry.value.defaultTrue,
          );
        }
      }
    }

    final wpRaw = await backend.readSetting('solunar-privacy-wallpaper');
    if (wpRaw != null) {
      privacyWallpaperPath = wpRaw.trim();
    }
    final hwRaw = await backend.readSetting('enable-hwcodec');
    if (hwRaw != null) {
      hwCodecEnabled = _decodeBoolOption(hwRaw, defaultTrue: true);
    }
    final pacingRaw = await backend.readSetting('solunar-frame-pacing');
    if (pacingRaw != null) {
      framePacingEnabled = _decodeBoolOption(pacingRaw, defaultTrue: true);
    }
    unawaited(SolunarDirectMetalBridge.setFramePacing(framePacingEnabled));
    final debugRaw = await backend.readSetting('solunar-debug-mode');
    if (debugRaw != null) {
      debugModeEnabled = _decodeBoolOption(debugRaw, defaultTrue: false);
    }
    final sceneRaw = await backend.readSetting('solunar-scene-policy');
    if (sceneRaw != null && sceneRaw.trim().isNotEmpty) {
      defaultScenePolicy = StreamSceneRegistry.byId(sceneRaw).id;
    }
    final hdr10Raw = await backend.readSetting('solunar-hdr10');
    if (hdr10Raw != null) {
      defaultHdr10 = _decodeBoolOption(hdr10Raw, defaultTrue: false);
    }
    final allow8bitRaw = await backend.readSetting('solunar-allow-8bit-fallback');
    if (allow8bitRaw != null) {
      prefer10bitSdr = !_decodeBoolOption(allow8bitRaw, defaultTrue: false);
    }
    final adaptiveResRaw = await backend.readSetting('solunar-adaptive-resolution');
    if (adaptiveResRaw != null) {
      defaultAdaptiveResolution = _decodeBoolOption(adaptiveResRaw, defaultTrue: true);
    }
    final audioModeRaw = await backend.readSetting('solunar-audio-mode');
    if (audioModeRaw != null && audioModeRaw.trim().isNotEmpty) {
      audioQualityMode = audioModeRaw.trim();
    }
    final recRaw = await backend.readSetting('allow-auto-record-outgoing');
    if (recRaw != null) {
      autoRecordSession = _decodeBoolOption(recRaw, defaultTrue: false);
    }
    final recDirRaw = await backend.readSetting('video-save-directory');
    if (recDirRaw != null) {
      videoSaveDirectory = recDirRaw.trim();
    }
    final twoFaRaw = await backend.readSetting('2fa');
    if (twoFaRaw != null) {
      enable2fa = twoFaRaw.isNotEmpty;
    }
    await readMap(generalOtherOptions, _generalOptionKeys);
    await readMap(securityPerms, _securityPermKeys);
    for (final entry in _securityExtraKeys.entries) {
      final raw = await backend.readSetting(entry.value.key);
      if (raw != null) {
        final decoded = _decodeBoolOption(
          raw,
          defaultTrue: entry.value.defaultTrue,
        );
        securityExtra[entry.key] = entry.value.inverted ? !decoded : decoded;
      }
    }
    await readMap(displayOtherOptions, _displayOptionKeys);
    SolunarDirectMetalBridge.rawFullscreenInputEnabled =
        displayOtherOptions['全屏原生键鼠直通 (Raw Input)'] ?? true;

    final accessMode = await backend.readSetting('access-mode');
    if (accessMode == 'full' || accessMode == 'view' || accessMode == 'custom') {
      permPreset = accessMode!;
    }
    final approveMode = await backend.readSetting('approve-mode');
    if (approveMode == 'password') {
      acceptSessionMode = '仅通过密码接受会话';
    } else if (approveMode == 'click') {
      acceptSessionMode = '仅通过点击接受会话';
    } else if (approveMode != null) {
      acceptSessionMode = '通过密码或点击接受会话';
    }
    final verifyMethod = await backend.readSetting('verification-method');
    if (verifyMethod == 'use-temporary-password') {
      pwMode = 'otp';
    } else if (verifyMethod == 'use-permanent-password') {
      pwMode = 'permanent';
    } else if (verifyMethod == 'use-both-passwords') {
      pwMode = 'both';
    }
    final otpLenRaw = await backend.readSetting('temporary-password-length');
    final parsedLen = int.tryParse(otpLenRaw ?? '');
    if (parsedLen == 6 || parsedLen == 8 || parsedLen == 10) {
      otpLength = parsedLen!;
    }
    final otpNumRaw =
        await backend.readSetting('allow-numeric-one-time-password');
    if (otpNumRaw != null) {
      otpNumericOnly = _decodeBoolOption(otpNumRaw, defaultTrue: false);
    }

    final wanRaw = await backend.readSetting('solunar-wan-mode');
    if (wanRaw != null) {
      wanMode = _decodeBoolOption(wanRaw, defaultTrue: false);
    }
    unawaited(refreshLocalLanIp());
    final autoRaw = await backend.readSetting('solunar-auto-mode');
    if (autoRaw != null) {
      autoNetworkMode = autoRaw == 'Y';
    }
    final profileRaw = await backend.readSetting('solunar-net-profile');
    if (profileRaw != null && profileRaw.isNotEmpty) {
      activeNetModule = _normalizeNetModule(profileRaw);
    }
    final pluginPathRaw = await backend.readSetting('solunar-net-plugin-path');
    if (pluginPathRaw != null) {
      netPluginPath = pluginPathRaw.trim();
    }
    final wsRaw = await backend.readSetting('allow-websocket');
    if (wsRaw != null) {
      netUseWebSocket = _decodeBoolOption(wsRaw, defaultTrue: false);
    }
    final tlsRaw = await backend.readSetting('allow-insecure-tls-fallback');
    if (tlsRaw != null) {
      netInsecureTls = _decodeBoolOption(tlsRaw, defaultTrue: false);
    }
    final noUdpRaw = await backend.readSetting('disable-udp');
    if (noUdpRaw != null) {
      netDisableUdp = _decodeBoolOption(noUdpRaw, defaultTrue: false);
    }
    final bypassTunRaw = await backend.readSetting('solunar-bypass-tun');
    if (bypassTunRaw != null) {
      netBypassTun = _decodeBoolOption(bypassTunRaw, defaultTrue: true);
    }

    final viewStyle = await backend.readSetting('view_style');
    if (viewStyle == 'adaptive') {
      defaultViewStyle = '自适应比例';
    } else if (viewStyle == 'original') {
      defaultViewStyle = '原始比例';
    }
    final scrollStyle = await backend.readSetting('scroll_style');
    if (scrollStyle == 'scrollbar') {
      defaultScrollStyle = 'Scrollbar';
    } else if (scrollStyle == 'scrolledge') {
      defaultScrollStyle = 'ScrollEdge';
    } else if (scrollStyle == 'scrollauto') {
      defaultScrollStyle = 'ScrollAuto';
    }
    final quality = await backend.readSetting('image_quality');
    if (quality == 'best') {
      defaultQuality = '画质优先';
    } else if (quality == 'low') {
      defaultQuality = '响应优先';
    } else if (quality == 'balanced' || quality == 'custom') {
      defaultQuality = '均衡';
    }
    final codec = await backend.readSetting('codec-preference');
    if (codec != null && codec.isNotEmpty) {
      final upper = codec.toUpperCase();
      if (const ['VP8', 'VP9', 'AV1', 'H264', 'H265'].contains(upper)) {
        defaultCodec = upper;
      } else if (codec == 'auto') {
        defaultCodec = 'Auto';
      }
    }
    final fpsMode = await backend.readSetting('solunar-fps-mode');
    if (fpsMode == 'vfr') {
      defaultFpsModeSetting = '可变帧率 (VFR)';
    } else if (fpsMode == 'cfr') {
      defaultFpsModeSetting = '固定帧率 (CFR)';
    } else {
      defaultFpsModeSetting = '随场景自动';
    }
    final fpsCapRaw = await backend.readSetting('custom-fps');
    final parsedFpsCap = int.tryParse(fpsCapRaw ?? '');
    if (parsedFpsCap != null) {
      const stops = [30, 60, 90, 120, 144, 240, 360, 480];
      int best = stops.first;
      int bestDist = (parsedFpsCap - best).abs();
      for (final s in stops) {
        final d = (parsedFpsCap - s).abs();
        if (d < bestDist) {
          bestDist = d;
          best = s;
        }
      }
      defaultFpsCap = '$best fps';
    }
    final bitrateRaw = await backend.readSetting('solunar-max-bitrate-kbps');
    final parsedBitrate = int.tryParse(bitrateRaw ?? '');
    if (parsedBitrate != null) {
      defaultMaxBitrateMbps =
          snapBitrateStopMbps((parsedBitrate / 1000).round().clamp(0, 1000));
    }
    final trackpadRaw = await backend.readSetting('trackpad-speed');
    final parsedTrackpad = double.tryParse(trackpadRaw ?? '');
    if (parsedTrackpad != null) {
      trackpadSpeed = parsedTrackpad.clamp(10, 500);
    }
    final kbMode = await backend.readSetting('keyboard_mode');
    if (kbMode == 'legacy') {
      keyboardMode = 'Legacy mode（兼容模式）';
    } else if (kbMode == 'translate') {
      keyboardMode = 'Translate mode（字符翻译）';
    } else if (kbMode == 'map') {
      keyboardMode = 'Map mode（键位映射）';
    }
    final kbLayoutRaw = await backend.readSetting('local-kb-layout-type');
    if (kbLayoutRaw != null) {
      final trimmed = kbLayoutRaw.trim();
      localKbLayoutType =
          (trimmed == 'ISO' || trimmed == 'Not ISO') ? trimmed : '';
    }

    final themeRaw = await backend.readSetting('solunar-theme-mode');
    if (themeRaw == 'light') {
      themeMode = ThemeMode.light;
    } else if (themeRaw == 'system') {
      themeMode = ThemeMode.system;
    } else if (themeRaw == 'dark') {
      themeMode = ThemeMode.dark;
    }

    final solunarLang = await backend.readSetting('solunar-lang');
    final rustLang = await backend.readSetting('lang');
    SolunarI18n.initFromSaved(solunarLang, rustLang);
    appLanguage = SolunarI18n.displayName;

    final permSetRaw = await backend.readSetting('permanent-password-set');
    if (permSetRaw != null) {
      hasPermanentPassword = permSetRaw == 'true';
    }

    notifyListeners();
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
      final recentlyPushedNet = _lastNetworkPushAt != null &&
          DateTime.now().difference(_lastNetworkPushAt!) <
              const Duration(seconds: 3);
      if (!recentlyPushedNet) {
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
        if (live.relayKey != relayPublicKey) {
          relayPublicKey = live.relayKey;
          changed = true;
        }
        if (live.autoMode != autoNetworkMode) {
          autoNetworkMode = live.autoMode;
          changed = true;
        }
      }
      if (live.systemNotice?.kind != _rawSystemNotice?.kind) {
        _rawSystemNotice = live.systemNotice;
        changed = true;
      }
      final solunarLang = await backend.readSetting('solunar-lang');
    final rustLang = await backend.readSetting('lang');
    SolunarI18n.initFromSaved(solunarLang, rustLang);
    appLanguage = SolunarI18n.displayName;

    final permSetRaw = await backend.readSetting('permanent-password-set');
      if (permSetRaw != null) {
        final nextHasPerm = permSetRaw == 'true';
        if (nextHasPerm != hasPermanentPassword) {
          hasPermanentPassword = nextHasPerm;
          changed = true;
        }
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
          hasSavedPassword: p.hasSavedPassword,
        );
      }).toList();
      bool devicesChanged = nextDevices.length != devices.length;
      if (!devicesChanged) {
        for (int i = 0; i < nextDevices.length; i++) {
          final a = nextDevices[i];
          final b = devices[i];
          if (a.id != b.id ||
              a.name != b.name ||
              a.os != b.os ||
              a.online != b.online ||
              a.isRecent != b.isRecent ||
              a.isFavorite != b.isFavorite ||
              a.hasSavedPassword != b.hasSavedPassword) {
            devicesChanged = true;
            break;
          }
        }
      }
      if (devicesChanged) {
        devices = nextDevices;
        changed = true;
      }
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
  ThemeMode themeMode = ThemeMode.dark;

  bool resolveIsDark(Brightness platformBrightness) {
    switch (themeMode) {
      case ThemeMode.dark:
        return true;
      case ThemeMode.light:
        return false;
      case ThemeMode.system:
        return platformBrightness == Brightness.dark;
    }
  }

  bool get isDark => resolveIsDark(
        WidgetsBinding.instance.platformDispatcher.platformBrightness,
      );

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
  String localLanIp = '';
  bool wanMode = false;
  bool allowControl = true;
  bool autoNetworkMode = true;
  bool pwVisible = false;
  bool hasPermanentPassword = false;
  int otpLength = 6;
  bool otpNumericOnly = false;
  late String _oneTimePw;
  String get oneTimePw => _oneTimePw;

  // General & Streaming Settings
  String appLanguage = SolunarI18n.displayName;
  bool hwCodecEnabled = true;
  bool framePacingEnabled = true;
  bool debugModeEnabled = false;
  String defaultScenePolicy = StreamSceneRegistry.defaultSceneId;
  bool defaultHdr10 = false;
  bool prefer10bitSdr = true;
  bool defaultAdaptiveResolution = true;
  String audioOutputDevice = '系统默认输出';
  /// 'stereo' | 'stereo-hd' | 'surround-5.1' | 'surround-7.1'
  String audioQualityMode = 'stereo-hd';
  bool autoRecordSession = false;
  String videoSaveDirectory = '';
  final Map<String, bool> generalOtherOptions = {
    '允许远程工具栏停靠到任意窗口边缘': false,
    '折叠工具栏时自动贴边隐藏': false,
    '自适应码率': true,
    '端口转发复用同一连接': true,
    '使用纹理渲染': true,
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
  String activeNetModule = 'solunar'; // solunar (recommended) | rustdesk-native | plugin
  String netPluginPath = '';
  String netKernelError = '';
  String idServerAddr = 'id.solunar.internal:21116';
  String relayServerAddr = 'relay.solunar.internal:21117';
  String apiServerAddr = '';
  String serverPublicKey = '';
  String relayPublicKey = '';
  String proxyAddr = '';
  bool netUseWebSocket = false;
  bool netInsecureTls = false;
  bool netDisableUdp = false;
  bool netBypassTun = true;

  // Security Settings
  String permPreset = 'custom'; // custom | full | view
  String acceptSessionMode = '通过密码或点击接受会话';
  String pwMode = 'both'; // otp | permanent | both
  bool enable2fa = false;
  String privacyWallpaperPath = '';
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
    '允许直接 IP 访问': true,
    '用户无操作时自动关闭接入会话': false,
    '接入会话期间保持屏幕常亮': true,
  };

  // Display Settings
  String defaultViewStyle = '自适应比例';
  String defaultScrollStyle = 'ScrollAuto';
  String defaultQuality = '均衡';
  String defaultFpsModeSetting = '随场景自动';
  String defaultFpsCap = '60 fps';
  int defaultMaxBitrateMbps = 0; // 0 = auto
  String defaultCodec = 'Auto';
  double trackpadSpeed = 100;
  String keyboardMode = 'Map mode（键位映射）';
  String localKbLayoutType = '';
  final Map<String, bool> displayOtherOptions = {
    '仅查看模式': false,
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
    '连接时自动进入全屏': false,
    '全屏原生键鼠直通 (Raw Input)': true,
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
    toastMessage = st(msg);
    final token = ++_toastToken;
    notifyListeners();
    Future.delayed(const Duration(milliseconds: 2200), () {
      if (_toastToken == token) {
        toastMessage = null;
        notifyListeners();
      }
    });
  }

  void setAppLanguage(String displayLang) {
    appLanguage = SolunarI18n.displayFromCode(displayLang);
    SolunarI18n.setLanguage(appLanguage);
    backend.syncSetting('solunar-lang', SolunarI18n.langCode);
    backend.syncSetting('lang', SolunarI18n.rustLangCode(appLanguage));
    notifyListeners();
  }

  void setThemeMode(ThemeMode mode) {
    themeMode = mode;
    final val = switch (mode) {
      ThemeMode.dark => 'dark',
      ThemeMode.light => 'light',
      ThemeMode.system => 'system',
    };
    backend.syncSetting('solunar-theme-mode', val);
    notifyListeners();
  }

  void toggleTheme() {
    final next = switch (themeMode) {
      ThemeMode.dark => ThemeMode.light,
      ThemeMode.light => ThemeMode.system,
      ThemeMode.system => ThemeMode.dark,
    };
    setThemeMode(next);
  }

  void setThemeDark(bool dark) {
    setThemeMode(dark ? ThemeMode.dark : ThemeMode.light);
  }

  void setView(AppView view, {SettingsTab? targetSettings}) {
    if (view != AppView.remote && isRemoteFullscreen) {
      setRemoteFullscreen(false, notifyToast: false);
    }
    if (view == AppView.home ||
        view == AppView.settings ||
        view == AppView.terminal ||
        view == AppView.files) {
      activeSessionKey = null;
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

  String _resolvePeerDisplayName(String peerId) {
    final norm = peerId.replaceAll(RegExp(r'\s+'), '');
    for (final d in devices) {
      if (d.id.replaceAll(RegExp(r'\s+'), '') == norm &&
          d.name.trim().isNotEmpty) {
        return d.name.trim();
      }
    }
    return peerId.trim();
  }

  void openEmbeddedSession({
    required String peerId,
    required String mode,
    String? password,
  }) {
    final normId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (normId.isEmpty) return;
    final normalizedMode = (mode == 'file' || mode == 'terminal' || mode == 'camera')
        ? mode
        : 'control';
    for (final existing in openSessions) {
      if (existing.peerId == normId && existing.mode == normalizedMode) {
        activeSessionKey = existing.key;
        notifyListeners();
        return;
      }
    }
    final tid = normalizedMode == 'terminal' ? _nextTerminalId++ : 1;
    final tabKey = normalizedMode == 'terminal'
        ? '${normId}_$tid'
        : '${normalizedMode}_$normId';
    final tab = SolunarSessionTab(
      key: tabKey,
      peerId: normId,
      peerName: _resolvePeerDisplayName(peerId),
      mode: normalizedMode,
      password: (password != null && password.isNotEmpty) ? password : null,
      terminalId: tid,
    );
    openSessions.add(tab);
    activeSessionKey = tab.key;
    notifyListeners();
    if (tab.mode == 'control') {
      // Decouple windowed vs fullscreen: only auto-enter fullscreen when
      // explicitly opted in via Settings -> Display -> 连接时自动进入全屏.
      if ((displayOtherOptions['连接时自动进入全屏'] ?? false) &&
          !isRemoteFullscreen) {
        setRemoteFullscreen(true, notifyToast: false);
      }
    } else {
      SolunarDirectMetalBridge.disable();
    }
  }

  /// Opens a persistent SSH Terminal (`'ssh_terminal'`) or SFTP (`'sftp'`) tab
  /// that stays alive in [openSessions] until explicitly closed by the user.
  /// When reusing an existing [SolunarSshConnection] across modes, increments
  /// its reference count or focuses an already-open tab of the same mode.
  void openSshSessionTab({
    required SshConnectionProfile profile,
    required SolunarSshConnection connection,
    required String mode,
  }) {
    final normalizedMode = mode == 'sftp' ? 'sftp' : 'ssh_terminal';
    for (final existing in openSessions) {
      if (identical(existing.sshConnection, connection) &&
          existing.mode == normalizedMode) {
        activeSessionKey = existing.key;
        SolunarDirectMetalBridge.disable();
        notifyListeners();
        return;
      }
    }
    final alreadyTracked = openSessions.any(
      (t) => identical(t.sshConnection, connection),
    );
    if (alreadyTracked) {
      connection.retain();
    }
    final displayName = profile.alias.trim().isNotEmpty
        ? profile.alias.trim()
        : profile.displayLabel;
    final tabKey =
        '${normalizedMode}_${_nextSshSessionId++}_${profile.host}_${profile.port}';
    final tab = SolunarSessionTab(
      key: tabKey,
      peerId: profile.displayLabel,
      peerName: displayName,
      mode: normalizedMode,
      sshProfile: profile,
      sshConnection: connection,
    );
    openSessions.add(tab);
    activeSessionKey = tab.key;
    SolunarDirectMetalBridge.disable();
    notifyListeners();
  }

  void selectSessionTab(String key) {
    if (activeSessionKey == key) return;
    final target = openSessions.where((s) => s.key == key).firstOrNull;
    if (target == null) return;
    if (target.mode != 'control') {
      SolunarDirectMetalBridge.disable();
    } else if (target.displayIndex != null &&
        Get.isRegistered<FFI>(tag: target.peerId)) {
      final ffi = Get.find<FFI>(tag: target.peerId);
      openMonitorInTheSameTab(target.displayIndex!, ffi, ffi.ffiModel.pi);
    }
    activeSessionKey = key;
    notifyListeners();
  }

  /// Splits a peer's single windowed control tab into one top tab per remote
  /// display (`主机名 · 屏 1`, `主机名 · 屏 2`, ...), sharing the same FFI.
  void setWindowedDisplayTabs({
    required String peerId,
    required int displayCount,
    required int activeDisplay,
  }) {
    if (displayCount <= 1) {
      collapseWindowedDisplayTabs(peerId);
      return;
    }
    final firstIdx = openSessions
        .indexWhere((s) => s.peerId == peerId && s.mode == 'control');
    if (firstIdx < 0) return;
    final template = openSessions[firstIdx];
    final wasActivePeer = activeSession?.peerId == peerId &&
        activeSession?.mode == 'control';
    openSessions.removeWhere((s) => s.peerId == peerId && s.mode == 'control');
    final clampedActive = activeDisplay.clamp(0, displayCount - 1);
    final newTabs = [
      for (int i = 0; i < displayCount; i++)
        SolunarSessionTab(
          key: 'control_${peerId}_d$i',
          peerId: peerId,
          peerName: template.peerName,
          mode: 'control',
          password: template.password,
          displayIndex: i,
        ),
    ];
    openSessions.insertAll(firstIdx, newTabs);
    if (wasActivePeer) {
      activeSessionKey = 'control_${peerId}_d$clampedActive';
    }
    notifyListeners();
  }

  /// Collapses display-split tabs for [peerId] back into a single control tab.
  void collapseWindowedDisplayTabs(String peerId) {
    final firstIdx = openSessions
        .indexWhere((s) => s.peerId == peerId && s.mode == 'control');
    if (firstIdx < 0) return;
    final hasSplit = openSessions.any(
        (s) => s.peerId == peerId && s.mode == 'control' && s.displayIndex != null);
    if (!hasSplit) return;
    final template = openSessions[firstIdx];
    final wasActivePeer = activeSession?.peerId == peerId &&
        activeSession?.mode == 'control';
    openSessions.removeWhere((s) => s.peerId == peerId && s.mode == 'control');
    final collapsed = SolunarSessionTab(
      key: 'control_$peerId',
      peerId: peerId,
      peerName: template.peerName,
      mode: 'control',
      password: template.password,
    );
    openSessions.insert(firstIdx, collapsed);
    if (wasActivePeer) {
      activeSessionKey = collapsed.key;
    }
    notifyListeners();
  }

  /// Highlights the matching display tab when the user switches display from
  /// the floating toolbar while windowed display tabs are active.
  void syncActiveWindowedDisplayTab(String peerId, int displayIdx) {
    for (final s in openSessions) {
      if (s.peerId == peerId &&
          s.mode == 'control' &&
          s.displayIndex == displayIdx) {
        if (activeSessionKey != s.key) {
          activeSessionKey = s.key;
          notifyListeners();
        }
        return;
      }
    }
  }

  /// Re-syncs windowed tab splitting or fullscreen multi-monitor distribution
  /// when a peer's display list arrives (initial connect) or changes (e.g.
  /// SolunarVDD virtual display hot-plugged/removed) while the toggle is
  /// already persisted as ON.
  void syncMultiDisplayForPeer(String peerId, FFI ffi) {
    if (!isDesktop || !isLiveBackend) return;
    final hasControlTab =
        openSessions.any((s) => s.peerId == peerId && s.mode == 'control');
    if (!hasControlTab) return;
    final pi = ffi.ffiModel.pi;
    final count = pi.displays.length;
    final activeIdx =
        (pi.currentDisplay < 0 || pi.currentDisplay >= count)
            ? 0
            : pi.currentDisplay;

    if (!isRemoteFullscreen) {
      final wantTabs = count > 1 &&
          bind.sessionGetDisplaysAsIndividualWindows(
                  sessionId: ffi.sessionId) ==
              'Y';
      if (wantTabs) {
        final existingDisplayTabs = openSessions
            .where((s) =>
                s.peerId == peerId &&
                s.mode == 'control' &&
                s.displayIndex != null)
            .length;
        if (existingDisplayTabs != count) {
          setWindowedDisplayTabs(
            peerId: peerId,
            displayCount: count,
            activeDisplay: activeIdx,
          );
        }
      } else {
        collapseWindowedDisplayTabs(peerId);
      }
      return;
    }

    // Fullscreen mode: auto-sync only for the currently active control session.
    if (activeSession?.peerId != peerId || activeSession?.mode != 'control') {
      return;
    }
    final wantAllDisplays = count > 1 &&
        bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
                sessionId: ffi.sessionId) ==
            'Y';
    final mgr = SolunarDisplayLayoutManager.instance;
    if (mgr.isRelocatingMainWindow) return;
    if (mgr.hasStaleCustomLayout(count)) {
      unawaited(mgr.reconcileRemoteDisplayCount(peerId: peerId, ffi: ffi));
      return;
    }
    if (wantAllDisplays) {
      final assignedRemoteCount = mgr.activeAssignments.values
          .fold<int>(0, (sum, list) => sum + list.length);
      if (mgr.customLayers != null && mgr.customLayers!.isNotEmpty) {
        if (mgr.activeAssignments.isEmpty) {
          unawaited(mgr.applyFreeCanvasLayers(
            peerId: peerId,
            ffi: ffi,
            layers: mgr.customLayers!,
            physicalViewportsMm: mgr.customPhysicalViewportsMm,
          ));
        }
      } else if (mgr.customArrangement != null) {
        // Respect the user's explicit custom arrangement (including placing all
        // remote displays onto a single local monitor); only apply if not yet active.
        if (mgr.activeAssignments.isEmpty) {
          unawaited(mgr.applyCustomArrangement(
            peerId: peerId,
            ffi: ffi,
            arrangement: mgr.customArrangement!,
          ));
        }
      } else if (mgr.activeAssignments.isEmpty ||
          assignedRemoteCount < count) {
        unawaited(mgr.applyFullscreenDistribution(
          peerId: peerId,
          ffi: ffi,
          selectedRemoteDisplay: activeIdx,
          allowMultiDisplay: true,
        ));
      }
    } else if (count <= 1 && mgr.customLayers == null) {
      unawaited(mgr.closeAllAuxWindows());
    }
  }

  /// Closes all control tabs (including any display-split tabs) for [peerId].
  void closeAllControlTabsForPeer(String peerId) {
    final hadAny =
        openSessions.any((s) => s.peerId == peerId && s.mode == 'control');
    if (!hadAny) return;
    final firstIdx = openSessions
        .indexWhere((s) => s.peerId == peerId && s.mode == 'control');
    final activeWasPeer = activeSession?.peerId == peerId &&
        activeSession?.mode == 'control';
    openSessions.removeWhere((s) => s.peerId == peerId && s.mode == 'control');
    SolunarDisplayLayoutManager.instance.clearForPeer(peerId);
    if (activeWasPeer) {
      SolunarDirectMetalBridge.disable();
      if (isRemoteFullscreen) {
        setRemoteFullscreen(false, notifyToast: false);
      }
      if (openSessions.isNotEmpty) {
        activeSessionKey =
            openSessions[max(0, min(firstIdx - 1, openSessions.length - 1))].key;
      } else {
        activeSessionKey = null;
        currentView = AppView.home;
      }
    }
    showToast(st('已关闭会话标签'));
  }

  void selectConsoleHome() {
    SolunarDirectMetalBridge.disable();
    if (isRemoteFullscreen) {
      setRemoteFullscreen(false, notifyToast: false);
    }
    activeSessionKey = null;
    currentView = AppView.home;
    notifyListeners();
  }

  void closeEmbeddedSession(String key) {
    final idx = openSessions.indexWhere((s) => s.key == key);
    if (idx < 0) return;
    final removed = openSessions.removeAt(idx);
    if (removed.mode == 'control') {
      final stillHasControl = openSessions
          .any((s) => s.peerId == removed.peerId && s.mode == 'control');
      if (!stillHasControl) {
        SolunarDisplayLayoutManager.instance.clearForPeer(removed.peerId);
      }
    }
    if (activeSessionKey == key) {
      SolunarDirectMetalBridge.disable();
      if (isRemoteFullscreen) {
        setRemoteFullscreen(false, notifyToast: false);
      }
      if (openSessions.isNotEmpty) {
        activeSessionKey = openSessions[max(0, idx - 1)].key;
      } else {
        activeSessionKey = null;
        currentView = AppView.home;
      }
    }
    showToast(st('已关闭会话标签'));
  }

  void _onFullscreenTransition(bool fullscreen) {
    final session = activeSession;
    if (!fullscreen) {
      unawaited(SolunarDisplayLayoutManager.instance.closeAllAuxWindows());
      if (session != null &&
          session.mode == 'control' &&
          Get.isRegistered<FFI>(tag: session.peerId)) {
        final ffi = Get.find<FFI>(tag: session.peerId);
        final pi = ffi.ffiModel.pi;
        if (pi.displays.length > 1 &&
            bind.sessionGetDisplaysAsIndividualWindows(
                    sessionId: ffi.sessionId) ==
                'Y') {
          final activeIdx = pi.currentDisplay < 0 ? 0 : pi.currentDisplay;
          setWindowedDisplayTabs(
            peerId: session.peerId,
            displayCount: pi.displays.length,
            activeDisplay: activeIdx,
          );
        }
      }
      return;
    }
    if (session != null &&
        session.mode == 'control' &&
        Get.isRegistered<FFI>(tag: session.peerId)) {
      final peerId = session.peerId;
      final ffi = Get.find<FFI>(tag: peerId);
      final pi = ffi.ffiModel.pi;
      Future.delayed(const Duration(milliseconds: 350), () async {
        if (!isRemoteFullscreen || !Get.isRegistered<FFI>(tag: peerId)) {
          return;
        }
        final mgr = SolunarDisplayLayoutManager.instance;
        if (mgr.customLayers != null && mgr.customLayers!.isNotEmpty) {
          if (mgr.hasStaleCustomLayout(pi.displays.length)) {
            await mgr.reconcileRemoteDisplayCount(peerId: peerId, ffi: ffi);
          } else {
            await mgr.applyFreeCanvasLayers(
              peerId: peerId,
              ffi: ffi,
              layers: mgr.customLayers!,
              physicalViewportsMm: mgr.customPhysicalViewportsMm,
            );
          }
          return;
        }
        final restored = await mgr.tryRestorePersistedLayout(
          peerId: peerId,
          ffi: ffi,
        );
        if (restored) return;
        if (pi.displays.length > 1 &&
            bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
                    sessionId: ffi.sessionId) ==
                'Y') {
          if (mgr.customArrangement != null) {
            await mgr.applyCustomArrangement(
              peerId: peerId,
              ffi: ffi,
              arrangement: mgr.customArrangement!,
            );
          } else {
            final selected = pi.currentDisplay < 0 ? 0 : pi.currentDisplay;
            await mgr.applyFullscreenDistribution(
              peerId: peerId,
              ffi: ffi,
              selectedRemoteDisplay: selected,
              allowMultiDisplay: true,
            );
          }
        }
      });
    }
  }

  void syncNativeFullscreenState(bool fullscreen) {
    if (!fullscreen) {
      SolunarDirectMetalBridge.disable();
    }
    if (isRemoteFullscreen == fullscreen) return;
    isRemoteFullscreen = fullscreen;
    notifyListeners();
    _onFullscreenTransition(fullscreen);
  }

  Future<void> setRemoteFullscreen(
    bool fullscreen, {
    bool notifyToast = true,
  }) async {
    if (!fullscreen) {
      SolunarDirectMetalBridge.disable();
    }
    if (isRemoteFullscreen == fullscreen) return;
    if (fullscreen) {
      // Complete native fullscreen window style/frame transition before
      // flipping UI state so DirectComposition underlay does not attach
      // over a mid-transition window and leave a black backdrop on first entry.
      try {
        await _hostChannel.invokeMethod('setFullscreenMode', true);
      } catch (_) {}
      try {
        await windowManager.setFullScreen(true);
      } catch (_) {
        try {
          await _windowChannel.invokeMethod('setFullScreen', true);
        } catch (_) {}
      }
      isRemoteFullscreen = true;
      if (notifyToast) {
        showToast(st('已进入全屏控制（按 Esc 退出）'));
      } else {
        notifyListeners();
      }
      _onFullscreenTransition(true);
      return;
    }
    isRemoteFullscreen = false;
    if (notifyToast) {
      showToast(st('已退出全屏模式'));
    } else {
      notifyListeners();
    }
    unawaited(
      _hostChannel
          .invokeMethod('setFullscreenMode', false)
          .catchError((_) => null),
    );
    try {
      await windowManager.setFullScreen(false);
    } catch (_) {
      try {
        await _windowChannel.invokeMethod('setFullScreen', false);
      } catch (_) {}
    }
    _onFullscreenTransition(false);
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
    showToast(st(value ? '已开启允许被控' : '已暂停本机被控'));
    backend.setAllowControl(value);
  }

  void setWanMode(bool value) {
    if (wanMode == value) return;
    wanMode = value;
    if (!value) {
      unawaited(refreshLocalLanIp());
    }
    showToast(st(value ? '已切换至公网模式' : '已切换至局域网模式'));
    notifyListeners();
    unawaited(backend.syncSetting('solunar-wan-mode', value));
  }

  static bool _isVirtualInterface(String name) {
    final lower = name.toLowerCase();
    const prefixes = [
      'utun',
      'tun',
      'tap',
      'wg',
      'tailscale',
      'docker',
      'br-',
      'bridge',
      'veth',
      'lo',
      'awdl',
      'llw',
      'anpi',
      'vmnet',
      'vboxnet',
      'virbr',
      'feth',
      'gif',
      'stf',
    ];
    return prefixes.any(lower.startsWith);
  }

  static int _lanIpPriority(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return 0;
    final a = int.tryParse(parts[0]) ?? -1;
    final b = int.tryParse(parts[1]) ?? -1;
    // Exclude CGNAT / proxy fake-IP ranges (198.18.0.0/15, 100.64.0.0/10).
    if (a == 198 && (b == 18 || b == 19)) return 0;
    if (a == 100 && b >= 64 && b <= 127) return 0;
    if (a == 192 && b == 168) return 3;
    if (a == 10) return 2;
    if (a == 172 && b >= 16 && b <= 31) return 2;
    return 1;
  }

  Future<void> refreshLocalLanIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
      String bestIp = '';
      int bestScore = -1;
      for (final iface in interfaces) {
        final isVirt = _isVirtualInterface(iface.name);
        for (final addr in iface.addresses) {
          final ip = addr.address.trim();
          final prio = _lanIpPriority(ip);
          if (prio == 0) continue;
          final score = (isVirt ? 0 : 10) + prio;
          if (score > bestScore) {
            bestScore = score;
            bestIp = ip;
          }
        }
      }
      if (bestIp != localLanIp) {
        localLanIp = bestIp;
        notifyListeners();
      }
    } catch (_) {}
  }

  static String _normalizeNetModule(String raw) {
    switch (raw.trim().toLowerCase()) {
      case 'rustdesk':
      case 'rustdesk-native':
      case 'native':
        return 'rustdesk-native';
      case 'plugin':
      case 'external':
        return 'plugin';
      default:
        return 'solunar';
    }
  }

  void _disableAutoModeOnManualChange() {
    if (!autoNetworkMode) return;
    autoNetworkMode = false;
    backend.syncSetting('solunar-auto-mode', 'N');
  }

  StreamSceneSpec get activeSceneSpec =>
      StreamSceneRegistry.byId(defaultScenePolicy);

  static String _qualityLabelForRust(String rustQuality) {
    switch (rustQuality) {
      case 'best':
        return '画质优先';
      case 'low':
        return '响应优先';
      default:
        return '均衡';
    }
  }

  static String _fpsModeLabelForRust(String rustFpsMode) {
    switch (rustFpsMode.toLowerCase()) {
      case 'cfr':
        return '固定帧率 (CFR)';
      case 'vfr':
        return '可变帧率 (VFR)';
      default:
        return '随场景自动';
    }
  }

  static String _codecLabelForRust(String rustCodec) {
    final lower = rustCodec.toLowerCase();
    if (lower == 'auto' || lower.isEmpty) return 'Auto';
    return lower.toUpperCase();
  }

  /// True when any stream/render parameter diverges from [activeSceneSpec].
  bool get isCurrentStreamCustom {
    final s = activeSceneSpec;
    final expectedFpsMode = _fpsModeLabelForRust(s.fpsMode);
    final expectedQuality = _qualityLabelForRust(s.imageQuality);
    final expectedCodec = _codecLabelForRust(s.codec);
    final curI444 = displayOtherOptions['真彩色 (4:4:4)'] ?? false;
    final curAbr = generalOtherOptions['自适应码率'] ?? true;
    return defaultFpsModeSetting != expectedFpsMode ||
        defaultFpsCap != '${s.fpsCap} fps' ||
        defaultMaxBitrateMbps != s.bitrateMbps ||
        defaultQuality != expectedQuality ||
        defaultCodec != expectedCodec ||
        curI444 != s.i444 ||
        defaultHdr10 != s.hdr10 ||
        prefer10bitSdr != s.sdr10bit ||
        curAbr != s.abr ||
        framePacingEnabled != s.framePacing;
  }

  void _applySceneSpecToDefaults(StreamSceneSpec spec) {
    defaultScenePolicy = spec.id;
    defaultQuality = _qualityLabelForRust(spec.imageQuality);
    defaultFpsModeSetting = _fpsModeLabelForRust(spec.fpsMode);
    defaultFpsCap = '${spec.fpsCap} fps';
    defaultMaxBitrateMbps = spec.bitrateMbps;
    defaultCodec = _codecLabelForRust(spec.codec);
    displayOtherOptions['真彩色 (4:4:4)'] = spec.i444;
    defaultHdr10 = spec.hdr10;
    prefer10bitSdr = spec.sdr10bit;
    generalOtherOptions['自适应码率'] = spec.abr;
    framePacingEnabled = spec.framePacing;

    backend.syncSetting('solunar-scene-policy', spec.id);
    backend.syncSetting('image_quality', spec.imageQuality);
    backend.syncSetting('solunar-fps-mode', spec.fpsMode);
    backend.syncSetting('custom-fps', '${spec.fpsCap}');
    backend.syncSetting('solunar-max-bitrate-kbps', '${spec.bitrateMbps * 1000}');
    backend.syncSetting('codec-preference', spec.codec);
    backend.syncSetting('i444', _encodeBoolOption(spec.i444, defaultTrue: false));
    backend.syncSetting('solunar-hdr10', spec.hdr10 ? 'Y' : 'N');
    backend.syncSetting('solunar-allow-8bit-fallback', prefer10bitSdr ? 'N' : 'Y');
    backend.syncSetting('enable-abr', _encodeBoolOption(spec.abr, defaultTrue: true));
    backend.syncSetting(
      'solunar-frame-pacing',
      spec.framePacing ? 'Y' : 'N',
    );
    unawaited(SolunarDirectMetalBridge.setFramePacing(spec.framePacing));
  }

  /// Selects one of the 4 streaming scenes. Preserves [autoNetworkMode] (Auto
  /// operates *within* the active scene rather than overwriting it).
  void selectDefaultScene(String sceneId) {
    final spec = StreamSceneRegistry.byId(sceneId);
    _applySceneSpecToDefaults(spec);
    notifyListeners();
    showToast(st('已切换默认场景：{scene}（{summary}）', {
      'scene': st(spec.title),
      'summary': spec.summaryBadge,
    }));
  }

  void setAutoNetworkMode(bool value, {bool notify = true}) {
    autoNetworkMode = value;
    if (value) {
      activeNetModule = 'solunar';
      // Preserve server-level WebSocket / TLS settings so Auto Mode does not
      // break servers that require WebSocket or self-signed TLS, while ensuring
      // UDP/P2P punching is enabled whenever direct transport is allowed.
      if (!netUseWebSocket) {
        netDisableUdp = false;
      }
      netBypassTun = true;
      hwCodecEnabled = true;
      generalOtherOptions['使用纹理渲染'] = true;
      generalOtherOptions['启用 UDP 打洞'] = true;
      securityExtra['禁止局域网发现'] = false;
      securityExtra['允许直接 IP 访问'] = true;
      defaultViewStyle = '自适应比例';
      defaultAdaptiveResolution = true;
      displayOtherOptions['反转鼠标滚轮'] = false;

      backend.syncSetting('solunar-bypass-tun', 'Y');
      backend.syncSetting('enable-hwcodec', 'Y');
      backend.syncSetting('use-texture-render', 'Y');
      backend.syncSetting('enable-udp-punch', 'Y');
      backend.syncSetting('enable-lan-discovery', 'Y');
      backend.syncSetting('direct-server', 'Y');
      backend.syncSetting('solunar-adaptive-resolution', 'Y');
      backend.syncSetting('view_style', 'adaptive');
      backend.syncSetting('reverse_mouse_wheel', '');

      // Apply recommended streaming params for the user's CURRENT scene
      // (defaults to 'balanced' if none was explicitly chosen).
      final scene = activeSceneSpec;
      _applySceneSpecToDefaults(scene);
    }
    _pushNetworkConfig();
    if (notify) {
      showToast(value
          ? st('已开启自动模式（当前场景：{scene}）', {'scene': st(activeSceneSpec.title)})
          : st('已关闭自动模式：可自由微调网络与串流参数'));
    } else {
      notifyListeners();
    }
  }

  void selectNetModule(String modId, String modName) {
    final normalized = _normalizeNetModule(modId);
    activeNetModule = normalized;
    if (autoNetworkMode && normalized != 'solunar') {
      autoNetworkMode = false;
      showToast(st('已热切换至 {name}（自动模式已关闭）', {'name': st(modName)}));
    } else {
      showToast(st('已热切换网络模块：{name}', {'name': st(modName)}));
    }
    _pushNetworkConfig();
    if (normalized == 'plugin' && netPluginPath.isNotEmpty) {
      unawaited(loadExternalNetPlugin(netPluginPath, silentSuccess: true));
    } else {
      unawaited(_syncFromBackend());
    }
  }

  Future<void> loadExternalNetPlugin(
    String path, {
    bool silentSuccess = false,
  }) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return;
    netPluginPath = trimmed;
    final res = await backend.reloadNetPlugin(trimmed);
    if (res.isUnimplemented) {
      showToast('「选择外部动态库文件」暂未生效');
      return;
    }
    if (res.isError) {
      netKernelError = res.message ?? '加载外部插件失败';
      await _syncFromBackend();
      showToast(st('插件加载失败（已回退内置内核）：{err}', {'err': netKernelError}));
      return;
    }
    netKernelError = '';
    activeNetModule = 'plugin';
    if (autoNetworkMode) {
      autoNetworkMode = false;
    }
    _pushNetworkConfig();
    await _syncFromBackend();
    if (!silentSuccess) {
      showToast(st('已加载外部内核：{name}', {'name': kernelLabel}));
    }
  }

  void setBypassTun(bool enabled) {
    netBypassTun = enabled;
    backend.syncSetting('solunar-bypass-tun', enabled ? 'Y' : 'N');
    showToast(enabled
        ? st('已开启 P2P 绕过代理 TUN（新连接生效）')
        : st('已关闭 P2P 绕过代理 TUN（允许经由 Tailscale / VPN 虚拟网卡直连）'));
  }

  void setNetOption({bool? ws, bool? tls, bool? noUdp}) {
    String? feedback;
    if (ws != null) {
      netUseWebSocket = ws;
      feedback = ws ? '已开启使用 WebSocket（已立即生效）' : '已关闭使用 WebSocket（已立即生效）';
    }
    if (tls != null) {
      netInsecureTls = tls;
      feedback = tls ? '已开启允许不安全的 TLS 回退（已立即生效）' : '已关闭允许不安全的 TLS 回退（已立即生效）';
    }
    if (noUdp != null) {
      netDisableUdp = noUdp;
      feedback = noUdp ? '已开启禁用 UDP（已立即生效）' : '已关闭禁用 UDP（已立即生效）';
    }
    if (autoNetworkMode) {
      autoNetworkMode = false;
      showToast(feedback ?? st('已切换为手动网络配置（自动模式已关闭）'));
    } else if (feedback != null) {
      showToast(feedback);
    } else {
      notifyListeners();
    }
    _pushNetworkConfig();
  }

  Future<void> regenerateDeviceId() async {
    final res = await backend.regenerateDeviceId();
    if (res.isOk && res.data != null && res.data!.isNotEmpty) {
      localId = res.data!;
      notifyListeners();
      showToast(st('已重新生成本机 ID：{id}', {'id': localId}));
    } else if (res.message != null) {
      showToast(res.message!);
    }
  }

  DateTime? _lastNetworkPushAt;

  Future<void> applyServerConfig({
    required String idServer,
    required String relayServer,
    String apiServer = '',
    required String publicKey,
    String relayKey = '',
    String? proxy,
    String? toastMessage,
  }) async {
    idServerAddr = idServer.trim();
    relayServerAddr = relayServer.trim();
    apiServerAddr = apiServer.trim();
    serverPublicKey = publicKey.trim();
    relayPublicKey = relayKey.trim();
    if (proxy != null) {
      proxyAddr = proxy.trim();
    }
    notifyListeners();
    final res = await _pushNetworkConfig();
    if (res != null && res.isError) {
      showToast(res.message ?? st('保存服务器配置失败'));
      return;
    }
    showToast(toastMessage ?? st('服务器配置已保存并热重连'));
  }

  Future<BackendResult<void>?> _pushNetworkConfig() async {
    if (!backend.isSupported(BackendFeature.networkHotSwap)) return null;
    _lastNetworkPushAt = DateTime.now();
    try {
      final res = await backend.applyNetworkConfig(
        NetworkConfigPayload(
          autoMode: autoNetworkMode,
          activeModuleId: activeNetModule,
          idServer: idServerAddr,
          relayServer: relayServerAddr,
          apiServer: apiServerAddr,
          publicKey: serverPublicKey,
          relayKey: relayPublicKey,
          proxyAddr: proxyAddr,
          useWebSocket: netUseWebSocket,
          insecureTls: netInsecureTls,
          disableUdp: netDisableUdp,
        ),
      );
      _lastNetworkPushAt = null;
      await _syncFromBackend();
      return res;
    } catch (e) {
      _lastNetworkPushAt = null;
      return BackendResult.error(e.toString());
    }
  }

  Future<void> removeRecentDevice(String peerId, String peerName) async {
    final norm = peerId.replaceAll(RegExp(r'\s+'), '');
    if (isLiveBackend) {
      final res = await backend.removeRecentPeer(peerId);
      if (res.isError) {
        showToast(res.message ?? st('移除最近记录失败'));
        return;
      }
      devices = devices
          .where((d) =>
              d.id.replaceAll(RegExp(r'\s+'), '') != norm || d.isFavorite)
          .map((d) {
        if (d.id.replaceAll(RegExp(r'\s+'), '') != norm) return d;
        return PeerDevice(
          id: d.id,
          name: d.name,
          os: d.os,
          online: d.online,
          latency: d.latency,
          lastSeen: d.lastSeen,
          gradient: d.gradient,
          isRecent: false,
          isFavorite: d.isFavorite,
          hasSavedPassword: d.hasSavedPassword,
        );
      }).toList();
      notifyListeners();
      showToast(st('已从最近记录移除 {name}', {'name': peerName}));
      await _syncFromBackend();
    } else {
      devices = devices
          .where((d) => d.id != peerId || d.isFavorite)
          .map((d) {
        if (d.id != peerId) return d;
        return PeerDevice(
          id: d.id,
          name: d.name,
          os: d.os,
          online: d.online,
          latency: d.latency,
          lastSeen: d.lastSeen,
          gradient: d.gradient,
          isRecent: false,
          isFavorite: d.isFavorite,
          hasSavedPassword: d.hasSavedPassword,
        );
      }).toList();
      notifyListeners();
      showToast(st('已从最近记录移除 {name}', {'name': peerName}));
    }
  }

  Future<void> toggleFavorite(String peerId, String peerName) async {
    if (isLiveBackend) {
      final res = await backend.toggleFavoritePeer(peerId);
      if (res.isError) {
        showToast(res.message ?? st('更新收藏失败'));
        return;
      }
      final added = res.data == true;
      await _syncFromBackend();
      showToast(added
          ? st('已收藏 {name}', {'name': peerName})
          : st('已取消收藏 {name}', {'name': peerName}));
      return;
    }
    devices = devices.map((d) {
      if (d.id != peerId) return d;
      return PeerDevice(
        id: d.id,
        name: d.name,
        os: d.os,
        online: d.online,
        latency: d.latency,
        lastSeen: d.lastSeen,
        gradient: d.gradient,
        isRecent: d.isRecent,
        isFavorite: !d.isFavorite,
        hasSavedPassword: d.hasSavedPassword,
      );
    }).toList();
    showToast(st('已更新 {name} 收藏状态', {'name': peerName}));
  }

  Future<bool> hasSavedPassword(String peerId) async {
    if (!isLiveBackend) return false;
    return backend.peerHasSavedPassword(peerId);
  }

  Future<void> forgetSavedPassword(String peerId, String peerName) async {
    if (isLiveBackend) {
      final res = await backend.forgetPeerPassword(peerId);
      if (res.isError) {
        showToast(res.message ?? st('清除已保存密码失败'));
        return;
      }
      await _syncFromBackend();
    }
    showToast(st('已清除 {name} 的已保存密码', {'name': peerName}));
  }

  Future<void> connectToPeer(
    String peerId, {
    String password = '',
    bool rememberPassword = true,
    String mode = 'control',
  }) async {
    if (backend.isSupported(BackendFeature.remoteDesktop)) {
      final res = await backend.preparePeerConnection(
        peerId: peerId,
        password: password,
        rememberPassword: rememberPassword,
      );
      if (res.isError) {
        showToast(res.message ?? st('连接失败'));
        return;
      }
      openEmbeddedSession(
        peerId: peerId,
        mode: mode,
        password: password,
      );
      final modeLabel = switch (mode) {
        'file' => st('文件传输'),
        'terminal' => st('远程终端'),
        'camera' => st('摄像头'),
        _ => st('远程桌面'),
      };
      showToast('${st('正在连接')} $peerId ($modeLabel)...');
      return;
    }
    if (mode == 'file') {
      setView(AppView.files);
    } else if (mode == 'terminal') {
      setView(AppView.terminal);
    } else {
      setView(AppView.remote);
    }
  }

  Future<void> sendWakeOnLan(String peerId, String peerName) async {
    final res = await backend.sendWakeOnLan(peerId);
    if (res.isError) {
      showToast(res.message ?? st('发送局域网唤醒包失败'));
      return;
    }
    showToast(st('已向 {id} 发送局域网唤醒包 (WoL)', {'id': '$peerName ($peerId)'}));
  }

  bool get autoStartDaemonInstalled => backend.isAutoStartDaemonInstalled();

  Future<void> toggleAutoStartDaemon(bool enable) async {
    final res = await backend.setAutoStartDaemon(enable);
    if (res.isError) {
      showToast(res.message ?? '切换开机自启服务失败');
      return;
    }
    notifyListeners();
    showToast(st(enable ? '正在安装并启用开机自启守护服务...' : '已停止开机自启守护服务'));
  }

  Future<void> restartBackendService() async {
    final res = await backend.restartBackendService();
    if (res.isError) {
      showToast(res.message ?? st('操作执行失败'));
      return;
    }
    showToast(st('已重新启动后台服务'));
  }

  Future<void> openLocalLogDirectory() async {
    final res = await backend.openLocalLogDirectory();
    if (res.isError) {
      showToast(res.message ?? st('操作执行失败'));
      return;
    }
    showToast(st('已打开本地日志目录'));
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
          showToast(st('已刷新一次性密码'));
        } else if (res.isError) {
          showToast(res.message ?? st('操作执行失败'));
        }
      });
      return;
    }
    _oneTimePw = _generateOtp();
    showToast(st('已刷新一次性密码'));
  }

  void setOtpLength(int len) {
    otpLength = len;
    if (isLiveBackend) {
      refreshOtp();
      showToast(st('一次性密码长度已设为 {len} 位', {'len': '$len'}));
      return;
    }
    _oneTimePw = _generateOtp();
    showToast(st('一次性密码长度已设为 {len} 位', {'len': '$len'}));
  }

  void setOtpNumericOnly(bool val) {
    otpNumericOnly = val;
    if (isLiveBackend) {
      refreshOtp();
      showToast(st(val ? '已切换为纯数字一次性密码' : '已切换为字母数字组合密码'));
      return;
    }
    _oneTimePw = _generateOtp();
    showToast(st(val ? '已切换为纯数字一次性密码' : '已切换为字母数字组合密码'));
  }

  Future<bool> savePermanentPassword(String password) async {
    if (password.length < 6) {
      showToast(st('固定密码长度至少为 6 位'));
      return false;
    }
    if (backend.isSupported(BackendFeature.permanentPassword)) {
      final res = await backend.setPermanentPassword(password);
      if (res.isError) {
        showToast(res.message ?? st('操作执行失败'));
        return false;
      }
      hasPermanentPassword = true;
      showToast(st('固定访问密码已保存'));
      return true;
    }
    hasPermanentPassword = true;
    showToast(st('固定访问密码已更新'));
    return true;
  }

  void setHwCodec(bool val) {
    hwCodecEnabled = val;
    if (!val) _disableAutoModeOnManualChange();
    backend.syncSetting(
      'enable-hwcodec',
      _encodeBoolOption(val, defaultTrue: true),
    );
    showToast(st(val ? '已启用硬件编解码' : '已关闭硬件编解码'));
  }


  void setFramePacing(bool val) {
    framePacingEnabled = val;
    if (val != activeSceneSpec.framePacing) _disableAutoModeOnManualChange();
    backend.syncSetting(
      'solunar-frame-pacing',
      val ? 'Y' : 'N',
    );
    unawaited(SolunarDirectMetalBridge.setFramePacing(val));
    notifyListeners();
    showToast(st(val ? '已开启 Solunar-Phase 智能闭环引擎' : '已关闭 Solunar-Phase（零缓冲直通 + 手动固定码率）'));
  }

  void setDefaultHdr10(bool val) {
    defaultHdr10 = val;
    if (val != activeSceneSpec.hdr10) _disableAutoModeOnManualChange();
    backend.syncSetting('solunar-hdr10', val ? 'Y' : 'N');
    notifyListeners();
    showToast(st(val ? '已开启默认 HDR10' : '已关闭默认 HDR10'));
  }

  void setPrefer10bitSdr(bool val) {
    prefer10bitSdr = val;
    if (val != activeSceneSpec.sdr10bit) _disableAutoModeOnManualChange();
    backend.syncSetting('solunar-allow-8bit-fallback', val ? 'N' : 'Y');
    notifyListeners();
    showToast(st(val
        ? '已开启 10-bit 色深 (SDR)'
        : '已切换为 8-bit 色深 (SDR)'));
  }

  void setDefaultAdaptiveResolution(bool val) {
    defaultAdaptiveResolution = val;
    if (!val) _disableAutoModeOnManualChange();
    backend.syncSetting('solunar-adaptive-resolution', val ? 'Y' : 'N');
    notifyListeners();
    showToast(st(val ? '已开启自适应分辨率' : '已关闭自适应分辨率'));
  }

  void setAudioQualityMode(String mode) {
    audioQualityMode = mode;
    backend.syncSetting('solunar-audio-mode', mode);
    notifyListeners();
    final label = switch (mode) {
      'stereo-hd' => '高清立体声 (192kbps)',
      'surround-5.1' => '5.1 环绕声 (384kbps)',
      'surround-7.1' => '7.1 环绕声 (512kbps)',
      _ => '标准立体声 (96kbps)',
    };
    showToast(st('音频模式已切换：{mode}', {'mode': st(label)}));
  }

  void setDebugMode(bool val) {
    debugModeEnabled = val;
    backend.syncSetting('solunar-debug-mode', val ? 'Y' : 'N');
    notifyListeners();
    showToast(st(val ? '已开启 Debug 诊断模式' : '已关闭 Debug 诊断模式（普通日志）'));
  }

  Future<void> applyCurrentStreamDefaultsToAllPeers() async {
    final fps =
        int.tryParse(defaultFpsCap.replaceAll(RegExp(r'[^0-9]'), '')) ?? 60;
    final rustFpsMode = defaultFpsModeSetting.contains('CFR')
        ? 'cfr'
        : defaultFpsModeSetting.contains('VFR')
            ? 'vfr'
            : 'auto';
    final rustQuality = defaultQuality == '画质优先'
        ? 'best'
        : defaultQuality == '响应优先'
            ? 'low'
            : 'balanced';
    final i444On = displayOtherOptions['真彩色 (4:4:4)'] ?? false;
    final res = await backend.applyStreamDefaultsToAllPeers({
      'solunar-scene-policy': defaultScenePolicy,
      'image_quality': rustQuality,
      'solunar-fps-mode': rustFpsMode,
      'custom-fps': '$fps',
      'solunar-max-bitrate-kbps': '${defaultMaxBitrateMbps * 1000}',
      'codec-preference': defaultCodec.toLowerCase(),
      'i444': i444On ? 'Y' : '',
      'solunar-hdr10': defaultHdr10 ? 'Y' : 'N',
      'solunar-allow-8bit-fallback': prefer10bitSdr ? 'N' : 'Y',
      'solunar-adaptive-resolution': defaultAdaptiveResolution ? 'Y' : 'N',
    });
    if (res.isError) {
      showToast(res.message ?? st('应用到已保存设备失败'));
      return;
    }
    final count = res.data ?? 0;
    showToast(count > 0
        ? st('已将当前串流配置应用到 {count} 台已保存设备', {'count': '$count'})
        : st('当前暂无已保存设备，新连接将直接使用此配置'));
  }

  void setAutoRecord(bool val) {
    autoRecordSession = val;
    backend.syncSetting(
      'allow-auto-record-outgoing',
      _encodeBoolOption(val, defaultTrue: false),
    );
    showToast(st(val ? '已开启会话自动录屏' : '已关闭自动录屏'));
  }

  void setVideoSaveDirectory(String path) {
    videoSaveDirectory = path.trim();
    backend.syncSetting('video-save-directory', videoSaveDirectory);
    showToast(videoSaveDirectory.isEmpty
        ? st('已恢复默认录屏保存目录')
        : st('已设置录屏保存目录'));
  }

  void toggleGeneralOption(String label, bool val) {
    generalOtherOptions[label] = val;
    if (!val &&
        (label == '使用纹理渲染' || label == '自适应码率' || label == '启用 UDP 打洞')) {
      _disableAutoModeOnManualChange();
    }
    final meta = _generalOptionKeys[label];
    if (meta != null) {
      backend.syncSetting(
        meta.key,
        _encodeBoolOption(val, defaultTrue: meta.defaultTrue),
      );
    }
    showToast('${st(label)}: ${st(val ? "已开启" : "已关闭")}');
  }

  void setAcceptSessionMode(String mode) {
    acceptSessionMode = mode;
    final rustVal = mode == '仅通过密码接受会话'
        ? 'password'
        : mode == '仅通过点击接受会话'
            ? 'click'
            : '';
    backend.syncSetting('approve-mode', rustVal);
    showToast(st('会话接受方式：{value}', {'value': st(mode)}));
  }

  void setPwMode(String mode, String title) {
    pwMode = mode;
    final rustVal = mode == 'otp'
        ? 'use-temporary-password'
        : mode == 'permanent'
            ? 'use-permanent-password'
            : 'use-both-passwords';
    backend.syncSetting('verification-method', rustVal);
    showToast(st('已切换：{value}', {'value': st(title)}));
  }

  void setEnable2fa(bool v) {
    enable2fa = v;
    notifyListeners();
  }

  void setPrivacyWallpaper(String path) {
    privacyWallpaperPath = path.trim();
    backend.syncSetting('solunar-privacy-wallpaper', privacyWallpaperPath);
    showToast(privacyWallpaperPath.isEmpty
        ? st('已恢复默认防窥屏样式')
        : st('已设置自定义防窥壁纸'));
  }

  void toggleSecurityExtra(String label, bool val) {
    final meta = _securityExtraKeys[label];
    if (meta == null) {
      showToast(st('「{label}」暂未生效', {'label': st(label)}));
      return;
    }
    securityExtra[label] = val;
    if ((label == '禁止局域网发现' && val) || (label == '允许直接 IP 访问' && !val)) {
      _disableAutoModeOnManualChange();
    }
    final effective = meta.inverted ? !val : val;
    backend.syncSetting(
      meta.key,
      _encodeBoolOption(effective, defaultTrue: meta.defaultTrue),
    );
    showToast('${st(label)}: ${st(val ? "已开启" : "已关闭")}');
  }

  void setDefaultViewStyle(String v) {
    defaultViewStyle = v;
    if (v != '自适应比例') _disableAutoModeOnManualChange();
    backend.syncSetting('view_style', v == '自适应比例' ? 'adaptive' : 'original');
    showToast(st('已切换：{value}', {'value': st(v)}));
  }

  void setDefaultScrollStyle(String v) {
    defaultScrollStyle = v;
    backend.syncSetting('scroll_style', v.toLowerCase());
    showToast(st('默认滚动样式：{value}', {'value': st(v)}));
  }

  void setDefaultQuality(String v) {
    defaultQuality = v;
    if (v != _qualityLabelForRust(activeSceneSpec.imageQuality)) {
      _disableAutoModeOnManualChange();
    }
    final rustVal = v == '画质优先'
        ? 'best'
        : v == '响应优先'
            ? 'low'
            : 'balanced';
    backend.syncSetting('image_quality', rustVal);
    showToast(st('已切换：{value}', {'value': st(v)}));
  }

  void setDefaultFpsMode(String v) {
    defaultFpsModeSetting = v;
    if (v != _fpsModeLabelForRust(activeSceneSpec.fpsMode)) {
      _disableAutoModeOnManualChange();
    }
    final rustVal = v.contains('CFR')
        ? 'cfr'
        : v.contains('VFR')
            ? 'vfr'
            : 'auto';
    backend.syncSetting('solunar-fps-mode', rustVal);
    notifyListeners();
    showToast(st('默认帧率模式：{value}', {'value': st(v)}));
  }

  void setDefaultFpsCap(String v) {
    defaultFpsCap = v;
    if (v != '${activeSceneSpec.fpsCap} fps') {
      _disableAutoModeOnManualChange();
    }
    final fps = int.tryParse(v.replaceAll(RegExp(r'[^0-9]'), '')) ?? 60;
    backend.syncSetting('custom-fps', fps.toString());
    notifyListeners();
    showToast(st('默认帧率上限：{value}', {'value': st(v)}));
  }

  static const List<int> bitrateStopsMbps = [
    0, 3, 4, 5, 10, 15, 20, 25, 30, 40, 50, 60, 80, 100, 125, 150, 200, 250, 300,
    400, 500, 600, 750, 1000,
  ];

  static int snapBitrateStopMbps(int mbps) {
    int best = bitrateStopsMbps.first;
    int bestDist = (mbps - best).abs();
    for (final stop in bitrateStopsMbps) {
      final d = (mbps - stop).abs();
      if (d < bestDist) {
        bestDist = d;
        best = stop;
      }
    }
    return best;
  }

  static int bitrateStopIndex(int mbps) {
    final idx = bitrateStopsMbps.indexOf(snapBitrateStopMbps(mbps));
    return idx < 0 ? 0 : idx;
  }

  void setDefaultMaxBitrateMbps(int mbps) {
    defaultMaxBitrateMbps = snapBitrateStopMbps(mbps.clamp(0, 1000));
    if (defaultMaxBitrateMbps != activeSceneSpec.bitrateMbps) {
      _disableAutoModeOnManualChange();
    }
    backend.syncSetting(
        'solunar-max-bitrate-kbps', '${defaultMaxBitrateMbps * 1000}');
    notifyListeners();
  }

  void setDefaultCodec(String v) {
    defaultCodec = v;
    if (v != _codecLabelForRust(activeSceneSpec.codec)) {
      _disableAutoModeOnManualChange();
    }
    backend.syncSetting('codec-preference', v.toLowerCase());
    showToast(st('默认编解码器：{value}', {'value': st(v)}));
  }

  void previewTrackpadSpeed(double v) {
    final clamped = v.clamp(10.0, 500.0);
    if (trackpadSpeed == clamped) return;
    trackpadSpeed = clamped;
    notifyListeners();
  }

  void setTrackpadSpeed(double v) {
    final clamped = v.clamp(10.0, 500.0);
    trackpadSpeed = clamped;
    backend.syncSetting('trackpad-speed', clamped.round().toString());
    showToast(st('触控板滚动速度：{value}%', {'value': '${clamped.round()}'}));
  }

  void setKeyboardMode(String v) {
    keyboardMode = v;
    final rustVal = v.startsWith('Legacy')
        ? 'legacy'
        : v.startsWith('Translate')
            ? 'translate'
            : 'map';
    backend.syncSetting('keyboard_mode', rustVal);
    showToast(st('键盘模式：{value}', {'value': st(v)}));
  }

  void setLocalKbLayoutType(String val) {
    final normalized = (val == 'ISO' || val == 'Not ISO') ? val : '';
    localKbLayoutType = normalized;
    backend.syncSetting('local-kb-layout-type', normalized);
    showToast(st('本地键盘布局类型：{value}', {
      'value': normalized.isEmpty ? st('自动询问') : normalized,
    }));
  }

  void toggleDisplayOption(String label, bool val) {
    displayOtherOptions[label] = val;
    if (label == '全屏原生键鼠直通 (Raw Input)') {
      SolunarDirectMetalBridge.rawFullscreenInputEnabled = val;
      if (!val) {
        unawaited(SolunarDirectMetalBridge.setRawInputConfig(active: false));
      }
    }
    if (label == '真彩色 (4:4:4)' && val != activeSceneSpec.i444) {
      _disableAutoModeOnManualChange();
    } else if (label == '反转鼠标滚轮') {
      _disableAutoModeOnManualChange();
    }
    final meta = _displayOptionKeys[label];
    if (meta != null) {
      backend.syncSetting(
        meta.key,
        _encodeBoolOption(val, defaultTrue: meta.defaultTrue),
      );
    }
    showToast('${st(label)}: ${st(val ? "已开启" : "已关闭")}');
  }

  Future<void> triggerSystemNoticeAction() async {
    final notice = activeSystemNotice;
    if (notice == null) return;
    final res = await backend.performSystemNoticeAction(notice.kind);
    if (res.isError) {
      showToast(res.message ?? st('操作执行失败'));
      return;
    }
    if (notice.kind == SystemNoticeKind.macScreenRecording ||
        notice.kind == SystemNoticeKind.macAccessibility ||
        notice.kind == SystemNoticeKind.macInputMonitoring) {
      showToast(st('已打开系统设置，请在列表中勾选 SolunarDesk'));
    } else if (notice.kind == SystemNoticeKind.winInstallPortable ||
        notice.kind == SystemNoticeKind.winUpgradeInstalled) {
      showToast(st('正在启动 SolunarDesk 安装程序...'));
    } else {
      showToast(st('正在安装 SolunarDesk 后台服务...'));
    }
    await _syncFromBackend();
  }

  void dismissSystemNotice() {
    final notice = activeSystemNotice;
    if (notice == null || !notice.dismissible) return;
    _dismissedNotices.add(notice.kind);
    notifyListeners();
  }

  Future<void> checkForUpdates({bool manual = false}) async {
    if (checkingUpdates) return;
    checkingUpdates = true;
    notifyListeners();
    final res = await backend.checkForUpdates(currentVersion: appVersion);
    checkingUpdates = false;
    if (res.isError) {
      if (manual) {
        showToast(res.message ?? st('检查更新失败'));
      } else {
        notifyListeners();
      }
      return;
    }
    if (res.data != null) {
      availableUpdate = res.data;
      updatePillDismissed = false;
      if (manual) {
        showToast(st('发现新版本 {tag}', {'tag': res.data!.tagName}));
      } else {
        notifyListeners();
      }
    } else {
      availableUpdate = null;
      if (manual) {
        showToast(st('当前已是最新版本 (v{ver})', {'ver': appVersion}));
      } else {
        notifyListeners();
      }
    }
  }

  void dismissUpdatePill() {
    updatePillDismissed = true;
    notifyListeners();
  }

  Future<void> openUpdateRelease() async {
    final info = availableUpdate;
    final url = info?.releaseUrl ??
        'https://github.com/ChuaKhunngan/SolunarDesk/releases';
    await backend.openExternalUrl(url);
  }

  Future<bool> startInAppUpdate() async {
    final info = availableUpdate;
    if (info == null || !info.hasDirectDownload || downloadingUpdate) {
      return false;
    }
    downloadingUpdate = true;
    updateDownloadProgress = 0.0;
    updateDownloadStatus = st('正在下载安装包...');
    notifyListeners();

    final res = await backend.downloadAndInstallUpdate(
      info,
      onProgress: (progress, received, total) {
        updateDownloadProgress = progress;
        if (progress >= 1.0) {
          updateDownloadStatus = st('正在解压并准备安装...');
        } else {
          final rxMb = (received / (1024 * 1024)).toStringAsFixed(1);
          final totMb = (total / (1024 * 1024)).toStringAsFixed(1);
          updateDownloadStatus = '$rxMb / $totMb MB (${(progress * 100).round()}%)';
        }
        notifyListeners();
      },
    );
    downloadingUpdate = false;
    if (res.isError) {
      updateDownloadStatus = '';
      showToast(res.message ?? st('下载更新失败'));
      return false;
    }
    updateDownloadProgress = 1.0;
    if (res.data == 'restarting') {
      updateDownloadStatus = st('正在应用更新并重启...');
      showToast(st('更新已下载，正在原地替换并自动重启...'));
    } else {
      updateDownloadStatus = st('已启动安装程序');
      showToast(st('安装包已就绪，正在启动安装程序...'));
    }
    return true;
  }

  Future<void> reloadNetKernel() async {
    final targetPath = activeNetModule == 'plugin' ? netPluginPath : '';
    final res = await backend.reloadNetPlugin(targetPath);
    if (res.isUnimplemented) {
      showToast('「热重载网络内核」暂未生效');
      return;
    }
    if (res.isError) {
      netKernelError = res.message ?? '热重载网络内核失败';
      showToast(netKernelError);
      return;
    }
    netKernelError = '';
    await _syncFromBackend();
    showToast(st('已热重载网络内核：{name}', {'name': kernelLabel}));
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
    backend.syncSetting('access-mode', preset);
    if (preset == 'full') {
      for (final k in securityPerms.keys) {
        securityPerms[k] = true;
        final meta = _securityPermKeys[k];
        if (meta != null) {
          backend.syncSetting(
            meta.key,
            _encodeBoolOption(true, defaultTrue: meta.defaultTrue),
          );
        }
      }
      showToast(st('已切换为完全控制权限'));
    } else if (preset == 'view') {
      for (final k in securityPerms.keys) {
        securityPerms[k] = false;
        final meta = _securityPermKeys[k];
        if (meta != null) {
          backend.syncSetting(
            meta.key,
            _encodeBoolOption(false, defaultTrue: meta.defaultTrue),
          );
        }
      }
      showToast(st('已切换为仅查看屏幕模式'));
    } else {
      notifyListeners();
    }
  }

  void toggleSecurityPerm(String key, bool val) {
    securityPerms[key] = val;
    permPreset = 'custom';
    backend.syncSetting('access-mode', 'custom');
    final meta = _securityPermKeys[key];
    if (meta != null) {
      backend.syncSetting(
        meta.key,
        _encodeBoolOption(val, defaultTrue: meta.defaultTrue),
      );
    }
    notifyListeners();
  }

  void applyStreamPreset(StreamPreset preset) {
    streamPreset = preset;
    switch (preset) {
      case StreamPreset.office:
        fpsMode = FpsMode.vfr;
        targetFps = 60;
        maxBitrateMbps = 4;
        hdr10Enabled = false;
        chroma444Enabled = true;
        showToast(st('已切换「办公」：VFR · 60fps · 4Mbps · 4:4:4'));
      case StreamPreset.editing:
        fpsMode = FpsMode.vfr;
        targetFps = 60;
        maxBitrateMbps = 150;
        hdr10Enabled = true;
        chroma444Enabled = true;
        showToast(st('已切换「剪辑」：VFR · 60fps · 150Mbps'));
      case StreamPreset.balanced:
        fpsMode = FpsMode.cfr;
        targetFps = 60;
        maxBitrateMbps = 150;
        hdr10Enabled = true;
        chroma444Enabled = false;
        showToast(st('已切换「电影」：CFR · 60fps · 150Mbps'));
      case StreamPreset.gaming:
        fpsMode = FpsMode.cfr;
        targetFps = 120;
        maxBitrateMbps = 200;
        hdr10Enabled = true;
        chroma444Enabled = false;
        showToast(st('已切换「游戏」：CFR · 120fps · 200Mbps'));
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
