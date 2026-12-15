import 'package:flutter/foundation.dart';

/// All discrete backend capabilities that can be enabled incrementally.
/// Any feature not included in [SolunarBackend.supportedFeatures] will be
/// rendered with a "未生效" indicator and safely guarded against crashes.
enum BackendFeature {
  // Core host & session
  hostAcceptControl,
  oneTimePassword,
  permanentPassword,
  twoFactorAuth,
  remoteDesktop,
  videoTexture,

  // Stream quality & display
  vfrCfrSwitch,
  hdr10,
  chroma444,
  multiDisplay,
  virtualDisplay,

  // Audio, capture & privacy
  audioStream,
  screenshot,
  screenRecording,
  privacyMode,

  // Input & actions
  mouseLock,
  gamepadPassthrough,
  remoteActions,
  whiteboard,
  wakeOnLan,

  // Network & transport
  networkHotSwap,
  customServerConfig,

  // Secondary sessions
  fileTransfer,
  remoteTerminal,
  tcpTunnel,
  cameraView,
  sessionChat,
  voiceCall,
}

enum BackendResultStatus { ok, unimplemented, error }

@immutable
class BackendResult<T> {
  const BackendResult._({
    required this.status,
    this.data,
    this.message,
  });

  const BackendResult.ok([T? data])
      : this._(status: BackendResultStatus.ok, data: data);

  const BackendResult.unimplemented([String feature = '该功能'])
      : this._(
          status: BackendResultStatus.unimplemented,
          message: '$feature暂未生效',
        );

  const BackendResult.error(String message)
      : this._(status: BackendResultStatus.error, message: message);

  final BackendResultStatus status;
  final T? data;
  final String? message;

  bool get isOk => status == BackendResultStatus.ok;
  bool get isUnimplemented => status == BackendResultStatus.unimplemented;
  bool get isError => status == BackendResultStatus.error;
}

@immutable
class HostIdentity {
  const HostIdentity({
    required this.deviceId,
    required this.oneTimePassword,
    required this.allowControl,
  });

  final String deviceId;
  final String oneTimePassword;
  final bool allowControl;
}

@immutable
class StreamConfigPayload {
  const StreamConfigPayload({
    required this.fpsMode,
    required this.targetFps,
    required this.maxBitrateMbps,
    required this.codec,
    required this.hdr10,
    required this.chroma444,
  });

  /// 'vfr' | 'cfr'
  final String fpsMode;
  final int targetFps;
  final int maxBitrateMbps;

  /// 'auto' | 'av1' | 'h265' | 'vp9' | 'h264'
  final String codec;
  final bool hdr10;
  final bool chroma444;
}

@immutable
class TelemetrySnapshot {
  const TelemetrySnapshot({
    required this.captureMs,
    required this.encodeMs,
    required this.networkMs,
    required this.decodeMs,
    required this.liveFps,
    required this.targetFps,
    required this.dropRatePercent,
    required this.bitrateMbps,
    required this.width,
    required this.height,
    required this.codecLabel,
    required this.protocolLabel,
  });

  final double captureMs;
  final double encodeMs;
  final double networkMs;
  final double decodeMs;
  final int liveFps;
  final int targetFps;
  final double dropRatePercent;
  final double bitrateMbps;
  final int width;
  final int height;
  final String codecLabel;
  final String protocolLabel;

  double get totalLatencyMs => captureMs + encodeMs + networkMs + decodeMs;
}

@immutable
class NetworkConfigPayload {
  const NetworkConfigPayload({
    required this.autoMode,
    required this.activeModuleId,
    required this.idServer,
    required this.relayServer,
    this.apiServer = '',
    required this.publicKey,
    this.relayKey = '',
    required this.proxyAddr,
    required this.useWebSocket,
    required this.insecureTls,
    required this.disableUdp,
  });

  final bool autoMode;

  /// 'quic' (recommended default) | 'rustdesk' | 'plugin'
  final String activeModuleId;
  final String idServer;
  final String relayServer;
  final String apiServer;
  final String publicKey;
  final String relayKey;
  final String proxyAddr;
  final bool useWebSocket;
  final bool insecureTls;
  final bool disableUdp;
}

@immutable
class VideoFrameSurface {
  const VideoFrameSurface({
    this.textureId,
    this.width = 0,
    this.height = 0,
  });

  /// Flutter external texture ID (Metal / D3D11 zero-copy).
  /// Null indicates the UI should render the fallback/mock canvas.
  final int? textureId;
  final int width;
  final int height;

  bool get hasNativeTexture => textureId != null;
}

@immutable
class LivePeerRecord {
  const LivePeerRecord({
    required this.id,
    required this.name,
    required this.os,
    required this.online,
    required this.isRecent,
    required this.isFavorite,
    this.hasSavedPassword = false,
  });

  final String id;
  final String name;
  final String os;
  final bool online;
  final bool isRecent;
  final bool isFavorite;
  final bool hasSavedPassword;
}

enum SystemNoticeKind {
  macScreenRecording,
  macAccessibility,
  macInputMonitoring,
  macInstallDaemon,
  winInstallPortable,
  winInstallDaemon,
  winUpgradeInstalled,
}

@immutable
class SystemNotice {
  const SystemNotice({
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    this.stepLabel,
    this.dismissible = false,
  });

  final SystemNoticeKind kind;
  final String title;
  final String subtitle;
  final String actionLabel;
  final String? stepLabel;
  final bool dismissible;
}

@immutable
class UpdateReleaseInfo {
  const UpdateReleaseInfo({
    required this.tagName,
    required this.version,
    required this.notes,
    required this.releaseUrl,
    this.publishedAt = '',
    this.downloadUrl = '',
    this.assetName = '',
    this.assetSize = 0,
  });

  final String tagName;
  final String version;
  final String notes;
  final String releaseUrl;
  final String publishedAt;
  final String downloadUrl;
  final String assetName;
  final int assetSize;

  bool get hasDirectDownload => downloadUrl.isNotEmpty;
}

@immutable
class LiveRuntimeSnapshot {
  const LiveRuntimeSnapshot({
    required this.connectStatus,
    required this.idServer,
    required this.relayServer,
    this.apiServer = '',
    required this.publicKey,
    this.relayKey = '',
    required this.autoMode,
    required this.kernelLabel,
    required this.peers,
    this.systemNotice,
  });

  /// -1 = connecting, 0 = disconnected, 1 = ready/online
  final int connectStatus;
  final String idServer;
  final String relayServer;
  final String apiServer;
  final String publicKey;
  final String relayKey;
  final bool autoMode;
  final String kernelLabel;
  final List<LivePeerRecord> peers;
  final SystemNotice? systemNotice;
}
