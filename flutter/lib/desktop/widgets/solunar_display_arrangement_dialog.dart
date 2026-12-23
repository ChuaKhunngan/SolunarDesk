import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/solunar/canvas/solunar_canvas_compositor.dart';
import 'package:flutter_hbb/solunar/services/solunar_display_layout_manager.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';

/// Combined result returned when the user applies their SolunarCanvas layout:
/// both the remote display free layers and any calibrated local physical monitor
/// rects (all in real-world millimeters `mm`).
class SolunarArrangementResult {
  const SolunarArrangementResult({
    required this.layers,
    required this.physicalViewportsMm,
  });

  final List<SolunarCanvasLayer> layers;
  final Map<int, Rect> physicalViewportsMm;
}

/// Opens the SolunarCanvas Spatial Display Arrangement dialog.
///
/// - Full-bleed physical-millimeter spatial stage with floating command island,
///   bottom display dock, and detached right context inspector.
/// - Supports free drag/resize, explicit Z-order, half-off-edge crop, 16:9 &
///   16:10 presets, cross-screen spanning, and manual exact size entry.
/// - Local monitors can be calibrated by dragging (non-overlapping), corner
///   resizing, diagonal/mm numeric input, inch presets, or one-click native reset.
Future<SolunarArrangementResult?> showSolunarDisplayArrangementDialog({
  required BuildContext context,
  required List<SolunarLocalScreen> localScreens,
  required List<Display> remoteDisplays,
  required Map<int, List<int>> initialAssignments,
  List<SolunarCanvasLayer>? initialLayers,
  Map<int, Rect>? initialPhysicalViewportsMm,
  RxList<Display>? liveRemoteDisplays,
  RxInt? livePlatformAdditionsVersion,
  bool canManageVirtualDisplay = false,
  int Function()? getVirtualDisplayCount,
  bool Function(int displayIndex)? isVirtualDisplay,
  Future<void> Function()? onAddVirtualDisplay,
  Future<void> Function()? onRemoveVirtualDisplay,
  Future<void> Function(int displayIndex, int width, int height)?
      onChangeRemoteResolution,
}) {
  return showDialog<SolunarArrangementResult>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.72),
    builder: (ctx) => _SolunarFreeLayerCanvasDialog(
      localScreens: localScreens,
      remoteDisplays: remoteDisplays,
      liveRemoteDisplays: liveRemoteDisplays,
      livePlatformAdditionsVersion: livePlatformAdditionsVersion,
      initialAssignments: initialAssignments,
      initialLayers: initialLayers,
      initialPhysicalViewportsMm: initialPhysicalViewportsMm,
      canManageVirtualDisplay: canManageVirtualDisplay,
      getVirtualDisplayCount: getVirtualDisplayCount,
      isVirtualDisplay: isVirtualDisplay,
      onAddVirtualDisplay: onAddVirtualDisplay,
      onRemoveVirtualDisplay: onRemoveVirtualDisplay,
      onChangeRemoteResolution: onChangeRemoteResolution,
    ),
  );
}

enum _CanvasEditMode {
  remoteLayers,
  localMonitors,
}

class _SnapPreview {
  const _SnapPreview({
    required this.rect,
    required this.label,
  });

  final Rect rect;
  final String label;
}

class _SolunarFreeLayerCanvasDialog extends StatefulWidget {
  const _SolunarFreeLayerCanvasDialog({
    required this.localScreens,
    required this.remoteDisplays,
    required this.initialAssignments,
    this.initialLayers,
    this.initialPhysicalViewportsMm,
    this.liveRemoteDisplays,
    this.livePlatformAdditionsVersion,
    this.canManageVirtualDisplay = false,
    this.getVirtualDisplayCount,
    this.isVirtualDisplay,
    this.onAddVirtualDisplay,
    this.onRemoveVirtualDisplay,
    this.onChangeRemoteResolution,
  });

  final List<SolunarLocalScreen> localScreens;
  final List<Display> remoteDisplays;
  final RxList<Display>? liveRemoteDisplays;
  final RxInt? livePlatformAdditionsVersion;
  final Map<int, List<int>> initialAssignments;
  final List<SolunarCanvasLayer>? initialLayers;
  final Map<int, Rect>? initialPhysicalViewportsMm;
  final bool canManageVirtualDisplay;
  final int Function()? getVirtualDisplayCount;
  final bool Function(int displayIndex)? isVirtualDisplay;
  final Future<void> Function()? onAddVirtualDisplay;
  final Future<void> Function()? onRemoveVirtualDisplay;
  final Future<void> Function(int displayIndex, int width, int height)?
      onChangeRemoteResolution;

  @override
  State<_SolunarFreeLayerCanvasDialog> createState() =>
      _SolunarFreeLayerCanvasDialogState();
}

