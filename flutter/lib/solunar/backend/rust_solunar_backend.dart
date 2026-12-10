import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';

import 'backend_models.dart';
import 'solunar_backend.dart';

/// Production Rust FFI backend bridging the new SolunarDesk Flutter shell
/// to the existing `librustdesk` + `soluna-transport` core.
class RustSolunarBackend extends SolunarBackend {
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
      };

  static String _formatId(String raw) {
    final clean = raw.replaceAll(RegExp(r'\s+'), '');
    if (clean.length == 9 && RegExp(r'^\d+$').hasMatch(clean)) {
      return '${clean.substring(0, 3)} ${clean.substring(3, 6)} ${clean.substring(6, 9)}';
    }
    return clean.isEmpty ? '--- --- ---' : clean;
  }

  @override
  Future<BackendResult<HostIdentity>> getHostIdentity() async {
    try {
      final rawId = await bind.mainGetMyId();
      final otp = await bind.mainGetTemporaryPassword();
      final stopped = await mainGetBoolOption(kOptionStopService);
      return BackendResult.ok(
        HostIdentity(
          deviceId: _formatId(rawId),
          oneTimePassword: otp,
          allowControl: !stopped,
        ),
      );
    } catch (e) {
      return BackendResult.error('读取本机身份失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> setAllowControl(bool enabled) async {
    try {
      await bind.mainSetOption(
        key: kOptionStopService,
        value: enabled ? '' : 'Y',
      );
      final currentlyStopped = await mainGetBoolOption(kOptionStopService);
      if (currentlyStopped == enabled) {
        gFFI.serverModel.toggleService();
      }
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

  @override
  Future<BackendResult<void>> applyNetworkConfig(
    NetworkConfigPayload config,
  ) async {
    try {
      await bind.mainSetOption(
        key: 'solunar-auto-mode',
        value: config.autoMode ? 'Y' : '',
      );
      await bind.mainSetOption(
        key: 'custom-rendezvous-server',
        value: config.idServer.trim(),
      );
      await bind.mainSetOption(
        key: 'relay-server',
        value: config.relayServer.trim(),
      );
      await bind.mainSetOption(
        key: 'api-server',
        value: config.apiServer.trim(),
      );
      await bind.mainSetOption(
        key: 'key',
        value: config.publicKey.trim(),
      );
      await bind.mainSetOption(
        key: kOptionAllowWebSocket,
        value: config.useWebSocket ? 'Y' : '',
      );
      await bind.mainSetOption(
        key: kOptionAllowInsecureTLSFallback,
        value: config.insecureTls ? 'Y' : '',
      );
      await bind.mainSetOption(
        key: kOptionDisableUdp,
        value: config.disableUdp ? 'Y' : '',
      );
      await bind.mainSetOption(
        key: kOptionEnableUdpPunch,
        value: config.disableUdp ? 'N' : 'Y',
      );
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
      'name': 'soluna-transport',
      'version': '0.1.0',
      'abi_version': 1,
      'protocol_version': 1,
      'path': '',
      'error': '',
    };
  }

  /// Hot-reload external `libsoluna_net` plugin (empty path resets to builtin).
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
  Future<BackendResult<VideoFrameSurface>> connectRemoteDesktop({
    required String peerId,
    required String password,
  }) async {
    final cleanId = peerId.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) {
      return const BackendResult.error('请输入有效的远程设备 ID');
    }
    try {
      await rustDeskWinManager.newRemoteDesktop(
        cleanId,
        password: password.isEmpty ? null : password,
      );
      return const BackendResult.ok(VideoFrameSurface());
    } catch (e) {
      return BackendResult.error('发起远程桌面连接失败: $e');
    }
  }

  @override
  Future<BackendResult<void>> syncSetting(String key, Object value) async {
    try {
      final strVal = value is bool ? (value ? 'Y' : '') : value.toString();
      await bind.mainSetOption(key: key, value: strVal);
      return const BackendResult.ok();
    } catch (e) {
      return BackendResult.error('同步设置失败: $e');
    }
  }

  @override
  Future<String?> readSetting(String key) async {
    try {
      return await bind.mainGetOption(key: key);
    } catch (_) {
      return null;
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
      final autoRaw = await bind.mainGetOption(key: 'solunar-auto-mode');
      final kernelInfo = await getNetKernelInfo();
      final mode = (kernelInfo['mode'] ?? 'builtin').toString();
      final name = (kernelInfo['name'] ?? 'soluna-transport').toString();
      final ver = (kernelInfo['version'] ?? '0.1.0').toString();
      final kernelLabel =
          mode == 'plugin' ? '外部插件 $name v$ver' : '内置内核 $name v$ver';

      final Map<String, LivePeerRecord> merged = {};
      for (final p in gFFI.recentPeersModel.peers) {
        final formattedId = _formatId(p.id);
        final displayName =
            p.hostname.isNotEmpty ? p.hostname : formattedId;
        merged[p.id] = LivePeerRecord(
          id: formattedId,
          name: displayName,
          os: p.platform.isNotEmpty ? p.platform : 'Desktop',
          online: p.online,
          isRecent: true,
          isFavorite: false,
        );
      }
      for (final p in gFFI.favoritePeersModel.peers) {
        final formattedId = _formatId(p.id);
        final displayName =
            p.hostname.isNotEmpty ? p.hostname : formattedId;
        final existing = merged[p.id];
        merged[p.id] = LivePeerRecord(
          id: formattedId,
          name: displayName,
          os: p.platform.isNotEmpty ? p.platform : (existing?.os ?? 'Desktop'),
          online: p.online || (existing?.online ?? false),
          isRecent: existing?.isRecent ?? false,
          isFavorite: true,
        );
      }

      return LiveRuntimeSnapshot(
        connectStatus: gFFI.serverModel.connectStatus,
        idServer: idServer,
        relayServer: relayServer,
        apiServer: apiServer,
        publicKey: publicKey,
        autoMode: autoRaw != 'N' && autoRaw != 'false',
        kernelLabel: kernelLabel,
        peers: merged.values.toList(),
      );
    } catch (_) {
      return null;
    }
  }
}
