import 'package:flutter/widgets.dart';

/// Independent multi-display orchestration module identity & semantic version.
/// Analogous to `solunar-pulse` (network) and `SolunarVDD` (virtual display).
const String kSolunarStageName = 'solunar-stage';
const String kSolunarStageVersion = '1.0.0';

/// OS-authoritative physical display descriptor on the controller (local) machine.
/// Coordinates and pixel dimensions come directly from macOS NSScreen/CoreGraphics
/// or Windows DisplayConfig rather than lossy logical-only window APIs.
class LocalPhysicalDisplay {
  final int displayId;
  final int index;
  final String name;
  final bool isPrimary;

  /// System arrangement frame in OS top-down logical coordinates.
  final Rect logicalFrame;

  /// True hardware pixel dimensions (e.g. 3024x1964 on MacBook Pro XDR, 1920x1080 on 1080p).
  final int physicalWidth;
  final int physicalHeight;

  final double scaleFactor;
  final double refreshRateHz;
  final bool supportsHdr;
  final double maxEdr;

  const LocalPhysicalDisplay({
    required this.displayId,
    required this.index,
    required this.name,
    required this.isPrimary,
    required this.logicalFrame,
    required this.physicalWidth,
    required this.physicalHeight,
    required this.scaleFactor,
    required this.refreshRateHz,
    required this.supportsHdr,
    required this.maxEdr,
  });

  double get physicalAspectRatio =>
      physicalHeight > 0 ? physicalWidth / physicalHeight : 16.0 / 9.0;

  String get resolutionLabel => '${physicalWidth}×$physicalHeight';

  String get scaleLabel {
    if ((scaleFactor - scaleFactor.roundToDouble()).abs() < 0.01) {
      return '${scaleFactor.round()}x';
    }
    return '${scaleFactor.toStringAsFixed(2)}x';
  }

  String get refreshLabel => '${refreshRateHz.round()}Hz';

  factory LocalPhysicalDisplay.fromMap(Map<dynamic, dynamic> map, int fallbackIndex) {
    final scale = ((map['scaleFactor'] as num?)?.toDouble() ?? 1.0).clamp(0.5, 8.0);
    final lx = (map['logicalX'] as num?)?.toDouble() ?? 0.0;
    final ly = (map['logicalY'] as num?)?.toDouble() ?? 0.0;
    final lw = (map['logicalWidth'] as num?)?.toDouble() ?? 1920.0;
    final lh = (map['logicalHeight'] as num?)?.toDouble() ?? 1080.0;
    final pw = (map['physicalWidth'] as num?)?.toInt() ?? (lw * scale).round();
    final ph = (map['physicalHeight'] as num?)?.toInt() ?? (lh * scale).round();
    final hz = (map['refreshRateHz'] as num?)?.toDouble() ?? 60.0;
    final edr = (map['maxEdr'] as num?)?.toDouble() ?? 1.0;
    final hdr = (map['supportsHdr'] as bool?) ?? (edr > 1.05);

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
      scaleFactor: scale,
      refreshRateHz: hz >= 24.0 ? hz : 60.0,
      supportsHdr: hdr,
      maxEdr: edr >= 1.0 ? edr : 1.0,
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
        'scaleFactor': scaleFactor,
        'refreshRateHz': refreshRateHz,
        'supportsHdr': supportsHdr,
        'maxEdr': maxEdr,
      };
}

/// Remote host display descriptor (physical monitor or SolunarVDD virtual display).
class RemoteDisplaySource {
  final int index;
  final String name;
  final int x;
  final int y;
  final int width;
  final int height;
  final bool isPrimary;
  final bool isVirtual;

  const RemoteDisplaySource({
    required this.index,
    required this.name,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.isPrimary = false,
    this.isVirtual = false,
  });

  String get resolutionLabel => '${width}×$height';
}

/// Point-in-time snapshot of local + remote display topology.
class DisplayTopologySnapshot {
  final List<LocalPhysicalDisplay> localDisplays;
  final List<RemoteDisplaySource> remoteDisplays;
  final DateTime capturedAt;

  const DisplayTopologySnapshot({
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
