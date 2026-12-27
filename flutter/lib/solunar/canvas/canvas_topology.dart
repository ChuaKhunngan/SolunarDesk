// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

import 'package:flutter/widgets.dart';

/// Independent cross-platform multi-display canvas & rendering orchestrator.
/// Analogous to `solunar-pulse` (network) and `SolunarVDD` (virtual display).
const String kSolunarCanvasName = 'solunar-canvas';
const String kSolunarCanvasVersion = '1.0.1';

/// Operating system identity for host or controller endpoints.
enum CanvasPlatform {
  macos,
  windows,
  linux,
  other,
}

/// Native GPU direct-scanout rendering backend abstracted by [SolunarCanvas].
/// Eliminates any Metal-only assumptions across Win↔Win, Mac↔Mac, Win↔Mac, Mac↔Win.
enum CanvasRenderBackend {
  metalDirect,
  d3d11DirectComposition,
  vulkan,
  flutterTexture,
}

/// Per-monitor HDR/SDR output pipeline mode (allows mixed XDR/HDR + SDR setups).
enum CanvasHdrMode {
  sdr,
  hdr10Pq,
  edrExtendedLinear,
  autoTonemap,
}

/// Canonical color space hint reported by OS display APIs.
enum CanvasColorSpace {
  srgb,
  displayP3,
  bt709,
  bt2020Pq,
}

/// OS-authoritative physical display descriptor on the controller (local) machine.
/// Coordinates and pixel dimensions come directly from macOS NSScreen/CoreGraphics
/// or Windows EnumDisplayMonitors/QueryDisplayConfig rather than lossy window APIs.
class LocalPhysicalDisplay {
  final int displayId;
  final int index;
  final String name;
  final bool isPrimary;

  /// System arrangement frame in OS top-down logical coordinates.
  final Rect logicalFrame;

  /// True hardware pixel dimensions (e.g. 3024×1964 on MacBook Pro XDR, 1920×1080 on 1080p).
  final int physicalWidth;
  final int physicalHeight;

  /// Real-world panel dimensions in millimeters from OS EDID (`CGDisplayScreenSize` / EDID).
  /// `0.0` when unavailable; use [effectiveWidthMm] / [effectiveHeightMm] for safe fallback.
  final double widthMm;
  final double heightMm;

  final double scaleFactor;
  final double refreshRateHz;
  final int rotationDegrees;
  final bool supportsHdr;

  /// macOS EDR headroom multiplier (1.0 for SDR, >1.0 for XDR/HDR).
  final double maxEdr;

  /// Peak luminance in nits when reported by Windows DXGI / DisplayConfig (0 if unknown).
  final double maxLuminanceNits;

  final CanvasColorSpace colorSpace;
  final CanvasRenderBackend backendHint;

  const LocalPhysicalDisplay({
    required this.displayId,
    required this.index,
    required this.name,
    required this.isPrimary,
    required this.logicalFrame,
    required this.physicalWidth,
    required this.physicalHeight,
    this.widthMm = 0.0,
    this.heightMm = 0.0,
    required this.scaleFactor,
    required this.refreshRateHz,
    this.rotationDegrees = 0,
    required this.supportsHdr,
    required this.maxEdr,
    this.maxLuminanceNits = 0.0,
    this.colorSpace = CanvasColorSpace.srgb,
    this.backendHint = CanvasRenderBackend.flutterTexture,
  });

  double get physicalAspectRatio =>
      physicalHeight > 0 ? physicalWidth / physicalHeight : 16.0 / 9.0;

  double get effectiveWidthMm => widthMm >= 50.0
      ? widthMm
      : (logicalFrame.width > 0 ? logicalFrame.width * 0.264583 : 527.0);

  double get effectiveHeightMm => heightMm >= 50.0
      ? heightMm
      : (effectiveWidthMm / physicalAspectRatio);

  String get resolutionLabel => '${physicalWidth}×$physicalHeight';

