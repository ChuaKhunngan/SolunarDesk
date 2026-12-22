import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:window_size/window_size.dart' as window_size;

import 'stage_plan.dart';
import 'stage_topology.dart';

export 'stage_plan.dart';
export 'stage_topology.dart';

/// Top-level versioned orchestrator (`SolunarStage`) governing multi-display
/// topology discovery, primary-monitor pacing designation, and canvas viewport
/// planning without touching the underlying codec / QoS / fallback pipelines.
class SolunarStage extends ChangeNotifier {
  SolunarStage._();

  static final SolunarStage instance = SolunarStage._();

  static const MethodChannel _displaysChannel =
      MethodChannel('solunar/displays');

  String get moduleName => kSolunarStageName;
  String get moduleVersion => kSolunarStageVersion;

  List<LocalPhysicalDisplay> _localDisplays = const [];
  List<LocalPhysicalDisplay> get localDisplays =>
      List.unmodifiable(_localDisplays);

  int? _preferredPrimaryDisplayId;
  int? get preferredPrimaryDisplayId => _preferredPrimaryDisplayId;

  StageCanvasPlan _activePlan = StageCanvasPlan.single();
  StageCanvasPlan get activePlan => _activePlan;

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

  /// Queries OS-native display topology (real physical pixels, system arrangement
  /// bounds, refresh rate, primary flag, HDR/EDR capability) with a safe fallback
  /// to `window_size` on platforms where the native bridge is not yet registered.
  Future<List<LocalPhysicalDisplay>> refreshLocalTopology() async {
    List<LocalPhysicalDisplay> parsed = const [];

    if (!kIsWeb && Platform.isMacOS) {
      try {
        final raw =
            await _displaysChannel.invokeMethod<List<dynamic>>('getDisplays');
        if (raw != null && raw.isNotEmpty) {
          parsed = [
            for (var i = 0; i < raw.length; i++)
              if (raw[i] is Map)
                LocalPhysicalDisplay.fromMap(raw[i] as Map, i),
          ];
        }
      } catch (e) {
        debugPrint('[SolunarStage] native solunar/displays fallback: $e');
      }
    }

    if (parsed.isEmpty && !kIsWeb) {
      try {
        final screens = await window_size.getScreenList();
        parsed = [
          for (var i = 0; i < screens.length; i++)
            _fromWindowSizeScreen(screens[i], i),
        ];
      } catch (e) {
        debugPrint('[SolunarStage] window_size fallback failed: $e');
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
    );
  }

  /// Designates which local monitor acts as the authoritative pacing primary.
  void setPrimaryLocalDisplay(int displayId) {
    if (_preferredPrimaryDisplayId == displayId) return;
    _preferredPrimaryDisplayId = displayId;
    notifyListeners();
  }

  /// Builds a validated [StageCanvasPlan] from a local->remote mapping.
  StageCanvasPlan buildPlanFromMapping({
    required List<LocalPhysicalDisplay> localDisplays,
    required List<RemoteDisplaySource> remoteDisplays,
    required Map<int, List<int>> mapping,
    int? primaryLocalDisplayId,
    StageRenderMode mode = StageRenderMode.multiStream,
  }) {
    if (localDisplays.isEmpty || remoteDisplays.isEmpty) {
      return StageCanvasPlan.single();
    }

    final resolvedPrimaryId = primaryLocalDisplayId ??
        (localDisplays.any((d) => d.displayId == effectivePrimaryDisplayId)
            ? effectivePrimaryDisplayId
            : localDisplays.first.displayId);

    // Compute total remote bounding box in physical pixels (used by singleCanvasCrop).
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
    final canvasW = (maxX - minX).clamp(1, 32768);
    final canvasH = (maxY - minY).clamp(1, 32768);

    final viewports = <StageViewportAssignment>[];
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

      final uv = mode == StageRenderMode.singleCanvasCrop
          ? StageUvRect(
              (rMinX - minX) / canvasW,
              (rMinY - minY) / canvasH,
              rw / canvasW,
              rh / canvasH,
            )
          : StageUvRect.full;

      viewports.add(
        StageViewportAssignment(
          localDisplayId: local.displayId,
          localScreenIndex: local.index,
          remoteDisplayIndices: assigned,
          uvRect: uv,
          remoteOriginX: rMinX,
          remoteOriginY: rMinY,
          remoteWidth: rw,
          remoteHeight: rh,
          isPrimaryPacer: local.displayId == resolvedPrimaryId,
        ),
      );
    }

    return StageCanvasPlan(
      mode: mode,
      primaryLocalDisplayId: resolvedPrimaryId,
      canvasPhysicalWidth: canvasW,
      canvasPhysicalHeight: canvasH,
      viewports: viewports,
    );
  }

  /// Commits a new [StageCanvasPlan] as the active orchestration state.
  void applyPlan(StageCanvasPlan plan) {
    _activePlan = plan;
    notifyListeners();
  }

  /// Cleanly resets back to the zero-overhead 1:1 single-display baseline.
  void resetToSingle() {
    _activePlan = StageCanvasPlan.single(
      primaryLocalDisplayId: effectivePrimaryDisplayId,
    );
    notifyListeners();
  }
}
