import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/desktop/widgets/solunar_display_arrangement_dialog.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/services/solunar_display_layout_manager.dart';
import 'package:flutter_hbb/solunar/canvas/solunar_canvas_compositor.dart';
import 'package:flutter_hbb/solunar/state/app_state.dart';
import 'package:get/get.dart';

class SolunarDisplayPanel extends StatefulWidget {
  final String id;
  final FFI ffi;

  const SolunarDisplayPanel({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<SolunarDisplayPanel> createState() => _SolunarDisplayPanelState();
}

class _SolunarDisplayPanelState extends State<SolunarDisplayPanel> {
  bool _loaded = false;
  int _currentDisplay = 0;
  String _viewMode = 'adaptive'; // 'adaptive' | 'original' | 'scroll'
  bool _individualWindows = false;
  bool _useAllMyDisplays = false;
  bool _followRemoteCursor = false;
  bool _showRemoteCursor = true;
  bool _muteRemoteSpeakers = false;
  bool _muteAudio = false;
  bool _disableClipboard = false;
  bool _adaptiveResolution = false;

  SessionID get _sessionId => widget.ffi.sessionId;
  PeerInfo get _pi => widget.ffi.ffiModel.pi;
  bool get _isFullscreenMode =>
      !isMainDesktopWindow ||
      (Get.isRegistered<SolunarAppState>()
          ? Get.find<SolunarAppState>().isRemoteFullscreen
          : stateGlobal.fullscreen.value);

  @override
  void initState() {
    super.initState();
    widget.ffi.ffiModel.addListener(_onFfiModelChanged);
    _loadState();
  }

  @override
  void didUpdateWidget(covariant SolunarDisplayPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi) {
      oldWidget.ffi.ffiModel.removeListener(_onFfiModelChanged);
      widget.ffi.ffiModel.addListener(_onFfiModelChanged);
    }
  }

  @override
  void dispose() {
    widget.ffi.ffiModel.removeListener(_onFfiModelChanged);
    super.dispose();
  }

  void _onFfiModelChanged() {
    if (!mounted) return;
    setState(() {
      _currentDisplay = _pi.currentDisplay;
    });
  }

  Future<void> _loadState() async {
    try {
      final viewStyleRaw =
          await bind.sessionGetViewStyle(sessionId: _sessionId);
      final scrollStyleRaw =
          await bind.sessionGetScrollStyle(sessionId: _sessionId);
      final individual =
          bind.sessionGetDisplaysAsIndividualWindows(sessionId: _sessionId) ==
              'Y';
      final useAllMyDisplays = bind
              .sessionGetUseAllMyDisplaysForTheRemoteSession(
                  sessionId: _sessionId) ==
          'Y';
      final followCursor = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'follow-remote-cursor');
      final showCursor = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'show-remote-cursor');
      bool muteRemoteSpeakers = false;
      try {
        muteRemoteSpeakers =
            PeerBoolOption.find(widget.id, 'solunar-mute-remote-speakers').value;
      } catch (_) {
        final muteRemoteSpeakersRaw = await bind.sessionGetOption(
            sessionId: _sessionId, arg: 'solunar-mute-remote-speakers');
        muteRemoteSpeakers = muteRemoteSpeakersRaw == 'Y';
      }
      final muteAudio = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'disable-audio');
      final disableClipboard = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'disable-clipboard');
      final peerAdaptiveResRaw = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-adaptive-resolution');
      final adaptiveResRaw =
          (peerAdaptiveResRaw != null && peerAdaptiveResRaw.isNotEmpty)
              ? peerAdaptiveResRaw
              : await bind.mainGetOption(key: 'solunar-adaptive-resolution');
      final adaptiveRes = (adaptiveResRaw == null || adaptiveResRaw.isEmpty)
          ? true
          : (adaptiveResRaw == 'Y' || adaptiveResRaw.toLowerCase() == 'true');

      String viewMode = 'adaptive';
      if (viewStyleRaw == kRemoteViewStyleOriginal) {
        viewMode =
            scrollStyleRaw == kRemoteScrollStyleBar ? 'scroll' : 'original';
      }

      if (!mounted) return;
      setState(() {
        _currentDisplay = _pi.currentDisplay;
        _viewMode = viewMode;
        _individualWindows = individual;
        _useAllMyDisplays = useAllMyDisplays;
        _followRemoteCursor = followCursor;
        _showRemoteCursor = showCursor;
        _muteRemoteSpeakers = muteRemoteSpeakers;
        _muteAudio = muteAudio;
        _disableClipboard = disableClipboard;
        _adaptiveResolution = adaptiveRes;
        _loaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  Future<void> _switchDisplay(int displayIdx) async {
    if (_currentDisplay == displayIdx && !_isFullscreenMode) return;
    setState(() => _currentDisplay = displayIdx);
    if (_isFullscreenMode) {
      if (!isMainDesktopWindow) {
        await DesktopMultiWindow.invokeMethod(
          kMainWindowId,
          kWindowEventSolunarAuxDisplayPicked,
          jsonEncode({
            'fromWindowId': stateGlobal.windowId,
            'id': widget.id,
            'display': displayIdx,
            'allowMultiDisplay': _useAllMyDisplays,
          }),
        );
      } else {
        await SolunarDisplayLayoutManager.instance.applyFullscreenDistribution(
          peerId: widget.id,
          ffi: widget.ffi,
          selectedRemoteDisplay: displayIdx,
          allowMultiDisplay: _useAllMyDisplays,
        );
      }
      return;
    }
    openMonitorInTheSameTab(displayIdx, widget.ffi, _pi,
        updateCursorPos: false);
    if (Get.isRegistered<SolunarAppState>()) {
      Get.find<SolunarAppState>()
          .syncActiveWindowedDisplayTab(widget.id, displayIdx);
    }
  }

  Future<void> _setViewMode(String mode) async {
    if (_viewMode == mode) return;
    setState(() => _viewMode = mode);
    if (mode == 'adaptive') {
      await bind.sessionSetViewStyle(
          sessionId: _sessionId, value: kRemoteViewStyleAdaptive);
      widget.ffi.canvasModel.updateViewStyle();
    } else if (mode == 'original') {
      await bind.sessionSetViewStyle(
          sessionId: _sessionId, value: kRemoteViewStyleOriginal);
      await bind.sessionSetScrollStyle(
          sessionId: _sessionId, value: kRemoteScrollStyleAuto);
      widget.ffi.canvasModel.updateViewStyle();
      widget.ffi.canvasModel.updateScrollStyle();
    } else if (mode == 'scroll') {
      await bind.sessionSetViewStyle(
          sessionId: _sessionId, value: kRemoteViewStyleOriginal);
      await bind.sessionSetScrollStyle(
          sessionId: _sessionId, value: kRemoteScrollStyleBar);
      widget.ffi.canvasModel.updateViewStyle();
      widget.ffi.canvasModel.updateScrollStyle();
    }
  }

  /// Detects legacy macOS hosts that report logical point modes instead of
  /// physical pixel modes when a HiDPI scale factor is active, returning the
  /// scale multiplier needed to display physical pixels while still sending
  /// the host's native mode values.
  double _macLogicalScale(
    Display? display,
    List<Resolution> reported,
  ) {
    if (_pi.platform != kPeerPlatformMacOS || display == null) return 1.0;
    final scale = display.scale;
    if (scale <= 1.01 || display.width <= 0 || display.height <= 0) return 1.0;
    final hasExactPhysical = reported
        .any((r) => r.width == display.width && r.height == display.height);
    if (hasExactPhysical) return 1.0;
    final hasScaledMatch = reported.any((r) =>
        (r.width * scale).round() == display.width &&
        (r.height * scale).round() == display.height);
    return hasScaledMatch ? scale : 1.0;
  }

  /// Curates up to 12 resolutions prioritizing 6K/5K/4K/16:10/16:9 physical
  /// standards, always keeping the currently active resolution in the list.
  /// On virtual displays, always offers 16:10 4K/2.5K/Retina quick presets
  /// even when the driver omits them from its top reported modes.
  List<_ResOption> _curatedResolutions(
    List<Resolution> reported, {
    required bool isVirtualDisplay,
    required int curW,
    required int curH,
    required double macLogicalScale,
  }) {
    const preferredOrder = <(int, int)>[
      (6016, 3384), // 6K 16:9
      (5120, 2880), // 5K 16:9
      (4096, 2304), // 4K+ 16:9 (macOS HiDPI)
      (3840, 2400), // 4K 16:10
      (3840, 2160), // 4K 16:9
      (3456, 2234), // MacBook Pro 16"
      (3024, 1964), // MacBook Pro 14"
      (2880, 1800), // Retina 16:10
      (2560, 1600), // 2.5K 16:10
      (2560, 1440), // 2K 16:9
      (1920, 1200), // FHD+ 16:10
      (1920, 1080), // 1080p 16:9
    ];
    const virtualGuaranteed16x10 = <(int, int)>[
      (3840, 2400),
      (2880, 1800),
      (2560, 1600),
      (1920, 1200),
    ];

    final reportedByDisplayKey = <String, _ResOption>{};
    final reportedOptions = <_ResOption>[];
    for (final r in reported) {
      final dw = (r.width * macLogicalScale).round();
      final dh = (r.height * macLogicalScale).round();
      final key = '${dw}x$dh';
      if (!reportedByDisplayKey.containsKey(key)) {
        final opt = _ResOption(
          displayWidth: dw,
          displayHeight: dh,
          sendWidth: r.width,
          sendHeight: r.height,
        );
        reportedByDisplayKey[key] = opt;
        reportedOptions.add(opt);
      }
    }

    final result = <_ResOption>[];
    final added = <String>{};

    void addOpt(_ResOption opt) {
      final key = '${opt.displayWidth}x${opt.displayHeight}';
      if (added.add(key)) {
        result.add(opt);
      }
    }

    for (final (w, h) in preferredOrder) {
      final key = '${w}x$h';
      final existing = reportedByDisplayKey[key];
      if (existing != null) {
        addOpt(existing);
      } else if (isVirtualDisplay && virtualGuaranteed16x10.contains((w, h))) {
        addOpt(_ResOption(
          displayWidth: w,
          displayHeight: h,
          sendWidth: w,
          sendHeight: h,
        ));
      }
    }
    for (final opt in reportedOptions) {
      if (result.length >= 12) break;
      addOpt(opt);
    }

    final curated = result.take(12).toList();
    if (curW > 0 && curH > 0) {
      final activeKey = '${curW}x$curH';
      final hasActive = curated.any(
        (o) => o.displayWidth == curW && o.displayHeight == curH,
      );
      if (!hasActive) {
        final activeOpt = reportedByDisplayKey[activeKey];
        if (activeOpt != null) {
          if (curated.length >= 12) {
            curated[curated.length - 1] = activeOpt;
          } else {
            curated.add(activeOpt);
          }
        }
      }
    }
    return curated;
  }

  Future<void> _changeResolution(int w, int h) async {
    if (_pi.currentDisplay == kAllDisplayValue) return;
    await bind.sessionChangeResolution(
      sessionId: _sessionId,
      display: _pi.currentDisplay,
      width: w,
      height: h,
    );
  }

  Future<void> _toggleWindowedDisplayTabs(bool value) async {
    setState(() => _individualWindows = value);
    await bind.sessionSetDisplaysAsIndividualWindows(
        sessionId: _sessionId, value: value ? 'Y' : 'N');
    if (!Get.isRegistered<SolunarAppState>()) return;
    final appState = Get.find<SolunarAppState>();
    if (value && _pi.displays.length > 1) {
      final active = _pi.currentDisplay == kAllDisplayValue
          ? 0
          : _pi.currentDisplay;
      if (_pi.currentDisplay == kAllDisplayValue) {
        openMonitorInTheSameTab(0, widget.ffi, _pi, updateCursorPos: false);
      }
      appState.setWindowedDisplayTabs(
        peerId: widget.id,
        displayCount: _pi.displays.length,
        activeDisplay: active,
      );
    } else {
      appState.collapseWindowedDisplayTabs(widget.id);
    }
  }

  Future<void> _toggleFullscreenMultiDisplay(bool value) async {
    setState(() => _useAllMyDisplays = value);
    await bind.sessionSetUseAllMyDisplaysForTheRemoteSession(
        sessionId: _sessionId, value: value ? 'Y' : 'N');
    if (!_isFullscreenMode || _pi.displays.length <= 1) return;
    final selected =
        _pi.currentDisplay == kAllDisplayValue ? 0 : _pi.currentDisplay;
    if (!isMainDesktopWindow) {
      await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventSolunarAuxDisplayPicked,
        jsonEncode({
          'fromWindowId': stateGlobal.windowId,
          'id': widget.id,
          'display': selected,
          'allowMultiDisplay': value,
        }),
      );
    } else {
      await SolunarDisplayLayoutManager.instance.applyFullscreenDistribution(
        peerId: widget.id,
        ffi: widget.ffi,
        selectedRemoteDisplay: selected,
        allowMultiDisplay: value,
      );
    }
  }

  Future<void> _openDisplayArrangementDialog() async {
    // Capture everything before closing the dropdown menu, because closing the
    // menu unmounts `_SolunarDisplayPanelState` (`mounted` becomes false before
    // the user finishes dragging and clicks "应用编排").
    final peerId = widget.id;
    final ffi = widget.ffi;
    final sessionId = _sessionId;
    final wasUseAll = _useAllMyDisplays;
    final displays = List<Display>.from(_pi.displays);
    final navContext = Navigator.of(context, rootNavigator: true).context;

    // Keep Raw Fullscreen Input suspended across menu close -> dialog open so
    // native NSEvent interception never steals clicks from the modal dialog.
    RemoteToolbar.onToolbarMenuOpened();
    MenuController.maybeOf(context)?.close();

    SolunarArrangementResult? result;
    final manager = SolunarDisplayLayoutManager.instance;
    try {
      final localScreens = await manager.fetchLocalScreens();
      if (!navContext.mounted) return;
      Map<int, List<int>> initialAssignments = {};
      List<SolunarCanvasLayer>? initialLayers;
      Map<int, Rect>? initialPhysicalViewportsMm;
      if (isMainDesktopWindow) {
        await manager.loadPersistedLayoutIfNeeded(
          peerId: peerId,
          remoteCount: displays.length,
          localScreens: localScreens,
        );
        initialLayers = manager.customLayers;
        initialPhysicalViewportsMm = manager.customPhysicalViewportsMm;
        initialAssignments =
            manager.customArrangement ?? manager.activeAssignments;
      } else {
        try {
          final raw = await DesktopMultiWindow.invokeMethod(
            kMainWindowId,
            kWindowEventSolunarGetLayers,
            '',
          );
          if (raw is String && raw.isNotEmpty) {
            final decoded = jsonDecode(raw) as Map<String, dynamic>;
            final rawLayers = decoded['layers'] as List<dynamic>?;
            if (rawLayers != null && rawLayers.isNotEmpty) {
              initialLayers = rawLayers
                  .whereType<Map<String, dynamic>>()
                  .map(SolunarCanvasLayer.fromJson)
                  .toList();
            }
            final rawVps = decoded['physicalViewportsMm'];
            if (rawVps is Map<String, dynamic> && rawVps.isNotEmpty) {
              initialPhysicalViewportsMm = {};
              for (final e in rawVps.entries) {
                final k = int.tryParse(e.key);
                final v = e.value;
                if (k != null && v is Map<String, dynamic>) {
                  initialPhysicalViewportsMm[k] = Rect.fromLTWH(
                    (v['l'] as num).toDouble(),
                    (v['t'] as num).toDouble(),
                    (v['w'] as num).toDouble(),
                    (v['h'] as num).toDouble(),
                  );
                }
              }
            }
            final rawAssign =
                decoded['assignments'] as Map<String, dynamic>? ?? const {};
            for (final e in rawAssign.entries) {
              final k = int.tryParse(e.key);
              if (k != null && e.value is List) {
                initialAssignments[k] =
                    (e.value as List).map((v) => (v as num).toInt()).toList();
              }
            }
          }
        } catch (_) {}
      }
      final pi = ffi.ffiModel.pi;
      final viewOnly = ffi.ffiModel.viewOnly;
      final privacyModeState = PrivacyModeState.find(peerId);
      final privacyBlocksVirtualDisplay = privacyModeState.isNotEmpty &&
          !allowVirtualDisplayInPrivacyMode(pi, privacyModeState.value);
      final canVirtualDisplay = showVirtualDisplayMenu(ffi) &&
          ffi.connType == ConnType.defaultConn &&
          !viewOnly &&
          !privacyBlocksVirtualDisplay;

      int getVirtualCount() => pi.isAmyuniIdd
          ? pi.amyuniVirtualDisplayCount
          : (pi.isRustDeskIdd
              ? pi.RustDeskVirtualDisplays.length
              : (pi.platform == kPeerPlatformMacOS
                  ? pi.macosVirtualDisplayCount
                  : 0));

      result = await showSolunarDisplayArrangementDialog(
        context: navContext,
        localScreens: localScreens,
        remoteDisplays: displays,
        liveRemoteDisplays: pi.displays,
        livePlatformAdditionsVersion: pi.platformAdditionsVersion,
        initialAssignments: initialAssignments,
        initialLayers: initialLayers,
        initialPhysicalViewportsMm: initialPhysicalViewportsMm,
        canManageVirtualDisplay: canVirtualDisplay,
        getVirtualDisplayCount: getVirtualCount,
        isVirtualDisplay: (idx) {
          final list = pi.displays;
          if (idx < 0 || idx >= list.length) return false;
          if (list[idx].isVirtualDisplayResolution) return true;
          final vCount = getVirtualCount();
          return vCount > 0 && idx >= list.length - vCount;
        },
        onAddVirtualDisplay: canVirtualDisplay
            ? () async {
                if (pi.isAmyuniIdd) {
                  if (pi.amyuniVirtualDisplayCount >= 4) return;
                  await bind.sessionToggleVirtualDisplay(
                    sessionId: sessionId,
                    index: 0,
                    on: true,
                  );
                } else if (pi.isRustDeskIdd) {
                  final used = pi.RustDeskVirtualDisplays;
                  for (var i = 1; i <= kMaxVirtualDisplayCount; i++) {
                    if (!used.contains(i)) {
                      await bind.sessionToggleVirtualDisplay(
                        sessionId: sessionId,
                        index: i,
                        on: true,
                      );
                      break;
                    }
                  }
                } else if (pi.platform == kPeerPlatformMacOS) {
                  await bind.sessionToggleVirtualDisplay(
                    sessionId: sessionId,
                    index: 0,
                    on: true,
                  );
                }
              }
            : null,
        onRemoveVirtualDisplay: canVirtualDisplay
            ? () async {
                if (pi.isAmyuniIdd) {
                  if (pi.amyuniVirtualDisplayCount <= 0) return;
                  await bind.sessionToggleVirtualDisplay(
                    sessionId: sessionId,
                    index: 0,
                    on: false,
                  );
                } else if (pi.isRustDeskIdd) {
                  await bind.sessionToggleVirtualDisplay(
                    sessionId: sessionId,
                    index: kAllVirtualDisplay,
                    on: false,
                  );
                } else if (pi.platform == kPeerPlatformMacOS) {
                  await bind.sessionToggleVirtualDisplay(
                    sessionId: sessionId,
                    index: 0,
                    on: false,
                  );
                }
              }
            : null,
        onChangeRemoteResolution: !viewOnly
            ? (displayIdx, w, h) async {
                await bind.sessionChangeResolution(
                  sessionId: sessionId,
                  display: displayIdx,
                  width: w,
                  height: h,
                );
              }
            : null,
      );
    } finally {
      RemoteToolbar.onToolbarMenuClosed();
    }
    if (result == null) return;
    final liveDisplayCount = ffi.ffiModel.pi.displays.length;
    if (!wasUseAll && (liveDisplayCount > 1 || displays.length > 1)) {
      if (mounted) {
        setState(() => _useAllMyDisplays = true);
      }
      await bind.sessionSetUseAllMyDisplaysForTheRemoteSession(
          sessionId: sessionId, value: 'Y');
    }
    if (isMainDesktopWindow) {
      await manager.applyFreeCanvasLayers(
        peerId: peerId,
        ffi: ffi,
        layers: result.layers,
        physicalViewportsMm: result.physicalViewportsMm,
      );
    } else {
      await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventSolunarApplyLayers,
        jsonEncode({
          'id': peerId,
          'layers': result.layers.map((l) => l.toJson()).toList(),
          'physicalViewportsMm': {
            for (final e in result.physicalViewportsMm.entries)
              e.key.toString(): {
                'l': e.value.left,
                't': e.value.top,
                'w': e.value.width,
                'h': e.value.height,
              },
          },
        }),
      );
    }
  }

  Future<void> _toggleFollowCursor(bool value) async {
    setState(() => _followRemoteCursor = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'follow-remote-cursor');
  }

  Future<void> _toggleShowRemoteCursor(bool value) async {
    setState(() => _showRemoteCursor = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'show-remote-cursor');
    try {
      ShowRemoteCursorState.find(widget.id).value = value;
    } catch (_) {}
  }

  Future<void> _toggleMuteRemoteSpeakers(bool value) async {
    widget.ffi.qualityMonitorModel.expectHostMute(value);
    setState(() => _muteRemoteSpeakers = value);
    try {
      PeerBoolOption.find(widget.id, 'solunar-mute-remote-speakers').value =
          value;
    } catch (_) {}
    await bind.sessionPeerOption(
      sessionId: _sessionId,
      name: 'solunar-mute-remote-speakers',
      value: value ? 'Y' : 'N',
    );
  }

  Future<void> _toggleMuteAudio(bool value) async {
    setState(() => _muteAudio = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'disable-audio');
  }

  Future<void> _toggleDisableClipboard(bool value) async {
    setState(() => _disableClipboard = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'disable-clipboard');
  }

  Future<void> _toggleAdaptiveResolution(bool value) async {
    setState(() => _adaptiveResolution = value);
    await bind.sessionPeerOption(
      sessionId: _sessionId,
      name: 'solunar-adaptive-resolution',
      value: value ? 'Y' : 'N',
    );
    if (!value || !mounted) return;
    int targetW = 0;
    int targetH = 0;
    try {
      final manager = SolunarDisplayLayoutManager.instance;
      final screens = await manager.fetchLocalScreens();
      if (screens.isNotEmpty) {
        final localIdx = await manager.detectWindowLocalScreenIndex(
          screens,
          windowId: stateGlobal.windowId,
        );
        final screen = screens.firstWhere(
          (s) => s.index == localIdx,
          orElse: () => screens.first,
        );
        targetW = screen.widthPx;
        targetH = screen.heightPx;
      }
    } catch (_) {}
    if (!mounted) return;
    if (targetW < 1280 || targetH < 720) {
      final mq = MediaQuery.of(context);
      targetW = (mq.size.width * mq.devicePixelRatio).round();
      targetH = (mq.size.height * mq.devicePixelRatio).round();
    }
    if (targetW <= 0 || targetH <= 0) return;
    int bestW = targetW;
    int bestH = targetH;
    final resolutions = _pi.resolutions;
    final currentDisplayObj = _pi.tryGetDisplayIfNotAllDisplay();
    final macScale = _macLogicalScale(currentDisplayObj, resolutions);
    if (resolutions.isNotEmpty) {
      int bestDist = 1 << 30;
      for (final r in resolutions) {
        final dw = ((r.width * macScale).round() - targetW).abs();
        final dh = ((r.height * macScale).round() - targetH).abs();
        final dist = dw + dh;
        if (dist < bestDist) {
          bestDist = dist;
          bestW = r.width;
          bestH = r.height;
        }
      }
    }
    await _changeResolution(bestW, bestH);
  }

  bool _macVirtualDisplayRequested = false;
  bool _addingVirtualDisplay = false;

  Future<void> _addVirtualDisplay() async {
    if (_addingVirtualDisplay) return;
    if (_pi.isAmyuniIdd && _pi.amyuniVirtualDisplayCount >= 4) return;
    setState(() => _addingVirtualDisplay = true);
    try {
      MenuController.maybeOf(context)?.close();
      if (_pi.isAmyuniIdd) {
        await bind.sessionToggleVirtualDisplay(
          sessionId: _sessionId,
          index: 0,
          on: true,
        );
      } else if (_pi.isRustDeskIdd) {
        final used = _pi.RustDeskVirtualDisplays;
        for (var i = 1; i <= kMaxVirtualDisplayCount; i++) {
          if (!used.contains(i)) {
            await bind.sessionToggleVirtualDisplay(
              sessionId: _sessionId,
              index: i,
              on: true,
            );
            break;
          }
        }
      } else if (_pi.platform == kPeerPlatformMacOS) {
        await bind.sessionToggleVirtualDisplay(
          sessionId: _sessionId,
          index: 0,
          on: true,
        );
        _macVirtualDisplayRequested = true;
      }
    } finally {
      _addingVirtualDisplay = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _removeVirtualDisplay() async {
    if (_pi.isAmyuniIdd && _pi.amyuniVirtualDisplayCount <= 0) return;
    MenuController.maybeOf(context)?.close();
    if (_pi.isAmyuniIdd) {
      await bind.sessionToggleVirtualDisplay(
        sessionId: _sessionId,
        index: 0,
        on: false,
      );
    } else if (_pi.isRustDeskIdd) {
      await bind.sessionToggleVirtualDisplay(
        sessionId: _sessionId,
        index: kAllVirtualDisplay,
        on: false,
      );
    } else if (_pi.platform == kPeerPlatformMacOS) {
      await bind.sessionToggleVirtualDisplay(
        sessionId: _sessionId,
        index: 0,
        on: false,
      );
      _macVirtualDisplayRequested = false;
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final accent = const Color(0xFF818CF8);
    final surfaceCard = const Color(0xFF0C101B);
    final selectedBg = const Color(0xFF1F2740);
    final mutedText = const Color(0xFF8E96B0);
    final primaryText = const Color(0xFFF1F4FD);

    final displays = _pi.displays;
    final displayCount = displays.isEmpty ? 1 : displays.length;
    final hasMultiDisplay = displays.length > 1;
    final currentDisplayObj = (displays.isNotEmpty &&
            _currentDisplay >= 0 &&
            _currentDisplay < displays.length)
        ? displays[_currentDisplay]
        : (displays.isNotEmpty ? displays[0] : null);
    final curW = currentDisplayObj?.width ?? 0;
    final curH = currentDisplayObj?.height ?? 0;
    final resolutions = _pi.resolutions;
    final macScale = _macLogicalScale(currentDisplayObj, resolutions);
    final origDisplayW = currentDisplayObj != null
        ? (currentDisplayObj.originalWidth * macScale).round()
        : 0;
    final origDisplayH = currentDisplayObj != null
        ? (currentDisplayObj.originalHeight * macScale).round()
        : 0;
    final viewOnly = widget.ffi.ffiModel.viewOnly;

    final gridTiles = <Widget>[];
    for (int i = 0; i < displayCount; i++) {
      final isSelected = _currentDisplay == i;
      final title = i == 0
          ? st('显示器 1 (主)')
          : '${st('显示器')} ${i + 1}';
      gridTiles.add(_displayTile(
        label: title,
        selected: isSelected,
        enabled: true,
        accent: accent,
        onTap: () => _switchDisplay(i),
      ));
    }
    gridTiles.add(_displayTile(
      label: st('全部显示器'),
      selected: _currentDisplay == kAllDisplayValue,
      enabled: hasMultiDisplay,
      accent: accent,
      onTap: hasMultiDisplay ? () => _switchDisplay(kAllDisplayValue) : null,
    ));
    if (_isFullscreenMode) {
      gridTiles.add(_displayTile(
        label: st('屏幕编排...'),
        selected: false,
        enabled: true,
        accent: accent,
        onTap: _openDisplayArrangementDialog,
      ));
    }
    final privacyModeState = PrivacyModeState.find(widget.id);
    final privacyBlocksVirtualDisplay = privacyModeState.isNotEmpty &&
        !allowVirtualDisplayInPrivacyMode(_pi, privacyModeState.value);
    final canVirtualDisplay = showVirtualDisplayMenu(widget.ffi) &&
        widget.ffi.connType == ConnType.defaultConn &&
        !viewOnly &&
        !privacyBlocksVirtualDisplay;
    final virtualCount = _pi.isAmyuniIdd
        ? _pi.amyuniVirtualDisplayCount
        : (_pi.isRustDeskIdd
            ? _pi.RustDeskVirtualDisplays.length
            : (_pi.platform == kPeerPlatformMacOS
                ? (_pi.macosVirtualDisplayCount > 0
                    ? _pi.macosVirtualDisplayCount
                    : (_macVirtualDisplayRequested ? 1 : 0))
                : 0));

    final canAddVirtual =
        canVirtualDisplay && virtualCount < 4 && !_addingVirtualDisplay;
    final addVirtualTile = _displayTile(
      label: _addingVirtualDisplay ? st('创建虚拟屏中...') : st('+ 虚拟显示器'),
      selected: virtualCount > 0,
      enabled: canAddVirtual,
      badge: virtualCount > 0 ? '+$virtualCount' : null,
      accent: accent,
      onTap: canAddVirtual ? _addVirtualDisplay : null,
    );
    gridTiles.add(privacyBlocksVirtualDisplay
        ? Tooltip(
            message: st('当前隐私屏模式不支持增删虚拟显示器'),
            child: addVirtualTile,
          )
        : addVirtualTile);
    if (canVirtualDisplay && virtualCount > 0) {
      gridTiles.add(_displayTile(
        label: st('移除虚拟屏'),
        selected: false,
        enabled: true,
        accent: const Color(0xFFF87171),
        onTap: _removeVirtualDisplay,
      ));
    }

    // Pair tiles into 2-column rows
    final gridRows = <Widget>[];
    for (int i = 0; i < gridTiles.length; i += 2) {
      gridRows.add(
        Row(
          children: [
            Expanded(child: gridTiles[i]),
            const SizedBox(width: 8),
            Expanded(
              child: i + 1 < gridTiles.length
                  ? gridTiles[i + 1]
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      );
      if (i + 2 < gridTiles.length) {
        gridRows.add(const SizedBox(height: 8));
      }
    }

    return Container(
      width: 356,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        color: const Color(0xFF111521),
        borderRadius: BorderRadius.circular(14),
      ),
      child: !_loaded
          ? const SizedBox(
              height: 140,
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Row(
                  children: [
                    Text(
                      st('远程显示器'),
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: primaryText,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      virtualCount > 0
                          ? '${(displayCount - virtualCount).clamp(0, displayCount)} ${st('物理')} + $virtualCount ${st('虚拟')}'
                          : '$displayCount ${st('块物理屏')}',
                      style: TextStyle(
                        fontSize: 12,
                        color: mutedText,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // 2-column Display Grid
                ...gridRows,
                const SizedBox(height: 14),

                // View Style (moved from Stream Quality)
                _sectionLabel(st('视图比例'), mutedText),
                const SizedBox(height: 6),
                _segmentedRow<String>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: [
                    _DispSegItem('adaptive', st('自适应')),
                    _DispSegItem('original', st('原始 1:1')),
                    _DispSegItem('scroll', st('滚动视图')),
                  ],
                  selected: _viewMode,
                  onTap: _setViewMode,
                ),

                // Remote Resolution selector
                if (curW > 0 && curH > 0) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      _sectionLabel(st('远程分辨率'), mutedText),
                      const Spacer(),
                      Text(
                        '$curW×$curH',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: accent,
                        ),
                      ),
                    ],
                  ),
                  if (resolutions.isNotEmpty &&
                      _currentDisplay != kAllDisplayValue &&
                      !viewOnly) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (currentDisplayObj != null &&
                            currentDisplayObj.originalWidth > 0 &&
                            currentDisplayObj.originalHeight > 0 &&
                            !currentDisplayObj.isOriginalResolution)
                          _resChip(
                            label:
                                '${st('原始')} ($origDisplayW×$origDisplayH)',
                            selected: false,
                            accent: accent,
                            onTap: () => _changeResolution(
                              currentDisplayObj.originalWidth,
                              currentDisplayObj.originalHeight,
                            ),
                          ),
                        ..._curatedResolutions(
                          resolutions,
                          isVirtualDisplay:
                              _pi.isRustDeskIdd || _pi.amyuniVirtualDisplayCount > 0,
                          curW: curW,
                          curH: curH,
                          macLogicalScale: macScale,
                        ).map((opt) {
                          final selected = opt.displayWidth == curW &&
                              opt.displayHeight == curH;
                          return _resChip(
                            label: '${opt.displayWidth}×${opt.displayHeight}',
                            selected: selected,
                            accent: accent,
                            onTap: () => _changeResolution(
                              opt.sendWidth,
                              opt.sendHeight,
                            ),
                          );
                        }),
                      ],
                    ),
                  ],
                ],

                const SizedBox(height: 12),
                Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                const SizedBox(height: 6),

                // Display & Session toggles
                if (_isFullscreenMode)
                  _toggleRow(
                    label: st('全屏使用多台显示器'),
                    value: _useAllMyDisplays,
                    enabled: hasMultiDisplay,
                    onChanged:
                        hasMultiDisplay ? _toggleFullscreenMultiDisplay : null,
                    accent: accent,
                  )
                else
                  _toggleRow(
                    label: st('多屏分标签显示'),
                    value: _individualWindows,
                    enabled: hasMultiDisplay,
                    onChanged:
                        hasMultiDisplay ? _toggleWindowedDisplayTabs : null,
                    accent: accent,
                  ),
                _toggleRow(
                  label: st('跟随远程鼠标自动切屏'),
                  value: _followRemoteCursor,
                  enabled: hasMultiDisplay,
                  onChanged: hasMultiDisplay ? _toggleFollowCursor : null,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('显示远程鼠标光标'),
                  value: _showRemoteCursor,
                  enabled: !viewOnly,
                  onChanged: viewOnly ? null : _toggleShowRemoteCursor,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('自适应远程分辨率'),
                  value: _adaptiveResolution,
                  enabled: !viewOnly && _currentDisplay != kAllDisplayValue,
                  onChanged: (!viewOnly && _currentDisplay != kAllDisplayValue)
                      ? _toggleAdaptiveResolution
                      : null,
                  accent: accent,
                ),
              ],
            ),
    );
  }

  Widget _displayTile({
    required String label,
    required bool selected,
    required bool enabled,
    required Color accent,
    String? badge,
    VoidCallback? onTap,
    VoidCallback? onDetach,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF19203A) : const Color(0xFF151926),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected
                ? accent.withOpacity(0.75)
                : Colors.white.withOpacity(0.10),
            width: selected ? 1.2 : 1,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: !enabled
                      ? const Color(0xFF6B738C)
                      : (selected ? accent : const Color(0xFFE2E6F3)),
                ),
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 4),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.06),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  badge,
                  style: const TextStyle(
                    fontSize: 9.5,
                    color: Color(0xFF8E96B0),
                  ),
                ),
              ),
            ],
            if (onDetach != null) ...[
              const SizedBox(width: 4),
              Tooltip(
                message: st('在独立窗口打开此显示器'),
                child: InkWell(
                  onTap: onDetach,
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(
                      Icons.open_in_new_rounded,
                      size: 13,
                      color: selected ? accent : const Color(0xFF8E96B0),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _resChip({
    required String label,
    required bool selected,
    required Color accent,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF1F2740) : const Color(0xFF0C101B),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected
                ? accent.withOpacity(0.65)
                : Colors.white.withOpacity(0.08),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? Colors.white : const Color(0xFFA2A9C2),
          ),
        ),
      ),
    );
  }

  Widget _sectionLabel(String text, Color color) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
        color: color,
      ),
    );
  }

  Widget _segmentedRow<T>({
    required Color bg,
    required Color selectedBg,
    required List<_DispSegItem<T>> items,
    required T? selected,
    required Future<void> Function(T) onTap,
  }) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: Colors.white.withOpacity(0.06)),
      ),
      child: Row(
        children: items.map((item) {
          final isSelected = selected == item.value;
          return Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onTap(item.value),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                decoration: BoxDecoration(
                  color: isSelected ? selectedBg : Colors.transparent,
                  borderRadius: BorderRadius.circular(6.5),
                  border: isSelected
                      ? Border.all(color: Colors.white.withOpacity(0.10))
                      : null,
                ),
                child: Text(
                  item.label,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                    color: isSelected
                        ? const Color(0xFFFFFFFF)
                        : const Color(0xFFA2A9C2),
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _toggleRow({
    required String label,
    required bool value,
    required bool enabled,
    required ValueChanged<bool>? onChanged,
    required Color accent,
    String? badge,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: enabled
                          ? const Color(0xFFE6EAF7)
                          : const Color(0xFF7D859E),
                    ),
                  ),
                ),
                if (badge != null) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.06),
                      borderRadius: BorderRadius.circular(4),
                      border:
                          Border.all(color: Colors.white.withOpacity(0.10)),
                    ),
                    child: Text(
                      badge,
                      style: const TextStyle(
                        fontSize: 10,
                        color: Color(0xFF8E96B0),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Transform.scale(
            scale: 0.78,
            alignment: Alignment.centerRight,
            child: Switch(
              value: value,
              onChanged: enabled ? onChanged : null,
              activeColor: Colors.white,
              activeTrackColor: accent,
              inactiveThumbColor: Colors.white.withOpacity(0.75),
              inactiveTrackColor: Colors.white.withOpacity(0.14),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }
}

class _DispSegItem<T> {
  final T value;
  final String label;

  const _DispSegItem(this.value, this.label);
}

class _ResOption {
  final int displayWidth;
  final int displayHeight;
  final int sendWidth;
  final int sendHeight;

  const _ResOption({
    required this.displayWidth,
    required this.displayHeight,
    required this.sendWidth,
    required this.sendHeight,
  });
}
