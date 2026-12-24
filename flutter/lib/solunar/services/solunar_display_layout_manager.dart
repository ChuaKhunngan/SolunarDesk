import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/solunar/canvas/solunar_canvas.dart';
import 'package:flutter_hbb/solunar/canvas/solunar_canvas_compositor.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;

/// Method name sent to an existing auxiliary fullscreen window to instantaneously
/// switch which remote display(s) it renders without closing/recreating the window.
const String kWindowEventSolunarSwitchDisplay = 'solunar_switch_display';

/// Method name sent from an auxiliary fullscreen window back to the main window
/// when the user picks a different remote display in that auxiliary window's toolbar.
const String kWindowEventSolunarAuxDisplayPicked =
    'solunar_aux_display_picked';

/// Method name sent from an auxiliary fullscreen window to query the main window's
/// current display arrangement map.
const String kWindowEventSolunarGetArrangement = 'solunar_get_arrangement';

/// Method name sent from an auxiliary fullscreen window to apply a custom
/// display arrangement through the main window's unified layout engine.
const String kWindowEventSolunarApplyArrangement = 'solunar_apply_arrangement';

/// Method name sent from an auxiliary fullscreen window to query the main window's
/// current SolunarCanvas 2.0 free-layer list.
const String kWindowEventSolunarGetLayers = 'solunar_get_layers';

/// Method name sent from an auxiliary fullscreen window to apply a SolunarCanvas 2.0
/// free-layer list through the main window's unified zero-overdraw compositor.
const String kWindowEventSolunarApplyLayers = 'solunar_apply_layers';

/// Method name sent from an auxiliary fullscreen window to disconnect the entire
/// peer session (main + all auxiliary windows) when the user clicks Disconnect.
const String kWindowEventSolunarDisconnectPeer = 'solunar_disconnect_peer';

class SolunarLocalScreen {
  const SolunarLocalScreen({
    required this.index,
    required this.name,
    required this.rect,
    required this.scaleFactor,
    required this.isPrimary,
    int? physicalWidth,
    int? physicalHeight,
    double? widthMm,
    double? heightMm,
    this.refreshRateHz = 60.0,
    this.supportsHdr = false,
  })  : _physicalWidth = physicalWidth,
        _physicalHeight = physicalHeight,
        _widthMm = widthMm,
        _heightMm = heightMm;

  final int index;
  final String name;
  final Rect rect;
  final double scaleFactor;
  final bool isPrimary;
  final int? _physicalWidth;
  final int? _physicalHeight;
  final double? _widthMm;
  final double? _heightMm;
  final double refreshRateHz;
  final bool supportsHdr;

  int get widthPx => _physicalWidth ?? (rect.width * scaleFactor).round();
  int get heightPx => _physicalHeight ?? (rect.height * scaleFactor).round();
  double get physicalAspectRatio =>
      heightPx > 0 ? widthPx / heightPx : (16.0 / 9.0);
  double get widthMm => (_widthMm != null && _widthMm! > 20.0)
      ? _widthMm!
      : (rect.width / 96.0) * 25.4;
  double get heightMm => (_heightMm != null && _heightMm! > 20.0)
      ? _heightMm!
      : (rect.height / 96.0) * 25.4;
  double get diagonalInches =>
      SolunarCanvasCompositor.diagonalInchesFromMm(widthMm, heightMm);
}

/// Unified, decoupled coordinator for Fullscreen Multi-Display mapping.
///
/// Windowed Mode never spawns auxiliary windows (it uses top tabs inside the
/// main window). Fullscreen Mode uses this manager to map local physical
/// monitors to remote displays cleanly:
/// - Default (auto) mode: the anchor screen shows the user-selected remote
///   display, and remaining remote displays fill remaining local monitors in
///   order; overflow remote displays are simply omitted.
/// - Custom Arrangement mode: exact `Map<localScreenIndex, List<remoteDisplay>>`
///   produced by the visual Display Arrangement dialog (supports ultrawide
///   side-by-side combinations, 3+ displays, or leaving local monitors free).
class SolunarDisplayLayoutManager {
  SolunarDisplayLayoutManager._();
  static final SolunarDisplayLayoutManager instance =
      SolunarDisplayLayoutManager._();

  /// Active auxiliary fullscreen windows keyed by local screen index.
  final Map<int, int> _auxWindowByLocalScreen = {};

  static const MethodChannel _windowChannel = MethodChannel('solunar/window');

  /// Currently applied assignment map: localScreenIndex -> ordered remote display indices.
  final Map<int, List<int>> activeAssignments = {};

  /// Optional user-defined arrangement from the visual Arrangement dialog.
  Map<int, List<int>>? customArrangement;

  /// Optional SolunarCanvas 2.0 free-layer list in physical canvas coordinates (mm).
  List<SolunarCanvasLayer>? customLayers;

  /// Optional user-calibrated local monitor physical viewports in millimeters.
  Map<int, Rect>? customPhysicalViewportsMm;

  /// True while the main macOS window is atomically relocating from one physical
  /// screen's fullscreen Space to another, preventing transient fullscreen-exit
  /// notifications from tearing down multi-display state.
  bool isRelocatingMainWindow = false;
  bool _isApplyingArrangement = false;

  String? _activePeerId;

  static const String _kOptCanvasLocalViewports =
      'solunar_canvas_local_viewports_v1';
  static const String _kOptCanvasPeerLayers = 'solunar_canvas_peer_layers_v1';

