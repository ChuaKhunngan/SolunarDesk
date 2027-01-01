import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:url_launcher/url_launcher.dart';

import '../i18n/solunar_i18n.dart';
import '../state/settings_registry.dart';
import 'backend_models.dart';
import 'solunar_backend.dart';

/// Production Rust FFI backend bridging the new SolunarDesk Flutter shell
/// to the existing `libsolunardesk` + `solunar-transport` core.
class RustSolunarBackend extends SolunarBackend {
  static const Duration _foregroundOnlinePollInterval = Duration(seconds: 90);
  static bool _isWindowForeground = true;
  static bool _forceOnlineQueryOnce = true;
  static DateTime _lastWindowRestoreTime = DateTime.fromMillisecondsSinceEpoch(0);
  static Set<String> _sharedPeerIds = {};

  DateTime _lastOnlineQuery = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastLanDiscover = DateTime.fromMillisecondsSinceEpoch(0);
  Set<String> _lastQueriedPeerIds = {};
  int _lastConnectStatus = 0;

  /// Called by the main window lifecycle/focus listener so background or
  /// minimized windows never wake the signaling server for presence polling,
  /// while returning to foreground triggers an immediate one-shot refresh.
  static void setWindowForeground(bool focused, {bool isRestore = false}) {
    if (isRestore && Platform.isWindows) {
      _lastWindowRestoreTime = DateTime.now();
    }
    if (!focused && Platform.isWindows) {
      // Windows fires onWindowBlur right next to onWindowRestore.
      if (DateTime.now().difference(_lastWindowRestoreTime) <
          const Duration(milliseconds: 300)) {
        return;
      }
    }
    final wasFocused = _isWindowForeground;
    _isWindowForeground = focused;
    if (focused && !wasFocused) {
      _forceOnlineQueryOnce = true;
      if (_sharedPeerIds.isNotEmpty) {
        try {
          bind.queryOnlines(ids: _sharedPeerIds.toList(growable: false));
        } catch (_) {}
      }
    }
  }

  @override
  String get backendName => 'Solunar Rust Core (FFI)';

  @override
  Set<BackendFeature> get supportedFeatures => const {
        BackendFeature.hostAcceptControl,
        BackendFeature.oneTimePassword,
        BackendFeature.permanentPassword,
        BackendFeature.networkHotSwap,
        BackendFeature.customServerConfig,
        BackendFeature.remoteDesktop,
        BackendFeature.fileTransfer,
        BackendFeature.remoteTerminal,
        BackendFeature.wakeOnLan,
      };

  static String _formatId(String raw) {
    final clean = raw.replaceAll(RegExp(r'\s+'), '');
    if (clean.isEmpty) return '--- --- ---';
    if (clean.length >= 6 && RegExp(r'^\d+$').hasMatch(clean)) {
      final buf = StringBuffer();
      final rem = clean.length % 3;
      if (rem > 0) {
        buf.write(clean.substring(0, rem));
      }
      for (int i = rem; i < clean.length; i += 3) {
        if (buf.isNotEmpty) buf.write(' ');
        buf.write(clean.substring(i, i + 3));
      }
      return buf.toString();
    }
    return clean;
  }

  @override
  Future<BackendResult<HostIdentity>> getHostIdentity() async {
    try {
      final rawId = await bind.mainGetMyId();
      final otp = await bind.mainGetTemporaryPassword();
      // Keep rendezvous service running even when incoming control is paused.
      final stopped = await mainGetBoolOption(kOptionStopService);
      if (stopped) {
        await bind.mainSetOption(key: kOptionStopService, value: '');
      }
      final allowRaw = await bind.mainGetOption(key: 'solunar-allow-control');
      final allowControl = allowRaw != 'N';
      return BackendResult.ok(
        HostIdentity(
          deviceId: _formatId(rawId),
          oneTimePassword: otp,
          allowControl: allowControl,
        ),
      );
    } catch (e) {
      return BackendResult.error('读取本机身份失败: $e');
    }
  }

