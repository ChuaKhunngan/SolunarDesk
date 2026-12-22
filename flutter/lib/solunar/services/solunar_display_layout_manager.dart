import 'dart:convert';
import 'dart:typed_data';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/solunar/canvas/solunar_canvas.dart';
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

class SolunarLocalScreen {
  const SolunarLocalScreen({
    required this.index,
    required this.name,
    required this.rect,
    required this.scaleFactor,
    required this.isPrimary,
    int? physicalWidth,
    int? physicalHeight,
    this.refreshRateHz = 60.0,
    this.supportsHdr = false,
  })  : _physicalWidth = physicalWidth,
        _physicalHeight = physicalHeight;

  final int index;
  final String name;
  final Rect rect;
  final double scaleFactor;
  final bool isPrimary;
  final int? _physicalWidth;
  final int? _physicalHeight;
  final double refreshRateHz;
  final bool supportsHdr;

  int get widthPx => _physicalWidth ?? (rect.width * scaleFactor).round();
  int get heightPx => _physicalHeight ?? (rect.height * scaleFactor).round();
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

  /// Currently applied assignment map: localScreenIndex -> remote display indices.
  final Map<int, List<int>> activeAssignments = {};

  /// Optional user-defined arrangement from the visual Arrangement dialog.
  Map<int, List<int>>? customArrangement;

  String? _activePeerId;

  Future<List<SolunarLocalScreen>> fetchLocalScreens() async {
    final result = <SolunarLocalScreen>[];
    if (isMainDesktopWindow && (isMacOS || isWindows || isLinux)) {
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

    // Single-screen or side-by-side or switch OFF -> current window only.
    if (!allowMultiDisplay ||
        screens.length <= 1 ||
        remoteCount <= 1 ||
        selectedRemoteDisplay == kAllDisplayValue) {
      await closeAllAuxWindows();
      activeAssignments
        ..clear()
        ..[mainLocalIdx] = selectedRemoteDisplay == kAllDisplayValue
            ? List.generate(remoteCount, (i) => i)
            : [selectedRemoteDisplay.clamp(0, remoteCount - 1)];
      openMonitorInTheSameTab(selectedRemoteDisplay, ffi, pi);
      return;
    }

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
    _activePeerId = peerId;
    customArrangement = {
      for (final e in arrangement.entries)
        if (e.value.isNotEmpty) e.key: List<int>.from(e.value),
    };
    final screens = await fetchLocalScreens();
    final mainLocalIdx =
        await detectWindowLocalScreenIndex(screens, windowId: kMainWindowId);

    // If the user left mainLocalIdx empty in custom arrangement, keep the first
    // occupied local screen on the main window (moving main window if needed)
    // or fallback to display 0.
    int effectiveMainLocal = mainLocalIdx;
    if ((customArrangement![effectiveMainLocal] ?? const []).isEmpty &&
        customArrangement!.isNotEmpty) {
      effectiveMainLocal = customArrangement!.keys.first;
    }

    await _executePlan(
      peerId: peerId,
      ffi: ffi,
      screens: screens,
      mainLocalIdx: effectiveMainLocal,
      plan: customArrangement!,
    );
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

    // 1. Update main window's displayed monitor(s).
    final mainDisplays = plan[mainLocalIdx] ?? const <int>[0];
    final mainTarget = mainDisplays.length > 1
        ? kAllDisplayValue
        : (mainDisplays.isNotEmpty ? mainDisplays.first : 0);
    if (mainDisplays.length > 1 && mainDisplays.length < remoteCount) {
      // Subset side-by-side on an ultrawide: request those specific displays.
      bind.sessionSwitchDisplay(
        isDesktop: isDesktop,
        sessionId: ffi.sessionId,
        value: Int32List.fromList(mainDisplays),
      );
      ffi.ffiModel.switchToNewDisplay(
          kAllDisplayValue, ffi.sessionId, ffi.id);
    } else {
      openMonitorInTheSameTab(mainTarget, ffi, pi);
    }

    // 2. Close auxiliary windows on local screens that are no longer assigned.
    final obsoleteLocalScreens = _auxWindowByLocalScreen.keys
        .where((idx) =>
            idx == mainLocalIdx || (plan[idx]?.isEmpty ?? true))
        .toList();
    for (final idx in obsoleteLocalScreens) {
      await _closeAuxWindowForLocalScreen(idx);
    }

    // 3. Open or update auxiliary windows for every other assigned local screen.
    final screenByIdx = {for (final s in screens) s.index: s};
    for (final entry in plan.entries) {
      final localIdx = entry.key;
      final remoteList = entry.value;
      if (localIdx == mainLocalIdx || remoteList.isEmpty) continue;
      final localScreen = screenByIdx[localIdx];
      if (localScreen == null) continue;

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
      }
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

    if (!allowMultiDisplay ||
        screens.length <= 1 ||
        pickedDisplay == kAllDisplayValue) {
      await applyFullscreenDistribution(
        peerId: peerId,
        ffi: ffi,
        selectedRemoteDisplay: pickedDisplay,
        allowMultiDisplay: allowMultiDisplay,
        anchorLocalScreenIdx: mainLocalIdx,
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
    try {
      await DesktopMultiWindow.invokeMethod(winId, 'onDestroy', '');
    } catch (_) {}
    try {
      await WindowController.fromWindowId(winId).close();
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
    if (_activePeerId == peerId) {
      _activePeerId = null;
      customArrangement = null;
      closeAllAuxWindows();
    }
  }
}