  String _localTopologyKey(List<SolunarLocalScreen> screens) {
    if (screens.isEmpty) return 'none';
    return screens
        .map((s) => '${s.index}:${s.widthPx}x${s.heightPx}:${s.isPrimary ? 1 : 0}')
        .join('|');
  }

  String _peerLayoutKey(
      String peerId, int remoteCount, List<SolunarLocalScreen> screens) {
    return '$peerId|$remoteCount|${_localTopologyKey(screens)}';
  }

  Future<void> _savePersistedLayout({
    required String peerId,
    required int remoteCount,
    required List<SolunarLocalScreen> screens,
    required List<SolunarCanvasLayer> layers,
    Map<int, Rect>? physicalViewportsMm,
  }) async {
    try {
      final topoKey = _localTopologyKey(screens);
      if (physicalViewportsMm != null && physicalViewportsMm.isNotEmpty) {
        final rawVp = await bind.mainGetLocalOption(
            key: _kOptCanvasLocalViewports);
        final vpStore = <String, dynamic>{};
        if (rawVp.isNotEmpty) {
          try {
            final decoded = jsonDecode(rawVp);
            if (decoded is Map<String, dynamic>) vpStore.addAll(decoded);
          } catch (_) {}
        }
        vpStore[topoKey] = {
          for (final e in physicalViewportsMm.entries)
            '${e.key}': {
              'l': e.value.left,
              't': e.value.top,
              'w': e.value.width,
              'h': e.value.height,
            },
        };
        await bind.mainSetLocalOption(
          key: _kOptCanvasLocalViewports,
          value: jsonEncode(vpStore),
        );
      }

      final rawLayers =
          await bind.mainGetLocalOption(key: _kOptCanvasPeerLayers);
      final layerStore = <String, dynamic>{};
      if (rawLayers.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawLayers);
          if (decoded is Map<String, dynamic>) layerStore.addAll(decoded);
        } catch (_) {}
      }
      final key = _peerLayoutKey(peerId, remoteCount, screens);
      layerStore[key] = layers.map((l) => l.toJson()).toList();
      await bind.mainSetLocalOption(
        key: _kOptCanvasPeerLayers,
        value: jsonEncode(layerStore),
      );
    } catch (e) {
      debugPrint('[SolunarDisplayLayout] _savePersistedLayout failed: $e');
    }
  }

  Future<void> _clearPersistedPeerLayers(String peerId) async {
    try {
      final rawLayers =
          await bind.mainGetLocalOption(key: _kOptCanvasPeerLayers);
      if (rawLayers.isEmpty) return;
      final decoded = jsonDecode(rawLayers);
      if (decoded is! Map<String, dynamic>) return;
      final prefix = '$peerId|';
      final before = decoded.length;
      decoded.removeWhere((k, _) => k.startsWith(prefix));
      if (decoded.length != before) {
        await bind.mainSetLocalOption(
          key: _kOptCanvasPeerLayers,
          value: jsonEncode(decoded),
        );
      }
    } catch (e) {
      debugPrint('[SolunarDisplayLayout] _clearPersistedPeerLayers failed: $e');
    }
  }

  /// Loads persisted local monitor physical calibration and (if available)
  /// persisted per-peer canvas layers for the current monitor topology.
  Future<void> loadPersistedLayoutIfNeeded({
    required String peerId,
    required int remoteCount,
    required List<SolunarLocalScreen> localScreens,
  }) async {
    if (localScreens.isEmpty) return;
    final topoKey = _localTopologyKey(localScreens);
    if (customPhysicalViewportsMm == null ||
        customPhysicalViewportsMm!.isEmpty) {
      try {
        final rawVp = await bind.mainGetLocalOption(
            key: _kOptCanvasLocalViewports);
        if (rawVp.isNotEmpty) {
          final decoded = jsonDecode(rawVp);
          if (decoded is Map<String, dynamic> && decoded[topoKey] is Map) {
            final map = decoded[topoKey] as Map;
            final parsed = <int, Rect>{};
            for (final entry in map.entries) {
              final idx = int.tryParse(entry.key.toString());
              final v = entry.value;
              if (idx != null && v is Map) {
                final l = (v['l'] as num?)?.toDouble();
                final t = (v['t'] as num?)?.toDouble();
                final w = (v['w'] as num?)?.toDouble();
                final h = (v['h'] as num?)?.toDouble();
                if (l != null && t != null && w != null && h != null && w > 20 && h > 20) {
                  parsed[idx] = Rect.fromLTWH(l, t, w, h);
                }
              }
            }
            if (parsed.isNotEmpty) {
              customPhysicalViewportsMm = parsed;
            }
          }
        }
      } catch (e) {
        debugPrint('[SolunarDisplayLayout] load physical viewports failed: $e');
      }
    }
    if (customLayers == null && remoteCount > 0) {
      try {
        final rawLayers =
            await bind.mainGetLocalOption(key: _kOptCanvasPeerLayers);
        if (rawLayers.isNotEmpty) {
          final decoded = jsonDecode(rawLayers);
          final key = _peerLayoutKey(peerId, remoteCount, localScreens);
          if (decoded is Map<String, dynamic> && decoded[key] is List) {
            final list = decoded[key] as List;
            final parsed = <SolunarCanvasLayer>[];
            for (final item in list) {
              if (item is Map<String, dynamic>) {
                final layer = SolunarCanvasLayer.fromJson(item);
                if (layer.displayIndex >= 0 &&
                    layer.displayIndex < remoteCount &&
                    layer.canvasRect.width > 10 &&
                    layer.canvasRect.height > 10) {
                  parsed.add(layer);
                }
              }
            }
            if (parsed.isNotEmpty) {
              customLayers = parsed;
            }
          }
        }
      } catch (e) {
        debugPrint('[SolunarDisplayLayout] load peer layers failed: $e');
      }
    }
  }

  /// Restores and applies a previously persisted canvas layout when entering
  /// fullscreen for [peerId]. Returns true if a saved layout was applied.
  Future<bool> tryRestorePersistedLayout({
    required String peerId,
    required FFI ffi,
  }) async {
    final remoteCount = ffi.ffiModel.pi.displays.length;
    if (remoteCount <= 0) return false;
    final screens = await fetchLocalScreens();
    if (screens.isEmpty) return false;
    await loadPersistedLayoutIfNeeded(
      peerId: peerId,
      remoteCount: remoteCount,
      localScreens: screens,
    );
    final layers = customLayers;
    if (layers == null || layers.isEmpty) return false;
    await applyFreeCanvasLayers(
      peerId: peerId,
      ffi: ffi,
      layers: layers,
      physicalViewportsMm: customPhysicalViewportsMm,
    );
    return true;
  }

  /// Returns true if an active custom canvas layout or arrangement references
  /// any remote display index that no longer exists (e.g., after deleting a VDD).
  bool hasStaleCustomLayout(int remoteCount) {
    if (customLayers != null &&
        customLayers!.any((l) => l.displayIndex >= remoteCount || l.displayIndex < 0)) {
      return true;
    }
    if (customArrangement != null &&
        customArrangement!.values.any((list) => list.any((d) => d >= remoteCount || d < 0))) {
      return true;
    }
    if (activeAssignments.values
        .any((list) => list.any((d) => d >= remoteCount || d < 0))) {
      return true;
    }
    return false;
  }

  /// Reconciles an active custom canvas layout or multi-monitor assignment when
  /// remote display count shrinks (for example after deleting a virtual display),
  /// pruning removed indices and closing auxiliary windows that no longer have a
  /// remote display so the local extended monitor cleanly returns to its desktop.
  Future<void> reconcileRemoteDisplayCount({
    required String peerId,
    required FFI ffi,
  }) async {
    final remoteCount = ffi.ffiModel.pi.displays.length;
    if (remoteCount <= 0) return;
    if (customLayers != null) {
      final hadStale = customLayers!
          .any((l) => l.displayIndex < 0 || l.displayIndex >= remoteCount);
      final hadStaleActive = activeAssignments.values
          .any((list) => list.any((d) => d < 0 || d >= remoteCount));
      if (!hadStale && !hadStaleActive) return;
      final surviving = customLayers!
          .where((l) => l.displayIndex >= 0 && l.displayIndex < remoteCount)
          .toList();
      if (remoteCount <= 1 || surviving.isEmpty) {
        // Reset to clean fullscreen on the surviving primary display and close
        // all auxiliary windows so the extended monitor returns to local desktop.
        customLayers = null;
        customArrangement = null;
        await applyFullscreenDistribution(
          peerId: peerId,
          ffi: ffi,
          selectedRemoteDisplay: 0,
          allowMultiDisplay: false,
        );
        return;
      }
      await applyFreeCanvasLayers(
        peerId: peerId,
        ffi: ffi,
        layers: surviving,
        physicalViewportsMm: customPhysicalViewportsMm,
      );
      return;
    }
    if (customArrangement != null) {
      final hadStale = customArrangement!.values
          .any((list) => list.any((d) => d < 0 || d >= remoteCount));
      final hadStaleActive = activeAssignments.values
          .any((list) => list.any((d) => d < 0 || d >= remoteCount));
      if (!hadStale && !hadStaleActive) return;
      final cleaned = <int, List<int>>{};
      for (final e in customArrangement!.entries) {
        final kept = e.value.where((d) => d >= 0 && d < remoteCount).toList();
        if (kept.isNotEmpty) cleaned[e.key] = kept;
      }
      if (remoteCount <= 1 || cleaned.isEmpty) {
        customArrangement = null;
        await applyFullscreenDistribution(
          peerId: peerId,
          ffi: ffi,
          selectedRemoteDisplay: 0,
          allowMultiDisplay: false,
        );
        return;
      }
      await applyCustomArrangement(
        peerId: peerId,
        ffi: ffi,
        arrangement: cleaned,
      );
      return;
    }
    if (activeAssignments.values
        .any((list) => list.any((d) => d < 0 || d >= remoteCount))) {
      await applyFullscreenDistribution(
        peerId: peerId,
        ffi: ffi,
        selectedRemoteDisplay: 0,
        allowMultiDisplay: remoteCount > 1,
      );
    }
  }

  Future<bool> _moveMainWindowToScreen(int screenIndex,
      {bool fullscreen = true}) async {
    if ((!isMacOS && !isWindows) || !isMainDesktopWindow) return false;
    isRelocatingMainWindow = true;
    try {
      final ok = await _windowChannel.invokeMethod<bool>('moveToScreen', {
        'screenIndex': screenIndex,
        'fullscreen': fullscreen,
      });
      return ok == true;
    } catch (e) {
      debugPrint('[SolunarDisplayLayout] moveToScreen($screenIndex) failed: $e');
      return false;
    } finally {
      await Future.delayed(const Duration(milliseconds: 120));
      isRelocatingMainWindow = false;
    }
  }

  Future<List<SolunarLocalScreen>> fetchLocalScreens() async {
    final result = <SolunarLocalScreen>[];
    if (isMacOS || isWindows || isLinux) {
      try {
        final topology = await SolunarCanvas.instance.refreshLocalTopology();
        for (int i = 0; i < topology.length; i++) {
          final d = topology[i];
          result.add(SolunarLocalScreen(
            index: i,
            name: d.isPrimary ? '主屏幕' : '扩展屏 ${i + 1}',
            rect: d.logicalFrame,
            scaleFactor: d.scaleFactor,
            isPrimary: d.isPrimary,
            physicalWidth: d.physicalWidth,
            physicalHeight: d.physicalHeight,
            widthMm: d.effectiveWidthMm,
            heightMm: d.effectiveHeightMm,
            refreshRateHz: d.refreshRateHz,
            supportsHdr: d.supportsHdr,
          ));
        }
      } catch (e) {
        debugPrint('[SolunarDisplayLayout] SolunarCanvas topology failed: $e');
      }
    }
    if (result.isEmpty && isMainDesktopWindow && (isMacOS || isWindows || isLinux)) {
      try {
        final screens = await window_size.getScreenList();
        for (int i = 0; i < screens.length; i++) {
          final s = screens[i];
          final rect = Rect.fromLTRB(
            s.frame.left,
            s.frame.top,
            s.frame.right,
            s.frame.bottom,
          );
          final scale = s.scaleFactor > 0 ? s.scaleFactor : 1.0;
          final isPrimary =
              (rect.left.abs() < 2 && rect.top.abs() < 2) || i == 0;
          result.add(SolunarLocalScreen(
            index: i,
            name: isPrimary ? '主屏幕' : '扩展屏 ${i + 1}',
            rect: rect,
            scaleFactor: scale,
            isPrimary: isPrimary,
            physicalWidth: (rect.width * scale).round(),
            physicalHeight: (rect.height * scale).round(),
          ));
        }
      } catch (e) {
        debugPrint('[SolunarDisplayLayout] window_size.getScreenList failed: $e');
      }
    }
    if (result.isEmpty) {
      final rects = await getScreenRectList();
      for (int i = 0; i < rects.length; i++) {
        result.add(SolunarLocalScreen(
          index: i,
          name: i == 0 ? '主屏幕' : '扩展屏 ${i + 1}',
          rect: rects[i],
          scaleFactor: 1.0,
          isPrimary: i == 0,
        ));
      }
    }
    return result;
  }

  /// Determines which local monitor currently hosts the main window (or given windowId).
  Future<int> detectWindowLocalScreenIndex(
    List<SolunarLocalScreen> screens, {
    int? windowId,
  }) async {
    if (screens.isEmpty) return 0;
    if ((isMacOS || isWindows) &&
        (windowId == null || windowId == kMainWindowId)) {
      try {
        final idx =
            await _windowChannel.invokeMethod<int>('getCurrentScreenIndex');
        if (idx != null && idx >= 0 && idx < screens.length) {
          return idx;
        }
      } catch (_) {}
    }
    try {
      Rect bounds;
      if (windowId == null || windowId == kMainWindowId) {
        bounds = await windowManager.getBounds();
      } else {
        bounds = await WindowController.fromWindowId(windowId).getFrame();
      }
      final center = bounds.center;
      int bestIdx = 0;
      double bestArea = -1;
      for (final s in screens) {
        if (s.rect.contains(center)) {
          return s.index;
        }
        final inter = bounds.intersect(s.rect);
        final area = (inter.width > 0 && inter.height > 0)
            ? inter.width * inter.height
            : 0.0;
        if (area > bestArea) {
          bestArea = area;
          bestIdx = s.index;
        }
      }
      return bestIdx;
    } catch (_) {
      return 0;
    }
  }

  /// Minimalist fullscreen distribution rule:
  /// - If `allowMultiDisplay` is false, or only 1 local screen exists, or user
  ///   picked `kAllDisplayValue` (side-by-side): show on current screen only and
  ///   close all auxiliary windows.
  /// - Otherwise: show `selectedRemoteDisplay` on `anchorLocalScreenIdx`, and
  ///   assign remaining remote displays in order to remaining local screens.
  /// Quick-switch preset built on top of the unified canvas arrangement engine:
  /// - Single-screen / switch OFF / side-by-side (`kAllDisplayValue`): generates
  ///   a single-monitor preset `{mainLocalIdx: targetDisplays}`.
  /// - Multi-display ON with a specific display: generates a 1:1 preset starting
  ///   from `anchorLocalScreenIdx`.
  Future<void> applyFullscreenDistribution({
    required String peerId,
    required FFI ffi,
    required int selectedRemoteDisplay,
    required bool allowMultiDisplay,
    int? anchorLocalScreenIdx,
  }) async {
    _activePeerId = peerId;
    final pi = ffi.ffiModel.pi;
    final remoteCount = pi.displays.length;
    final screens = await fetchLocalScreens();
    final mainLocalIdx = anchorLocalScreenIdx ??
        await detectWindowLocalScreenIndex(screens, windowId: kMainWindowId);

    // Single-screen or side-by-side or switch OFF -> single-monitor preset.
    if (!allowMultiDisplay ||
        screens.length <= 1 ||
        remoteCount <= 1 ||
        selectedRemoteDisplay == kAllDisplayValue) {
      final targetDisplays = selectedRemoteDisplay == kAllDisplayValue
          ? List.generate(remoteCount, (i) => i)
          : [selectedRemoteDisplay.clamp(0, remoteCount - 1)];
      final presetPlan = {mainLocalIdx: targetDisplays};
      // Register side-by-side preset as the active arrangement so display
      // sync ticks never revert it back to 1:1.
      customArrangement = selectedRemoteDisplay == kAllDisplayValue
          ? {mainLocalIdx: List<int>.from(targetDisplays)}
          : null;
      customLayers = null;
      unawaited(_clearPersistedPeerLayers(peerId));
      await _executePlan(
        peerId: peerId,
        ffi: ffi,
        screens: screens,
        mainLocalIdx: mainLocalIdx,
        plan: presetPlan,
      );
      return;
    }
    customArrangement = null;
    customLayers = null;
    unawaited(_clearPersistedPeerLayers(peerId));

    // Ultra-simple deterministic assignment:
    // anchor local screen -> selectedRemoteDisplay
    // remaining local screens -> remaining remote displays in order.
    final clampedSelected = selectedRemoteDisplay.clamp(0, remoteCount - 1);
    final remainingRemote = <int>[
      for (int d = 0; d < remoteCount; d++)
        if (d != clampedSelected) d,
    ];
    final remainingLocal = <int>[
      for (final s in screens)
        if (s.index != mainLocalIdx) s.index,
    ];

    final plan = <int, List<int>>{
      mainLocalIdx: [clampedSelected],
    };
    final pairCount = remainingRemote.length < remainingLocal.length
        ? remainingRemote.length
        : remainingLocal.length;
    for (int i = 0; i < pairCount; i++) {
      plan[remainingLocal[i]] = [remainingRemote[i]];
    }

    await _executePlan(
      peerId: peerId,
      ffi: ffi,
      screens: screens,
      mainLocalIdx: mainLocalIdx,
      plan: plan,
    );
  }

  /// Applies an explicit user-crafted arrangement from the Display Arrangement dialog.
  Future<void> applyCustomArrangement({
    required String peerId,
    required FFI ffi,
    required Map<int, List<int>> arrangement,
  }) async {
    if (_isApplyingArrangement) return;
    _isApplyingArrangement = true;
    try {
      _activePeerId = peerId;
      customLayers = null;
      customArrangement = {
        for (final e in arrangement.entries)
          if (e.value.isNotEmpty) e.key: List<int>.from(e.value),
      };
      final screens = await fetchLocalScreens();
      final mainLocalIdx =
          await detectWindowLocalScreenIndex(screens, windowId: kMainWindowId);

      // If the user left the main window's current physical screen empty (e.g.
      // dragged all remote displays onto an external monitor), physically relocate
      // the main fullscreen window onto the target local screen so the empty
      // monitor cleanly returns to the local macOS desktop.
      int effectiveMainLocal = mainLocalIdx;
      if ((customArrangement![effectiveMainLocal] ?? const []).isEmpty &&
          customArrangement!.isNotEmpty) {
        effectiveMainLocal = customArrangement!.keys.first;
        if (effectiveMainLocal != mainLocalIdx) {
          await _closeAuxWindowForLocalScreen(effectiveMainLocal);
          await _moveMainWindowToScreen(effectiveMainLocal, fullscreen: true);
        }
      }

      await _executePlan(
        peerId: peerId,
        ffi: ffi,
        screens: screens,
        mainLocalIdx: effectiveMainLocal,
        plan: customArrangement!,
      );
    } finally {
      _isApplyingArrangement = false;
    }
  }

  /// Applies a SolunarCanvas 2.0 free-layer layout with zero-overdraw occlusion
  /// culling. Each local monitor receives only its pre-culled, non-overlapping
  /// visible pieces so Multi-Piece Direct Metal + AFP renders every pixel once.
  Future<void> applyFreeCanvasLayers({
    required String peerId,
    required FFI ffi,
    required List<SolunarCanvasLayer> layers,
    Map<int, Rect>? physicalViewportsMm,
  }) async {
    if (_isApplyingArrangement) return;
    _isApplyingArrangement = true;
    try {
      _activePeerId = peerId;
      final pi = ffi.ffiModel.pi;
      final remoteCount = pi.displays.length;
      final screens = await fetchLocalScreens();
      if (physicalViewportsMm != null && physicalViewportsMm.isNotEmpty) {
        customPhysicalViewportsMm = Map<int, Rect>.from(physicalViewportsMm);
      }
      final defaultViewports =
          SolunarCanvasCompositor.computePhysicalViewports(screens);
      final viewports = <int, Rect>{
        for (final s in screens)
          s.index: customPhysicalViewportsMm?[s.index] ??
              defaultViewports[s.index] ??
              Rect.fromLTWH(0, 0, s.widthMm, s.heightMm),
      };
      final validLayers = layers
          .where((l) => l.displayIndex >= 0 && l.displayIndex < remoteCount)
          .toList();
      customLayers = List<SolunarCanvasLayer>.from(validLayers);

      final piecesByScreen = <int, List<SolunarVisiblePiece>>{};
      final assignmentsByScreen = <int, List<int>>{};
      for (final s in screens) {
        final vp = viewports[s.index] ?? Rect.fromLTWH(0, 0, s.widthMm, s.heightMm);
        final pieces = SolunarCanvasCompositor.compileMonitorPieces(
          vp,
          validLayers,
        );
        if (pieces.isNotEmpty) {
          piecesByScreen[s.index] = pieces;
          final seen = <int>{};
          final ordered = <int>[];
          for (final p in pieces) {
            if (seen.add(p.displayIndex)) ordered.add(p.displayIndex);
          }
          assignmentsByScreen[s.index] = ordered;
        }
      }

      customArrangement = {
        for (final e in assignmentsByScreen.entries)
          e.key: List<int>.from(e.value),
      };
      activeAssignments
        ..clear()
        ..addAll(customArrangement!);

      final mainLocalIdx =
          await detectWindowLocalScreenIndex(screens, windowId: kMainWindowId);
      int effectiveMainLocal = mainLocalIdx;
      if ((piecesByScreen[effectiveMainLocal] ?? const []).isEmpty &&
          piecesByScreen.isNotEmpty) {
        effectiveMainLocal = piecesByScreen.keys.first;
        if (effectiveMainLocal != mainLocalIdx) {
          await _closeAuxWindowForLocalScreen(effectiveMainLocal);
          await _moveMainWindowToScreen(effectiveMainLocal, fullscreen: true);
        }
      }

      final desiredAuxScreens = piecesByScreen.keys
          .where((idx) => idx != effectiveMainLocal)
          .toSet();
      final staleAux = _auxWindowByLocalScreen.keys
          .where((idx) => !desiredAuxScreens.contains(idx))
          .toList();
      for (final idx in staleAux) {
        await _closeAuxWindowForLocalScreen(idx);
      }

      final screenByIdx = {for (final s in screens) s.index: s};
      bool spawnedAnyAux = false;
      for (final localIdx in desiredAuxScreens) {
        final pieces = piecesByScreen[localIdx]!;
        final uniqueDisplays = assignmentsByScreen[localIdx]!;
        final localScreen = screenByIdx[localIdx];
        if (localScreen == null) continue;
        final targetDisplay = uniqueDisplays.length > 1
            ? kAllDisplayValue
            : uniqueDisplays.first;
        final piecesJson = pieces.map((p) => p.toJson()).toList();
        final existingWinId = _auxWindowByLocalScreen[localIdx];
        if (existingWinId != null) {
          try {
            final ok = await DesktopMultiWindow.invokeMethod(
              existingWinId,
              kWindowEventSolunarSwitchDisplay,
              jsonEncode({
                'id': peerId,
                'display': targetDisplay,
                'displays': uniqueDisplays,
                'pieces': piecesJson,
              }),
            );
            if (ok == true) {
              await WindowController.fromWindowId(existingWinId).show();
              continue;
            }
          } catch (_) {
            _auxWindowByLocalScreen.remove(localIdx);
          }
        }
        final winId = await rustDeskWinManager.openMonitorSession(
          kMainWindowId,
          peerId,
          targetDisplay,
          remoteCount,
          localScreen.rect,
          WindowType.RemoteDesktop.index,
        );
        if (winId != null) {
          _auxWindowByLocalScreen[localIdx] = winId;
          spawnedAnyAux = true;
          for (final delayMs in const [400, 900]) {
            Future.delayed(Duration(milliseconds: delayMs), () async {
              if (_auxWindowByLocalScreen[localIdx] != winId) return;
              try {
                await DesktopMultiWindow.invokeMethod(
                  winId,
                  kWindowEventSolunarSwitchDisplay,
                  jsonEncode({
                    'id': peerId,
                    'display': targetDisplay,
                    'displays': uniqueDisplays,
                    'pieces': piecesJson,
                  }),
                );
              } catch (_) {}
            });
          }
        }
      }

      final mainPieces = piecesByScreen[effectiveMainLocal] ?? const <SolunarVisiblePiece>[];
      final mainDisplays = assignmentsByScreen[effectiveMainLocal] ?? const <int>[0];
      final mainTarget = mainDisplays.length > 1
          ? kAllDisplayValue
          : (mainDisplays.isNotEmpty ? mainDisplays.first : 0);
      ffi.ffiModel.lastUserDisplay = mainTarget;
      ffi.ffiModel.cancelPendingRestoreTimer();
      ffi.ffiModel.pendingMonitorRestore = null;
      await bind.sessionSwitchDisplay(
        isDesktop: isDesktop,
        sessionId: ffi.sessionId,
        value: Int32List.fromList(mainDisplays),
      );
      ffi.ffiModel.switchToNewDisplay(
        mainTarget,
        ffi.sessionId,
        ffi.id,
        displayOrder: mainDisplays,
        canvasPieces: mainPieces.isNotEmpty ? mainPieces : null,
      );

      if (spawnedAnyAux && (isMacOS || isWindows)) {
        Future.delayed(const Duration(milliseconds: 350), () async {
          try {
            await windowManager.focus();
          } catch (_) {}
        });
      }
      for (final delayMs in const [150, 400]) {
        Future.delayed(Duration(milliseconds: delayMs), () {
          try {
            sessionRefreshVideo(ffi.sessionId, pi);
          } catch (_) {}
        });
      }
      if (validLayers.isNotEmpty) {
        unawaited(_savePersistedLayout(
          peerId: peerId,
          remoteCount: remoteCount,
          screens: screens,
          layers: validLayers,
          physicalViewportsMm: customPhysicalViewportsMm,
        ));
      }
    } finally {
      _isApplyingArrangement = false;
    }
  }

  Future<void> _executePlan({
    required String peerId,
    required FFI ffi,
    required List<SolunarLocalScreen> screens,
    required int mainLocalIdx,
    required Map<int, List<int>> plan,
  }) async {
    final pi = ffi.ffiModel.pi;
    final remoteCount = pi.displays.length;
    activeAssignments
      ..clear()
      ..addAll({
        for (final e in plan.entries) e.key: List<int>.from(e.value),
      });

    // 0. Pre-declare the union of all planned remote displays on the main
    // session BEFORE switching any individual window. This prevents Rust's
    // `check_remove_unused_displays` from temporarily unsubscribing a display
    // during an in-place Main <-> Aux swap.
    final allPlannedDisplays = <int>{
      for (final list in plan.values) ...list,
    }.toList()
      ..sort();
    if (allPlannedDisplays.length > 1) {
      await bind.sessionSwitchDisplay(
        isDesktop: isDesktop,
        sessionId: ffi.sessionId,
        value: Int32List.fromList(allPlannedDisplays),
      );
    }

    // 1. Close auxiliary windows on local screens that are no longer assigned.
    final obsoleteLocalScreens = _auxWindowByLocalScreen.keys
        .where((idx) =>
            idx == mainLocalIdx || (plan[idx]?.isEmpty ?? true))
        .toList();
    for (final idx in obsoleteLocalScreens) {
      await _closeAuxWindowForLocalScreen(idx);
    }

    // 2. Open or update auxiliary windows first so their `h.displays` in Rust
    // already reflect their new targets before the main window narrows down.
    final screenByIdx = {for (final s in screens) s.index: s};
    for (final entry in plan.entries) {
      final localIdx = entry.key;
      final remoteList = entry.value;
      if (localIdx == mainLocalIdx || remoteList.isEmpty) continue;
      final localScreen = screenByIdx[localIdx];
      if (localScreen == null) continue;

      List<Map<String, dynamic>>? auxPiecesJson;
      if (remoteList.length > 1) {
        final vp = Rect.fromLTWH(0, 0, localScreen.widthPx.toDouble(), localScreen.heightPx.toDouble());
        final layers = SolunarCanvasCompositor.layersFromAssignments(
          assignments: {localScreen.index: remoteList},
          viewports: {localScreen.index: vp},
          remoteDisplays: pi.displays,
        );
        final pieces = SolunarCanvasCompositor.compileMonitorPieces(
          vp,
          layers,
        );
        if (pieces.isNotEmpty) {
          auxPiecesJson = pieces.map((p) => p.toJson()).toList();
        }
      }

      final targetDisplay =
          remoteList.length > 1 ? kAllDisplayValue : remoteList.first;
      final existingWinId = _auxWindowByLocalScreen[localIdx];
      if (existingWinId != null) {
        try {
          final ok = await DesktopMultiWindow.invokeMethod(
            existingWinId,
            kWindowEventSolunarSwitchDisplay,
            jsonEncode({
              'id': peerId,
              'display': targetDisplay,
              'displays': remoteList,
              if (auxPiecesJson != null) 'pieces': auxPiecesJson,
            }),
          );
          if (ok == true) {
            await WindowController.fromWindowId(existingWinId).show();
            continue;
          }
        } catch (_) {
          _auxWindowByLocalScreen.remove(localIdx);
        }
      }

      final winId = await rustDeskWinManager.openMonitorSession(
        kMainWindowId,
        peerId,
        targetDisplay,
        remoteCount,
        localScreen.rect,
        WindowType.RemoteDesktop.index,
      );
      if (winId != null) {
        _auxWindowByLocalScreen[localIdx] = winId;
        if (isMacOS || isWindows) {
          Future.delayed(const Duration(milliseconds: 350), () async {
            try {
              await windowManager.focus();
            } catch (_) {}
          });
        }
        if (remoteList.length > 1) {
          final orderedCopy = List<int>.from(remoteList);
          for (final delayMs in const [400, 900]) {
            Future.delayed(Duration(milliseconds: delayMs), () async {
              if (_auxWindowByLocalScreen[localIdx] != winId) return;
              try {
                await DesktopMultiWindow.invokeMethod(
                  winId,
                  kWindowEventSolunarSwitchDisplay,
                  jsonEncode({
                    'id': peerId,
                    'display': kAllDisplayValue,
                    'displays': orderedCopy,
                    if (auxPiecesJson != null) 'pieces': auxPiecesJson,
                  }),
                );
              } catch (_) {}
            });
          }
        }
      }
    }

    // 3. Narrow the main window to its assigned remote monitor(s) in exact order.
    final mainDisplays = plan[mainLocalIdx] ?? const <int>[0];
    final mainTarget = mainDisplays.length > 1
        ? kAllDisplayValue
        : (mainDisplays.isNotEmpty ? mainDisplays.first : 0);
    List<SolunarVisiblePiece>? mainPieces;
    if (mainDisplays.length > 1) {
      final mainScreen = screenByIdx[mainLocalIdx];
      if (mainScreen != null) {
        final vp = Rect.fromLTWH(0, 0, mainScreen.widthPx.toDouble(), mainScreen.heightPx.toDouble());
        final layers = SolunarCanvasCompositor.layersFromAssignments(
          assignments: {mainScreen.index: mainDisplays},
          viewports: {mainScreen.index: vp},
          remoteDisplays: pi.displays,
        );
        final compiled = SolunarCanvasCompositor.compileMonitorPieces(
          vp,
          layers,
        );
        if (compiled.isNotEmpty) {
          mainPieces = compiled;
        }
      }
    }
    ffi.ffiModel.lastUserDisplay = mainTarget;
    ffi.ffiModel.cancelPendingRestoreTimer();
    ffi.ffiModel.pendingMonitorRestore = null;
    if (pi.forceTextureRender && mainTarget != kAllDisplayValue) {
      ffi.imageModel.clearImage();
    }
    final mainRustDisplays = mainTarget == kAllDisplayValue
        ? List<int>.from(mainDisplays)
        : [mainTarget];
    await bind.sessionSwitchDisplay(
      isDesktop: isDesktop,
      sessionId: ffi.sessionId,
      value: Int32List.fromList(mainRustDisplays),
    );
    ffi.ffiModel.switchToNewDisplay(
      mainTarget,
      ffi.sessionId,
      ffi.id,
      displayOrder: mainDisplays,
      canvasPieces: mainPieces,
    );

    // 4. After simultaneous main/aux swaps, request delayed keyframe refreshes
    // on the main session so a static remote virtual display delivers a fresh
    // GPU frame after any SwitchDisplay decoder reset and activates Direct Metal.
    for (final delayMs in const [150, 400]) {
      Future.delayed(Duration(milliseconds: delayMs), () {
        try {
          sessionRefreshVideo(ffi.sessionId, pi);
        } catch (_) {}
      });
    }
  }

  /// Called when the user selects a remote display inside an auxiliary window's
  /// floating toolbar: that auxiliary window takes `pickedDisplay`, and the
  /// remaining remote displays are deterministically redistributed.
  Future<void> handleAuxWindowDisplayPicked({
    required int fromWindowId,
    required String peerId,
    required int pickedDisplay,
    required FFI ffi,
    required bool allowMultiDisplay,
  }) async {
    int? localIdx;
    for (final e in _auxWindowByLocalScreen.entries) {
      if (e.value == fromWindowId) {
        localIdx = e.key;
        break;
      }
    }
    final screens = await fetchLocalScreens();
    final mainLocalIdx =
        await detectWindowLocalScreenIndex(screens, windowId: kMainWindowId);
    final anchorIdx = localIdx ??
        await detectWindowLocalScreenIndex(screens, windowId: fromWindowId);

    if (!allowMultiDisplay || screens.length <= 1) {
      await applyFullscreenDistribution(
        peerId: peerId,
        ffi: ffi,
        selectedRemoteDisplay: pickedDisplay,
        allowMultiDisplay: allowMultiDisplay,
        anchorLocalScreenIdx: mainLocalIdx,
      );
      return;
    }
    if (pickedDisplay == kAllDisplayValue) {
      final remoteCount = ffi.ffiModel.pi.displays.length;
      // Keep the side-by-side preset registered in `customArrangement` so
      // background display-count sync never tears it back to 1:1.
      await applyCustomArrangement(
        peerId: peerId,
        ffi: ffi,
        arrangement: {anchorIdx: List.generate(remoteCount, (i) => i)},
      );
      return;
    }

    final remoteCount = ffi.ffiModel.pi.displays.length;
    final clamped = pickedDisplay.clamp(0, remoteCount - 1);
    final remainingRemote = <int>[
      for (int d = 0; d < remoteCount; d++)
        if (d != clamped) d,
    ];
    final remainingLocal = <int>[
      for (final s in screens)
        if (s.index != anchorIdx) s.index,
    ];
    final plan = <int, List<int>>{
      anchorIdx: [clamped],
    };
    final pairCount = remainingRemote.length < remainingLocal.length
        ? remainingRemote.length
        : remainingLocal.length;
    for (int i = 0; i < pairCount; i++) {
      plan[remainingLocal[i]] = [remainingRemote[i]];
    }
    await _executePlan(
      peerId: peerId,
      ffi: ffi,
      screens: screens,
      mainLocalIdx: mainLocalIdx,
      plan: plan,
    );
  }

  Future<void> _closeAuxWindowForLocalScreen(int localIdx) async {
    final winId = _auxWindowByLocalScreen.remove(localIdx);
    if (winId == null) return;
    final wc = WindowController.fromWindowId(winId);
    try {
      await DesktopMultiWindow.invokeMethod(winId, 'onDestroy', '');
    } catch (_) {}
    try {
      await wc.setPreventClose(false);
    } catch (_) {}
    try {
      await wc.setFullscreen(false);
    } catch (_) {}
    try {
      await wc.close();
    } catch (_) {}
  }

  Future<void> closeAllAuxWindows() async {
    final keys = _auxWindowByLocalScreen.keys.toList();
    for (final k in keys) {
      await _closeAuxWindowForLocalScreen(k);
    }
    activeAssignments.clear();
  }

  void clearForPeer(String peerId) {
    if (_activePeerId == peerId ||
        (_activePeerId == null && _auxWindowByLocalScreen.isNotEmpty)) {
      _activePeerId = null;
      customArrangement = null;
      customLayers = null;
      closeAllAuxWindows();
    }
  }
}