  String get scaleLabel {
    if ((scaleFactor - scaleFactor.roundToDouble()).abs() < 0.01) {
      return '${scaleFactor.round()}x';
    }
    return '${scaleFactor.toStringAsFixed(2)}x';
  }

  String get refreshLabel => '${refreshRateHz.round()}Hz';

  static CanvasColorSpace _parseColorSpace(dynamic raw, bool supportsHdr) {
    final s = (raw as String?)?.toLowerCase() ?? '';
    if (s.contains('2020') || s.contains('pq')) return CanvasColorSpace.bt2020Pq;
    if (s.contains('p3')) return CanvasColorSpace.displayP3;
    if (s.contains('709')) return CanvasColorSpace.bt709;
    return supportsHdr ? CanvasColorSpace.displayP3 : CanvasColorSpace.srgb;
  }

  static CanvasRenderBackend _parseBackend(dynamic raw) {
    final s = (raw as String?)?.toLowerCase() ?? '';
    if (s.contains('metal')) return CanvasRenderBackend.metalDirect;
    if (s.contains('d3d') || s.contains('directcomp') || s.contains('dxgi')) {
      return CanvasRenderBackend.d3d11DirectComposition;
    }
    if (s.contains('vulkan')) return CanvasRenderBackend.vulkan;
    return CanvasRenderBackend.flutterTexture;
  }

  factory LocalPhysicalDisplay.fromMap(
    Map<dynamic, dynamic> map,
    int fallbackIndex, {
    CanvasRenderBackend defaultBackend = CanvasRenderBackend.flutterTexture,
  }) {
    final scale =
        ((map['scaleFactor'] as num?)?.toDouble() ?? 1.0).clamp(0.5, 8.0);
    final lx = (map['logicalX'] as num?)?.toDouble() ?? 0.0;
    final ly = (map['logicalY'] as num?)?.toDouble() ?? 0.0;
    final lw = (map['logicalWidth'] as num?)?.toDouble() ?? 1920.0;
    final lh = (map['logicalHeight'] as num?)?.toDouble() ?? 1080.0;
    final pw = (map['physicalWidth'] as num?)?.toInt() ?? (lw * scale).round();
    final ph = (map['physicalHeight'] as num?)?.toInt() ?? (lh * scale).round();
    final wMm = (map['widthMm'] as num?)?.toDouble() ?? 0.0;
    final hMm = (map['heightMm'] as num?)?.toDouble() ?? 0.0;
    final hz = (map['refreshRateHz'] as num?)?.toDouble() ?? 60.0;
    final rot = (map['rotationDegrees'] as num?)?.toInt() ?? 0;
    final edr = (map['maxEdr'] as num?)?.toDouble() ?? 1.0;
    final nits = (map['maxLuminanceNits'] as num?)?.toDouble() ?? 0.0;
    final hdr = (map['supportsHdr'] as bool?) ?? (edr > 1.05 || nits > 450.0);

    return LocalPhysicalDisplay(
      displayId: (map['displayId'] as num?)?.toInt() ?? fallbackIndex,
      index: (map['index'] as num?)?.toInt() ?? fallbackIndex,
      name: (map['name'] as String?)?.trim().isNotEmpty == true
          ? (map['name'] as String).trim()
          : 'Display ${fallbackIndex + 1}',
      isPrimary: (map['isPrimary'] as bool?) ?? (fallbackIndex == 0),
      logicalFrame: Rect.fromLTWH(lx, ly, lw, lh),
      physicalWidth: pw > 0 ? pw : 1920,
      physicalHeight: ph > 0 ? ph : 1080,
      widthMm: wMm > 0 ? wMm : 0.0,
      heightMm: hMm > 0 ? hMm : 0.0,
      scaleFactor: scale,
      refreshRateHz: hz >= 24.0 ? hz : 60.0,
      rotationDegrees: rot,
      supportsHdr: hdr,
      maxEdr: edr >= 1.0 ? edr : 1.0,
      maxLuminanceNits: nits >= 0.0 ? nits : 0.0,
      colorSpace: _parseColorSpace(map['colorSpace'], hdr),
      backendHint: map['backend'] != null
          ? _parseBackend(map['backend'])
          : defaultBackend,
    );
  }