  @override
  Future<BackendResult<String>> regenerateDeviceId() async {
    try {
      final oldId = (await bind.mainGetMyId()).trim();
      await bind.mainChangeId(newId: '__SOLUNAR_REGENERATE_ID__');
      String nextId = oldId;
      for (int i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final cur = (await bind.mainGetMyId()).trim();
        if (cur.isNotEmpty && cur != oldId) {
          nextId = cur;
          break;
        }
      }
      await bind.mainCheckConnectStatus();
      return BackendResult.ok(_formatId(nextId));
    } catch (e) {
      return BackendResult.error('重新生成本机 ID 失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> setAllowControl(bool enabled) async {
    try {
      await bind.mainSetOption(
        key: 'solunar-allow-control',
        value: enabled ? 'Y' : 'N',
      );
      await bind.mainSetOption(key: kOptionStopService, value: '');
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('切换被控状态失败: $e');
    }
  }

  @override
  Future<BackendResult<String>> refreshOneTimePassword({
    required int length,
    required bool numericOnly,
  }) async {
    try {
      await bind.mainSetOption(
        key: 'temporary-password-length',
        value: length.toString(),
      );
      await bind.mainSetOption(
        key: kOptionAllowNumericOneTimePassword,
        value: numericOnly ? 'Y' : '',
      );
      await bind.mainUpdateTemporaryPassword();
      final updated = await bind.mainGetTemporaryPassword();
      return BackendResult.ok(updated);
    } catch (e) {
      return BackendResult.error('刷新一次性密码失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> setPermanentPassword(String password) async {
    try {
      final ok =
          await bind.mainSetPermanentPasswordWithResult(password: password);
      if (!ok) {
        return const BackendResult.error('保存固定密码失败');
      }
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('设置固定密码失败: $e');
    }
  }

  // Storage-layer routing is centralized in SettingsRegistry (settings_registry.dart).

  static String _normalizeProfile(String raw) {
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

  @override
  Future<BackendResult<void>> applyNetworkConfig(
    NetworkConfigPayload config,
  ) async {
    try {
      await bind.mainSetOption(
        key: 'solunar-net-profile',
        value: _normalizeProfile(config.activeModuleId),
      );
      await bind.mainSetOption(
        key: 'solunar-auto-mode',
        value: config.autoMode ? 'Y' : 'N',
      );

      // Atomically update all server, key, and transport options in one IPC
      // round-trip so RendezvousMediator restarts ONCE with the new server AND
      // new public key together (never racing old key against new server).
      final rawOpts = await bind.mainGetOptions();
      final Map<String, String> opts = {};
      if (rawOpts.trim().isNotEmpty) {
        final decoded = jsonDecode(rawOpts);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            if (entry.key is String && entry.value != null) {
              opts[entry.key as String] = entry.value.toString();
            }
          }
        }
      }

      void setOrRemove(String k, String v) {
        final trimmed = v.trim();
        if (trimmed.isEmpty) {
          opts.remove(k);
        } else {
          opts[k] = trimmed;
        }
      }

      opts.remove('solunar-net-kernel-info');
      opts.remove('solunar-net-kernels');
      opts['solunar-net-profile'] = _normalizeProfile(config.activeModuleId);
      opts['solunar-auto-mode'] = config.autoMode ? 'Y' : 'N';
      setOrRemove('custom-rendezvous-server', config.idServer);
      setOrRemove('relay-server', config.relayServer);
      setOrRemove('api-server', config.apiServer);
      setOrRemove('key', config.publicKey);
      setOrRemove('relay-key', config.relayKey);
      setOrRemove(kOptionAllowWebSocket, config.useWebSocket ? 'Y' : '');
      setOrRemove(
        kOptionAllowInsecureTLSFallback,
        config.insecureTls ? 'Y' : '',
      );
      setOrRemove(kOptionDisableUdp, config.disableUdp ? 'Y' : '');

      await bind.mainSetOptions(json: jsonEncode(opts));

      await bind.mainSetSocks(
        proxy: config.proxyAddr.trim(),
        username: '',
        password: '',
      );

      await bind.mainSetLocalOption(
        key: kOptionEnableUdpPunch,
        value: config.disableUdp ? 'N' : 'Y',
      );
      if (config.autoMode) {
        await bind.mainSetLocalOption(
          key: kOptionEnableTcpPunch,
          value: 'Y',
        );
      }
      await bind.mainCheckConnectStatus();
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('应用网络配置失败: $e');
    }
  }

  /// Read live net-kernel status JSON from Rust `src/net_kernel.rs`.
  Future<Map<String, dynamic>> getNetKernelInfo() async {
    try {
      final raw = await bind.mainGetOption(key: 'solunar-net-kernel-info');
      if (raw.isNotEmpty) {
        return jsonDecode(raw) as Map<String, dynamic>;
      }
    } catch (_) {}
    return const {
      'mode': 'builtin',
      'name': 'solunar-pulse',
      'version': '',
      'abi_version': 4,
      'protocol_version': 1,
      'path': '',
      'error': '',
    };
  }

  /// Hot-reload external `libsolunar_net` plugin (empty path resets to builtin).
  @override
  Future<BackendResult<Map<String, dynamic>>> reloadNetPlugin(
    String pluginPath,
  ) async {
    try {
      await bind.mainSetOption(
        key: 'solunar-net-plugin-path',
        value: pluginPath.trim(),
      );
      final info = await getNetKernelInfo();
      final err = (info['error'] ?? '').toString();
      if (err.isNotEmpty) {
        return BackendResult.error(err);
      }
      return BackendResult.ok(info);
    } catch (e) {
      return BackendResult.error('加载网络内核插件失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> preparePeerConnection({
    required String peerId,
    required String password,
    bool rememberPassword = true,
  }) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return BackendResult.error(st('请输入有效的远程设备 ID'));
    }
    try {
      if (password.isNotEmpty) {
        await bind.mainSetPeerOption(
          id: cleanId,
          key: 'solunar-remember-password',
          value: rememberPassword ? 'Y' : 'N',
        );
      }
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error(st('准备远程连接失败: {err}', {'err': '$e'}));
    }
  }

  @override
  Future<BackendResult<VideoFrameSurface>> connectRemoteDesktop({
    required String peerId,
    required String password,
    bool rememberPassword = true,
    String mode = 'control',
  }) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return BackendResult.error(st('请输入有效的远程设备 ID'));
    }
    try {
      if (password.isNotEmpty) {
        await bind.mainSetPeerOption(
          id: cleanId,
          key: 'solunar-remember-password',
          value: rememberPassword ? 'Y' : 'N',
        );
      }
      final pwArg = password.isEmpty ? null : password;
      switch (mode) {
        case 'file':
          await rustDeskWinManager.newFileTransfer(
            cleanId,
            password: pwArg,
          );
          break;
        case 'terminal':
          await rustDeskWinManager.newTerminal(
            cleanId,
            password: pwArg,
          );
          break;
        case 'camera':
          await rustDeskWinManager.newViewCamera(
            cleanId,
            password: pwArg,
          );
          break;
        default:
          await rustDeskWinManager.newRemoteDesktop(
            cleanId,
            password: pwArg,
          );
          break;
      }
      return const BackendResult.ok(VideoFrameSurface());
    } catch (e) {
      return BackendResult.error(st('发起远程连接失败: {err}', {'err': '$e'}));
    }
  }

