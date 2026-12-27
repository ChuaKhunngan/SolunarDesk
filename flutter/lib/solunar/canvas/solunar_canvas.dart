// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

import 'package:flutter/foundation.dart';
import 'package:window_size/window_size.dart' as window_size;

import 'canvas_backend.dart';
import 'canvas_plan.dart';
import 'canvas_topology.dart';

export 'canvas_backend.dart';
export 'canvas_plan.dart';
export 'canvas_topology.dart';

/// Top-level versioned cross-platform canvas & rendering orchestrator (`SolunarCanvas`).
///
/// Unifies Win→Win, Mac→Mac, Win→Mac, and Mac→Win multi-display topology discovery,
/// primary-monitor pacing designation, HDR/SDR per-surface routing, hardware encoder
/// limits (including 2×2 tile packing for >8K canvases), and UV-crop planning — while
/// keeping Rust's stable encode/transport/QoS/fallback pipeline completely untouched.
class SolunarCanvas extends ChangeNotifier {
  SolunarCanvas({CanvasRenderBackendAdapter? adapter})
      : _adapter = adapter ?? MethodChannelCanvasBackend();

  static final SolunarCanvas instance = SolunarCanvas();

  final CanvasRenderBackendAdapter _adapter;

  String get moduleName => kSolunarCanvasName;
  String get moduleVersion => kSolunarCanvasVersion;
  CanvasPlatform get localPlatform => _adapter.platform;
  CanvasRenderBackend get activeBackend => _adapter.backend;
  CanvasRenderBackendAdapter get backendAdapter => _adapter;

  List<LocalPhysicalDisplay> _localDisplays = const [];
  List<LocalPhysicalDisplay> get localDisplays =>
      List.unmodifiable(_localDisplays);

  int? _preferredPrimaryDisplayId;
  int? get preferredPrimaryDisplayId => _preferredPrimaryDisplayId;

  CanvasPlan _activePlan = CanvasPlan.single();
  CanvasPlan get activePlan => _activePlan;

  /// Effective primary display ID: user-designated primary if still connected,
  /// otherwise the OS primary display.
  int get effectivePrimaryDisplayId {
    if (_preferredPrimaryDisplayId != null &&
        _localDisplays.any((d) => d.displayId == _preferredPrimaryDisplayId)) {
      return _preferredPrimaryDisplayId!;
    }
    for (final d in _localDisplays) {
      if (d.isPrimary) return d.displayId;
    }
    return _localDisplays.isNotEmpty ? _localDisplays.first.displayId : 0;
  }

  /// Queries OS-native display topology across macOS & Windows with safe fallback
  /// to `window_size` on platforms where the native bridge is not yet implemented.
  Future<List<LocalPhysicalDisplay>> refreshLocalTopology() async {
    var parsed = await _adapter.queryLocalDisplays();

    if (parsed.isEmpty && !kIsWeb) {
      try {
        final screens = await window_size.getScreenList();
        parsed = [
          for (var i = 0; i < screens.length; i++)
            _fromWindowSizeScreen(screens[i], i),
        ];
      } catch (e) {
        debugPrint('[SolunarCanvas] window_size fallback failed: $e');
      }
    }

    _localDisplays = parsed;
    if (_preferredPrimaryDisplayId != null &&
        !_localDisplays.any((d) => d.displayId == _preferredPrimaryDisplayId)) {
      _preferredPrimaryDisplayId = null;
    }
    notifyListeners();
    return localDisplays;
  }

  LocalPhysicalDisplay _fromWindowSizeScreen(
    window_size.Screen screen,
    int index,
  ) {
    final scale = screen.scaleFactor > 0 ? screen.scaleFactor : 1.0;
    final frame = screen.frame;
    return LocalPhysicalDisplay(
      displayId: index + 1,
      index: index,
      name: index == 0 ? 'Primary Display' : 'Display ${index + 1}',
      isPrimary: index == 0,
      logicalFrame: frame,
      physicalWidth: (frame.width * scale).round(),
      physicalHeight: (frame.height * scale).round(),
      scaleFactor: scale,
      refreshRateHz: 60.0,
      supportsHdr: false,
      maxEdr: 1.0,
      backendHint: _adapter.backend,
    );
  }

  /// Designates which local monitor owns the authoritative adaptive FramePacer.
  void setPrimaryLocalDisplay(int displayId) {
    if (_preferredPrimaryDisplayId == displayId) return;
    _preferredPrimaryDisplayId = displayId;
    notifyListeners();
  }

  /// Evaluates hardware encoder bounds for a stitched remote bounding box and
  /// selects between direct single-canvas crop and 2×2 tile packing.
  CanvasRenderMode resolveOptimalCropMode({
    required int canvasWidth,
    required int canvasHeight,
    CanvasEncoderConstraints constraints =
        CanvasEncoderConstraints.hevcAv1Modern,
  }) {
    return constraints.fitsDirectly(canvasWidth, canvasHeight)
        ? CanvasRenderMode.singleCanvasCrop
        : CanvasRenderMode.tilePackedCrop;
  }