class _SolunarFreeLayerCanvasDialogState
    extends State<_SolunarFreeLayerCanvasDialog> {
  // Restrained Dark-Pro Palette (clean, high-craft studio neutral)
  static const Color _bgStage = Color(0xFF0B0E17);
  static const Color _bgIsland = Color(0xFF121624);
  static const Color _bgCard = Color(0xFF181E2F);
  static const Color _bgInput = Color(0xFF0E121E);
  static const Color _accent = Color(0xFF818CF8); // Soft Indigo
  static const Color _primaryBtn = Color(0xFF4F46E5); // Pro Indigo CTA
  static const Color _emerald = Color(0xFF10B981); // Calm Emerald
  static const Color _amber = Color(0xFFF59E0B); // Warm Amber
  static const Color _textPrimary = Color(0xFFF1F4FD);
  static const Color _textMuted = Color(0xFF8E96B0);

  static const List<Color> _layerPalette = [
    Color(0xFF60A5FA), // Soft Blue
    Color(0xFFA78BFA), // Soft Violet
    Color(0xFF34D399), // Soft Emerald
    Color(0xFFFBBF24), // Warm Amber
    Color(0xFFF472B6), // Soft Rose
    Color(0xFF38BDF8), // Sky Slate
  ];

  static const List<double> _localInchPresets = [
    13.3,
    14.2,
    15.6,
    16.2,
    23.8,
    27,
    31.5,
    34,
    38,
  ];

  static const double _hudInset = 14.0;

  _CanvasEditMode _editMode = _CanvasEditMode.remoteLayers;

  late final Map<int, Rect> _nativeViewportMap;
  late Map<int, Rect> _viewportMap;
  Rect? _frozenWorkspaceBounds;

  late List<SolunarCanvasLayer> _layers; // Normalized: zIndex 0..N-1 (higher = on top)
  int? _selectedDisplay;
  int? _selectedLocalScreenIndex;
  bool _magneticSnap = true;
  _SnapPreview? _activeSnap;

  // Remote layer drag/resize anchors
  int? _draggingDisplay;
  Offset? _dragStartGlobal;
  Rect? _dragStartCanvasRect;
  Offset? _resizeStartGlobal;
  Rect? _resizeStartCanvasRect;

  // Local physical monitor drag/resize anchors
  int? _draggingLocalIndex;
  Offset? _localDragStartGlobal;
  Rect? _localDragStartRect;
  int? _resizingLocalIndex;
  Offset? _localResizeStartGlobal;
  Rect? _localResizeStartRect;

  // Manual precision input controllers & focus nodes
  late final TextEditingController _inchCtrl;
  late final TextEditingController _localWCtrl;
  late final TextEditingController _localHCtrl;
  late final TextEditingController _remoteWCtrl;
  late final TextEditingController _remoteHCtrl;

  late final FocusNode _inchFocus;
  late final FocusNode _localWFocus;
  late final FocusNode _localHFocus;
  late final FocusNode _remoteWFocus;
  late final FocusNode _remoteHFocus;

  late List<Display> _remoteDisplays;
  StreamSubscription<List<Display>>? _liveDisplaysSub;
  StreamSubscription<int>? _livePlatformAdditionsSub;
  bool _vddOpBusy = false;
  int? _pendingDriverResDisplay;
  Timer? _pendingDriverResTimer;
  int? _recentlyUpdatedResDisplay;
  Timer? _recentlyUpdatedResTimer;

  @override
  void initState() {
    super.initState();
    _remoteDisplays = List<Display>.from(
      widget.liveRemoteDisplays ?? widget.remoteDisplays,
    );
    _nativeViewportMap =
        SolunarCanvasCompositor.computePhysicalViewports(widget.localScreens);
    _viewportMap = {
      for (final s in widget.localScreens)
        s.index: widget.initialPhysicalViewportsMm?[s.index] ??
            _nativeViewportMap[s.index] ??
            Rect.fromLTWH(0, 0, s.widthMm, s.heightMm),
    };

    if (widget.initialLayers != null && widget.initialLayers!.isNotEmpty) {
      final valid = widget.initialLayers!
          .where((l) =>
              l.displayIndex >= 0 &&
              l.displayIndex < _remoteDisplays.length)
          .toList()
        ..sort((a, b) => a.zIndex.compareTo(b.zIndex));
      _layers = _renumberZ(valid);
    } else {
      _layers = _renumberZ(_buildInitialLayersFromAssignments());
    }
    if (_layers.isNotEmpty) {
      _selectedDisplay = _layers.last.displayIndex;
    }
    if (widget.localScreens.isNotEmpty) {
      _selectedLocalScreenIndex = widget.localScreens.first.index;
    }

    _inchCtrl = TextEditingController();
    _localWCtrl = TextEditingController();
    _localHCtrl = TextEditingController();
    _remoteWCtrl = TextEditingController();
    _remoteHCtrl = TextEditingController();

    _inchFocus = FocusNode()..addListener(() {
      if (!_inchFocus.hasFocus) _commitLocalDiagonalInput();
    });
    _localWFocus = FocusNode()..addListener(() {
      if (!_localWFocus.hasFocus) _commitLocalMmInput(fromWidth: true);
    });
    _localHFocus = FocusNode()..addListener(() {
      if (!_localHFocus.hasFocus) _commitLocalMmInput(fromWidth: false);
    });
    _remoteWFocus = FocusNode()..addListener(() {
      if (!_remoteWFocus.hasFocus) _commitRemotePxInput(fromWidth: true);
    });
    _remoteHFocus = FocusNode()..addListener(() {
      if (!_remoteHFocus.hasFocus) _commitRemotePxInput(fromWidth: false);
    });

    if (widget.liveRemoteDisplays != null) {
      _liveDisplaysSub =
          widget.liveRemoteDisplays!.listen(_onLiveRemoteDisplaysUpdated);
    }
    if (widget.livePlatformAdditionsVersion != null) {
      _livePlatformAdditionsSub =
          widget.livePlatformAdditionsVersion!.listen((_) {
        if (mounted) setState(() {});
      });
    }

    _syncAllInputs(force: true);
  }

  @override
  void dispose() {
    _liveDisplaysSub?.cancel();
    _livePlatformAdditionsSub?.cancel();
    _pendingDriverResTimer?.cancel();
    _recentlyUpdatedResTimer?.cancel();
    _inchCtrl.dispose();
    _localWCtrl.dispose();
    _localHCtrl.dispose();
    _remoteWCtrl.dispose();
    _remoteHCtrl.dispose();
    _inchFocus.dispose();
    _localWFocus.dispose();
    _localHFocus.dispose();
    _remoteWFocus.dispose();
    _remoteHFocus.dispose();
    super.dispose();
  }

  void _onLiveRemoteDisplaysUpdated(List<Display> updated) {
    if (!mounted) return;
    final prev = _remoteDisplays;
    final next = List<Display>.from(updated);
    final nextLayers = List<SolunarCanvasLayer>.from(_layers);
    int? nextSelected = _selectedDisplay;

    nextLayers.removeWhere((l) => l.displayIndex >= next.length);

    if (next.length > prev.length) {
      for (int i = prev.length; i < next.length; i++) {
        if (nextLayers.indexWhere((l) => l.displayIndex == i) < 0) {
          final targetVp = _orderedViewports.isNotEmpty
              ? _orderedViewports[i % _orderedViewports.length]
              : const Rect.fromLTWH(0, 0, 520, 292);
          final d = next[i];
          final aspect = (d.width > 0 && d.height > 0)
              ? d.width / d.height
              : 16.0 / 9.0;
          final fitted = SolunarCanvasCompositor.fitAspectInside(
            targetVp.deflate(math.min(targetVp.width, targetVp.height) * 0.08),
            aspect,
          );
          nextLayers.add(SolunarCanvasLayer(
            displayIndex: i,
            canvasRect: fitted,
            zIndex: nextLayers.length,
          ));
          nextSelected = i;
        }
      }
    }

    for (int i = 0; i < nextLayers.length; i++) {
      final layer = nextLayers[i];
      final dIdx = layer.displayIndex;
      if (dIdx < prev.length && dIdx < next.length) {
        final oldD = prev[dIdx];
        final newD = next[dIdx];
        if (oldD.width != newD.width || oldD.height != newD.height) {
          if (newD.width > 0 && newD.height > 0) {
            final newAspect = newD.width / newD.height;
            final r = layer.canvasRect;
            final area = r.width * r.height;
            final newW = math.sqrt(area * newAspect).clamp(50.0, 2400.0);
            final newH = (newW / newAspect).clamp(40.0, 1800.0);
            nextLayers[i] = layer.copyWith(
              canvasRect:
                  Rect.fromCenter(center: r.center, width: newW, height: newH),
            );
          }
          if (_pendingDriverResDisplay == dIdx) {
            _pendingDriverResDisplay = null;
            _pendingDriverResTimer?.cancel();
          }
          _recentlyUpdatedResDisplay = dIdx;
          _recentlyUpdatedResTimer?.cancel();
          _recentlyUpdatedResTimer = Timer(const Duration(milliseconds: 1400), () {
            if (mounted && _recentlyUpdatedResDisplay == dIdx) {
              setState(() => _recentlyUpdatedResDisplay = null);
            }
          });
        }
      }
    }

    if (nextSelected != null &&
        nextLayers.indexWhere((l) => l.displayIndex == nextSelected) < 0) {
      nextSelected = nextLayers.isNotEmpty ? nextLayers.last.displayIndex : null;
    }

    setState(() {
      _remoteDisplays = next;
      _layers = _renumberZ(nextLayers);
      _selectedDisplay = nextSelected;
      _vddOpBusy = false;
    });
    _syncAllInputs(force: true);
  }

  bool _isDisplayVirtual(int idx) {
    if (idx < 0 || idx >= _remoteDisplays.length) return false;
    if (_remoteDisplays[idx].isVirtualDisplayResolution) return true;
    return widget.isVirtualDisplay?.call(idx) ?? false;
  }

  Future<void> _handleAddVirtualDisplay() async {
    if (_vddOpBusy || widget.onAddVirtualDisplay == null) return;
    setState(() => _vddOpBusy = true);
    try {
      await widget.onAddVirtualDisplay!();
    } finally {
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && _vddOpBusy) {
          setState(() => _vddOpBusy = false);
        }
      });
    }
  }

  Future<void> _handleRemoveVirtualDisplay() async {
    if (_vddOpBusy || widget.onRemoveVirtualDisplay == null) return;
    setState(() => _vddOpBusy = true);
    try {
      await widget.onRemoveVirtualDisplay!();
    } finally {
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && _vddOpBusy) {
          setState(() => _vddOpBusy = false);
        }
      });
    }
  }

  Future<void> _applyVirtualDriverResolution(
    int displayIndex,
    int width,
    int height,
  ) async {
    if (widget.onChangeRemoteResolution == null) return;
    setState(() => _pendingDriverResDisplay = displayIndex);
    _pendingDriverResTimer?.cancel();
    _pendingDriverResTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _pendingDriverResDisplay == displayIndex) {
        setState(() => _pendingDriverResDisplay = null);
      }
    });
    await widget.onChangeRemoteResolution!(displayIndex, width, height);
  }

  SolunarLocalScreen? get _selectedLocalScreen {
    if (widget.localScreens.isEmpty) return null;
    final targetIdx = _selectedLocalScreenIndex ?? widget.localScreens.first.index;
    return widget.localScreens.firstWhere(
      (s) => s.index == targetIdx,
      orElse: () => widget.localScreens.first,
    );
  }

  void _syncAllInputs({bool force = false}) {
    final local = _selectedLocalScreen;
    if (local != null) {
      final vp = _viewportMap[local.index] ??
          Rect.fromLTWH(0, 0, local.widthMm, local.heightMm);
      final diag = SolunarCanvasCompositor.diagonalInchesFromMm(
        vp.width,
        vp.height,
      );
      if (force || !_inchFocus.hasFocus) {
        _setCtrlText(_inchCtrl, diag.toStringAsFixed(1));
      }
      if (force || !_localWFocus.hasFocus) {
        _setCtrlText(_localWCtrl, '${vp.width.round()}');
      }
      if (force || !_localHFocus.hasFocus) {
        _setCtrlText(_localHCtrl, '${vp.height.round()}');
      }
    }

    if (_selectedDisplay != null) {
      final idx = _indexOfDisplay(_selectedDisplay!);
      if (idx >= 0) {
        final layer = _layers[idx];
        final mmPerPx = _mmPerPxFor(layer.canvasRect);
        final curPxW = (layer.canvasRect.width / mmPerPx).round();
        final curPxH = (layer.canvasRect.height / mmPerPx).round();
        if (force || !_remoteWFocus.hasFocus) {
          _setCtrlText(_remoteWCtrl, '$curPxW');
        }
        if (force || !_remoteHFocus.hasFocus) {
          _setCtrlText(_remoteHCtrl, '$curPxH');
        }
      }
    }
  }

  void _setCtrlText(TextEditingController ctrl, String value) {
    if (ctrl.text == value) return;
    ctrl.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  void _commitLocalDiagonalInput() {
    final screen = _selectedLocalScreen;
    if (screen == null) return;
    final parsed = double.tryParse(_inchCtrl.text.trim());
    if (parsed == null || !parsed.isFinite || parsed <= 0) {
      _syncAllInputs(force: true);
      return;
    }
    final clamped = parsed.clamp(8.0, 85.0);
    _applyLocalDiagonalPreset(screen.index, clamped);
  }

  void _stepLocalDiagonal(double deltaInches) {
    final screen = _selectedLocalScreen;
    if (screen == null) return;
    final vp = _viewportMap[screen.index];
    if (vp == null) return;
    final cur = SolunarCanvasCompositor.diagonalInchesFromMm(
      vp.width,
      vp.height,
    );
    final next = ((cur + deltaInches) * 2).round() / 2.0;
    _applyLocalDiagonalPreset(screen.index, next.clamp(8.0, 85.0));
  }

  void _commitLocalMmInput({required bool fromWidth}) {
    final screen = _selectedLocalScreen;
    if (screen == null) return;
    final cur = _viewportMap[screen.index];
    if (cur == null) return;

    final raw = double.tryParse(
      (fromWidth ? _localWCtrl.text : _localHCtrl.text).trim(),
    );
    if (raw == null || !raw.isFinite || raw <= 0) {
      _syncAllInputs(force: true);
      return;
    }

    final aspect = screen.physicalAspectRatio;
    final minSz =
        SolunarCanvasCompositor.physicalSizeForDiagonalInches(8.0, aspect);
    final maxSz =
        SolunarCanvasCompositor.physicalSizeForDiagonalInches(85.0, aspect);

    double newW;
    double newH;
    if (fromWidth) {
      newW = raw.clamp(minSz.width, maxSz.width);
      newH = newW / aspect;
    } else {
      newH = raw.clamp(minSz.height, maxSz.height);
      newW = newH * aspect;
    }

    final candidate = Rect.fromCenter(
      center: cur.center,
      width: newW,
      height: newH,
    );
    final resolved = SolunarCanvasCompositor.resolveNonOverlappingMonitorMove(
      movingIndex: screen.index,
      candidate: candidate,
      allViewports: _viewportMap,
    );
    setState(() {
      _viewportMap[screen.index] = resolved;
    });
    _syncAllInputs(force: true);
  }

  void _commitRemotePxInput({required bool fromWidth}) {
    if (_selectedDisplay == null) return;
    final idx = _indexOfDisplay(_selectedDisplay!);
    if (idx < 0) return;

    final raw = double.tryParse(
      (fromWidth ? _remoteWCtrl.text : _remoteHCtrl.text).trim(),
    );
    if (raw == null || !raw.isFinite || raw <= 0) {
      _syncAllInputs(force: true);
      return;
    }

    final layer = _layers[idx];
    final aspect = _remoteAspect(layer.displayIndex);
    double targetPxW;
    double targetPxH;
    if (fromWidth) {
      targetPxW = raw.clamp(320.0, 7680.0);
      targetPxH = targetPxW / aspect;
    } else {
      targetPxH = raw.clamp(200.0, 4320.0);
      targetPxW = targetPxH * aspect;
    }
    _applyRemotePixelBoxPreset(
      layer.displayIndex,
      targetPxW: targetPxW,
      targetPxH: targetPxH,
    );
  }

  List<Rect> get _orderedViewports => [
        for (final s in widget.localScreens)
          _viewportMap[s.index] ??
              Rect.fromLTWH(0, 0, s.widthMm, s.heightMm),
      ];

  Rect _computeWorkspaceBounds(List<Rect> vps) {
    if (vps.isEmpty) return const Rect.fromLTWH(0, 0, 527, 296);
    final union = SolunarCanvasCompositor.unionOfRects(vps);
    final padX = math.max(85.0, union.width * 0.14);
    final padY = math.max(65.0, union.height * 0.22);
    return Rect.fromLTRB(
      union.left - padX,
      union.top - padY,
      union.right + padX,
      union.bottom + padY,
    );
  }

  Rect get _effectiveWorkspaceBounds =>
      _frozenWorkspaceBounds ?? _computeWorkspaceBounds(_orderedViewports);

  List<SolunarCanvasLayer> _buildInitialLayersFromAssignments() {
    final effective = <int, List<int>>{};
    for (final e in widget.initialAssignments.entries) {
      if (e.value.isNotEmpty) {
        effective[e.key] = List<int>.from(e.value);
      }
    }
    if (effective.isEmpty &&
        widget.localScreens.isNotEmpty &&
        _remoteDisplays.isNotEmpty) {
      final pairCount =
          math.min(widget.localScreens.length, _remoteDisplays.length);
      for (int i = 0; i < pairCount; i++) {
        effective[widget.localScreens[i].index] = [i];
      }
    }
    return SolunarCanvasCompositor.layersFromAssignments(
      assignments: effective,
      viewports: _viewportMap,
      remoteDisplays: _remoteDisplays,
    );
  }

  List<SolunarCanvasLayer> _renumberZ(List<SolunarCanvasLayer> list) {
    return [
      for (int i = 0; i < list.length; i++) list[i].copyWith(zIndex: i),
    ];
  }

  Color _colorForDisplay(int displayIndex) =>
      _layerPalette[displayIndex % _layerPalette.length];

  String _remoteName(int idx) {
    final base = idx == 0 ? st('被控屏 1 (主)') : '${st('被控屏')} ${idx + 1}';
    return _isDisplayVirtual(idx) ? '$base · ${st('虚拟')}' : base;
  }

  String _localName(SolunarLocalScreen s, int orderIdx) =>
      s.isPrimary ? st('本机主屏') : '${st('本机拓展屏')} ${orderIdx + 1}';

  String _remoteRes(int idx) {
    if (idx < 0 || idx >= _remoteDisplays.length) return '';
    final d = _remoteDisplays[idx];
    return '${d.width}×${d.height}';
  }

  double _remoteAspect(int idx) {
    if (idx < 0 || idx >= _remoteDisplays.length) return 16.0 / 9.0;
    final d = _remoteDisplays[idx];
    if (d.width > 0 && d.height > 0) return d.width / d.height;
    return 16.0 / 9.0;
  }

  int _indexOfDisplay(int displayIndex) =>
      _layers.indexWhere((l) => l.displayIndex == displayIndex);

  SolunarLocalScreen _hostScreenFor(Rect layerRect) {
    for (final s in widget.localScreens) {
      final vp = _viewportMap[s.index];
      if (vp != null && vp.contains(layerRect.center)) return s;
    }
    if (widget.localScreens.isNotEmpty) {
      SolunarLocalScreen best = widget.localScreens.first;
      double bestDist = double.infinity;
      for (final s in widget.localScreens) {
        final vp = _viewportMap[s.index];
        if (vp == null) continue;
        final d = (vp.center - layerRect.center).distanceSquared;
        if (d < bestDist) {
          bestDist = d;
          best = s;
        }
      }
      return best;
    }
    return const SolunarLocalScreen(
      index: 0,
      name: 'Main',
      rect: Rect.fromLTWH(0, 0, 1920, 1080),
      scaleFactor: 1.0,
      isPrimary: true,
      physicalWidth: 1920,
      physicalHeight: 1080,
      widthMm: 527,
      heightMm: 296,
    );
  }

  Rect _hostViewportFor(Rect layerRect) {
    final s = _hostScreenFor(layerRect);
    return _viewportMap[s.index] ?? Rect.fromLTWH(0, 0, s.widthMm, s.heightMm);
  }

  double _mmPerPxFor(Rect layerRect) {
    final s = _hostScreenFor(layerRect);
    final vp = _viewportMap[s.index];
    if (vp != null && s.widthPx > 0) {
      return vp.width / s.widthPx;
    }
    return 0.25;
  }

  bool _isLocalMonitorCustomized(int screenIndex) {
    final cur = _viewportMap[screenIndex];
    final nat = _nativeViewportMap[screenIndex];
    if (cur == null || nat == null) return false;
    return (cur.width - nat.width).abs() > 1.0 ||
        (cur.height - nat.height).abs() > 1.0 ||
        (cur.left - nat.left).abs() > 1.0 ||
        (cur.top - nat.top).abs() > 1.0;
  }

  bool get _anyLocalMonitorCustomized =>
      widget.localScreens.any((s) => _isLocalMonitorCustomized(s.index));

  void _selectRemoteLayer(int displayIndex) {
    setState(() {
      _selectedDisplay = displayIndex;
    });
    _syncAllInputs(force: true);
  }

  void _selectLocalMonitor(int screenIndex, {bool switchToLocalMode = false}) {
    setState(() {
      _selectedLocalScreenIndex = screenIndex;
      if (switchToLocalMode) {
        _editMode = _CanvasEditMode.localMonitors;
        _activeSnap = null;
      }
    });
    _syncAllInputs(force: true);
  }

  void _bringToFront(int displayIndex) {
    final idx = _indexOfDisplay(displayIndex);
    if (idx < 0 || idx == _layers.length - 1) return;
    setState(() {
      final item = _layers.removeAt(idx);
      _layers.add(item);
      _layers = _renumberZ(_layers);
      _selectedDisplay = displayIndex;
    });
    _syncAllInputs(force: true);
  }

  void _moveLayerBy(int displayIndex, int delta) {
    final idx = _indexOfDisplay(displayIndex);
    if (idx < 0) return;
    final target = (idx + delta).clamp(0, _layers.length - 1);
    if (target == idx) return;
    setState(() {
      final item = _layers.removeAt(idx);
      _layers.insert(target, item);
      _layers = _renumberZ(_layers);
      _selectedDisplay = displayIndex;
    });
    _syncAllInputs(force: true);
  }

  void _reorderFromTopList(int oldTopIdx, int newTopIdx) {
    if (newTopIdx > oldTopIdx) newTopIdx -= 1;
    final topDown = _layers.reversed.toList();
    final item = topDown.removeAt(oldTopIdx);
    topDown.insert(newTopIdx, item);
    setState(() {
      _layers = _renumberZ(topDown.reversed.toList());
      _selectedDisplay = item.displayIndex;
    });
    _syncAllInputs(force: true);
  }

  void _removeLayer(int displayIndex) {
    setState(() {
      _layers.removeWhere((l) => l.displayIndex == displayIndex);
      _layers = _renumberZ(_layers);
      if (_selectedDisplay == displayIndex) {
        _selectedDisplay = _layers.isNotEmpty ? _layers.last.displayIndex : null;
      }
    });
    _syncAllInputs(force: true);
  }

  void _addOrFocusLayer(int displayIndex) {
    if (_indexOfDisplay(displayIndex) >= 0) {
      _selectRemoteLayer(displayIndex);
      return;
    }
    final vps = _orderedViewports;
    Rect targetVp =
        vps.isNotEmpty ? vps.first : const Rect.fromLTWH(0, 0, 527, 296);
    for (final vp in vps) {
      final occupied = _layers.any((l) => l.canvasRect.overlaps(vp));
      if (!occupied) {
        targetVp = vp;
        break;
      }
    }
    final aspect = _remoteAspect(displayIndex);
    final fitted = SolunarCanvasCompositor.fitAspectInside(targetVp, aspect);
    setState(() {
      _layers.add(SolunarCanvasLayer(
        displayIndex: displayIndex,
        canvasRect: fitted,
        zIndex: _layers.length,
      ));
      _layers = _renumberZ(_layers);
      _selectedDisplay = displayIndex;
    });
    _syncAllInputs(force: true);
  }

  void _resetOneToOne() {
    final map = <int, List<int>>{};
    final count =
        math.min(widget.localScreens.length, _remoteDisplays.length);
    for (int i = 0; i < count; i++) {
      map[widget.localScreens[i].index] = [i];
    }
    setState(() {
      _layers = _renumberZ(SolunarCanvasCompositor.layersFromAssignments(
        assignments: map,
        viewports: _viewportMap,
        remoteDisplays: _remoteDisplays,
      ));
      _selectedDisplay = _layers.isNotEmpty ? _layers.last.displayIndex : null;
      _activeSnap = null;
    });
    _syncAllInputs(force: true);
  }

  void _applyLocalDiagonalPreset(int screenIndex, double inches) {
    final screen = widget.localScreens.firstWhere(
      (s) => s.index == screenIndex,
      orElse: () => widget.localScreens.first,
    );
    final cur = _viewportMap[screenIndex];
    if (cur == null) return;
    final sz = SolunarCanvasCompositor.physicalSizeForDiagonalInches(
      inches,
      screen.physicalAspectRatio,
    );
    final candidate = Rect.fromCenter(
      center: cur.center,
      width: sz.width,
      height: sz.height,
    );
    final resolved = SolunarCanvasCompositor.resolveNonOverlappingMonitorMove(
      movingIndex: screenIndex,
      candidate: candidate,
      allViewports: _viewportMap,
    );
    setState(() {
      _viewportMap[screenIndex] = resolved;
    });
    _syncAllInputs(force: true);
  }

  void _resetSingleLocalMonitorToNative(int screenIndex) {
    final nat = _nativeViewportMap[screenIndex];
    final cur = _viewportMap[screenIndex];
    if (nat == null || cur == null) return;
    final candidate = Rect.fromCenter(
      center: cur.center,
      width: nat.width,
      height: nat.height,
    );
    final resolved = SolunarCanvasCompositor.resolveNonOverlappingMonitorMove(
      movingIndex: screenIndex,
      candidate: candidate,
      allViewports: _viewportMap,
    );
    setState(() {
      _viewportMap[screenIndex] = resolved;
    });
    _syncAllInputs(force: true);
  }

  void _resetAllLocalMonitorsToNative() {
    setState(() {
      _viewportMap = {
        for (final e in _nativeViewportMap.entries) e.key: e.value,
      };
    });
    _syncAllInputs(force: true);
  }

  _SnapPreview? _computeSnapPreview(Offset pointerCanvas, int displayIndex) {
    if (!_magneticSnap) return null;
    final aspect = _remoteAspect(displayIndex);
    final vps = _orderedViewports;
    for (int i = 0; i < vps.length; i++) {
      final vp = vps[i];
      if (!vp.contains(pointerCanvas)) continue;
      final screenName = widget.localScreens[i].isPrimary
          ? st('主屏')
          : '${st('拓展屏')} ${i + 1}';
      return _SnapPreview(
        rect: SolunarCanvasCompositor.fitAspectInside(vp, aspect),
        label: '$screenName · ${st('自适应铺满')}',
      );
    }
    return null;
  }

  void _applyRemoteFitViewport(int displayIndex, Rect targetRect) {
    final idx = _indexOfDisplay(displayIndex);
    if (idx < 0) return;
    final aspect = _remoteAspect(displayIndex);
    final fitted = SolunarCanvasCompositor.fitAspectInside(targetRect, aspect);
    _updateLayerRect(displayIndex, fitted, syncInputs: true);
  }

  void _applyRemotePixelBoxPreset(
    int displayIndex, {
    required double targetPxW,
    required double targetPxH,
  }) {
    final idx = _indexOfDisplay(displayIndex);
    if (idx < 0) return;
    final current = _layers[idx].canvasRect;
    final mmPerPx = _mmPerPxFor(current);
    final aspect = _remoteAspect(displayIndex);
    final isPortrait = aspect < 1.0;
    final effW = isPortrait && targetPxW > targetPxH ? targetPxH : targetPxW;
    final effH = isPortrait && targetPxW > targetPxH ? targetPxW : targetPxH;
    final boxW = (effW * mmPerPx).clamp(40.0, 2600.0);
    final boxH = (effH * mmPerPx).clamp(25.0, 1800.0);
    final box =
        Rect.fromCenter(center: current.center, width: boxW, height: boxH);
    final fitted = SolunarCanvasCompositor.fitAspectInside(box, aspect);
    _updateLayerRect(displayIndex, fitted, syncInputs: true);
  }

  void _applyRemoteWidthFraction(int displayIndex, double fraction) {
    final idx = _indexOfDisplay(displayIndex);
    if (idx < 0) return;
    final current = _layers[idx].canvasRect;
    final hostVp = _hostViewportFor(current);
    final aspect = _remoteAspect(displayIndex);
    final w = (hostVp.width * fraction).clamp(40.0, 2600.0);
    final h = w / aspect;
    _updateLayerRect(
      displayIndex,
      Rect.fromCenter(center: current.center, width: w, height: h),
      syncInputs: true,
    );
  }

  void _updateLayerRect(
    int displayIndex,
    Rect nextRect, {
    bool syncInputs = false,
  }) {
    final idx = _indexOfDisplay(displayIndex);
    if (idx < 0) return;
    setState(() {
      _layers[idx] = _layers[idx].copyWith(canvasRect: nextRect);
    });
    if (syncInputs) {
      _syncAllInputs(force: true);
    } else {
      _syncAllInputs(force: false);
    }
  }

  int _totalCompiledPieces() {
    int total = 0;
    for (final vp in _orderedViewports) {
      total += SolunarCanvasCompositor.compileMonitorPieces(
        vp,
        _layers,
      ).length;
    }
    return total;
  }

  bool _hasLayerOverlap() {
    for (int i = 0; i < _layers.length; i++) {
      for (int j = i + 1; j < _layers.length; j++) {
        if (_layers[i].canvasRect.overlaps(_layers[j].canvasRect)) {
          return true;
        }
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final totalPieces = _totalCompiledPieces();
    final hasAnyVisible = totalPieces > 0;
    final hasOverlap = _hasLayerOverlap();
    final screenSize = MediaQuery.sizeOf(context);
    final dialogW = math.min(math.max(540.0, screenSize.width - 36.0), 1120.0);
    final dialogH = math.min(math.max(440.0, screenSize.height - 32.0), 700.0);
    final inspectorW = (dialogW * 0.29).clamp(268.0, 316.0);

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => FocusScope.of(context).unfocus(),
        child: Container(
          width: dialogW,
          height: dialogH,
          decoration: BoxDecoration(
            color: _bgStage,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.11),
              width: 1,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.65),
                blurRadius: 42,
                offset: const Offset(0, 20),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(17),
            child: Stack(
              children: [
                // 1. Full-bleed physical spatial stage
                Positioned.fill(
                  child: _buildSpatialStage(inspectorWidth: inspectorW),
                ),

                // 2. Floating Top Command Island
                Positioned(
                  left: _hudInset,
                  top: _hudInset,
                  right: inspectorW + _hudInset * 2,
                  child: _buildTopCommandIsland(),
                ),

                // 3. Floating Bottom Interactive Display Dock
                Positioned(
                  left: _hudInset,
                  bottom: _hudInset,
                  right: inspectorW + _hudInset * 2,
                  child: _buildBottomDisplayDock(hasOverlap: hasOverlap),
                ),

                // 4. Floating Detached Right Context Inspector Card
                Positioned(
                  top: _hudInset,
                  bottom: _hudInset,
                  right: _hudInset,
                  width: inspectorW,
                  child: _buildFloatingInspectorCard(
                    hasAnyVisible: hasAnyVisible,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Floating Top Command Island: Brand + Fixed-Anchor Mode Switch + Context Quick Tools.
  Widget _buildTopCommandIsland() {
    final isLocalMode = _editMode == _CanvasEditMode.localMonitors;

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final compact = maxW < 520;
        final showBrandText = maxW >= 430;

        final modeSwitch = Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: _bgStage,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _modeSwitchItem(
                icon: Icons.layers_rounded,
                label: st('画面排布'),
                active: !isLocalMode,
                accent: _accent,
                compact: compact,
                onTap: () {
                  setState(() {
                    _editMode = _CanvasEditMode.remoteLayers;
                    _activeSnap = null;
                  });
                  _syncAllInputs(force: true);
                },
              ),
              const SizedBox(width: 2),
              _modeSwitchItem(
                icon: Icons.straighten_rounded,
                label: st('本机屏校准'),
                active: isLocalMode,
                accent: _emerald,
                compact: compact,
                onTap: () {
                  setState(() {
                    _editMode = _CanvasEditMode.localMonitors;
                    _activeSnap = null;
                  });
                  _syncAllInputs(force: true);
                },
              ),
            ],
          ),
        );

        // Left-anchored brand + mode tabs: position is 100% invariant across tab switches.
        final brandAndTabs = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color:
                    (isLocalMode ? _emerald : _accent).withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: (isLocalMode ? _emerald : _accent)
                      .withValues(alpha: 0.35),
                ),
              ),
              child: Icon(
                isLocalMode ? Icons.straighten_rounded : Icons.layers_rounded,
                color: isLocalMode ? _emerald : _accent,
                size: 15,
              ),
            ),
            if (showBrandText) ...[
              const SizedBox(width: 8),
              const Text(
                'SolunarCanvas',
                style: TextStyle(
                  color: _textPrimary,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.2,
                ),
              ),
            ],
            const SizedBox(width: 10),
            modeSwitch,
          ],
        );

        final contextActions = Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 5,
          children: [
            if (!isLocalMode) ...[
              _islandChipBtn(
                icon: Icons.crop_free_rounded,
                label: st('吸附铺满'),
                active: _magneticSnap,
                compact: compact,
                onTap: () => setState(() {
                  _magneticSnap = !_magneticSnap;
                  if (!_magneticSnap) _activeSnap = null;
                }),
              ),
              _islandChipBtn(
                icon: Icons.grid_view_rounded,
                label: st('1:1 重置'),
                compact: compact,
                onTap: _resetOneToOne,
              ),
            ] else ...[
              _islandChipBtn(
                icon: Icons.restore_rounded,
                label: st('恢复全部原生'),
                compact: compact,
                onTap: _resetAllLocalMonitorsToNative,
              ),
            ],
          ],
        );

        return Container(
          constraints: const BoxConstraints(minHeight: 46),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: _bgIsland.withValues(alpha: 0.94),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.36),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              brandAndTabs,
              contextActions,
            ],
          ),
        );
      },
    );
  }

  Widget _buildCompactStatusPill({required bool hasOverlap}) {
    late final String text;
    late final Color bg;
    late final Color border;
    late final Color fg;
    late final FontWeight weight;

    if (hasOverlap && _editMode == _CanvasEditMode.remoteLayers) {
      text = st('图层重叠 · 上层优先响应');
      bg = _amber.withValues(alpha: 0.14);
      border = _amber.withValues(alpha: 0.35);
      fg = const Color(0xFFFDE68A);
      weight = FontWeight.w600;
    } else if (_anyLocalMonitorCustomized &&
        _editMode == _CanvasEditMode.localMonitors) {
      text = st('物理空间已校准');
      bg = _emerald.withValues(alpha: 0.14);
      border = _emerald.withValues(alpha: 0.35);
      fg = const Color(0xFF6EE7B7);
      weight = FontWeight.w600;
    } else {
      text = st('{n} 块本机屏 · {m} 个远端画面', {
        'n': '${widget.localScreens.length}',
        'm': '${_remoteDisplays.length}',
      });
      bg = Colors.white.withValues(alpha: 0.05);
      border = Colors.white.withValues(alpha: 0.07);
      fg = _textMuted;
      weight = FontWeight.w500;
    }

    return Tooltip(
      message: text,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: border),
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: fg,
            fontSize: 10.5,
            fontWeight: weight,
          ),
        ),
      ),
    );
  }

  Widget _modeSwitchItem({
    required IconData icon,
    required String label,
    required bool active,
    required Color accent,
    required VoidCallback onTap,
    bool compact = false,
  }) {
    return Tooltip(
      message: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6.5),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: EdgeInsets.symmetric(
              horizontal: compact ? 7 : 8.5, vertical: 5),
          decoration: BoxDecoration(
            color:
                active ? accent.withValues(alpha: 0.20) : Colors.transparent,
            borderRadius: BorderRadius.circular(6.5),
            border: Border.all(
              color:
                  active ? accent.withValues(alpha: 0.55) : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: active ? accent : _textMuted),
              const SizedBox(width: 4.5),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: compact ? 96 : 148),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: active ? _textPrimary : _textMuted,
                    fontSize: compact ? 11.0 : 11.4,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _islandChipBtn({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
    bool compact = false,
  }) {
    return Tooltip(
      message: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: EdgeInsets.symmetric(
              horizontal: compact ? 7 : 8.5, vertical: 5.5),
          decoration: BoxDecoration(
            color: active
                ? _accent.withValues(alpha: 0.16)
                : Colors.white.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: active
                  ? _accent.withValues(alpha: 0.55)
                  : Colors.white.withValues(alpha: 0.09),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: active ? _accent : _textMuted),
              const SizedBox(width: 4),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: compact ? 96 : 148),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: active ? _textPrimary : _textMuted,
                    fontSize: compact ? 10.8 : 11.2,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Floating Bottom Interactive Dock: switches smoothly between Remote Displays & Local Monitors.
  Widget _buildBottomDisplayDock({required bool hasOverlap}) {
    final isLocalMode = _editMode == _CanvasEditMode.localMonitors;
    final dockTitle = isLocalMode ? st('本机物理屏') : st('被控端画面');

    return LayoutBuilder(
      builder: (context, constraints) {
        final showStatusPill = constraints.maxWidth >= 460;
        return Container(
          height: 54,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: _bgIsland.withValues(alpha: 0.94),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.36),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            children: [
              Icon(
                isLocalMode
                    ? Icons.monitor_rounded
                    : Icons.cast_connected_rounded,
                size: 14,
                color: isLocalMode ? _emerald : _accent,
              ),
              const SizedBox(width: 7),
              Tooltip(
                message: dockTitle,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 112),
                  child: Text(
                    dockTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: _textMuted,
                      fontSize: 11.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Container(
                width: 1,
                height: 22,
                color: Colors.white.withValues(alpha: 0.08),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: isLocalMode
                        ? [
                            for (int i = 0;
                                i < widget.localScreens.length;
                                i++) ...[
                              _buildLocalDockPill(widget.localScreens[i], i),
                              if (i < widget.localScreens.length - 1)
                                const SizedBox(width: 7),
                            ],
                          ]
                        : [
                            for (int i = 0; i < _remoteDisplays.length; i++) ...[
                              _buildRemoteDockPill(i),
                              if (i < _remoteDisplays.length - 1)
                                const SizedBox(width: 7),
                            ],
                            if (widget.canManageVirtualDisplay) ...[
                              const SizedBox(width: 8),
                              _buildVirtualDisplayDockActions(),
                            ],
                          ],
                  ),
                ),
              ),
              if (showStatusPill) ...[
                const SizedBox(width: 10),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (constraints.maxWidth * 0.28).clamp(110.0, 200.0),
                  ),
                  child: _buildCompactStatusPill(hasOverlap: hasOverlap),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildRemoteDockPill(int displayIndex) {
    final onCanvas = _indexOfDisplay(displayIndex) >= 0;
    final isSelected = _selectedDisplay == displayIndex && onCanvas;
    final color = _colorForDisplay(displayIndex);

    return InkWell(
      onTap: () => _addOrFocusLayer(displayIndex),
      borderRadius: BorderRadius.circular(9),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected
              ? color.withValues(alpha: 0.18)
              : (onCanvas
                  ? _bgCard
                  : Colors.white.withValues(alpha: 0.03)),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: isSelected
                ? color.withValues(alpha: 0.78)
                : (onCanvas
                    ? color.withValues(alpha: 0.35)
                    : Colors.white.withValues(alpha: 0.10)),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: onCanvas ? color : Colors.white.withValues(alpha: 0.25),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 7),
            Text(
              _remoteName(displayIndex),
              style: TextStyle(
                color: onCanvas ? _textPrimary : _textMuted,
                fontSize: 11.5,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              _remoteRes(displayIndex),
              style: TextStyle(
                color: _textMuted.withValues(alpha: 0.85),
                fontSize: 10,
                fontFamily: 'monospace',
              ),
            ),
            if (!onCanvas) ...[
              const SizedBox(width: 5),
              const Icon(Icons.add_rounded, size: 13, color: _textMuted),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLocalDockPill(SolunarLocalScreen screen, int orderIdx) {
    final vp = _viewportMap[screen.index] ??
        Rect.fromLTWH(0, 0, screen.widthMm, screen.heightMm);
    final diag = SolunarCanvasCompositor.diagonalInchesFromMm(
      vp.width,
      vp.height,
    );
    final isSelected = _selectedLocalScreenIndex == screen.index;
    final customized = _isLocalMonitorCustomized(screen.index);

    return InkWell(
      onTap: () => _selectLocalMonitor(screen.index),
      borderRadius: BorderRadius.circular(9),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? _emerald.withValues(alpha: 0.16) : _bgCard,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: isSelected
                ? _emerald.withValues(alpha: 0.72)
                : Colors.white.withValues(alpha: 0.10),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              screen.isPrimary
                  ? Icons.laptop_mac_rounded
                  : Icons.desktop_windows_rounded,
              size: 13.5,
              color: isSelected ? _emerald : _textMuted,
            ),
            const SizedBox(width: 6),
            Text(
              _localName(screen, orderIdx),
              style: TextStyle(
                color: isSelected ? _textPrimary : Colors.white.withValues(alpha: 0.82),
                fontSize: 11.5,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '${diag.toStringAsFixed(1)}"',
              style: TextStyle(
                color: isSelected ? const Color(0xFF6EE7B7) : _textMuted,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
              ),
            ),
            if (customized) ...[
              const SizedBox(width: 5),
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: _amber,
                  shape: BoxShape.circle,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Full-bleed physical millimeter spatial stage.
  Widget _buildSpatialStage({required double inspectorWidth}) {
    final isLocalMode = _editMode == _CanvasEditMode.localMonitors;
    final bounds = _effectiveWorkspaceBounds;

    return LayoutBuilder(
      builder: (context, constraints) {
        // Reserve clean breathing margins so floating HUD islands never cover monitors
        const padLeft = 24.0;
        const padTop = 88.0;
        final padRight = inspectorWidth + _hudInset * 2 + 16.0;
        const padBottom = 82.0;

        final availW = math.max(120.0, constraints.maxWidth - padLeft - padRight);
        final availH = math.max(120.0, constraints.maxHeight - padTop - padBottom);
        final scale = math.min(
          availW / bounds.width,
          availH / bounds.height,
        );
        final offsetX = padLeft +
            (availW - bounds.width * scale) / 2 -
            bounds.left * scale;
        final offsetY = padTop +
            (availH - bounds.height * scale) / 2 -
            bounds.top * scale;

        Rect toUiRect(Rect canvasRect) => Rect.fromLTWH(
              canvasRect.left * scale + offsetX,
              canvasRect.top * scale + offsetY,
              canvasRect.width * scale,
              canvasRect.height * scale,
            );

        final vps = _orderedViewports;
        final scaleBarPx = (100.0 * scale).clamp(36.0, 140.0);

        return Container(
          color: _bgStage,
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              // Subtle studio coordinate grid
              Positioned.fill(
                child: CustomPaint(
                  painter: _SubtleStudioGridPainter(
                    minorColor: Colors.white.withValues(alpha: 0.024),
                    majorColor: Colors.white.withValues(alpha: 0.055),
                  ),
                ),
              ),
              // Render monitors & remote layers according to active mode
              if (!isLocalMode) ...[
                for (int i = 0; i < vps.length; i++)
                  _buildMonitorViewportFrame(
                    screen: widget.localScreens[i],
                    vpMm: vps[i],
                    uiRect: toUiRect(vps[i]),
                    monitorIndex: i,
                    interactive: false,
                    scale: scale,
                  ),
                for (int rankFromBottom = 0;
                    rankFromBottom < _layers.length;
                    rankFromBottom++)
                  _buildDraggableLayerCard(
                    layer: _layers[rankFromBottom],
                    topRank: _layers.length - rankFromBottom,
                    uiRect: toUiRect(_layers[rankFromBottom].canvasRect),
                    scale: scale,
                    dimmed: false,
                  ),
              ] else ...[
                for (int rankFromBottom = 0;
                    rankFromBottom < _layers.length;
                    rankFromBottom++)
                  _buildDraggableLayerCard(
                    layer: _layers[rankFromBottom],
                    topRank: _layers.length - rankFromBottom,
                    uiRect: toUiRect(_layers[rankFromBottom].canvasRect),
                    scale: scale,
                    dimmed: true,
                  ),
                for (int i = 0; i < vps.length; i++)
                  _buildMonitorViewportFrame(
                    screen: widget.localScreens[i],
                    vpMm: vps[i],
                    uiRect: toUiRect(vps[i]),
                    monitorIndex: i,
                    interactive: true,
                    scale: scale,
                  ),
              ],
              // Snap Assist ghost preview
              if (!isLocalMode && _activeSnap != null)
                Positioned.fromRect(
                  key: const ValueKey('solunar_snap_preview'),
                  rect: toUiRect(_activeSnap!.rect),
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        color: _accent.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: _accent,
                          width: 1.8,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: _bgIsland.withValues(alpha: 0.94),
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(
                              color: _accent.withValues(alpha: 0.55)),
                        ),
                        child: Text(
                          _activeSnap!.label,
                          style: const TextStyle(
                            color: _textPrimary,
                            fontSize: 11.2,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              // Subtle live physical millimeter scale ruler above bottom dock
              Positioned(
                left: 20,
                bottom: 78,
                child: IgnorePointer(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${st('空间比例尺')} · 100 mm',
                            style: TextStyle(
                              color: _textMuted.withValues(alpha: 0.65),
                              fontSize: 9.5,
                              fontFamily: 'monospace',
                            ),
                          ),
                          const SizedBox(height: 3),
                          SizedBox(
                            width: scaleBarPx,
                            height: 6,
                            child: CustomPaint(
                              painter: _ScaleRulerPainter(
                                color: _textMuted.withValues(alpha: 0.48),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMonitorViewportFrame({
    required SolunarLocalScreen screen,
    required Rect vpMm,
    required Rect uiRect,
    required int monitorIndex,
    required bool interactive,
    required double scale,
  }) {
    final piecesCount = SolunarCanvasCompositor.compileMonitorPieces(
      vpMm,
      _layers,
    ).length;
    final title = _localName(screen, monitorIndex);
    final diagInches =
        SolunarCanvasCompositor.diagonalInchesFromMm(vpMm.width, vpMm.height);
    final sizeTag =
        '${diagInches.toStringAsFixed(1)}" · ${vpMm.width.round()}×${vpMm.height.round()}mm';
    final spec =
        '${screen.widthPx}×${screen.heightPx} · ${screen.refreshRateHz.round()}Hz${screen.supportsHdr ? ' · HDR' : ''}';
    final isSelectedLocal =
        interactive && _selectedLocalScreenIndex == screen.index;
    final isCustomized = _isLocalMonitorCustomized(screen.index);

    final borderColor = interactive
        ? (isSelectedLocal
            ? _emerald
            : _emerald.withValues(alpha: 0.42))
        : (screen.isPrimary
            ? _accent.withValues(alpha: 0.42)
            : Colors.white.withValues(alpha: 0.18));

    final frameBox = Container(
      decoration: BoxDecoration(
        color: interactive
            ? (isSelectedLocal
                ? const Color(0xFF132222)
                : const Color(0xFF131826))
            : const Color(0xFF121726),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: borderColor,
          width: isSelectedLocal ? 2.0 : 1.2,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: interactive ? 0.45 : 0.30),
            blurRadius: interactive ? 16 : 10,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Stack(
        children: [
          if (interactive)
            Positioned(
              left: 9,
              top: 7,
              right: 9,
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 6.5, vertical: 2.5),
                    decoration: BoxDecoration(
                      color: _emerald.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(
                        color: _emerald.withValues(alpha: 0.45),
                        width: 0.8,
                      ),
                    ),
                    child: Text(
                      sizeTag,
                      style: const TextStyle(
                        color: Color(0xFF6EE7B7),
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                  if (isCustomized) ...[
                    const SizedBox(width: 5),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 2),
                      decoration: BoxDecoration(
                        color: _amber.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(4.5),
                      ),
                      child: Text(
                        st('已校准'),
                        style: const TextStyle(
                          color: Color(0xFFFDE68A),
                          fontSize: 9.2,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          Positioned(
            left: 9,
            bottom: 7,
            right: interactive ? 24 : 9,
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    interactive
                        ? '$title  $spec'
                        : '$title · ${diagInches.toStringAsFixed(1)}"  $spec',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white
                          .withValues(alpha: interactive ? 0.78 : 0.48),
                      fontSize: 10.2,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                // Quick jump to calibrate this monitor right from Layout mode
                if (!interactive && uiRect.width >= 150) ...[
                  const SizedBox(width: 6),
                  InkWell(
                    onTap: () => _selectLocalMonitor(
                      screen.index,
                      switchToLocalMode: true,
                    ),
                    borderRadius: BorderRadius.circular(5),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5.5, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                            color: Colors.white.withValues(alpha: 0.10)),
                      ),
                      child: Text(
                        st('校准'),
                        style: TextStyle(
                          color: _textMuted.withValues(alpha: 0.85),
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (!interactive && piecesCount == 0)
            Center(
              child: Text(
                st('留作本机桌面'),
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.28),
                  fontSize: 11.2,
                ),
              ),
            ),
          if (interactive)
            Center(
              child: Text(
                title,
                style: TextStyle(
                  color: _textPrimary.withValues(alpha: 0.90),
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          if (interactive)
            Positioned(
              right: 0,
              bottom: 0,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeUpLeftDownRight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (details) {
                    setState(() {
                      _selectedLocalScreenIndex = screen.index;
                      _resizingLocalIndex = screen.index;
                      _localResizeStartGlobal = details.globalPosition;
                      _localResizeStartRect = vpMm;
                      _frozenWorkspaceBounds =
                          _computeWorkspaceBounds(_orderedViewports);
                    });
                    _syncAllInputs(force: true);
                  },
                  onPanUpdate: (details) {
                    if (_resizingLocalIndex != screen.index ||
                        _localResizeStartGlobal == null ||
                        _localResizeStartRect == null) {
                      return;
                    }
                    final dxMm = (details.globalPosition.dx -
                            _localResizeStartGlobal!.dx) /
                        scale;
                    final aspect = screen.physicalAspectRatio;
                    final minW = SolunarCanvasCompositor
                            .physicalSizeForDiagonalInches(8.0, aspect)
                        .width;
                    final maxW = SolunarCanvasCompositor
                            .physicalSizeForDiagonalInches(85.0, aspect)
                        .width;
                    final newW =
                        (_localResizeStartRect!.width + dxMm).clamp(minW, maxW);
                    final newH = newW / aspect;
                    final candidate = Rect.fromLTWH(
                      _localResizeStartRect!.left,
                      _localResizeStartRect!.top,
                      newW,
                      newH,
                    );
                    final resolved = SolunarCanvasCompositor
                        .resolveNonOverlappingMonitorMove(
                      movingIndex: screen.index,
                      candidate: candidate,
                      allViewports: _viewportMap,
                    );
                    setState(() {
                      _viewportMap[screen.index] = resolved;
                    });
                    _syncAllInputs(force: false);
                  },
                  onPanEnd: (_) {
                    setState(() {
                      _resizingLocalIndex = null;
                      _localResizeStartGlobal = null;
                      _localResizeStartRect = null;
                      _frozenWorkspaceBounds = null;
                    });
                    _syncAllInputs(force: true);
                  },
                  onPanCancel: () {
                    setState(() {
                      _resizingLocalIndex = null;
                      _localResizeStartGlobal = null;
                      _localResizeStartRect = null;
                      _frozenWorkspaceBounds = null;
                    });
                    _syncAllInputs(force: true);
                  },
                  child: Container(
                    width: 22,
                    height: 22,
                    alignment: Alignment.bottomRight,
                    padding: const EdgeInsets.all(4),
                    child: const Icon(
                      Icons.drag_handle_rounded,
                      size: 13,
                      color: Color(0xFF6EE7B7),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    if (!interactive) {
      return Positioned.fromRect(
        key: ValueKey('local_monitor_bg_${screen.index}'),
        rect: uiRect,
        child: frameBox,
      );
    }

    return Positioned.fromRect(
      key: ValueKey('local_monitor_edit_${screen.index}'),
      rect: uiRect,
      child: MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _selectLocalMonitor(screen.index),
          onPanStart: (details) {
            setState(() {
              _selectedLocalScreenIndex = screen.index;
              _draggingLocalIndex = screen.index;
              _localDragStartGlobal = details.globalPosition;
              _localDragStartRect = vpMm;
              _frozenWorkspaceBounds =
                  _computeWorkspaceBounds(_orderedViewports);
            });
            _syncAllInputs(force: true);
          },
          onPanUpdate: (details) {
            if (_draggingLocalIndex != screen.index ||
                _localDragStartGlobal == null ||
                _localDragStartRect == null) {
              return;
            }
            final totalDelta = details.globalPosition - _localDragStartGlobal!;
            final candidate = _localDragStartRect!.shift(
              Offset(totalDelta.dx / scale, totalDelta.dy / scale),
            );
            final resolved =
                SolunarCanvasCompositor.resolveNonOverlappingMonitorMove(
              movingIndex: screen.index,
              candidate: candidate,
              allViewports: _viewportMap,
            );
            setState(() {
              _viewportMap[screen.index] = resolved;
            });
          },
          onPanEnd: (_) {
            setState(() {
              _draggingLocalIndex = null;
              _localDragStartGlobal = null;
              _localDragStartRect = null;
              _frozenWorkspaceBounds = null;
            });
          },
          onPanCancel: () {
            setState(() {
              _draggingLocalIndex = null;
              _localDragStartGlobal = null;
              _localDragStartRect = null;
              _frozenWorkspaceBounds = null;
            });
          },
          child: frameBox,
        ),
      ),
    );
  }

  Widget _buildDraggableLayerCard({
    required SolunarCanvasLayer layer,
    required int topRank,
    required Rect uiRect,
    required double scale,
    required bool dimmed,
  }) {
    final color = _colorForDisplay(layer.displayIndex);
    final isSelected = !dimmed && _selectedDisplay == layer.displayIndex;
    final isTopmost = topRank == 1;
    final canRaise = topRank > 1;
    final canLower = topRank < _layers.length;
    final mmPerPx = _mmPerPxFor(layer.canvasRect);
    final equivW = (layer.canvasRect.width / mmPerPx).round();
    final equivH = (layer.canvasRect.height / mmPerPx).round();
    final remoteDisp = layer.displayIndex < _remoteDisplays.length
        ? _remoteDisplays[layer.displayIndex]
        : null;
    final nativeW = (remoteDisp != null && remoteDisp.width > 0)
        ? remoteDisp.width
        : 0;
    final nativeH = (remoteDisp != null && remoteDisp.height > 0)
        ? remoteDisp.height
        : 0;
    final isVirtual = _isDisplayVirtual(layer.displayIndex);
    final isPendingRes = _pendingDriverResDisplay == layer.displayIndex;
    final isJustUpdatedRes = _recentlyUpdatedResDisplay == layer.displayIndex;
    final isNativePortrait = nativeH > nativeW && nativeW > 0;

    final card = Container(
      decoration: BoxDecoration(
        color: dimmed
            ? color.withValues(alpha: 0.08)
            : Color.lerp(_bgCard, color, isSelected ? 0.24 : 0.14)!
                .withValues(alpha: 0.90),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: dimmed
              ? color.withValues(alpha: 0.22)
              : (isSelected ? color : color.withValues(alpha: 0.58)),
          width: isSelected ? 2.0 : 1.2,
        ),
        boxShadow: dimmed
            ? null
            : [
                BoxShadow(
                  color: Colors.black
                      .withValues(alpha: isTopmost ? 0.50 : 0.30),
                  blurRadius: isTopmost ? 16 : 8,
                  offset: const Offset(0, 5),
                ),
              ],
      ),
      child: Stack(
        children: [
          Positioned(
            left: 8,
            top: 7,
            right: 8,
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: isTopmost
                        ? _amber.withValues(alpha: dimmed ? 0.45 : 0.95)
                        : _bgStage.withValues(alpha: 0.88),
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(
                      color: isTopmost
                          ? _amber.withValues(alpha: dimmed ? 0.35 : 0.9)
                          : color.withValues(alpha: dimmed ? 0.35 : 0.55),
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    isTopmost ? st('顶层 · L1') : 'L$topRank',
                    style: TextStyle(
                      color: isTopmost ? const Color(0xFF111521) : _textPrimary,
                      fontSize: 9.8,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _remoteName(layer.displayIndex),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: _textPrimary.withValues(alpha: dimmed ? 0.40 : 0.95),
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (isVirtual && uiRect.width >= 145) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: _emerald.withValues(alpha: dimmed ? 0.08 : 0.18),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: _emerald.withValues(alpha: dimmed ? 0.2 : 0.45),
                        width: 0.7,
                      ),
                    ),
                    child: Text(
                      st('虚拟'),
                      style: TextStyle(
                        color: const Color(0xFF6EE7B7)
                            .withValues(alpha: dimmed ? 0.45 : 0.95),
                        fontSize: 8.8,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Center(
            child: Padding(
              padding: const EdgeInsets.only(top: 12, left: 6, right: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (nativeW > 0 && nativeH > 0)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: isJustUpdatedRes
                            ? _emerald.withValues(alpha: 0.30)
                            : (isPendingRes
                                ? _amber.withValues(alpha: 0.22)
                                : _bgStage.withValues(
                                    alpha: dimmed ? 0.28 : 0.72)),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: isJustUpdatedRes
                              ? _emerald.withValues(alpha: 0.90)
                              : (isPendingRes
                                  ? _amber.withValues(alpha: 0.75)
                                  : (isVirtual
                                      ? _emerald.withValues(
                                          alpha: dimmed ? 0.18 : 0.45)
                                      : Colors.white.withValues(
                                          alpha: dimmed ? 0.06 : 0.14))),
                          width: isJustUpdatedRes ? 1.3 : 0.9,
                        ),
                      ),
                      child: Text(
                        isPendingRes
                            ? '${st('原生')} ${st('切换中...')}'
                            : '${st('原生')} $nativeW×$nativeH${isNativePortrait ? ' · ${st('竖屏')}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isJustUpdatedRes
                              ? const Color(0xFFA7F3D0)
                              : (isPendingRes
                                  ? const Color(0xFFFDE68A)
                                  : (isVirtual
                                      ? const Color(0xFF6EE7B7).withValues(
                                          alpha: dimmed ? 0.40 : 0.98)
                                      : _textPrimary.withValues(
                                          alpha: dimmed ? 0.38 : 0.94))),
                          fontSize: 10.8,
                          fontWeight: FontWeight.w700,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  if (uiRect.height >= 72) ...[
                    const SizedBox(height: 3),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6.5, vertical: 1.8),
                      decoration: BoxDecoration(
                        color:
                            _bgStage.withValues(alpha: dimmed ? 0.18 : 0.44),
                        borderRadius: BorderRadius.circular(4.5),
                      ),
                      child: Text(
                        '${st('渲染')} $equivW×$equivH · ${layer.canvasRect.width.round()}×${layer.canvasRect.height.round()}mm',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: _textMuted.withValues(
                              alpha: dimmed ? 0.32 : 0.85),
                          fontSize: 9.2,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          // Compact Z-order action pill on selected card
          if (!dimmed &&
              isSelected &&
              uiRect.width >= 115 &&
              uiRect.height >= 64)
            Positioned(
              left: 7,
              bottom: 7,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2.5),
                decoration: BoxDecoration(
                  color: _bgIsland.withValues(alpha: 0.94),
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _miniZBtn(
                      icon: Icons.vertical_align_top_rounded,
                      tooltip: st('置顶图层'),
                      enabled: canRaise,
                      onTap: () => _bringToFront(layer.displayIndex),
                    ),
                    _miniZBtn(
                      icon: Icons.arrow_upward_rounded,
                      tooltip: st('上移一层'),
                      enabled: canRaise,
                      onTap: () => _moveLayerBy(layer.displayIndex, 1),
                    ),
                    _miniZBtn(
                      icon: Icons.arrow_downward_rounded,
                      tooltip: st('下移一层'),
                      enabled: canLower,
                      onTap: () => _moveLayerBy(layer.displayIndex, -1),
                    ),
                    _miniZBtn(
                      icon: Icons.close_rounded,
                      tooltip: st('移出画布'),
                      enabled: true,
                      color: const Color(0xFFF87171),
                      onTap: () => _removeLayer(layer.displayIndex),
                    ),
                  ],
                ),
              ),
            ),
          if (!dimmed)
            Positioned(
              right: 0,
              bottom: 0,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeUpLeftDownRight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (details) {
                    final idx = _indexOfDisplay(layer.displayIndex);
                    if (idx < 0) return;
                    setState(() {
                      _selectedDisplay = layer.displayIndex;
                      _resizeStartGlobal = details.globalPosition;
                      _resizeStartCanvasRect = _layers[idx].canvasRect;
                    });
                    _syncAllInputs(force: true);
                  },
                  onPanUpdate: (details) {
                    if (_resizeStartGlobal == null ||
                        _resizeStartCanvasRect == null) {
                      return;
                    }
                    final aspect = _remoteAspect(layer.displayIndex);
                    final dxCanvas =
                        (details.globalPosition.dx - _resizeStartGlobal!.dx) /
                            scale;
                    final newW = math.max(
                      60.0,
                      _resizeStartCanvasRect!.width + dxCanvas,
                    );
                    final newH = newW / aspect;
                    _updateLayerRect(
                      layer.displayIndex,
                      Rect.fromLTWH(
                        _resizeStartCanvasRect!.left,
                        _resizeStartCanvasRect!.top,
                        newW,
                        newH,
                      ),
                    );
                  },
                  onPanEnd: (_) {
                    _resizeStartGlobal = null;
                    _resizeStartCanvasRect = null;
                    _syncAllInputs(force: true);
                  },
                  child: Container(
                    width: 20,
                    height: 20,
                    alignment: Alignment.bottomRight,
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.drag_handle_rounded,
                      size: 12.5,
                      color: isSelected
                          ? color
                          : Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    return Positioned(
      key: ValueKey('canvas_layer_${layer.displayIndex}'),
      left: uiRect.left,
      top: uiRect.top,
      width: math.max(54, uiRect.width),
      height: math.max(40, uiRect.height),
      child: dimmed
          ? IgnorePointer(child: card)
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _selectRemoteLayer(layer.displayIndex),
              onPanStart: (details) {
                final idx = _indexOfDisplay(layer.displayIndex);
                if (idx < 0) return;
                setState(() {
                  _selectedDisplay = layer.displayIndex;
                  _draggingDisplay = layer.displayIndex;
                  _dragStartGlobal = details.globalPosition;
                  _dragStartCanvasRect = _layers[idx].canvasRect;
                  _activeSnap = null;
                });
                _syncAllInputs(force: true);
              },
              onPanUpdate: (details) {
                if (_draggingDisplay != layer.displayIndex ||
                    _dragStartGlobal == null ||
                    _dragStartCanvasRect == null) {
                  return;
                }
                final totalDelta = details.globalPosition - _dragStartGlobal!;
                final shifted = _dragStartCanvasRect!.shift(
                  Offset(totalDelta.dx / scale, totalDelta.dy / scale),
                );
                final preview = _computeSnapPreview(
                  shifted.center,
                  layer.displayIndex,
                );
                final idx = _indexOfDisplay(layer.displayIndex);
                if (idx < 0) return;
                setState(() {
                  _layers[idx] = _layers[idx].copyWith(canvasRect: shifted);
                  _activeSnap = preview;
                });
              },
              onPanEnd: (_) {
                final snap = _activeSnap;
                final targetDisplay = _draggingDisplay;
                setState(() {
                  if (snap != null && targetDisplay != null) {
                    final idx = _indexOfDisplay(targetDisplay);
                    if (idx >= 0) {
                      _layers[idx] =
                          _layers[idx].copyWith(canvasRect: snap.rect);
                    }
                  }
                  _activeSnap = null;
                  _draggingDisplay = null;
                  _dragStartGlobal = null;
                  _dragStartCanvasRect = null;
                });
                _syncAllInputs(force: true);
              },
              onPanCancel: () {
                setState(() {
                  _activeSnap = null;
                  _draggingDisplay = null;
                  _dragStartGlobal = null;
                  _dragStartCanvasRect = null;
                });
                _syncAllInputs(force: true);
              },
              child: card,
            ),
    );
  }

  /// Floating Detached Right Context Inspector Card with docked Apply/Cancel footer.
  Widget _buildFloatingInspectorCard({required bool hasAnyVisible}) {
    final isLocalMode = _editMode == _CanvasEditMode.localMonitors;

    return Container(
      decoration: BoxDecoration(
        color: _bgIsland.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.44),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        children: [
          // Inspector top bar with close button
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 11, 8, 9),
            child: Row(
              children: [
                Icon(
                  isLocalMode ? Icons.straighten_rounded : Icons.layers_outlined,
                  size: 15,
                  color: isLocalMode ? _emerald : _accent,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    isLocalMode ? st('物理尺寸校准') : st('图层顺序'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: _textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (!isLocalMode) ...[
                  const SizedBox(width: 6),
                  Flexible(
                    child: Tooltip(
                      message: st('上层遮挡下层'),
                      child: Text(
                        st('上层遮挡下层'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: _textMuted,
                          fontSize: 10.2,
                        ),
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                InkWell(
                  onTap: () => Navigator.of(context).pop(null),
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.close_rounded,
                      size: 17,
                      color: _textMuted.withValues(alpha: 0.85),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          Expanded(
            child: isLocalMode
                ? _buildLocalInspectorBody()
                : _buildRemoteInspectorBody(),
          ),
          Container(height: 1, color: Colors.white.withValues(alpha: 0.07)),
          // Docked action footer inside the floating inspector
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
            child: Row(
              children: [
                Expanded(
                  child: TextButton(
                    onPressed: () => Navigator.of(context).pop(null),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(9),
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: 0.10),
                        ),
                      ),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        st('取消'),
                        maxLines: 1,
                        softWrap: false,
                        style: const TextStyle(
                          color: _textMuted,
                          fontSize: 12.2,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: Opacity(
                    opacity: hasAnyVisible ? 1.0 : 0.40,
                    child: ElevatedButton.icon(
                      onPressed: hasAnyVisible
                          ? () {
                              FocusScope.of(context).unfocus();
                              Navigator.of(context).pop(
                                SolunarArrangementResult(
                                  layers: List<SolunarCanvasLayer>.from(_layers),
                                  physicalViewportsMm:
                                      Map<int, Rect>.from(_viewportMap),
                                ),
                              );
                            }
                          : null,
                      icon: const Icon(Icons.check_rounded, size: 15),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          st('应用编排'),
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _primaryBtn,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 10),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(9),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Remote Layers Inspector Body: compact reorderable stack + manual px inputs + presets.
  Widget _buildRemoteInspectorBody() {
    final topDown = _layers.reversed.toList();
    final selectedLayer =
        (_selectedDisplay != null && _indexOfDisplay(_selectedDisplay!) >= 0)
            ? _layers[_indexOfDisplay(_selectedDisplay!)]
            : null;
    final selectedIsVirtual = selectedLayer != null &&
        _isDisplayVirtual(selectedLayer.displayIndex) &&
        widget.onChangeRemoteResolution != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (topDown.isEmpty)
            Expanded(
              child: Center(
                child: Text(
                  st('点击下方远端画面添加到画布'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: _textMuted,
                    fontSize: 11.8,
                  ),
                ),
              ),
            )
          else
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: selectedLayer != null
                    ? (selectedIsVirtual ? 124.0 : 176.0)
                    : 420.0,
              ),
              child: ReorderableListView.builder(
                shrinkWrap: true,
                buildDefaultDragHandles: false,
                    itemCount: topDown.length,
                    onReorder: _reorderFromTopList,
                    itemBuilder: (context, topIdx) {
                      final layer = topDown[topIdx];
                      final color = _colorForDisplay(layer.displayIndex);
                      final isSelected =
                          _selectedDisplay == layer.displayIndex;
                      final isTop = topIdx == 0;
                      final isBottom = topIdx == topDown.length - 1;

                      return Container(
                        key: ValueKey('layer_${layer.displayIndex}'),
                        margin: const EdgeInsets.only(bottom: 6),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? color.withValues(alpha: 0.14)
                              : _bgCard,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: isSelected
                                ? color.withValues(alpha: 0.72)
                                : Colors.white.withValues(alpha: 0.07),
                          ),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(9),
                          onTap: () => _selectRemoteLayer(layer.displayIndex),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 7),
                            child: Row(
                              children: [
                                ReorderableDragStartListener(
                                  index: topIdx,
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.grab,
                                    child: Icon(
                                      Icons.drag_indicator_rounded,
                                      size: 15,
                                      color: _textMuted.withValues(alpha: 0.7),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Container(
                                  width: 21,
                                  height: 19,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: isTop
                                        ? _amber
                                        : color.withValues(alpha: 0.18),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    isTop ? st('顶') : '${topIdx + 1}',
                                    style: TextStyle(
                                      color: isTop
                                          ? const Color(0xFF111521)
                                          : color,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _remoteName(layer.displayIndex),
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: _textPrimary,
                                          fontSize: 11.8,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        _remoteRes(layer.displayIndex),
                                        style: const TextStyle(
                                          color: _textMuted,
                                          fontSize: 9.8,
                                          fontFamily: 'monospace',
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                _miniZBtn(
                                  icon: Icons.arrow_upward_rounded,
                                  tooltip: st('上移一层'),
                                  enabled: !isTop,
                                  onTap: () =>
                                      _moveLayerBy(layer.displayIndex, 1),
                                ),
                                _miniZBtn(
                                  icon: Icons.arrow_downward_rounded,
                                  tooltip: st('下移一层'),
                                  enabled: !isBottom,
                                  onTap: () =>
                                      _moveLayerBy(layer.displayIndex, -1),
                                ),
                                _miniZBtn(
                                  icon: Icons.close_rounded,
                                  tooltip: st('移出画布'),
                                  enabled: true,
                                  color: const Color(0xFFF87171),
                                  onTap: () => _removeLayer(layer.displayIndex),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
            ),
          if (selectedLayer != null) ...[
            const SizedBox(height: 8),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (selectedIsVirtual) ...[
                      _buildVirtualDriverModeCard(selectedLayer),
                      const SizedBox(height: 8),
                    ],
                    _buildRemotePrecisionSizeCard(
                      selectedLayer,
                      isVirtual: selectedIsVirtual,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVirtualDisplayDockActions() {
    final vCount = widget.getVirtualDisplayCount?.call() ?? 0;
    final canAdd = !_vddOpBusy && vCount < 4 && widget.onAddVirtualDisplay != null;
    final canRemove =
        !_vddOpBusy && vCount > 0 && widget.onRemoveVirtualDisplay != null;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: canAdd ? _handleAddVirtualDisplay : null,
          borderRadius: BorderRadius.circular(8),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: canAdd
                  ? _emerald.withValues(alpha: 0.14)
                  : Colors.white.withValues(alpha: 0.03),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: canAdd
                    ? _emerald.withValues(alpha: 0.45)
                    : Colors.white.withValues(alpha: 0.08),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_vddOpBusy)
                  const SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: _emerald,
                    ),
                  )
                else
                  Icon(
                    Icons.add_to_queue_rounded,
                    size: 13,
                    color: canAdd ? _emerald : _textMuted.withValues(alpha: 0.5),
                  ),
                const SizedBox(width: 4),
                Text(
                  st('+ 虚拟屏'),
                  style: TextStyle(
                    color: canAdd
                        ? const Color(0xFF6EE7B7)
                        : _textMuted.withValues(alpha: 0.5),
                    fontSize: 10.8,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (vCount > 0 && widget.onRemoveVirtualDisplay != null) ...[
          const SizedBox(width: 5),
          InkWell(
            onTap: canRemove ? _handleRemoveVirtualDisplay : null,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFF87171).withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFFF87171).withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                st('- 虚拟屏'),
                style: const TextStyle(
                  color: Color(0xFFFCA5A5),
                  fontSize: 10.8,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildVirtualDriverModeCard(SolunarCanvasLayer layer) {
    final d = layer.displayIndex < _remoteDisplays.length
        ? _remoteDisplays[layer.displayIndex]
        : null;
    final curW = (d != null && d.width > 0) ? d.width : 1920;
    final curH = (d != null && d.height > 0) ? d.height : 1080;
    final isPending = _pendingDriverResDisplay == layer.displayIndex;
    final aspect = curW / math.max(1, curH);
    final String orientTag;
    if (curH > curW) {
      orientTag = st('竖屏');
    } else if (aspect >= 2.05) {
      orientTag = st('带鱼屏');
    } else {
      orientTag = st('横屏');
    }

    final isPortrait = curH > curW;
    bool matchesNative(int w, int h) =>
        (curW == w && curH == h) || (curW == h && curH == w);

    Widget modeRow(String label, List<(String, int, int)> presets) {
      return Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 34,
              child: Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: _textMuted,
                    fontSize: 9.2,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            ),
            Expanded(
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (final p in presets)
                    _presetChip(
                      p.$1,
                      () => _applyVirtualDriverResolution(
                        layer.displayIndex,
                        isPortrait ? p.$3 : p.$2,
                        isPortrait ? p.$2 : p.$3,
                      ),
                      active: matchesNative(p.$2, p.$3),
                      accent: _emerald,
                    ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: _bgCard,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _emerald.withValues(alpha: 0.32)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.monitor_rounded, size: 13, color: _emerald),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  st('虚拟屏原生输出'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: _textPrimary,
                    fontSize: 11.4,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
                decoration: BoxDecoration(
                  color: _emerald.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  isPending ? st('切换中...') : '$curW×$curH · $orientTag',
                  style: const TextStyle(
                    color: Color(0xFF6EE7B7),
                    fontSize: 9.4,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          InkWell(
            onTap: isPending
                ? null
                : () => _applyVirtualDriverResolution(
                      layer.displayIndex,
                      curH,
                      curW,
                    ),
            borderRadius: BorderRadius.circular(7),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5.5),
              decoration: BoxDecoration(
                color: _emerald.withValues(alpha: 0.11),
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: _emerald.withValues(alpha: 0.35)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.screen_rotation_rounded,
                    size: 13,
                    color: Color(0xFF6EE7B7),
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      '${st('横竖屏切换')} ($curH×$curW)',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF6EE7B7),
                        fontSize: 10.6,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 3),
          modeRow('16:9', const [
            ('1080p', 1920, 1080),
            ('1440p', 2560, 1440),
            ('4K', 3840, 2160),
          ]),
          modeRow('16:10', const [
            ('1920×1200', 1920, 1200),
            ('2560×1600', 2560, 1600),
            ('3840×2400', 3840, 2400),
          ]),
          modeRow(st('带鱼'), const [
            ('2560×1080', 2560, 1080),
            ('3440×1440', 3440, 1440),
            ('3840×1600', 3840, 1600),
            ('5120×1440', 5120, 1440),
          ]),
        ],
      ),
    );
  }

  Widget _buildRemotePrecisionSizeCard(
    SolunarCanvasLayer layer, {
    bool isVirtual = false,
  }) {
    final d = layer.displayIndex < _remoteDisplays.length
        ? _remoteDisplays[layer.displayIndex]
        : null;
    final nativeW = (d != null && d.width > 0) ? d.width.toDouble() : 1920.0;
    final nativeH = (d != null && d.height > 0) ? d.height.toDouble() : 1080.0;
    final hostVp = _hostViewportFor(layer.canvasRect);
    final mmPerPx = _mmPerPxFor(layer.canvasRect);
    final curPxW = (layer.canvasRect.width / mmPerPx).round();
    final curPxH = (layer.canvasRect.height / mmPerPx).round();
    final allMonitorsUnion =
        SolunarCanvasCompositor.unionOfRects(_orderedViewports);

    bool matchesPx(int w, int h) =>
        (curPxW - w).abs() <= 6 && (curPxH - h).abs() <= 6;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: _bgCard,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  isVirtual ? st('画布渲染缩放') : st('精确尺寸'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: _textPrimary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.link_rounded,
                        size: 12, color: _accent.withValues(alpha: 0.85)),
                    const SizedBox(width: 3),
                    Flexible(
                      child: Text(
                        st('等比锁定'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: _textMuted,
                          fontSize: 10,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Manual W × H (px) numeric inputs
          Row(
            children: [
              Expanded(
                child: _numericField(
                  label: st('宽 (px)'),
                  controller: _remoteWCtrl,
                  focusNode: _remoteWFocus,
                  allowDecimal: false,
                  onSubmitted: () => _commitRemotePxInput(fromWidth: true),
                ),
              ),
              const Padding(
                padding: EdgeInsets.only(top: 15, left: 6, right: 6),
                child: Text(
                  '×',
                  style: TextStyle(color: _textMuted, fontSize: 13),
                ),
              ),
              Expanded(
                child: _numericField(
                  label: st('高 (px)'),
                  controller: _remoteHCtrl,
                  focusNode: _remoteHFocus,
                  allowDecimal: false,
                  onSubmitted: () => _commitRemotePxInput(fromWidth: false),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Wrap(
            spacing: 5,
            runSpacing: 5,
            children: [
              _presetChip(
                st('铺满本屏'),
                () => _applyRemoteFitViewport(layer.displayIndex, hostVp),
              ),
              if (widget.localScreens.length >= 2)
                _presetChip(
                  st('跨屏铺满'),
                  () => _applyRemoteFitViewport(
                      layer.displayIndex, allMonitorsUnion),
                ),
              _presetChip(
                st('1:1 原尺寸'),
                () => _applyRemotePixelBoxPreset(
                  layer.displayIndex,
                  targetPxW: nativeW,
                  targetPxH: nativeH,
                ),
                active: matchesPx(nativeW.round(), nativeH.round()),
              ),
              _presetChip(
                '50%',
                () => _applyRemoteWidthFraction(layer.displayIndex, 0.5),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              const SizedBox(
                width: 30,
                child: Text(
                  '16:9',
                  style: TextStyle(
                    color: _textMuted,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              Expanded(
                child: Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    _presetChip(
                      '720p',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 1280, targetPxH: 720),
                      active: matchesPx(1280, 720),
                    ),
                    _presetChip(
                      '1080p',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 1920, targetPxH: 1080),
                      active: matchesPx(1920, 1080),
                    ),
                    _presetChip(
                      '1440p',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 2560, targetPxH: 1440),
                      active: matchesPx(2560, 1440),
                    ),
                    _presetChip(
                      '4K',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 3840, targetPxH: 2160),
                      active: matchesPx(3840, 2160),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Row(
            children: [
              const SizedBox(
                width: 30,
                child: Text(
                  '16:10',
                  style: TextStyle(
                    color: _textMuted,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              Expanded(
                child: Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    _presetChip(
                      '1280×800',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 1280, targetPxH: 800),
                      active: matchesPx(1280, 800),
                    ),
                    _presetChip(
                      '1920×1200',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 1920, targetPxH: 1200),
                      active: matchesPx(1920, 1200),
                    ),
                    _presetChip(
                      '2560×1600',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 2560, targetPxH: 1600),
                      active: matchesPx(2560, 1600),
                    ),
                    _presetChip(
                      '3840×2400',
                      () => _applyRemotePixelBoxPreset(layer.displayIndex,
                          targetPxW: 3840, targetPxH: 2400),
                      active: matchesPx(3840, 2400),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Local Monitor Calibration Inspector Body: manual diagonal/mm inputs + presets + native reset.
  Widget _buildLocalInspectorBody() {
    final screen = _selectedLocalScreen;
    if (screen == null) return const SizedBox.shrink();
    final orderIdx = widget.localScreens.indexOf(screen);
    final vp = _viewportMap[screen.index] ??
        Rect.fromLTWH(0, 0, screen.widthMm, screen.heightMm);
    final curDiag = SolunarCanvasCompositor.diagonalInchesFromMm(
      vp.width,
      vp.height,
    );
    final natDiag = screen.diagonalInches;
    final isCustomized = _isLocalMonitorCustomized(screen.index);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Selected monitor identity card
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _bgCard,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _emerald.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: _emerald.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    screen.isPrimary
                        ? Icons.laptop_mac_rounded
                        : Icons.desktop_windows_rounded,
                    size: 16,
                    color: _emerald,
                  ),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              _localName(screen, orderIdx),
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: _textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (isCustomized) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 5, vertical: 1.5),
                              decoration: BoxDecoration(
                                color: _amber.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                st('已校准'),
                                style: const TextStyle(
                                  color: Color(0xFFFDE68A),
                                  fontSize: 9.2,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${screen.widthPx}×${screen.heightPx} · ${screen.refreshRateHz.round()}Hz${screen.supportsHdr ? ' · HDR' : ' · SDR'}',
                        style: const TextStyle(
                          color: _textMuted,
                          fontSize: 10.2,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          // Manual exact physical size input card
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _bgCard,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        st('精确尺寸'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: _textPrimary,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.link_rounded,
                              size: 12,
                              color: _emerald.withValues(alpha: 0.85)),
                          const SizedBox(width: 3),
                          Flexible(
                            child: Text(
                              st('等比锁定'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: _textMuted,
                                fontSize: 10,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 9),

                // Diagonal inches input with -0.5" / +0.5" fine steppers
                Text(
                  st('对角线 (英寸)'),
                  style: const TextStyle(
                    color: _textMuted,
                    fontSize: 10.2,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    _stepperBtn(
                      icon: Icons.remove_rounded,
                      onTap: () => _stepLocalDiagonal(-0.5),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _rawNumericBox(
                        controller: _inchCtrl,
                        focusNode: _inchFocus,
                        suffix: '"',
                        allowDecimal: true,
                        accent: _emerald,
                        onSubmitted: _commitLocalDiagonalInput,
                      ),
                    ),
                    const SizedBox(width: 6),
                    _stepperBtn(
                      icon: Icons.add_rounded,
                      onTap: () => _stepLocalDiagonal(0.5),
                    ),
                  ],
                ),
                const SizedBox(height: 9),

                // Width (mm) × Height (mm) linked numeric inputs
                Row(
                  children: [
                    Expanded(
                      child: _numericField(
                        label: st('宽 (mm)'),
                        controller: _localWCtrl,
                        focusNode: _localWFocus,
                        allowDecimal: false,
                        accent: _emerald,
                        onSubmitted: () => _commitLocalMmInput(fromWidth: true),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.only(top: 15, left: 6, right: 6),
                      child: Text(
                        '×',
                        style: TextStyle(color: _textMuted, fontSize: 13),
                      ),
                    ),
                    Expanded(
                      child: _numericField(
                        label: st('高 (mm)'),
                        controller: _localHCtrl,
                        focusNode: _localHFocus,
                        allowDecimal: false,
                        accent: _emerald,
                        onSubmitted: () =>
                            _commitLocalMmInput(fromWidth: false),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  st('原生尺寸：{inch}" ({w}×{h}mm)', {
                    'inch': natDiag.toStringAsFixed(1),
                    'w': '${screen.widthMm.round()}',
                    'h': '${screen.heightMm.round()}',
                  }),
                  style: TextStyle(
                    color: _textMuted.withValues(alpha: 0.85),
                    fontSize: 10,
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          // Quick common inch presets
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _bgCard,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  st('常见尺寸预设'),
                  style: const TextStyle(
                    color: _textPrimary,
                    fontSize: 11.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 7),
                Wrap(
                  spacing: 5,
                  runSpacing: 5,
                  children: [
                    for (final inch in _localInchPresets)
                      _presetChip(
                        inch == inch.roundToDouble()
                            ? '${inch.round()}"'
                            : '${inch.toStringAsFixed(1)}"',
                        () => _applyLocalDiagonalPreset(screen.index, inch),
                        active: (curDiag - inch).abs() <= 0.25,
                        accent: _emerald,
                      ),
                  ],
                ),
                const SizedBox(height: 9),
                InkWell(
                  onTap: () => _resetSingleLocalMonitorToNative(screen.index),
                  borderRadius: BorderRadius.circular(7),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 7),
                    decoration: BoxDecoration(
                      color: isCustomized
                          ? _amber.withValues(alpha: 0.14)
                          : Colors.white.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: isCustomized
                            ? _amber.withValues(alpha: 0.45)
                            : Colors.white.withValues(alpha: 0.10),
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.restore_rounded,
                          size: 13.5,
                          color: isCustomized
                              ? const Color(0xFFFDE68A)
                              : _textMuted,
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            st('恢复原生尺寸'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: isCustomized
                                  ? const Color(0xFFFDE68A)
                                  : _textPrimary.withValues(alpha: 0.8),
                              fontSize: 11.2,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 9),
          Text(
            st('拖动可对齐真实桌面位置，输入数值或拖动右下角可精确调大小'),
            style: TextStyle(
              color: _textMuted.withValues(alpha: 0.78),
              fontSize: 10.4,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _stepperBtn({
    required IconData icon,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(7),
      child: Container(
        width: 30,
        height: 30,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: _bgInput,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
        ),
        child: Icon(icon, size: 15, color: _textPrimary),
      ),
    );
  }

  Widget _numericField({
    required String label,
    required TextEditingController controller,
    required FocusNode focusNode,
    required bool allowDecimal,
    required VoidCallback onSubmitted,
    Color accent = _accent,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: _textMuted,
            fontSize: 10,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 4),
        _rawNumericBox(
          controller: controller,
          focusNode: focusNode,
          allowDecimal: allowDecimal,
          accent: accent,
          onSubmitted: onSubmitted,
        ),
      ],
    );
  }

  Widget _rawNumericBox({
    required TextEditingController controller,
    required FocusNode focusNode,
    required bool allowDecimal,
    required VoidCallback onSubmitted,
    Color accent = _accent,
    String? suffix,
  }) {
    return SizedBox(
      height: 30,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        keyboardType: TextInputType.numberWithOptions(decimal: allowDecimal),
        inputFormatters: [
          FilteringTextInputFormatter.allow(
            allowDecimal ? RegExp(r'[0-9.]') : RegExp(r'[0-9]'),
          ),
        ],
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: _textPrimary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          fontFamily: 'monospace',
        ),
        decoration: InputDecoration(
          filled: true,
          fillColor: _bgInput,
          isDense: true,
          suffixText: suffix,
          suffixStyle: const TextStyle(
            color: _textMuted,
            fontSize: 11,
            fontFamily: 'monospace',
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(7),
            borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(7),
            borderSide: BorderSide(color: accent, width: 1.3),
          ),
        ),
        onSubmitted: (_) => onSubmitted(),
      ),
    );
  }

  Widget _presetChip(
    String label,
    VoidCallback onTap, {
    bool active = false,
    Color accent = _accent,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6.5),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 4.5),
        decoration: BoxDecoration(
          color: active
              ? accent.withValues(alpha: 0.20)
              : Colors.white.withValues(alpha: 0.045),
          borderRadius: BorderRadius.circular(6.5),
          border: Border.all(
            color: active
                ? accent.withValues(alpha: 0.70)
                : Colors.white.withValues(alpha: 0.10),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? _textPrimary : Colors.white.withValues(alpha: 0.72),
            fontSize: 10.5,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _miniZBtn({
    required IconData icon,
    required String tooltip,
    required bool enabled,
    required VoidCallback onTap,
    Color? color,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(5),
        child: Padding(
          padding: const EdgeInsets.all(3.5),
          child: Icon(
            icon,
            size: 13.5,
            color: enabled
                ? (color ?? _textPrimary.withValues(alpha: 0.88))
                : Colors.white.withValues(alpha: 0.18),
          ),
        ),
      ),
    );
  }
}

class _SubtleStudioGridPainter extends CustomPainter {
  const _SubtleStudioGridPainter({
    required this.minorColor,
    required this.majorColor,
  });

  final Color minorColor;
  final Color majorColor;

  @override
  void paint(Canvas canvas, Size size) {
    final minorPaint = Paint()
      ..color = minorColor
      ..strokeWidth = 1;
    final majorPaint = Paint()
      ..color = majorColor
      ..strokeWidth = 1;

    const minorStep = 24.0;
    const majorStep = 96.0;

    for (double x = 0; x < size.width; x += minorStep) {
      final isMajor = (x % majorStep).abs() < 0.5;
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        isMajor ? majorPaint : minorPaint,
      );
    }
    for (double y = 0; y < size.height; y += minorStep) {
      final isMajor = (y % majorStep).abs() < 0.5;
      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y),
        isMajor ? majorPaint : minorPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SubtleStudioGridPainter oldDelegate) =>
      oldDelegate.minorColor != minorColor ||
      oldDelegate.majorColor != majorColor;
}

class _ScaleRulerPainter extends CustomPainter {
  const _ScaleRulerPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    canvas.drawLine(Offset(0, size.height), Offset(size.width, size.height), p);
    canvas.drawLine(const Offset(0, 0), Offset(0, size.height), p);
    canvas.drawLine(Offset(size.width, 0), Offset(size.width, size.height), p);
    canvas.drawLine(
      Offset(size.width / 2, size.height * 0.45),
      Offset(size.width / 2, size.height),
      p,
    );
  }

  @override
  bool shouldRepaint(covariant _ScaleRulerPainter oldDelegate) =>
      oldDelegate.color != color;
}