  Map<String, dynamic> toJson() => {
        'displayId': displayId,
        'index': index,
        'name': name,
        'isPrimary': isPrimary,
        'logicalX': logicalFrame.left,
        'logicalY': logicalFrame.top,
        'logicalWidth': logicalFrame.width,
        'logicalHeight': logicalFrame.height,
        'physicalWidth': physicalWidth,
        'physicalHeight': physicalHeight,
        'widthMm': widthMm,
        'heightMm': heightMm,
        'scaleFactor': scaleFactor,
        'refreshRateHz': refreshRateHz,
        'rotationDegrees': rotationDegrees,
        'supportsHdr': supportsHdr,
        'maxEdr': maxEdr,
        'maxLuminanceNits': maxLuminanceNits,
        'colorSpace': colorSpace.name,
        'backend': backendHint.name,
      };
}

/// Remote host display descriptor (physical monitor or SolunarVDD / virtual display).
class RemoteDisplaySource {
  final int index;
  final String name;
  final int x;
  final int y;
  final int width;
  final int height;
  final double scaleFactor;
  final double refreshRateHz;
  final bool supportsHdr;
  final bool isPrimary;
  final bool isVirtual;
  final CanvasPlatform platform;

  const RemoteDisplaySource({
    required this.index,
    required this.name,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.scaleFactor = 1.0,
    this.refreshRateHz = 60.0,
    this.supportsHdr = false,
    this.isPrimary = false,
    this.isVirtual = false,
    this.platform = CanvasPlatform.other,
  });

  String get resolutionLabel => '${width}×$height';
}

/// Hardware encoder envelope used when deciding whether a stitched canvas can be
/// encoded directly or needs 2×2 tile packing (e.g. triple 4K = 11520×2160 > 8192).
class CanvasEncoderConstraints {
  final int maxWidth;
  final int maxHeight;
  final bool preferHevcOrAv1;
  final bool requiresEvenDimensions;

  const CanvasEncoderConstraints({
    this.maxWidth = 8192,
    this.maxHeight = 4320,
    this.preferHevcOrAv1 = true,
    this.requiresEvenDimensions = true,
  });

  static const CanvasEncoderConstraints h264Conservative =
      CanvasEncoderConstraints(maxWidth: 4096, maxHeight: 4096);

  static const CanvasEncoderConstraints hevcAv1Modern =
      CanvasEncoderConstraints(maxWidth: 8192, maxHeight: 4320);

  bool fitsDirectly(int width, int height) =>
      width <= maxWidth && height <= maxHeight;
}

/// Point-in-time snapshot of local + remote display topology across any OS pair.
class DisplayTopologySnapshot {
  final CanvasPlatform localPlatform;
  final CanvasPlatform remotePlatform;
  final List<LocalPhysicalDisplay> localDisplays;
  final List<RemoteDisplaySource> remoteDisplays;
  final DateTime capturedAt;

  const DisplayTopologySnapshot({
    this.localPlatform = CanvasPlatform.other,
    this.remotePlatform = CanvasPlatform.other,
    required this.localDisplays,
    required this.remoteDisplays,
    required this.capturedAt,
  });

  LocalPhysicalDisplay? get primaryLocalDisplay {
    if (localDisplays.isEmpty) return null;
    for (final d in localDisplays) {
      if (d.isPrimary) return d;
    }
    return localDisplays.first;
  }

  LocalPhysicalDisplay? localById(int displayId) {
    for (final d in localDisplays) {
      if (d.displayId == displayId) return d;
    }
    return null;
  }
}