  /// Compiles a validated cross-platform [CanvasPlan] from a local→remote mapping.
  CanvasPlan buildPlanFromMapping({
    required List<LocalPhysicalDisplay> localDisplays,
    required List<RemoteDisplaySource> remoteDisplays,
    required Map<int, List<int>> mapping,
    int? primaryLocalDisplayId,
    CanvasRenderMode mode = CanvasRenderMode.multiStream,
    CanvasEncoderConstraints encoderConstraints =
        CanvasEncoderConstraints.hevcAv1Modern,
  }) {
    if (localDisplays.isEmpty || remoteDisplays.isEmpty) {
      return CanvasPlan.single(backend: _adapter.backend);
    }

    final resolvedPrimaryId = primaryLocalDisplayId ??
        (localDisplays.any((d) => d.displayId == effectivePrimaryDisplayId)
            ? effectivePrimaryDisplayId
            : localDisplays.first.displayId);

    var minX = remoteDisplays.first.x;
    var minY = remoteDisplays.first.y;
    var maxX = remoteDisplays.first.x + remoteDisplays.first.width;
    var maxY = remoteDisplays.first.y + remoteDisplays.first.height;
    for (final r in remoteDisplays.skip(1)) {
      if (r.x < minX) minX = r.x;
      if (r.y < minY) minY = r.y;
      if (r.x + r.width > maxX) maxX = r.x + r.width;
      if (r.y + r.height > maxY) maxY = r.y + r.height;
    }
    var canvasW = (maxX - minX).clamp(1, 32768);
    var canvasH = (maxY - minY).clamp(1, 32768);
    if (encoderConstraints.requiresEvenDimensions) {
      if (canvasW.isOdd) canvasW += 1;
      if (canvasH.isOdd) canvasH += 1;
    }

    var effectiveMode = mode;
    var tileCols = 1;
    var tileRows = 1;
    if (mode == CanvasRenderMode.singleCanvasCrop ||
        mode == CanvasRenderMode.tilePackedCrop) {
      effectiveMode = resolveOptimalCropMode(
        canvasWidth: canvasW,
        canvasHeight: canvasH,
        constraints: encoderConstraints,
      );
      if (effectiveMode == CanvasRenderMode.tilePackedCrop) {
        tileCols = 2;
        tileRows = 2;
      }
    }

    final surfaces = <CanvasSurfaceAssignment>[];
    for (final local in localDisplays) {
      final assigned = (mapping[local.index] ?? const <int>[])
          .where((idx) => idx >= 0 && idx < remoteDisplays.length)
          .toList(growable: false);
      if (assigned.isEmpty) continue;

      var rMinX = remoteDisplays[assigned.first].x;
      var rMinY = remoteDisplays[assigned.first].y;
      var rMaxX =
          remoteDisplays[assigned.first].x + remoteDisplays[assigned.first].width;
      var rMaxY = remoteDisplays[assigned.first].y +
          remoteDisplays[assigned.first].height;
      for (final rIdx in assigned.skip(1)) {
        final r = remoteDisplays[rIdx];
        if (r.x < rMinX) rMinX = r.x;
        if (r.y < rMinY) rMinY = r.y;
        if (r.x + r.width > rMaxX) rMaxX = r.x + r.width;
        if (r.y + r.height > rMaxY) rMaxY = r.y + r.height;
      }
      final rw = (rMaxX - rMinX).clamp(1, 32768);
      final rh = (rMaxY - rMinY).clamp(1, 32768);

      final uv = (effectiveMode == CanvasRenderMode.singleCanvasCrop)
          ? CanvasUvRect(
              (rMinX - minX) / canvasW,
              (rMinY - minY) / canvasH,
              rw / canvasW,
              rh / canvasH,
            )
          : CanvasUvRect.full;

      final hdrMode = local.supportsHdr
          ? (_adapter.platform == CanvasPlatform.macos
              ? CanvasHdrMode.edrExtendedLinear
              : CanvasHdrMode.hdr10Pq)
          : CanvasHdrMode.autoTonemap;

      surfaces.add(
        CanvasSurfaceAssignment(
          localDisplayId: local.displayId,
          localScreenIndex: local.index,
          remoteDisplayIndices: assigned,
          uvRect: uv,
          remoteOriginX: rMinX,
          remoteOriginY: rMinY,
          remoteWidth: rw,
          remoteHeight: rh,
          isPrimaryPacer: local.displayId == resolvedPrimaryId,
          hdrMode: hdrMode,
          rotationDegrees: local.rotationDegrees,
          targetRefreshHz: local.refreshRateHz,
        ),
      );
    }

    return CanvasPlan(
      mode: effectiveMode,
      backend: _adapter.backend,
      primaryLocalDisplayId: resolvedPrimaryId,
      canvasPhysicalWidth: canvasW,
      canvasPhysicalHeight: canvasH,
      tileGridCols: tileCols,
      tileGridRows: tileRows,
      surfaces: surfaces,
    );
  }

  /// Commits a new [CanvasPlan] as the active orchestration state.
  void applyPlan(CanvasPlan plan) {
    _activePlan = plan;
    notifyListeners();
  }

  /// Cleanly resets back to the zero-overhead 1:1 single-display baseline.
  void resetToSingle() {
    _activePlan = CanvasPlan.single(
      primaryLocalDisplayId: effectivePrimaryDisplayId,
      backend: _adapter.backend,
    );
    notifyListeners();
  }
}
