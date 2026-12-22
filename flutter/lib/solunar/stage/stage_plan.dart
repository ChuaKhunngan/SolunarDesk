import 'package:flutter/widgets.dart';

import 'stage_topology.dart';

/// Rendering pipeline mode orchestrated by SolunarStage.
/// - [single]: Default 1:1 path; zero overhead, identical to legacy single-screen path.
/// - [multiStream]: Each local monitor displays an assigned remote display stream.
/// - [singleCanvasCrop]: Single decoded GPU canvas sliced via per-surface UV rects.
enum StageRenderMode {
  single,
  multiStream,
  singleCanvasCrop,
}

/// Normalized [0, 1] texture UV crop rectangle passed directly to the Metal/DX
/// direct-scanout shader so each local monitor samples its exact canvas region
/// with zero extra pixel copies.
class StageUvRect {
  final double x;
  final double y;
  final double width;
  final double height;

  const StageUvRect(this.x, this.y, this.width, this.height);

  static const StageUvRect full = StageUvRect(0.0, 0.0, 1.0, 1.0);

  bool get isFull =>
      x.abs() < 1e-5 &&
      y.abs() < 1e-5 &&
      (width - 1.0).abs() < 1e-5 &&
      (height - 1.0).abs() < 1e-5;

  Rect toRect() => Rect.fromLTWH(x, y, width, height);

  Map<String, double> toMap() => {
        'uvX': x,
        'uvY': y,
        'uvW': width,
        'uvH': height,
      };

  @override
  bool operator ==(Object other) =>
      other is StageUvRect &&
      (x - other.x).abs() < 1e-5 &&
      (y - other.y).abs() < 1e-5 &&
      (width - other.width).abs() < 1e-5 &&
      (height - other.height).abs() < 1e-5;

  @override
  int get hashCode => Object.hash(
        (x * 10000).round(),
        (y * 10000).round(),
        (width * 10000).round(),
        (height * 10000).round(),
      );
}

/// Per-local-monitor viewport contract consumed by both the native Metal surface
/// renderer and the per-window RawInputBridge.
class StageViewportAssignment {
  final int localDisplayId;
  final int localScreenIndex;
  final List<int> remoteDisplayIndices;
  final StageUvRect uvRect;

  /// Remote virtual desktop pixel region mapped into this local viewport (for input).
  final int remoteOriginX;
  final int remoteOriginY;
  final int remoteWidth;
  final int remoteHeight;

  /// Whether this local monitor owns the authoritative adaptive FramePacer.
  /// Secondary monitors pull the latest frame on their own VSync without stalling primary.
  final bool isPrimaryPacer;

  const StageViewportAssignment({
    required this.localDisplayId,
    required this.localScreenIndex,
    required this.remoteDisplayIndices,
    this.uvRect = StageUvRect.full,
    this.remoteOriginX = 0,
    this.remoteOriginY = 0,
    this.remoteWidth = 0,
    this.remoteHeight = 0,
    this.isPrimaryPacer = false,
  });

  bool get isEmpty => remoteDisplayIndices.isEmpty;
}

/// Immutable orchestration contract uniting DisplayTopology, Metal multi-surface
/// presentation, primary/secondary pacing, and per-window raw mouse routing.
class StageCanvasPlan {
  final String stageVersion;
  final StageRenderMode mode;
  final int primaryLocalDisplayId;
  final int canvasPhysicalWidth;
  final int canvasPhysicalHeight;
  final List<StageViewportAssignment> viewports;

  const StageCanvasPlan({
    this.stageVersion = kSolunarStageVersion,
    required this.mode,
    required this.primaryLocalDisplayId,
    required this.canvasPhysicalWidth,
    required this.canvasPhysicalHeight,
    required this.viewports,
  });

  factory StageCanvasPlan.single({int primaryLocalDisplayId = 0}) {
    return StageCanvasPlan(
      mode: StageRenderMode.single,
      primaryLocalDisplayId: primaryLocalDisplayId,
      canvasPhysicalWidth: 0,
      canvasPhysicalHeight: 0,
      viewports: const [],
    );
  }

  StageViewportAssignment? viewportForLocalDisplay(int displayId) {
    for (final v in viewports) {
      if (v.localDisplayId == displayId) return v;
    }
    return null;
  }

  StageViewportAssignment? viewportForLocalIndex(int localIndex) {
    for (final v in viewports) {
      if (v.localScreenIndex == localIndex) return v;
    }
    return null;
  }

  /// Exports as `Map<localScreenIndex, List<remoteDisplayIndex>>` for compatibility
  /// with existing arrangement UI and window-layout code.
  Map<int, List<int>> toIndexMapping() {
    final map = <int, List<int>>{};
    for (final v in viewports) {
      map[v.localScreenIndex] = List<int>.from(v.remoteDisplayIndices);
    }
    return map;
  }
}