  @override
  Future<BackendResult<void>> sendWakeOnLan(String peerId) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return BackendResult.error(st('无效的设备 ID'));
    }
    try {
      await bind.mainWol(id: cleanId);
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error(st('发送局域网唤醒包失败: {err}', {'err': '$e'}));
    }
  }

  @override
  bool isAutoStartDaemonInstalled() {
    try {
      return bind.mainIsInstalledDaemon(prompt: false);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<BackendResult<void>> setAutoStartDaemon(bool enable) async {
    try {
      if (enable) {
        if (Platform.isWindows && !bind.mainIsInstalled()) {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainGotoInstall();
          return const BackendResult.ok();
        }
        if (Platform.isMacOS) {
          bind.mainIsInstalledDaemon(prompt: true);
          return const BackendResult.ok();
        }
        await start_service(true);
      } else {
        await start_service(false);
      }
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('切换开机自启服务失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> restartBackendService() async {
    try {
      await start_service(true);
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('重启后台服务失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> openLocalLogDirectory() async {
    try {
      String? dir;
      if (Platform.isMacOS) {
        final home = Platform.environment['HOME'] ?? '';
        if (home.isNotEmpty) {
          dir = '$home/Library/Logs/SolunarDesk';
        }
      } else if (Platform.isWindows) {
        final appData = Platform.environment['APPDATA'] ?? '';
        final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
        final candidates = [
          if (appData.isNotEmpty) '$appData\\SolunarDesk\\log',
          if (localAppData.isNotEmpty) '$localAppData\\SolunarDesk\\log',
          if (appData.isNotEmpty) '$appData\\SolunarDesk',
        ];
        for (final c in candidates) {
          if (Directory(c).existsSync()) {
            dir = c;
            break;
          }
        }
        dir ??= candidates.isNotEmpty ? candidates.first : null;
      } else if (Platform.isLinux) {
        final home = Platform.environment['HOME'] ?? '';
        final candidates = [
          if (home.isNotEmpty) '$home/.local/share/logs/SolunarDesk',
          if (home.isNotEmpty) '$home/.config/solunardesk',
        ];
        for (final c in candidates) {
          if (Directory(c).existsSync()) {
            dir = c;
            break;
          }
        }
        dir ??= candidates.isNotEmpty ? candidates.first : null;
      }
      if (dir == null || dir.isEmpty) {
        return const BackendResult.error('未找到本地日志目录');
      }
      final directory = Directory(dir);
      if (!directory.existsSync()) {
        directory.createSync(recursive: true);
      }
      if (Platform.isMacOS) {
        await Process.run('open', [dir]);
      } else if (Platform.isWindows) {
        await Process.run('explorer', [dir]);
      } else {
        await Process.run('xdg-open', [dir]);
      }
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('打开日志目录失败: $e');
    }
  }

  @override
  Future<bool> peerHasSavedPassword(String peerId) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) return false;
    try {
      return await bind.mainPeerHasPassword(id: cleanId);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<BackendResult<void>> forgetPeerPassword(String peerId) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return BackendResult.error(st('无效的设备 ID'));
    }
    try {
      await bind.mainForgetPassword(id: cleanId);
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error(st('清除已保存密码失败: {err}', {'err': '$e'}));
    }
  }

  @override
  Future<BackendResult<void>> removeRecentPeer(String peerId) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return BackendResult.error(st('无效的设备 ID'));
    }
    try {
      await bind.mainRemovePeer(id: cleanId);
      await bind.mainLoadRecentPeers();
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error(st('移除最近记录失败: {err}', {'err': '$e'}));
    }
  }

  @override
  Future<BackendResult<void>> syncSetting(String key, Object value) async {
    try {
      final strVal = value is bool ? (value ? 'Y' : '') : value.toString();
      if (key == 'solunar-theme-mode') {
        await bind.mainSetOption(key: key, value: strVal);
        await bind.mainSetLocalOption(key: 'theme', value: strVal);
        try {
          bind.mainChangeTheme(dark: strVal);
        } catch (_) {}
        return const BackendResult.ok();
      }
      if (key == 'local-kb-layout-type') {
        await bind.setLocalKbLayoutType(kbLayoutType: strVal);
        return const BackendResult.ok();
      }
      switch (SettingsRegistry.layerFor(key)) {
        case SettingStorageLayer.dualL1AndL3:
          await bind.mainSetUserDefaultOption(key: key, value: strVal);
          await bind.mainSetOption(key: key, value: strVal);
          break;
        case SettingStorageLayer.userDefaultL3:
          await bind.mainSetUserDefaultOption(key: key, value: strVal);
          break;
        case SettingStorageLayer.localL2:
          await bind.mainSetLocalOption(key: key, value: strVal);
          break;
        case SettingStorageLayer.serviceL1:
          await bind.mainSetOption(key: key, value: strVal);
          break;
      }
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('同步设置失败: $e');
    }
  }

  @override
  Future<String?> readSetting(String key) async {
    try {
      if (key == 'local-kb-layout-type') {
        return bind.getLocalKbLayoutType();
      }
      switch (SettingsRegistry.layerFor(key)) {
        case SettingStorageLayer.dualL1AndL3:
          final v = bind.mainGetUserDefaultOption(key: key);
          if (v.isNotEmpty) return v;
          return await bind.mainGetOption(key: key);
        case SettingStorageLayer.userDefaultL3:
          return bind.mainGetUserDefaultOption(key: key);
        case SettingStorageLayer.localL2:
          return bind.mainGetLocalOption(key: key);
        case SettingStorageLayer.serviceL1:
          return await bind.mainGetOption(key: key);
      }
    } catch (_) {
      return null;
    }
  }

  @override
  Future<BackendResult<int>> applyStreamDefaultsToAllPeers(
    Map<String, String> peerOptions,
  ) async {
    try {
      await bind.mainLoadRecentPeers();
      await bind.mainLoadFavPeers();
      final Set<String> peerIds = {};
      for (final p in gFFI.recentPeersModel.peers) {
        if (p.id.isNotEmpty) peerIds.add(p.id);
      }
      for (final p in gFFI.favoritePeersModel.peers) {
        if (p.id.isNotEmpty) peerIds.add(p.id);
      }
      for (final id in peerIds) {
        for (final entry in peerOptions.entries) {
          await bind.mainSetPeerOption(
            id: id,
            key: entry.key,
            value: entry.value,
          );
        }
      }
      return BackendResult.ok(peerIds.length);
    } catch (e) {
      return BackendResult.error('应用到已保存设备失败: $e');
    }
  }

  @override
  Future<LiveRuntimeSnapshot?> fetchLiveSnapshot() async {
    try {
      final idServer =
          await bind.mainGetOption(key: 'custom-rendezvous-server');
      final relayServer = await bind.mainGetOption(key: 'relay-server');
      final apiServer = await bind.mainGetOption(key: 'api-server');
      final publicKey = await bind.mainGetOption(key: 'key');
      final relayKey = await bind.mainGetOption(key: 'relay-key');
      final autoRaw = await bind.mainGetOption(key: 'solunar-auto-mode');
      final kernelInfo = await getNetKernelInfo();
      final mode = (kernelInfo['mode'] ?? 'builtin').toString();
      final profile = (kernelInfo['profile'] ??
              await bind.mainGetOption(key: 'solunar-net-profile'))
          .toString();
      final name = (kernelInfo['name'] ?? 'solunar-pulse').toString();
      final ver = (kernelInfo['version'] ?? '').toString().trim();
      final sha = (kernelInfo['sha256'] ?? '').toString();
      final shortSha = sha.length >= 12 ? ' · sha256:${sha.substring(0, 12)}' : '';
      final verSuffix = ver.isNotEmpty ? ' v$ver' : '';
      final kernelLabel = mode == 'plugin'
          ? '${st('外部插件 {name}', {'name': '$name$verSuffix'})}$shortSha'
          : (profile == 'rustdesk-native'
              ? st('原版 RustDesk 内核')
              : st('内置内核 {name}', {'name': '$name$verSuffix'}));

      await bind.mainLoadRecentPeers();
      await bind.mainLoadFavPeers();

      final Set<String> allPeerIds = {};
      for (final p in gFFI.recentPeersModel.peers) {
        if (p.id.isNotEmpty) allPeerIds.add(p.id);
      }
      for (final p in gFFI.favoritePeersModel.peers) {
        if (p.id.isNotEmpty) allPeerIds.add(p.id);
      }
      final now = DateTime.now();
      _sharedPeerIds = allPeerIds;
      final connectStatus = gFFI.serverModel.connectStatus;
      final isReady = connectStatus == 1;
      final becameReady = isReady && _lastConnectStatus != 1;
      _lastConnectStatus = connectStatus;
      final directIpIds = allPeerIds
          .where((id) => id.contains('.') || id.contains(':'))
          .toList(growable: false);
      final queryIds = isReady
          ? allPeerIds.toList(growable: false)
          : directIpIds;
      final queryIdSet = queryIds.toSet();
      final idsChanged = queryIdSet.length != _lastQueriedPeerIds.length ||
          !queryIdSet.containsAll(_lastQueriedPeerIds);
      if (_isWindowForeground &&
          queryIds.isNotEmpty &&
          (becameReady ||
              idsChanged ||
              _forceOnlineQueryOnce ||
              now.difference(_lastOnlineQuery) >= _foregroundOnlinePollInterval)) {
        _lastOnlineQuery = now;
        _lastQueriedPeerIds = queryIdSet;
        _forceOnlineQueryOnce = false;
        try {
          bind.queryOnlines(ids: queryIds);
        } catch (_) {}
      }
      if (now.difference(_lastLanDiscover) >= const Duration(seconds: 60)) {
        _lastLanDiscover = now;
        final lanDiscoveryRaw = await bind.mainGetOption(key: 'enable-lan-discovery');
        if (lanDiscoveryRaw != 'N') {
          try {
            bind.mainDiscover().catchError((_) {});
          } catch (_) {}
        }
      }

      final Map<String, LivePeerRecord> merged = {};
      final Map<String, bool> savedPwCache = {};
      Future<bool> checkSavedPw(String rawId) async {
        if (savedPwCache.containsKey(rawId)) return savedPwCache[rawId]!;
        bool has = false;
        try {
          has = await bind.mainPeerHasPassword(id: rawId);
        } catch (_) {}
        savedPwCache[rawId] = has;
        return has;
      }

      final Set<String> lanOnlineIds = {
        for (final p in gFFI.lanPeersModel.peers)
          if (p.id.isNotEmpty) p.id,
      };

      for (final p in gFFI.recentPeersModel.peers) {
        final formattedId = _formatId(p.id);
        final displayName =
            p.hostname.isNotEmpty ? p.hostname : formattedId;
        final hasSaved = await checkSavedPw(p.id);
        merged[p.id] = LivePeerRecord(
          id: formattedId,
          name: displayName,
          os: p.platform.isNotEmpty ? p.platform : 'Desktop',
          online: p.online || lanOnlineIds.contains(p.id),
          isRecent: true,
          isFavorite: false,
          hasSavedPassword: hasSaved,
        );
      }
      for (final p in gFFI.favoritePeersModel.peers) {
        final formattedId = _formatId(p.id);
        final displayName =
            p.hostname.isNotEmpty ? p.hostname : formattedId;
        final existing = merged[p.id];
        final hasSaved = await checkSavedPw(p.id);
        merged[p.id] = LivePeerRecord(
          id: formattedId,
          name: displayName,
          os: p.platform.isNotEmpty ? p.platform : (existing?.os ?? 'Desktop'),
          online: p.online ||
              lanOnlineIds.contains(p.id) ||
              (existing?.online ?? false),
          isRecent: existing?.isRecent ?? false,
          isFavorite: true,
          hasSavedPassword: hasSaved,
        );
      }

      return LiveRuntimeSnapshot(
        connectStatus: gFFI.serverModel.connectStatus,
        idServer: idServer,
        relayServer: relayServer,
        apiServer: apiServer,
        publicKey: publicKey,
        relayKey: relayKey,
        autoMode: autoRaw == 'Y',
        kernelLabel: kernelLabel,
        peers: merged.values.toList(),
        systemNotice: _detectSystemNotice(),
      );
    } catch (_) {
      return null;
    }
  }

  SystemNotice? _detectSystemNotice() {
    try {
      final isOutgoingOnly = bind.isOutgoingOnly();
      if (isWindows && !bind.isDisableInstallation()) {
        if (!bind.mainIsInstalled()) {
          return const SystemNotice(
            kind: SystemNoticeKind.winInstallPortable,
            title: '便携模式运行中',
            subtitle: '安装到 SolunarDesk 后支持开机自启、UAC 与锁屏被控',
            actionLabel: '一键安装',
            dismissible: true,
          );
        }
        if (!isOutgoingOnly &&
            !mainGetBoolOptionSync(kOptionStopService) &&
            !bind.mainIsInstalledDaemon(prompt: false)) {
          return const SystemNotice(
            kind: SystemNoticeKind.winInstallDaemon,
            title: '后台服务未安装',
            subtitle: '安装 SolunarDesk 服务以启用系统级被控',
            actionLabel: '安装服务',
            dismissible: false,
          );
        }
        if (bind.mainIsInstalledLowerVersion()) {
          return const SystemNotice(
            kind: SystemNoticeKind.winUpgradeInstalled,
            title: '检测到更高便携版本',
            subtitle: '已安装版本低于当前程序，可一键覆盖升级',
            actionLabel: '升级安装',
            dismissible: true,
          );
        }
      } else if (isMacOS) {
        if (!(isOutgoingOnly || bind.mainIsCanScreenRecording(prompt: false))) {
          return const SystemNotice(
            kind: SystemNoticeKind.macScreenRecording,
            title: '需要屏幕录制权限',
            subtitle: '授予「屏幕录制」权限后才能被远端查看桌面',
            actionLabel: '去授权',
            stepLabel: '1/3',
            dismissible: false,
          );
        }
        if (!isOutgoingOnly && !bind.mainIsProcessTrusted(prompt: false)) {
          return const SystemNotice(
            kind: SystemNoticeKind.macAccessibility,
            title: '需要辅助功能权限',
            subtitle: '授予「辅助功能」权限后才能响应远端键鼠控制',
            actionLabel: '去授权',
            stepLabel: '2/3',
            dismissible: false,
          );
        }
        if (!bind.mainIsCanInputMonitoring(prompt: false)) {
          return const SystemNotice(
            kind: SystemNoticeKind.macInputMonitoring,
            title: '需要输入监控权限',
            subtitle: '授予「输入监控」权限以启用快捷键与输入转发',
            actionLabel: '去授权',
            stepLabel: '3/3',
            dismissible: false,
          );
        }
        if (!isOutgoingOnly &&
            !mainGetBoolOptionSync(kOptionStopService) &&
            bind.mainIsInstalled() &&
            !bind.mainIsInstalledDaemon(prompt: false)) {
          return const SystemNotice(
            kind: SystemNoticeKind.macInstallDaemon,
            title: '后台服务未就绪',
            subtitle: '安装 SolunarDesk 守护服务以支持开机自启',
            actionLabel: '安装服务',
            dismissible: true,
          );
        }
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<BackendResult<void>> performSystemNoticeAction(
    SystemNoticeKind kind,
  ) async {
    try {
      switch (kind) {
        case SystemNoticeKind.macScreenRecording:
          bind.mainIsCanScreenRecording(prompt: true);
          await launchUrl(Uri.parse(
            'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture',
          ));
          break;
        case SystemNoticeKind.macAccessibility:
          bind.mainIsProcessTrusted(prompt: true);
          await launchUrl(Uri.parse(
            'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility',
          ));
          break;
        case SystemNoticeKind.macInputMonitoring:
          bind.mainIsCanInputMonitoring(prompt: true);
          await launchUrl(Uri.parse(
            'x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent',
          ));
          break;
        case SystemNoticeKind.macInstallDaemon:
          bind.mainIsInstalledDaemon(prompt: true);
          break;
        case SystemNoticeKind.winInstallPortable:
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainGotoInstall();
          break;
        case SystemNoticeKind.winInstallDaemon:
          await rustDeskWinManager.closeAllSubWindows();
          await start_service(true);
          break;
        case SystemNoticeKind.winUpgradeInstalled:
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainUpdateMe();
          break;
      }
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('执行引导操作失败: $e');
    }
  }

  static const String _githubLatestReleaseApi =
      'https://api.github.com/repos/ChuaKhunngan/SolunarDesk/releases/latest';
  static const String _githubReleasesFallbackUrl =
      'https://github.com/ChuaKhunngan/SolunarDesk/releases';

  static List<int> _parseSemver(String raw) {
    final clean = raw.trim().replaceFirst(RegExp(r'^[vV]'), '').split('-').first;
    final parts = clean.split('.');
    return List<int>.generate(
      3,
      (i) => i < parts.length ? (int.tryParse(parts[i]) ?? 0) : 0,
    );
  }

  static bool _isNewerVersion(String latest, String current) {
    final a = _parseSemver(latest);
    final b = _parseSemver(current);
    for (int i = 0; i < 3; i++) {
      if (a[i] > b[i]) return true;
      if (a[i] < b[i]) return false;
    }
    return false;
  }

  static bool _detectMsixPackaged() {
    if (!Platform.isWindows) return false;
    final exe = Platform.resolvedExecutable;
    if (exe.toLowerCase().contains('\\windowsapps\\')) return true;
    final dir = File(exe).parent.path;
    return File('$dir\\AppxManifest.xml').existsSync();
  }

  @override
  bool get isMsixPackaged => _detectMsixPackaged();

  @override
  Future<BackendResult<UpdateReleaseInfo?>> checkForUpdates({
    required String currentVersion,
  }) async {
    if (isMsixPackaged) {
      return const BackendResult.ok(null);
    }
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(Uri.parse(_githubLatestReleaseApi));
      req.headers.set(HttpHeaders.userAgentHeader, 'SolunarDesk/$currentVersion');
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode == 404) {
        // Repo has no published Release yet — treat cleanly as up to date.
        return const BackendResult.ok(null);
      }
      if (res.statusCode != 200) {
        return BackendResult.error(
            st('检查更新失败 (HTTP {code})', {'code': '${res.statusCode}'}));
      }
      final body = await res.transform(utf8.decoder).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final tagName = (json['tag_name'] ?? '').toString().trim();
      if (tagName.isEmpty) return const BackendResult.ok(null);
      if (!_isNewerVersion(tagName, currentVersion)) {
        return const BackendResult.ok(null);
      }
      final htmlUrl = (json['html_url'] ?? '').toString().trim();
      final safeUrl = htmlUrl.startsWith('https://github.com/ChuaKhunngan/SolunarDesk')
          ? htmlUrl
          : _githubReleasesFallbackUrl;
      final notes = (json['body'] ?? '').toString().trim();
      final publishedAt = (json['published_at'] ?? '').toString().trim();

      String downloadUrl = '';
      String assetName = '';
      int assetSize = 0;
      final assets = json['assets'];
      if (assets is List) {
        Map<String, dynamic>? bestAsset;
        int bestScore = -1;
        for (final item in assets) {
          if (item is! Map) continue;
          final name = (item['name'] ?? '').toString();
          final lower = name.toLowerCase();
          final url = (item['browser_download_url'] ?? '').toString();
          if (url.isEmpty || lower.endsWith('.sha256') || lower.endsWith('.sig')) {
            continue;
          }
          int score = -1;
          if (Platform.isMacOS) {
            if (lower.endsWith('.dmg')) {
              score = lower.contains('aarch64') || lower.contains('arm64') ? 100 : 85;
            } else if (lower.endsWith('.zip') &&
                (lower.contains('mac') ||
                    lower.contains('darwin') ||
                    lower.contains('aarch64') ||
                    lower.contains('arm64'))) {
              score = lower.contains('aarch64') || lower.contains('arm64') ? 95 : 80;
            } else if (lower.endsWith('.pkg')) {
              score = 70;
            }
          } else if (Platform.isWindows) {
            bool isInstalledWin = false;
            try {
              isInstalledWin = bind.mainIsInstalled();
            } catch (_) {}
            if (lower.contains('linux') ||
                lower.contains('musl') ||
                lower.contains('macos') ||
                lower.contains('darwin') ||
                lower.contains('server') ||
                lower.endsWith('.msix')) {
              score = -1;
            } else if (isInstalledWin) {
              // Installed Windows builds prefer the one-click installer (.exe),
              // falling back to .zip (elevated robocopy) or .msi.
              if (lower.endsWith('.exe')) {
                score = lower.contains('x86_64') || lower.contains('x64') ? 100 : 85;
              } else if (lower.endsWith('.zip') && lower.contains('win')) {
                score = lower.contains('x86_64') || lower.contains('x64') ? 95 : 85;
              } else if (lower.endsWith('.msi')) {
                score = 92;
              } else if (lower.endsWith('.zip') &&
                  (lower.contains('x64') || lower.contains('x86_64'))) {
                score = 75;
              }
            } else {
              // Portable Windows builds prefer the portable .zip so in-place
              // replacement preserves portable mode instead of forcing install.
              if (lower.endsWith('.zip') && lower.contains('win')) {
                score = lower.contains('x86_64') || lower.contains('x64') ? 100 : 90;
              } else if (lower.endsWith('.zip') &&
                  (lower.contains('x64') || lower.contains('x86_64'))) {
                score = 80;
              } else if (lower.endsWith('.exe')) {
                score = lower.contains('x86_64') || lower.contains('x64') ? 60 : 50;
              } else if (lower.endsWith('.msi')) {
                score = 45;
              }
            }
          }
          if (score > bestScore) {
            bestScore = score;
            bestAsset = Map<String, dynamic>.from(item);
          }
        }
        if (bestAsset != null) {
          downloadUrl = (bestAsset['browser_download_url'] ?? '').toString();
          assetName = (bestAsset['name'] ?? '').toString();
          assetSize = (bestAsset['size'] as num?)?.toInt() ?? 0;
        }
      }

      return BackendResult.ok(
        UpdateReleaseInfo(
          tagName: tagName,
          version: tagName.replaceFirst(RegExp(r'^[vV]'), ''),
          notes: notes.isEmpty ? st('点击下方按钮下载并安装最新版本的 SolunarDesk。') : notes,
          releaseUrl: safeUrl,
          publishedAt: publishedAt,
          downloadUrl: downloadUrl,
          assetName: assetName,
          assetSize: assetSize,
        ),
      );
    } catch (e) {
      return BackendResult.error(st('连接 GitHub Releases 失败: {err}', {'err': '$e'}));
    } finally {
      client.close(force: true);
    }
  }

  static String _shQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

  static String _psQuote(String s) => "'${s.replaceAll("'", "''")}'";

  static String? _currentMacAppBundlePath() {
    var dir = File(Platform.resolvedExecutable).parent;
    for (int i = 0; i < 6; i++) {
      if (dir.path.toLowerCase().endsWith('.app')) {
        return dir.path;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  @override
  Future<BackendResult<String>> downloadAndInstallUpdate(
    UpdateReleaseInfo info, {
    void Function(double progress, int receivedBytes, int totalBytes)? onProgress,
  }) async {
    if (isMsixPackaged) {
      return BackendResult.error(
          st('当前为 Microsoft Store 版本，请通过 Microsoft Store 更新'));
    }
    if (!info.hasDirectDownload) {
      return BackendResult.error(st('未找到适用于当前系统的安装包'));
    }
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);
    try {
      final safeName = info.assetName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final safeTag = info.tagName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final targetPath =
          '${Directory.systemTemp.path}${Platform.pathSeparator}SolunarDesk_${safeTag}_$safeName';
      final file = File(targetPath);
      if (await file.exists()) {
        await file.delete();
      }
      final req = await client.getUrl(Uri.parse(info.downloadUrl));
      req.headers.set(HttpHeaders.userAgentHeader, 'SolunarDesk/updater');
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return BackendResult.error(
            st('下载失败 (HTTP {code})', {'code': '${res.statusCode}'}));
      }
      final totalBytes =
          res.contentLength > 0 ? res.contentLength : info.assetSize;
      int received = 0;
      final sink = file.openWrite();
      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        if (onProgress != null && totalBytes > 0) {
          onProgress((received / totalBytes).clamp(0.0, 1.0), received, totalBytes);
        }
      }
      await sink.flush();
      await sink.close();

      final actualSize = await file.length();
      if (actualSize < 1024 * 256 ||
          (info.assetSize > 0 && actualSize != info.assetSize)) {
        return BackendResult.error(st('安装包校验失败，文件不完整'));
      }

      if (Platform.isMacOS) {
        final lowerPath = targetPath.toLowerCase();
        if (lowerPath.endsWith('.zip') || lowerPath.endsWith('.dmg')) {
          final extractDir =
              '${Directory.systemTemp.path}/SolunarDesk_update_$safeTag';
          final dir = Directory(extractDir);
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
          await dir.create(recursive: true);

          String? newAppPath;
          if (lowerPath.endsWith('.zip')) {
            final unzip =
                await Process.run('ditto', ['-xk', targetPath, extractDir]);
            if (unzip.exitCode != 0) {
              return BackendResult.error(
                  st('解压更新包失败: {err}', {'err': '${unzip.stderr}'}));
            }
            // Prefer top-level .app first so nested helper bundles are never matched.
            await for (final entity
                in dir.list(recursive: false, followLinks: false)) {
              if (entity is Directory &&
                  entity.path.toLowerCase().endsWith('.app')) {
                newAppPath = entity.path;
                break;
              }
            }
            if (newAppPath == null) {
              final candidates = <String>[];
              await for (final entity
                  in dir.list(recursive: true, followLinks: false)) {
                if (entity is Directory &&
                    entity.path.toLowerCase().endsWith('.app')) {
                  candidates.add(entity.path);
                }
              }
              candidates.sort((a, b) => a.length.compareTo(b.length));
              if (candidates.isNotEmpty) newAppPath = candidates.first;
            }
          } else {
            // Auto-mount .dmg, copy .app out to temp, and detach cleanly.
            final mountPoint =
                '${Directory.systemTemp.path}/SolunarDesk_dmg_$safeTag';
            final mountDir = Directory(mountPoint);
            if (await mountDir.exists()) {
              await mountDir.delete(recursive: true);
            }
            await mountDir.create(recursive: true);
            final attach = await Process.run('hdiutil', [
              'attach',
              '-nobrowse',
              '-readonly',
              '-mountpoint',
              mountPoint,
              targetPath,
            ]);
            if (attach.exitCode != 0) {
              return BackendResult.error(
                  st('挂载磁盘映像失败: {err}', {'err': '${attach.stderr}'}));
            }
            try {
              String? mountedApp;
              await for (final entity
                  in mountDir.list(recursive: false, followLinks: false)) {
                if (entity is Directory &&
                    entity.path.toLowerCase().endsWith('.app')) {
                  mountedApp = entity.path;
                  break;
                }
              }
              if (mountedApp != null) {
                final copiedApp =
                    '$extractDir/${mountedApp.split('/').last}';
                final cp =
                    await Process.run('ditto', [mountedApp, copiedApp]);
                if (cp.exitCode == 0) {
                  newAppPath = copiedApp;
                }
              }
            } finally {
              await Process.run('hdiutil', ['detach', mountPoint, '-force']);
              try {
                if (await mountDir.exists()) {
                  await mountDir.delete(recursive: true);
                }
              } catch (_) {}
            }
          }

          if (newAppPath == null) {
            await Process.start('open', [extractDir],
                mode: ProcessStartMode.detached);
            return BackendResult.ok(extractDir);
          }
          await Process.run('xattr', ['-dr', 'com.apple.quarantine', newAppPath]);

          var currentAppPath = _currentMacAppBundlePath();
          if (currentAppPath == null) {
            // Dev / non-bundle run: reveal extracted .app cleanly without killing dev process.
            await Process.start('open', ['-R', newAppPath],
                mode: ProcessStartMode.detached);
            return BackendResult.ok(newAppPath);
          }
          // If launched from App Translocation or a read-only mounted DMG volume,
          // install directly into /Applications/SolunarDesk.app instead of failing.
          if (currentAppPath.contains('/AppTranslocation/') ||
              currentAppPath.startsWith('/Volumes/')) {
            currentAppPath = '/Applications/SolunarDesk.app';
          }

          final installHelperPath =
              '${Directory.systemTemp.path}/SolunarDesk_install_$safeTag.sh';
          final scriptPath =
              '${Directory.systemTemp.path}/SolunarDesk_apply_$safeTag.sh';
          final targetParent = Directory(currentAppPath).parent.path;
          final logPath = '${Directory.systemTemp.path}/SolunarDesk_update.log';

          // Standalone atomic replacement helper (can run directly or via osascript with admin privileges).
          final installHelper = '''#!/bin/sh
set -e
TARGET_APP=${_shQuote(currentAppPath)}
NEW_APP=${_shQuote(newAppPath)}
STAGING_APP="\${TARGET_APP}.solunar_new"
BACKUP_APP="\${TARGET_APP}.solunar_old"

rm -rf "\$STAGING_APP" "\$BACKUP_APP"
ditto "\$NEW_APP" "\$STAGING_APP"
xattr -dr com.apple.quarantine "\$STAGING_APP" 2>/dev/null || true

# Stop lingering helper processes (--tray / --server) launched from the old bundle.
pkill -f "\$TARGET_APP/Contents/MacOS/" 2>/dev/null || true
sleep 0.5

if [ -e "\$TARGET_APP" ]; then
  mv "\$TARGET_APP" "\$BACKUP_APP"
fi
if mv "\$STAGING_APP" "\$TARGET_APP"; then
  rm -rf "\$BACKUP_APP" 2>/dev/null || true
else
  [ -e "\$BACKUP_APP" ] && mv "\$BACKUP_APP" "\$TARGET_APP" 2>/dev/null || true
  rm -rf "\$STAGING_APP" 2>/dev/null || true
  exit 1
fi
''';
          await File(installHelperPath).writeAsString(installHelper);
          await Process.run('chmod', ['+x', installHelperPath]);

          final script = '''#!/bin/sh
LOG_FILE=${_shQuote(logPath)}
exec >"\$LOG_FILE" 2>&1
echo "[SolunarDesk updater] start \$(date)"
OLD_PID=$pid
TARGET_APP=${_shQuote(currentAppPath)}
TARGET_DIR=${_shQuote(targetParent)}
NEW_APP=${_shQuote(newAppPath)}
EXTRACT_DIR=${_shQuote(extractDir)}
ZIP_FILE=${_shQuote(targetPath)}
INSTALL_HELPER=${_shQuote(installHelperPath)}

i=0
while kill -0 "\$OLD_PID" 2>/dev/null && [ "\$i" -lt 40 ]; do
  sleep 0.5
  i=\$((i + 1))
done

REPLACED=0
if [ -w "\$TARGET_DIR" ] && ( [ ! -e "\$TARGET_APP" ] || [ -w "\$TARGET_APP" ] ); then
  echo "[SolunarDesk updater] running direct atomic replace -> \$TARGET_APP"
  if /bin/sh "\$INSTALL_HELPER"; then
    REPLACED=1
  fi
fi

if [ "\$REPLACED" -ne 1 ]; then
  echo "[SolunarDesk updater] direct replace unavailable or failed, requesting administrator privileges"
  if /usr/bin/osascript -e 'on run argv' -e 'do shell script ("/bin/sh " & quoted form of (item 1 of argv)) with administrator privileges' -e 'end run' -- "\$INSTALL_HELPER"; then
    REPLACED=1
  fi
fi

if [ "\$REPLACED" -eq 1 ] && [ -d "\$TARGET_APP" ]; then
  echo "[SolunarDesk updater] replace succeeded, relaunching \$TARGET_APP"
  open -n "\$TARGET_APP"
  rm -rf "\$EXTRACT_DIR" "\$ZIP_FILE" "\$INSTALL_HELPER" "\$0" 2>/dev/null || true
else
  echo "[SolunarDesk updater] replace failed (REPLACED=\$REPLACED), revealing \$NEW_APP"
  open -R "\$NEW_APP"
  rm -f "\$INSTALL_HELPER" "\$0" 2>/dev/null || true
fi
''';
          await File(scriptPath).writeAsString(script);
          await Process.run('chmod', ['+x', scriptPath]);
          await Process.start('/bin/sh', [scriptPath],
              mode: ProcessStartMode.detached);
          Future<void>.delayed(const Duration(milliseconds: 450), () => exit(0));
          return const BackendResult.ok('restarting');
        } else {
          await Process.start('open', [targetPath],
              mode: ProcessStartMode.detached);
        }
      } else if (Platform.isWindows) {
        if (targetPath.toLowerCase().endsWith('.exe') ||
            targetPath.toLowerCase().endsWith('.msi')) {
          try {
            await rustDeskWinManager.closeAllSubWindows();
          } catch (_) {}
          await Process.start(targetPath, [], mode: ProcessStartMode.detached);
        } else if (targetPath.toLowerCase().endsWith('.zip')) {
          final extractDir =
              '${Directory.systemTemp.path}\\SolunarDesk_update_$safeTag';
          final dir = Directory(extractDir);
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
          await dir.create(recursive: true);
          final unzip = await Process.run(
            'powershell.exe',
            [
              '-NoProfile',
              '-ExecutionPolicy',
              'Bypass',
              '-Command',
              'Expand-Archive -LiteralPath ${_psQuote(targetPath)} -DestinationPath ${_psQuote(extractDir)} -Force',
            ],
          );
          if (unzip.exitCode != 0) {
            return BackendResult.error(
                st('解压更新包失败: {err}', {'err': '${unzip.stderr}'}));
          }
          String? sourceDir;
          await for (final entity in dir.list(recursive: true, followLinks: false)) {
            if (entity is File &&
                entity.uri.pathSegments.last.toLowerCase() == 'solunardesk.exe') {
              sourceDir = entity.parent.path;
              break;
            }
          }
          if (sourceDir == null) {
            await Process.start('explorer.exe', ['/select,', targetPath],
                mode: ProcessStartMode.detached);
            return BackendResult.ok(targetPath);
          }
          final targetDir = File(Platform.resolvedExecutable).parent.path;
          final scriptPath =
              '${Directory.systemTemp.path}\\SolunarDesk_apply_$safeTag.ps1';
          final logPath =
              '${Directory.systemTemp.path}\\SolunarDesk_update.log';
          final script = '''
param([switch]\$Elevated)
\$ErrorActionPreference = 'Continue'
\$OldPid = $pid
\$SourceDir = ${_psQuote(sourceDir)}
\$TargetDir = ${_psQuote(targetDir)}
\$ExtractDir = ${_psQuote(extractDir)}
\$ZipFile = ${_psQuote(targetPath)}
\$LogFile = ${_psQuote(logPath)}

function Write-Log([string]\$msg) {
  try {
    \$ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -LiteralPath \$LogFile -Value "[\$ts] \$msg" -Encoding UTF8
  } catch {}
}

Write-Log "Updater started (Elevated=\$Elevated, OldPid=\$OldPid, TargetDir=\$TargetDir)"

\$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# Elevation is required if TargetDir is not writable OR if SolunarDesk Windows Service exists
# (stopping/starting the LocalSystem service and replacing DLLs locked by it requires admin rights).
\$needsAdmin = \$false
try {
  \$probe = Join-Path \$TargetDir ".solunar_update_probe_\$PID"
  [System.IO.File]::WriteAllText(\$probe, "ok")
  Remove-Item -LiteralPath \$probe -Force
} catch {
  \$needsAdmin = \$true
}
\$svcCheck = Get-Service -Name 'SolunarDesk' -ErrorAction SilentlyContinue
if (\$svcCheck -ne \$null -and -not \$isAdmin) {
  \$needsAdmin = \$true
}

if (\$needsAdmin -and -not \$Elevated -and -not \$isAdmin) {
  Write-Log "Requesting UAC elevation..."
  try {
    Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + \$PSCommandPath + '"'), '-Elevated'
    )
    exit 0
  } catch {
    Write-Log "UAC elevation cancelled or failed: \$_"
    # Fall back to opening extracted folder so the user is never left with zero feedback.
    Start-Process explorer.exe -ArgumentList @(\$ExtractDir)
    exit 1
  }
}

# Wait up to 20s for current SolunarDesk UI process to exit cleanly.
for (\$i = 0; \$i -lt 40; \$i++) {
  if (-not (Get-Process -Id \$OldPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 500
}

# Stop SolunarDesk Windows Service if installed & running.
\$svc = Get-Service -Name 'SolunarDesk' -ErrorAction SilentlyContinue
\$wasRunning = (\$svc -ne \$null -and \$svc.Status -eq 'Running')
if (\$wasRunning) {
  Write-Log "Stopping SolunarDesk service..."
  Stop-Service -Name 'SolunarDesk' -Force -ErrorAction SilentlyContinue
  for (\$i = 0; \$i -lt 24; \$i++) {
    \$svc.Refresh()
    if (\$svc.Status -eq 'Stopped') { break }
    Start-Sleep -Milliseconds 500
  }
}

# Ensure no lingering solunardesk.exe holds DLL locks in target directory.
Get-Process -Name 'solunardesk' -ErrorAction SilentlyContinue | ForEach-Object {
  try {
    if (-not \$_.Path -or (\$_.Path.StartsWith(\$TargetDir, [System.StringComparison]::OrdinalIgnoreCase))) {
      Write-Log "Terminating lingering solunardesk process PID=\$(\$_.Id)"
      Stop-Process -Id \$_.Id -Force -ErrorAction SilentlyContinue
    }
  } catch {}
}
Start-Sleep -Milliseconds 600

# Copy extracted files into target directory with retries to survive transient AV/file locks.
\$copied = \$false
for (\$attempt = 1; \$attempt -le 8; \$attempt++) {
  try {
    & robocopy \$SourceDir \$TargetDir /E /IS /IT /R:3 /W:1 /NFL /NDL /NJH /NJS | Out-Null
    \$rc = \$LASTEXITCODE
    Write-Log "robocopy attempt \$attempt exit code=\$rc"
    if (\$rc -lt 8) {
      \$copied = \$true
      break
    }
  } catch {
    Write-Log "robocopy attempt \$attempt exception: \$_"
  }
  Start-Sleep -Milliseconds 700
}

if (-not \$copied) {
  Write-Log "robocopy failed, trying Copy-Item fallback..."
  try {
    Copy-Item -Path (Join-Path \$SourceDir '*') -Destination \$TargetDir -Recurse -Force -ErrorAction Stop
    \$copied = \$true
  } catch {
    Write-Log "Copy-Item fallback failed: \$_"
  }
}

\$legacyDll = Join-Path \$TargetDir 'librustdesk.dll'
if (Test-Path -LiteralPath \$legacyDll) {
  Remove-Item -LiteralPath \$legacyDll -Force -ErrorAction SilentlyContinue
}

if (\$wasRunning) {
  Write-Log "Restarting SolunarDesk service..."
  Start-Service -Name 'SolunarDesk' -ErrorAction SilentlyContinue
}

\$newExe = Join-Path \$TargetDir 'solunardesk.exe'
if (\$copied -and (Test-Path -LiteralPath \$newExe)) {
  Write-Log "Update succeeded, relaunching \$newExe"
  Start-Process -FilePath \$newExe -WorkingDirectory \$TargetDir
  Remove-Item -LiteralPath \$ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath \$ZipFile -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath \$PSCommandPath -Force -ErrorAction SilentlyContinue
} else {
  Write-Log "Update copy failed; opening extracted directory \$ExtractDir"
  Start-Process explorer.exe -ArgumentList @(\$ExtractDir)
  Remove-Item -LiteralPath \$PSCommandPath -Force -ErrorAction SilentlyContinue
}
''';
          await File(scriptPath).writeAsString(script);
          await Process.start(
            'powershell.exe',
            [
              '-NoProfile',
              '-ExecutionPolicy',
              'Bypass',
              '-WindowStyle',
              'Hidden',
              '-File',
              scriptPath,
            ],
            mode: ProcessStartMode.detached,
          );
          Future<void>.delayed(const Duration(milliseconds: 450), () => exit(0));
          return const BackendResult.ok('restarting');
        } else {
          await Process.start('explorer.exe', ['/select,', targetPath],
              mode: ProcessStartMode.detached);
        }
      }
      return BackendResult.ok(targetPath);
    } catch (e) {
      return BackendResult.error(st('下载或启动安装包失败: {err}', {'err': '$e'}));
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> openExternalUrl(String url) async {
    try {
      await launchUrl(Uri.parse(url));
    } catch (_) {}
  }

  @override
  Future<BackendResult<bool>> toggleFavoritePeer(String peerId) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return BackendResult.error(st('无效的设备 ID'));
    }
    try {
      final favs = (await bind.mainGetFav()).toList();
      final bool added;
      if (favs.contains(cleanId)) {
        favs.remove(cleanId);
        added = false;
      } else {
        favs.add(cleanId);
        added = true;
      }
      await bind.mainStoreFav(favs: favs);
      await bind.mainLoadFavPeers();
      return BackendResult.ok(added);
    } catch (e) {
      return BackendResult.error(st('更新收藏失败: {err}', {'err': '$e'}));
    }
  }
}
