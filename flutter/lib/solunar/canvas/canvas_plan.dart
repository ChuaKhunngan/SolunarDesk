// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

import 'package:flutter/widgets.dart';

import 'canvas_topology.dart';

/// Rendering pipeline mode orchestrated by [SolunarCanvas].
/// - [single]: Default 1:1 baseline; zero overhead, identical to legacy single-screen path.
/// - [multiStream]: Each local monitor displays an assigned independent remote stream.
/// - [singleCanvasCrop]: Single decoded GPU canvas sliced per monitor via UV rects.
/// - [tilePackedCrop]: Reserved for canvases exceeding hardware width limits (e.g. 3×4K)
///   folded into a 2×2 tile frame before encoding and unpacked via UV rects on output.
enum CanvasRenderMode {
  single,
  multiStream,
  singleCanvasCrop,
  tilePackedCrop,
}

/// Normalized [0, 1] texture UV crop rectangle consumed uniformly by Metal (macOS)
/// and Direct3D 11 / DirectComposition (Windows) shaders with zero pixel copies.
class CanvasUvRect {
  final double x;
  final double y;
  final double width;
  final double height;

  const CanvasUvRect(this.x, this.y, this.width, this.height);

  static const CanvasUvRect full = CanvasUvRect(0.0, 0.0, 1.0, 1.0);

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
      other is CanvasUvRect &&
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

/// Per-local-monitor rendering & input contract consumed by the active platform
/// backend (Metal on macOS, DirectComposition/D3D11 on Windows) and RawInputBridge.
class CanvasSurfaceAssignment {
  final int localDisplayId;
  final int localScreenIndex;
  final List<int> remoteDisplayIndices;
  final CanvasUvRect uvRect;

  /// Remote virtual desktop pixel region mapped into this local surface (for input).
  final int remoteOriginX;
  final int remoteOriginY;
  final int remoteWidth;
  final int remoteHeight;

  /// Whether this local monitor owns the authoritative adaptive FramePacer.
  /// Secondary monitors sample the latest decoded frame on their own VSync.
  final bool isPrimaryPacer;

  /// Target HDR/SDR output pipeline for this specific physical screen.
  final CanvasHdrMode hdrMode;

  /// Rotation (0/90/180/270) reported by the OS for portrait/rotated monitors.
  final int rotationDegrees;

  /// Native refresh rate of this local monitor (Hz).
  final double targetRefreshHz;

  const CanvasSurfaceAssignment({
    required this.localDisplayId,
    required this.localScreenIndex,
    required this.remoteDisplayIndices,
    this.uvRect = CanvasUvRect.full,
    this.remoteOriginX = 0,
    this.remoteOriginY = 0,
    this.remoteWidth = 0,
    this.remoteHeight = 0,
    this.isPrimaryPacer = false,
    this.hdrMode = CanvasHdrMode.autoTonemap,
    this.rotationDegrees = 0,
    this.targetRefreshHz = 60.0,
  });

  bool get isEmpty => remoteDisplayIndices.isEmpty;
}

/// Immutable cross-platform orchestration contract uniting OS display topology,
/// multi-surface native rendering, primary/secondary pacing, and per-window input.
class CanvasPlan {
  final String canvasVersion;
  final CanvasRenderMode mode;
  final CanvasRenderBackend backend;
  final int primaryLocalDisplayId;
  final int canvasPhysicalWidth;
  final int canvasPhysicalHeight;
  final int tileGridCols;
  final int tileGridRows;
  final List<CanvasSurfaceAssignment> surfaces;

  const CanvasPlan({
    this.canvasVersion = kSolunarCanvasVersion,
    required this.mode,
    this.backend = CanvasRenderBackend.flutterTexture,
    required this.primaryLocalDisplayId,
    required this.canvasPhysicalWidth,
    required this.canvasPhysicalHeight,
    this.tileGridCols = 1,
    this.tileGridRows = 1,
    required this.surfaces,
  });

  factory CanvasPlan.single({
    int primaryLocalDisplayId = 0,
    CanvasRenderBackend backend = CanvasRenderBackend.flutterTexture,
  }) {
    return CanvasPlan(
      mode: CanvasRenderMode.single,
      backend: backend,
      primaryLocalDisplayId: primaryLocalDisplayId,
      canvasPhysicalWidth: 0,
      canvasPhysicalHeight: 0,
      surfaces: const [],
    );
  }

  CanvasSurfaceAssignment? surfaceForLocalDisplay(int displayId) {
    for (final s in surfaces) {
      if (s.localDisplayId == displayId) return s;
    }
    return null;
  }

  CanvasSurfaceAssignment? surfaceForLocalIndex(int localIndex) {
    for (final s in surfaces) {
      if (s.localScreenIndex == localIndex) return s;
    }
    return null;
  }

  /// Exports as `Map<localScreenIndex, List<remoteDisplayIndex>>` for compatibility
  /// with existing arrangement UI and multi-window layout code.
  Map<int, List<int>> toIndexMapping() {
    final map = <int, List<int>>{};
    for (final s in surfaces) {
      map[s.localScreenIndex] = List<int>.from(s.remoteDisplayIndices);
    }
    return map;
  }
}
