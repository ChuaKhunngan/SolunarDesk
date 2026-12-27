import 'dart:convert';
import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:dash_chat_2/dash_chat_2.dart' as dash_chat;
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/display.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:debounce_throttle/debounce_throttle.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:window_size/window_size.dart' as window_size;

import '../../common.dart';
import '../../models/desktop_render_texture.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../common/shared_state.dart';
import './popup_menu.dart';
import './tabbar_widget.dart';
import './kb_layout_type_chooser.dart';
import './solunar_stream_quality_panel.dart';
import './solunar_telemetry_panel.dart';
import './solunar_display_panel.dart';
import 'package:flutter_hbb/utils/scale.dart';
import 'package:flutter_hbb/common/widgets/custom_scale_base.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/services/solunar_display_layout_manager.dart';
import 'package:flutter_hbb/solunar/state/app_state.dart';
import 'package:flutter_hbb/solunar/theme/solunar_theme.dart';

enum _ToolbarEdge { top, right, bottom, left }

_ToolbarEdge _parseToolbarEdge(String? s) {
  switch (s) {
    case 'right':
      return _ToolbarEdge.right;
    case 'bottom':
      return _ToolbarEdge.bottom;
    case 'left':
      return _ToolbarEdge.left;
    default:
      return _ToolbarEdge.top;
  }
}

String _toolbarEdgeToString(_ToolbarEdge e) {
  switch (e) {
    case _ToolbarEdge.top:
      return 'top';
    case _ToolbarEdge.right:
      return 'right';
    case _ToolbarEdge.bottom:
      return 'bottom';
    case _ToolbarEdge.left:
      return 'left';
  }
}

bool _isHorizontalEdge(_ToolbarEdge e) =>
    e == _ToolbarEdge.top || e == _ToolbarEdge.bottom;

const _legacyRemoteMenubarDragX = 'remote-menubar-drag-x';

double _clampToolbarFraction(double fraction, double left, double right) {
  if (fraction < left) fraction = left;
  if (fraction > right) fraction = right;
  return fraction;
}

Size _toolbarSizeForEdge(_ToolbarEdge edge, Size? measured) {
  final isHorizontal = _isHorizontalEdge(edge);
  final fallback = isHorizontal ? const Size(360, 40) : const Size(40, 360);
  final size = measured ?? fallback;
  final long = size.longestSide;
  final short = size.shortestSide;
  return Size(isHorizontal ? long : short, isHorizontal ? short : long);
}

Offset _toolbarOffsetForEdge({
  required _ToolbarEdge edge,
  required double fraction,
  required Size parentSize,
  required Size toolbarSize,
}) {
  final xTravel = parentSize.width - toolbarSize.width;
  final yTravel = parentSize.height - toolbarSize.height;
  switch (edge) {
    case _ToolbarEdge.top:
      return Offset(xTravel * fraction, 0);
    case _ToolbarEdge.bottom:
      return Offset(xTravel * fraction, yTravel);
    case _ToolbarEdge.left:
      return Offset(0, yTravel * fraction);
    case _ToolbarEdge.right:
      return Offset(xTravel, yTravel * fraction);
  }
}

double _fractionForAlignedDrag({
  required double cursor,
  required double grabOffset,
  required double parentExtent,
  required double toolbarExtent,
  required double left,
  required double right,
}) {
  final travelExtent = parentExtent - toolbarExtent;
  if (travelExtent <= 0) {
    return _clampToolbarFraction(0.5, left, right);
  }
  return _clampToolbarFraction(
      (cursor - grabOffset) / travelExtent, left, right);
}

({double left, double right}) _fractionBoundsForEdge(
  _ToolbarEdge edge,
  double left,
  double right,
) {
  return _isHorizontalEdge(edge)
      ? (left: left, right: right)
      : (left: 0, right: 1);
}

String _toolbarRawFraction({
  required bool multiEdgeEnabled,
  required _ToolbarEdge edge,
  required String? savedFraction,
  required String? legacyFraction,
}) {
  if (!multiEdgeEnabled) {
    return (legacyFraction != null && legacyFraction.isNotEmpty)
        ? legacyFraction
        : '0.5';
  }
  if (savedFraction != null && savedFraction.isNotEmpty) {
    return savedFraction;
  }
  if (edge == _ToolbarEdge.top &&
      legacyFraction != null &&
      legacyFraction.isNotEmpty) {
    return legacyFraction;
  }
  return '0.5';
}

// Returns the alignment for the wrapper Align that positions the entire
// toolbar against the given edge at the given fraction along that edge.
// Alignment uses [-1, 1] coordinates (0 = center).
Alignment _alignmentForEdge(_ToolbarEdge edge, double fraction) {
  final f = fraction * 2 - 1;
  switch (edge) {
    case _ToolbarEdge.top:
      return Alignment(f, -1);
    case _ToolbarEdge.bottom:
      return Alignment(f, 1);
    case _ToolbarEdge.left:
      return Alignment(-1, f);
    case _ToolbarEdge.right:
      return Alignment(1, f);
  }
}

// The drag handle hangs off the side of the toolbar facing away from the
// docked edge, so the icons themselves sit flush against that edge.
BorderRadius _collapseHandleBorderRadius(_ToolbarEdge edge) {
  const r = Radius.circular(5);
  switch (edge) {
    case _ToolbarEdge.top:
      return const BorderRadius.vertical(bottom: r);
    case _ToolbarEdge.bottom:
      return const BorderRadius.vertical(top: r);
    case _ToolbarEdge.left:
      return const BorderRadius.horizontal(right: r);
    case _ToolbarEdge.right:
      return const BorderRadius.horizontal(left: r);
  }
}

int _monitorMenuQuarterTurns(_ToolbarEdge edge) {
  switch (edge) {
    case _ToolbarEdge.left:
      return 1;
    case _ToolbarEdge.right:
      return 3;
    case _ToolbarEdge.top:
    case _ToolbarEdge.bottom:
      return 0;
  }
}

IconData _toolbarCollapseIcon(_ToolbarEdge edge, bool isCollapsed) {
  switch (edge) {
    case _ToolbarEdge.top:
      return isCollapsed ? Icons.expand_more : Icons.expand_less;
    case _ToolbarEdge.bottom:
      return isCollapsed ? Icons.expand_less : Icons.expand_more;
    case _ToolbarEdge.left:
      return isCollapsed ? Icons.chevron_right : Icons.chevron_left;
    case _ToolbarEdge.right:
      return isCollapsed ? Icons.chevron_left : Icons.chevron_right;
  }
}

class _ToolbarDockingOptions {
  _ToolbarDockingOptions({
    required this.edge,
    required this.fraction,
    required this.multiEdgeEnabled,
  });

  _ToolbarEdge edge;
  double fraction;
  bool multiEdgeEnabled;
}

final _toolbarDockingOptionsBySession = <String, _ToolbarDockingOptions>{};

String _toolbarDockingCacheKey(SessionID sessionId) => sessionId.toString();

_ToolbarDockingOptions? _cachedToolbarDockingOptions(SessionID sessionId) =>
    _toolbarDockingOptionsBySession[_toolbarDockingCacheKey(sessionId)];

void _cacheToolbarDockingOptions({
  required SessionID sessionId,
  required _ToolbarEdge edge,
  required double fraction,
  required bool multiEdgeEnabled,
}) {
  final key = _toolbarDockingCacheKey(sessionId);
  final cached = _toolbarDockingOptionsBySession[key];
  if (cached == null) {
    _toolbarDockingOptionsBySession[key] = _ToolbarDockingOptions(
      edge: edge,
      fraction: fraction,
      multiEdgeEnabled: multiEdgeEnabled,
    );
    return;
  }
  cached.edge = edge;
  cached.fraction = fraction;
  cached.multiEdgeEnabled = multiEdgeEnabled;
}

class ToolbarState {
  late RxBool _pin;

  RxBool collapse = false.obs;
  RxBool hide = false.obs;

  // Track initialization state to prevent flickering
  final RxBool initialized = false.obs;
  bool _isInitializing = false;

  ToolbarState() {
    _pin = RxBool(false);
    final s = bind.getLocalFlutterOption(k: kOptionRemoteMenubarState);
    if (s.isEmpty) {
      return;
    }

    try {
      final m = jsonDecode(s);
      if (m != null) {
        _pin = RxBool(m['pin'] ?? false);
      }
    } catch (e) {
      debugPrint('Failed to decode toolbar state ${e.toString()}');
    }
  }

  bool get pin => _pin.value;

  /// Initialize all toolbar states from session options.
  /// This should be called once when the toolbar is first created.
  Future<void> init(SessionID sessionId) async {
    if (initialized.value || _isInitializing) return;
    _isInitializing = true;

    try {
      // Load both states in parallel for better performance
      final results = await Future.wait([
        bind.sessionGetToggleOption(
            sessionId: sessionId, arg: kOptionCollapseToolbar),
        bind.sessionGetToggleOption(
            sessionId: sessionId, arg: kOptionHideToolbar),
      ]);

      collapse.value = results[0] ?? false;
      hide.value = results[1] ?? false;
    } finally {
      _isInitializing = false;
      initialized.value = true;
    }
  }

  switchCollapse(SessionID sessionId) async {
    bind.sessionToggleOption(
        sessionId: sessionId, value: kOptionCollapseToolbar);
    collapse.value = !collapse.value;
  }

  // Switch hide state for entire toolbar visibility
  switchHide(SessionID sessionId) async {
    bind.sessionToggleOption(sessionId: sessionId, value: kOptionHideToolbar);
    hide.value = !hide.value;
  }

  switchPin() async {
    _pin.value = !_pin.value;
    // Save everytime changed, as this func will not be called frequently
    await _savePin();
  }

  setPin(bool v) async {
    if (_pin.value != v) {
      _pin.value = v;
      // Save everytime changed, as this func will not be called frequently
      await _savePin();
    }
  }

  _savePin() async {
    bind.setLocalFlutterOption(
        k: kOptionRemoteMenubarState, v: jsonEncode({'pin': _pin.value}));
  }
}

class _ToolbarTheme {
  static const Color blueColor = Color(0xFF7C5DF0);
  static const Color hoverBlueColor = Color(0xFF9378FF);
  static Color inactiveColor = const Color(0xFF252A3A);
  static Color hoverInactiveColor = const Color(0xFF343B52);

  static const Color redColor = Color(0xFFEF5350);
  static const Color hoverRedColor = Color(0xFFE53935);
  // kMinInteractiveDimension
  static const double height = 20.0;
  static const double dividerHeight = 12.0;

  static const double buttonSize = 32;
  static const double buttonHMargin = 3;
  static const double buttonVMargin = 5;
  static const double iconRadius = 10;
  static const double elevation = 0;

  static double dividerSpaceToAction = isWindows ? 8 : 14;

  static double menuBorderRadius = 12.0;
  static EdgeInsets menuPadding = isWindows
      ? EdgeInsets.fromLTRB(4, 10, 4, 10)
      : EdgeInsets.fromLTRB(6, 12, 6, 12);
  static const double menuButtonBorderRadius = 6.0;

  static Color borderColor(BuildContext context) =>
      MyTheme.color(context).border3 ?? MyTheme.border;

  static Color? dividerColor(BuildContext context) =>
      MyTheme.color(context).divider;

  static MenuStyle defaultMenuStyle(BuildContext context) => MenuStyle(
        backgroundColor: const MaterialStatePropertyAll(Color(0xFF111521)),
        surfaceTintColor: const MaterialStatePropertyAll(Colors.transparent),
        shadowColor: MaterialStatePropertyAll(Colors.black.withOpacity(0.55)),
        elevation: const MaterialStatePropertyAll(12),
        side: MaterialStatePropertyAll(BorderSide(
          width: 1,
          color: Colors.white.withOpacity(0.12),
        )),
        shape: MaterialStatePropertyAll(RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14))),
        padding: const MaterialStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 8, vertical: 8)),
      );
  static final defaultMenuButtonStyle = ButtonStyle(
    backgroundColor: const MaterialStatePropertyAll(Colors.transparent),
    surfaceTintColor: const MaterialStatePropertyAll(Colors.transparent),
    shadowColor: const MaterialStatePropertyAll(Colors.transparent),
    elevation: const MaterialStatePropertyAll(0),
    side: const MaterialStatePropertyAll(BorderSide.none),
    padding: const MaterialStatePropertyAll(EdgeInsets.zero),
    overlayColor: const MaterialStatePropertyAll(Colors.transparent),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    visualDensity: VisualDensity.compact,
  );

  static const MenuStyle transparentMenuBarStyle = MenuStyle(
    backgroundColor: MaterialStatePropertyAll(Colors.transparent),
    surfaceTintColor: MaterialStatePropertyAll(Colors.transparent),
    shadowColor: MaterialStatePropertyAll(Colors.transparent),
    elevation: MaterialStatePropertyAll(0),
    padding: MaterialStatePropertyAll(EdgeInsets.zero),
    side: MaterialStatePropertyAll(BorderSide.none),
    shape: MaterialStatePropertyAll(RoundedRectangleBorder()),
  );

  static Widget borderWrapper(
      BuildContext context, Widget child, BorderRadius borderRadius) {
    return Container(
      decoration: BoxDecoration(
        border: Border.all(
          color: borderColor(context),
          width: 1,
        ),
        borderRadius: borderRadius,
      ),
      child: child,
    );
  }
}

typedef DismissFunc = void Function();

class RemoteMenuEntry {
  static MenuEntryButton<String> insertLock(
    SessionID sessionId,
    EdgeInsets? padding, {
    DismissFunc? dismissFunc,
    DismissCallback? dismissCallback,
  }) {
    return MenuEntryButton<String>(
      childBuilder: (TextStyle? style) => Text(
        translate('Insert Lock'),
        style: style,
      ),
      proc: () {
        bind.sessionLockScreen(sessionId: sessionId);
        if (dismissFunc != null) {
          dismissFunc();
        }
      },
      padding: padding,
      dismissOnClicked: true,
      dismissCallback: dismissCallback,
    );
  }

  static insertCtrlAltDel(
    SessionID sessionId,
    EdgeInsets? padding, {
    DismissFunc? dismissFunc,
    DismissCallback? dismissCallback,
  }) {
    return MenuEntryButton<String>(
      childBuilder: (TextStyle? style) => Text(
        translate("Insert Ctrl + Alt + Del"),
        style: style,
      ),
      proc: () {
        bind.sessionCtrlAltDel(sessionId: sessionId);
        if (dismissFunc != null) {
          dismissFunc();
        }
      },
      padding: padding,
      dismissOnClicked: true,
      dismissCallback: dismissCallback,
    );
  }
}

class RemoteToolbar extends StatefulWidget {
  static int _openMenuCount = 0;
  static bool _isToolbarHovered = false;
  static final Set<VoidCallback> _menuClosedListeners = <VoidCallback>{};
  static bool get isAnyMenuOpen => _openMenuCount > 0;
  static bool get isToolbarHovered => _isToolbarHovered;
  static void addMenuClosedListener(VoidCallback cb) =>
      _menuClosedListeners.add(cb);
  static void removeMenuClosedListener(VoidCallback cb) =>
      _menuClosedListeners.remove(cb);
  static void _syncRawInputSuspension() {
    SolunarDirectMetalBridge.setRawInputSuspended(
        _openMenuCount > 0 || _isToolbarHovered);
  }
  static void onToolbarMenuOpened() {
    _openMenuCount++;
    _syncRawInputSuspension();
  }
  static void onToolbarMenuClosed() {
    if (_openMenuCount > 0) _openMenuCount--;
    _syncRawInputSuspension();
    if (_openMenuCount == 0) {
      for (final cb in List<VoidCallback>.from(_menuClosedListeners)) {
        cb();
      }
    }
  }
  static void setToolbarHovered(bool hovered) {
    if (_isToolbarHovered == hovered) return;
    _isToolbarHovered = hovered;
    _syncRawInputSuspension();
  }
  static void resetOpenMenuCount() {
    _openMenuCount = 0;
    _isToolbarHovered = false;
    _syncRawInputSuspension();
  }

  final String id;
  final FFI ffi;
  final ToolbarState state;
  final Function(int, Function(bool)) onEnterOrLeaveImageSetter;
  final Function(int) onEnterOrLeaveImageCleaner;
  final Function(VoidCallback) setRemoteState;

  RemoteToolbar({
    Key? key,
    required this.id,
    required this.ffi,
    required this.state,
    required this.onEnterOrLeaveImageSetter,
    required this.onEnterOrLeaveImageCleaner,
    required this.setRemoteState,
  }) : super(key: key);

  @override
  State<RemoteToolbar> createState() => _RemoteToolbarState();
}

class _RemoteToolbarState extends State<RemoteToolbar> {
  late Debouncer<int> _debouncerHide;
  bool _isCursorOverImage = false;
  bool _isLocalToolbarHovered = false;
  final _fraction = 0.5.obs;
  final _edge = _ToolbarEdge.top.obs;
  final _dragging = false.obs;
  // Live drag preview: where the toolbar would dock if the user dropped now.
  final _previewEdge = Rxn<_ToolbarEdge>();
  final _previewFraction = Rxn<double>();
  // Measured size of the live toolbar, so the preview ghost matches reality
  // (collapsed handle vs expanded toolbar). Updated after every layout pass.
  final _toolbarSize = Rxn<Size>();
  final _toolbarKey = GlobalKey(debugLabel: 'remote_toolbar_root');
  // When false (default), the toolbar stays on the top edge and the drag
  // handle just slides it horizontally — preserving long-standing UX while
  // still fixing the bug where dragging only moved the handle. When true,
  // the user has opted into multi-edge docking with nearest-edge snap.
  // Kept in sync after settings-triggered rebuilds.
  final _multiEdgeEnabled = false.obs;
  final _collapseEdgeHideEnabled = false.obs;
  final _collapsedEdgeHovered = false.obs;
  Timer? _edgeHideTimer;
  Worker? _collapseResetWorker;
  final _dockingOptionsInitialized = false.obs;
  bool _pendingDockingOptionSync = false;
  int _dockingOptionSyncSerial = 0;
  int _dragEpoch = 0;

  int get windowId => stateGlobal.windowId;

  void _setFullscreen(bool v) {
    stateGlobal.setFullscreen(v);
    // stateGlobal.fullscreen is RxBool now, no need to call setState.
    // setState(() {});
  }

  RxBool get collapse => widget.state.collapse;
  RxBool get hide => widget.state.hide;
  bool get pin => widget.state.pin;

  PeerInfo get pi => widget.ffi.ffiModel.pi;
  FfiModel get ffiModel => widget.ffi.ffiModel;

  triggerAutoHide() => _debouncerHide.value = _debouncerHide.value + 1;

  void _minimize() async =>
      await WindowController.fromWindowId(windowId).minimize();

  Future<void> _syncDockingOptions({required bool force}) async {
    final syncSerial = ++_dockingOptionSyncSerial;
    if (_dragging.isTrue) {
      _deferDockingOptionsSync();
      return;
    }
    final dragEpoch = _dragEpoch;

    // Use the canonical helper so the option's documented default semantics
    // apply (allow-* prefix => default false). Keeping it raw-string would
    // diverge from how _OptionCheckBox displays the same key.
    final multiEdgeEnabled =
        mainGetLocalBoolOptionSync(kOptionAllowMultiEdgeToolbarDock);
    _collapseEdgeHideEnabled.value =
        mainGetLocalBoolOptionSync(kOptionAllowToolbarCollapseEdgeHide);
    final cached = _cachedToolbarDockingOptions(widget.ffi.sessionId);
    if (cached == null && pi.isSet.isFalse) {
      return;
    }
    final hadDockingOptions = cached != null;
    final wasMultiEdgeEnabled =
        cached?.multiEdgeEnabled ?? _multiEdgeEnabled.value;
    if (!force &&
        hadDockingOptions &&
        wasMultiEdgeEnabled == multiEdgeEnabled) {
      _pendingDockingOptionSync = false;
      return;
    }

    final savedFraction = await bind.sessionGetOption(
        sessionId: widget.ffi.sessionId, arg: kOptionRemoteMenubarFraction);
    // Backward compat: legacy horizontal-only position.
    final legacyFraction = await bind.sessionGetOption(
        sessionId: widget.ffi.sessionId, arg: _legacyRemoteMenubarDragX);
    if (!mounted || syncSerial != _dockingOptionSyncSerial) return;

    var nextEdge = _edge.value;
    var savedFractionForNextEdge = savedFraction;
    var keepCurrentPosition = false;
    if (!multiEdgeEnabled) {
      nextEdge = _ToolbarEdge.top;
    } else if (force || wasMultiEdgeEnabled || cached == null) {
      final edgeStr = await bind.sessionGetOption(
          sessionId: widget.ffi.sessionId, arg: kOptionRemoteMenubarEdge);
      if (!mounted || syncSerial != _dockingOptionSyncSerial) return;
      nextEdge = _parseToolbarEdge(edgeStr);
    } else {
      // The setting changed from top-only to multi-edge while this toolbar is
      // already visible. Keep its current position instead of jumping to the
      // last saved multi-edge dock.
      nextEdge = cached.edge;
      savedFractionForNextEdge = cached.fraction.toString();
      keepCurrentPosition = true;
    }

    final rawFraction = _toolbarRawFraction(
      multiEdgeEnabled: multiEdgeEnabled,
      edge: nextEdge,
      savedFraction: savedFractionForNextEdge,
      legacyFraction: legacyFraction,
    );
    // Clamp to the saved drag-bound contract so a corrupted or out-of-range
    // saved value can't bypass it until the user drags again.
    final dragLeft = double.tryParse(
            bind.mainGetLocalOption(key: kOptionRemoteMenubarDragLeft)) ??
        0.0;
    final dragRight = double.tryParse(
            bind.mainGetLocalOption(key: kOptionRemoteMenubarDragRight)) ??
        1.0;
    final fractionBounds =
        _fractionBoundsForEdge(nextEdge, dragLeft, dragRight);
    final nextFraction = (double.tryParse(rawFraction) ?? 0.5)
        .clamp(fractionBounds.left, fractionBounds.right)
        .toDouble();
    if (!mounted || syncSerial != _dockingOptionSyncSerial) return;
    if (_dragging.isTrue || dragEpoch != _dragEpoch) {
      _deferDockingOptionsSync();
      return;
    }
    _edge.value = nextEdge;
    _fraction.value = nextFraction;
    _multiEdgeEnabled.value = multiEdgeEnabled;
    _dockingOptionsInitialized.value = true;
    _cacheToolbarDockingOptions(
      sessionId: widget.ffi.sessionId,
      edge: nextEdge,
      fraction: nextFraction,
      multiEdgeEnabled: multiEdgeEnabled,
    );
    _pendingDockingOptionSync = false;
    if (!multiEdgeEnabled || keepCurrentPosition) {
      bind.sessionPeerOption(
        sessionId: widget.ffi.sessionId,
        name: kOptionRemoteMenubarEdge,
        value: _toolbarEdgeToString(nextEdge),
      );
      bind.sessionPeerOption(
        sessionId: widget.ffi.sessionId,
        name: kOptionRemoteMenubarFraction,
        value: nextFraction.toString(),
      );
    }
  }

  void _deferDockingOptionsSync() {
    _pendingDockingOptionSync = true;
    if (_dragging.isFalse) {
      _syncDockingOptionsAfterDragIfNeeded();
    }
  }

  void _markToolbarDragEpoch() {
    ++_dragEpoch;
  }

  void _syncDockingOptionsAfterDragIfNeeded() {
    if (!_pendingDockingOptionSync) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _syncDockingOptions(force: false);
    });
  }

  @override
  initState() {
    super.initState();

    final cached = _cachedToolbarDockingOptions(widget.ffi.sessionId);
    final multiEdgeEnabled =
        mainGetLocalBoolOptionSync(kOptionAllowMultiEdgeToolbarDock);
    _collapseEdgeHideEnabled.value =
        mainGetLocalBoolOptionSync(kOptionAllowToolbarCollapseEdgeHide);
    _collapseResetWorker = ever<bool>(collapse, (isCollapsed) {
      _edgeHideTimer?.cancel();
      if (!isCollapsed) {
        _collapsedEdgeHovered.value = false;
        if (!pin && _dragging.isFalse) {
          triggerAutoHide();
        }
      }
    });
    final shouldResetToTop =
        cached != null && cached.multiEdgeEnabled && !multiEdgeEnabled;
    if (cached != null && !shouldResetToTop) {
      _edge.value = cached.edge;
      _fraction.value = cached.fraction;
      _multiEdgeEnabled.value = multiEdgeEnabled;
      _dockingOptionsInitialized.value = true;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _syncDockingOptions(force: cached == null || shouldResetToTop);
      // Initialize toolbar states (collapse, hide) from session options
      await widget.state.init(widget.ffi.sessionId);
      if (mounted && !pin && collapse.isFalse && _dragging.isFalse) {
        triggerAutoHide();
      }
    });

    _debouncerHide = Debouncer<int>(
      Duration(milliseconds: 5000),
      onChanged: _debouncerHideProc,
      initialValue: 0,
    );

    RemoteToolbar.addMenuClosedListener(_onMenuClosed);

    widget.onEnterOrLeaveImageSetter(identityHashCode(this), (enter) {
      if (enter) {
        _isLocalToolbarHovered = false;
        RemoteToolbar.setToolbarHovered(false);
        triggerAutoHide();
        _isCursorOverImage = true;
      } else {
        _isCursorOverImage = false;
      }
    });
  }

  void _onMenuClosed() {
    if (!mounted) return;
    if (!pin &&
        collapse.isFalse &&
        !_isLocalToolbarHovered &&
        _dragging.isFalse) {
      triggerAutoHide();
    }
  }

  @override
  void didUpdateWidget(covariant RemoteToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _syncDockingOptions(force: false);
    });
  }

  _debouncerHideProc(int v) {
    if (!pin &&
        collapse.isFalse &&
        _dragging.isFalse &&
        !RemoteToolbar.isAnyMenuOpen &&
        !_isLocalToolbarHovered) {
      collapse.value = true;
    }
  }

  @override
  dispose() {
    ++_dockingOptionSyncSerial;
    _edgeHideTimer?.cancel();
    _collapseResetWorker?.dispose();
    RemoteToolbar.removeMenuClosedListener(_onMenuClosed);
    widget.onEnterOrLeaveImageCleaner(identityHashCode(this));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      // Wait for initialization to complete to prevent flickering
      if (!widget.state.initialized.value ||
          !_dockingOptionsInitialized.value) {
        return const SizedBox.shrink();
      }
      // If toolbar is hidden, return empty widget
      if (hide.value) {
        return const SizedBox.shrink();
      }
      final edge = _edge.value;
      final isHorizontal = _isHorizontalEdge(edge);

      // Measure the live toolbar after every layout so the preview ghost can
      // match its actual footprint (collapsed handle vs expanded toolbar).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_dragging.isTrue) return;
        final ro = _toolbarKey.currentContext?.findRenderObject();
        if (ro is RenderBox && ro.hasSize) {
          final s = ro.size;
          if (_toolbarSize.value != s) _toolbarSize.value = s;
        }
      });

      final toolbar = Align(
        alignment: _alignmentForEdge(edge, _fraction.value),
        child: KeyedSubtree(
          key: _toolbarKey,
          child: collapse.isFalse
              ? _buildToolbar(context, edge, isHorizontal)
              : _buildDraggableCollapse(context, edge, isHorizontal),
        ),
      );

      // Always return the Stack — even when not dragging — so the toolbar's
      // position in the Element tree stays stable. Wrapping/unwrapping it
      // mid-drag was killing the Draggable's gesture state.
      return Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            child: Obx(() {
              final pe = _previewEdge.value;
              final pf = _previewFraction.value;
              if (!_dragging.isTrue || pe == null || pf == null) {
                return const SizedBox.shrink();
              }
              return _buildDragPreview(context, pe, pf, _toolbarSize.value);
            }),
          ),
          toolbar,
        ],
      );
    });
  }

  Widget _buildDragPreview(BuildContext context, _ToolbarEdge edge,
      double fraction, Size? measured) {
    final color = Theme.of(context).colorScheme.primary;
    // Use the measured live toolbar size so collapsed vs expanded looks
    // right. The current orientation may differ from the preview orientation
    // (e.g. dragging a top-docked toolbar toward the left edge), so swap the
    // long/short axes when previewing a different orientation.
    final previewSize = _toolbarSizeForEdge(edge, measured);
    return Align(
      alignment: _alignmentForEdge(edge, fraction),
      child: Container(
        width: previewSize.width,
        height: previewSize.height,
        decoration: BoxDecoration(
          color: color.withOpacity(0.10),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withOpacity(0.55), width: 1.5),
        ),
      ),
    );
  }

  void _onCollapsedEdgeEnter() {
    _edgeHideTimer?.cancel();
    if (!_collapsedEdgeHovered.value) {
      _collapsedEdgeHovered.value = true;
    }
  }

  void _onCollapsedEdgeExit() {
    _edgeHideTimer?.cancel();
    _edgeHideTimer = Timer(const Duration(milliseconds: 300), () {
      if (mounted && _dragging.isFalse) {
        _collapsedEdgeHovered.value = false;
      }
    });
  }

  Widget _buildEdgeTuckStrip(_ToolbarEdge edge, bool isHorizontal) {
    final Alignment barAlignment;
    switch (edge) {
      case _ToolbarEdge.top:
        barAlignment = Alignment.topCenter;
        break;
      case _ToolbarEdge.bottom:
        barAlignment = Alignment.bottomCenter;
        break;
      case _ToolbarEdge.left:
        barAlignment = Alignment.centerLeft;
        break;
      case _ToolbarEdge.right:
        barAlignment = Alignment.centerRight;
        break;
    }
    return MouseRegion(
      onEnter: (_) => _onCollapsedEdgeEnter(),
      onExit: (_) => _onCollapsedEdgeExit(),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _onCollapsedEdgeEnter,
        child: Container(
          width: isHorizontal ? 120 : 12,
          height: isHorizontal ? 12 : 96,
          alignment: barAlignment,
          padding: EdgeInsets.only(
            top: edge == _ToolbarEdge.top ? 2 : 0,
            bottom: edge == _ToolbarEdge.bottom ? 2 : 0,
            left: edge == _ToolbarEdge.left ? 2 : 0,
            right: edge == _ToolbarEdge.right ? 2 : 0,
          ),
          child: Container(
            width: isHorizontal ? 44 : 3,
            height: isHorizontal ? 3 : 44,
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.26),
              borderRadius: BorderRadius.circular(99),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDraggableCollapse(
      BuildContext context, _ToolbarEdge edge, bool isHorizontal) {
    return Obx(() {
      if (collapse.isFalse && _dragging.isFalse) {
        triggerAutoHide();
      }
      final _ = _collapseEdgeHideEnabled.value;
      final edgeAutoHide = collapse.isTrue &&
          mainGetLocalBoolOptionSync(kOptionAllowToolbarCollapseEdgeHide);
      if (edgeAutoHide && _collapsedEdgeHovered.isFalse && _dragging.isFalse) {
        return Offstage(
          offstage: _dragging.isTrue,
          child: _buildEdgeTuckStrip(edge, isHorizontal),
        );
      }

      final isCollapsedHorizontal = collapse.isTrue && isHorizontal;
      final borderRadius = isCollapsedHorizontal
          ? BorderRadius.circular(99.0)
          : _collapseHandleBorderRadius(edge);
      final handleWidget = _DraggableShowHide(
        id: widget.id,
        ffi: widget.ffi,
        sessionId: widget.ffi.sessionId,
        dragging: _dragging,
        fraction: _fraction,
        edge: _edge,
        previewEdge: _previewEdge,
        previewFraction: _previewFraction,
        toolbarSize: _toolbarSize,
        markDragEpoch: _markToolbarDragEpoch,
        syncDockingOptionsAfterDragIfNeeded:
            _syncDockingOptionsAfterDragIfNeeded,
        isHorizontal: isHorizontal,
        multiEdgeEnabled: _multiEdgeEnabled.value,
        toolbarState: widget.state,
        setFullscreen: _setFullscreen,
        setMinimize: _minimize,
        borderRadius: borderRadius,
      );

      final Widget content;
      if (isCollapsedHorizontal) {
        content = Padding(
          padding: EdgeInsets.only(
            top: edge == _ToolbarEdge.top ? 10 : 0,
            bottom: edge == _ToolbarEdge.bottom ? 10 : 0,
          ),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.45),
                  blurRadius: 20,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: borderRadius,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Material(
                  elevation: 0,
                  color: const Color(0xEB0E121D),
                  borderRadius: borderRadius,
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: borderRadius,
                      border: Border.all(
                        color: Colors.white.withOpacity(0.14),
                        width: 1,
                      ),
                    ),
                    child: handleWidget,
                  ),
                ),
              ),
            ),
          ),
        );
      } else {
        content = Material(
          elevation: 0,
          color: const Color(0xEB0E121D),
          borderRadius: borderRadius,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              border: Border.all(color: Colors.white.withOpacity(0.14)),
            ),
            child: handleWidget,
          ),
        );
      }

      return Offstage(
        offstage: _dragging.isTrue,
        child: edgeAutoHide
            ? MouseRegion(
                onEnter: (_) => _onCollapsedEdgeEnter(),
                onExit: (_) => _onCollapsedEdgeExit(),
                child: content,
              )
            : content,
      );
    });
  }

  Widget _buildToolbar(
      BuildContext context, _ToolbarEdge edge, bool isHorizontal) {
    final List<Widget> toolbarItems = [];
    toolbarItems.add(_PinMenu(state: widget.state));
    toolbarItems.add(Obx(() {
      final privacyModeState = PrivacyModeState.find(widget.id);
      if ((privacyModeState.isEmpty ||
              allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) &&
          pi.displaysCount.value > 1 &&
          mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMainToolbar)) {
        return _MainMonitorSwitchButton(id: widget.id, ffi: widget.ffi);
      } else {
        return const Offstage();
      }
    }));
    if (!isWebDesktop) {
      toolbarItems.add(_MobileActionMenu(ffi: widget.ffi));
    }

    toolbarItems.add(Obx(() {
      final privacyModeState = PrivacyModeState.find(widget.id);
      if ((privacyModeState.isEmpty ||
              allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) &&
          pi.displaysCount.value > 1) {
        return _MonitorMenu(
            id: widget.id,
            ffi: widget.ffi,
            edge: edge,
            setRemoteState: widget.setRemoteState);
      } else {
        return Offstage();
      }
    }));

    if (bind.mainGetBuildinOption(key: kOptionHideToolbarDisplaySettings) !=
        'Y') {
      toolbarItems.add(_DisplayMenu(
        id: widget.id,
        ffi: widget.ffi,
        state: widget.state,
        setFullscreen: _setFullscreen,
      ));
      toolbarItems.add(_StreamQualityMenu(
        id: widget.id,
        ffi: widget.ffi,
      ));
    }
    toolbarItems
        .add(_ControlMenu(id: widget.id, ffi: widget.ffi, state: widget.state));
    // Do not show keyboard for camera connection type.
    if (widget.ffi.connType == ConnType.defaultConn &&
        bind.mainGetBuildinOption(key: kOptionHideToolbarKeyboardSettings) !=
            'Y') {
      toolbarItems.add(_KeyboardMenu(id: widget.id, ffi: widget.ffi));
    }
    toolbarItems.add(_ChatMenu(id: widget.id, ffi: widget.ffi));
    if (!isWeb && widget.ffi.connType == ConnType.defaultConn) {
      toolbarItems.add(
        _IconMenuButton(
          iconData: Icons.folder_outlined,
          label: st('文件'),
          tooltip: st('文件传输'),
          onPressed: () {
            if (Get.isRegistered<DesktopTabController>()) {
              Get.find<DesktopTabController>()
                  .onOpenModeTab
                  ?.call(widget.id, 'file');
            }
          },
          color: Colors.transparent,
          hoverColor: Colors.white.withOpacity(0.10),
        ),
      );
      toolbarItems.add(
        _IconMenuButton(
          iconData: Icons.terminal_rounded,
          label: st('终端'),
          tooltip: st('远程终端'),
          onPressed: () {
            if (Get.isRegistered<DesktopTabController>()) {
              Get.find<DesktopTabController>()
                  .onOpenModeTab
                  ?.call(widget.id, 'terminal');
            }
          },
          color: Colors.transparent,
          hoverColor: Colors.white.withOpacity(0.10),
        ),
      );
    }
    if (isHorizontal) {
      toolbarItems.add(
        Container(
          width: 1,
          height: 16,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          color: Colors.white.withOpacity(0.14),
        ),
      );
    }
    if (!isWeb &&
        widget.ffi.connType == ConnType.defaultConn &&
        bind.mainGetBuildinOption(key: kOptionHideToolbarViewCamera) != 'Y') {
      toolbarItems.add(
        _IconMenuButton(
          iconData: Icons.videocam_outlined,
          tooltip: st('摄像头'),
          onPressed: () {
            if (Get.isRegistered<DesktopTabController>()) {
              Get.find<DesktopTabController>()
                  .onOpenModeTab
                  ?.call(widget.id, 'camera');
            }
          },
          color: Colors.transparent,
          hoverColor: Colors.white.withOpacity(0.10),
        ),
      );
    }
    if (!isWeb && widget.ffi.connType == ConnType.defaultConn) {
      toolbarItems.add(_RemoteSpeakerToggleButton(ffi: widget.ffi));
      toolbarItems.add(_LocalAudioToggleButton(ffi: widget.ffi));
    }
    if (!isWeb &&
        (widget.ffi.connType == ConnType.defaultConn ||
            widget.ffi.connType == ConnType.viewCamera) &&
        bind.mainGetBuildinOption(key: kOptionHideToolbarScreenshot) != 'Y') {
      toolbarItems.add(_ScreenshotQuickButton(ffi: widget.ffi));
    }
    if (!isWeb) toolbarItems.add(_RecordMenu());
    final List<Widget> pinnedRightItems = [];
    if (isHorizontal) {
      pinnedRightItems.add(
        Container(
          width: 1,
          height: 16,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          color: Colors.white.withOpacity(0.14),
        ),
      );
      pinnedRightItems.add(_CloseMenu(id: widget.id, ffi: widget.ffi));
      pinnedRightItems.add(
        Obx(() => _IconMenuButton(
              iconData: stateGlobal.fullscreen.isTrue
                  ? Icons.fullscreen_exit_rounded
                  : Icons.fullscreen_rounded,
              tooltip: stateGlobal.fullscreen.isTrue
                  ? st('退出全屏')
                  : st('全屏'),
              onPressed: () => _setFullscreen(!stateGlobal.fullscreen.value),
              color: Colors.transparent,
              hoverColor: Colors.white.withOpacity(0.10),
            )),
      );
      pinnedRightItems.add(
        _IconMenuButton(
          iconData: edge == _ToolbarEdge.bottom
              ? Icons.keyboard_arrow_down_rounded
              : Icons.keyboard_arrow_up_rounded,
          tooltip: st('折叠'),
          onPressed: () => widget.state.switchCollapse(widget.ffi.sessionId),
          color: Colors.transparent,
          hoverColor: Colors.white.withOpacity(0.10),
        ),
      );
    } else {
      toolbarItems.add(_CloseMenu(id: widget.id, ffi: widget.ffi));
    }
    final toolbarBorderRadius = isHorizontal
        ? BorderRadius.circular(99.0)
        : BorderRadius.circular(14.0);
    // innerAxis: how the toolbar icons themselves flow.
    // outerAxis: how the toolbar block and the handle stack against each other
    // (perpendicular to the dock edge, so the handle hangs off the interior face).
    final innerAxis = isHorizontal ? Axis.horizontal : Axis.vertical;
    final outerAxis = isHorizontal ? Axis.vertical : Axis.horizontal;
    final spacer = isHorizontal
        ? const SizedBox(width: 4)
        : const SizedBox(height: 8);
    final Widget? statusPill = isHorizontal
        ? ChangeNotifierProvider.value(
            value: widget.ffi.qualityMonitorModel,
            child: Consumer<QualityMonitorModel>(
              builder: (_, qm, __) {
                final peerLabel =
                    pi.hostname.isNotEmpty ? pi.hostname : widget.id;
                final fps = (qm.data.fps ?? '').trim();
                final delay = qm.data.delay;
                final metricParts = <String>[];
                if (fps.isNotEmpty) metricParts.add('${fps}fps');
                if (delay != null) metricParts.add('${delay}ms');
                final metricText =
                    metricParts.isEmpty ? st('已连接') : metricParts.join(' · ');
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MenuBar(
                      style: _ToolbarTheme.transparentMenuBarStyle,
                      children: [
                        SubmenuButton(
                          alignmentOffset:
                              Offset(0, edge == _ToolbarEdge.bottom ? -12 : 12),
                          onOpen: RemoteToolbar.onToolbarMenuOpened,
                          onClose: RemoteToolbar.onToolbarMenuClosed,
                          menuStyle: _ToolbarTheme.defaultMenuStyle(context)
                              .copyWith(
                            padding:
                                const MaterialStatePropertyAll(EdgeInsets.zero),
                            backgroundColor: const MaterialStatePropertyAll(
                                Color(0xFF111521)),
                            shape: MaterialStatePropertyAll(
                              RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                                side: BorderSide(
                                    color: Colors.white.withOpacity(0.12)),
                              ),
                            ),
                          ),
                          style: _ToolbarTheme.defaultMenuButtonStyle.copyWith(
                            minimumSize:
                                const MaterialStatePropertyAll(Size(0, 28)),
                            padding: const MaterialStatePropertyAll(
                                EdgeInsets.symmetric(horizontal: 6)),
                          ),
                          menuChildren: [
                            _buildPointerTrackWidget(
                              SolunarTelemetryPanel(
                                id: widget.id,
                                ffi: widget.ffi,
                              ),
                              widget.ffi,
                            ),
                          ],
                          child: Tooltip(
                            message: st('串流遥测与管线耗时'),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: const BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: Color(0xFF34D399),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 130),
                                  child: Text(
                                    peerLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFFEEF1F8),
                                    ),
                                  ),
                                ),
                                _SolunarProtocolBadge(
                                    id: widget.id, ffi: widget.ffi),
                                const SizedBox(width: 8),
                                Text(
                                  metricText,
                                  style: const TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF34D399),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    Container(
                      width: 1,
                      height: 16,
                      margin: const EdgeInsets.symmetric(horizontal: 6),
                      color: Colors.white.withOpacity(0.14),
                    ),
                  ],
                );
              },
            ),
          )
        : null;
    final maxToolbarWidth =
        (MediaQuery.of(context).size.width - 24).clamp(320.0, double.infinity);
    final toolbarMaterial = ConstrainedBox(
      constraints: isHorizontal
          ? BoxConstraints(maxWidth: maxToolbarWidth)
          : const BoxConstraints(),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: toolbarBorderRadius,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.45),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: toolbarBorderRadius,
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Material(
              elevation: 0,
              color: const Color(0xE00C0F18),
              borderRadius: toolbarBorderRadius,
              child: Theme(
                data: themeData(),
                child: Container(
                  padding: isHorizontal
                      ? const EdgeInsets.symmetric(horizontal: 6, vertical: 2)
                      : const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
                  decoration: BoxDecoration(
                    borderRadius: toolbarBorderRadius,
                    border: Border.all(
                      color: Colors.white.withOpacity(0.14),
                      width: 1,
                    ),
                  ),
                  child: isHorizontal
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            spacer,
                            Flexible(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (statusPill != null) statusPill,
                                    ...toolbarItems,
                                  ],
                                ),
                              ),
                            ),
                            ...pinnedRightItems,
                            spacer,
                          ],
                        )
                      : SingleChildScrollView(
                          scrollDirection: Axis.vertical,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              spacer,
                              ...toolbarItems,
                              spacer,
                            ],
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final interactiveToolbar = MouseRegion(
      onEnter: (_) {
        _isLocalToolbarHovered = true;
        RemoteToolbar.setToolbarHovered(true);
      },
      onExit: (_) {
        _isLocalToolbarHovered = false;
        RemoteToolbar.setToolbarHovered(false);
        if (!pin &&
            collapse.isFalse &&
            !RemoteToolbar.isAnyMenuOpen &&
            _dragging.isFalse) {
          triggerAutoHide();
        }
      },
      child: toolbarMaterial,
    );
    final handle = _buildDraggableCollapse(context, edge, isHorizontal);
    if (isHorizontal) {
      return Padding(
        padding: EdgeInsets.only(
          top: edge == _ToolbarEdge.top ? 10 : 0,
          bottom: edge == _ToolbarEdge.bottom ? 10 : 0,
        ),
        child: interactiveToolbar,
      );
    }
    final children = (edge == _ToolbarEdge.top || edge == _ToolbarEdge.left)
        ? [interactiveToolbar, handle]
        : [handle, interactiveToolbar];
    return Padding(
      padding: EdgeInsets.only(
        top: edge == _ToolbarEdge.top ? 10 : 0,
        bottom: edge == _ToolbarEdge.bottom ? 10 : 0,
      ),
      child: Flex(
        direction: outerAxis,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }

  ThemeData themeData() {
    final base = Theme.of(context);
    final darkScheme = ColorScheme.dark(
      primary: _ToolbarTheme.blueColor,
      onPrimary: Colors.white,
      surface: const Color(0xFF151822),
      onSurface: const Color(0xFFE2E6F3),
      surfaceContainerHighest: const Color(0xFF1E2333),
      outline: Colors.white.withOpacity(0.14),
    );
    return ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      colorScheme: darkScheme,
      fontFamily: SolunarTheme.uiFont,
      fontFamilyFallback: SolunarTheme.uiFontFallback,
      extensions: base.extensions.values,
      iconTheme: const IconThemeData(color: Color(0xFFB6BED6), size: 16),
      textTheme: ThemeData.dark().textTheme.apply(
            bodyColor: const Color(0xFFE2E6F3),
            displayColor: const Color(0xFFE2E6F3),
            fontFamily: SolunarTheme.uiFont,
            fontFamilyFallback: SolunarTheme.uiFontFallback,
          ),
      checkboxTheme: CheckboxThemeData(
        fillColor: MaterialStateProperty.resolveWith((states) {
          if (states.contains(MaterialState.selected)) {
            return _ToolbarTheme.blueColor;
          }
          return Colors.transparent;
        }),
        checkColor: const MaterialStatePropertyAll(Colors.white),
        side: BorderSide(color: Colors.white.withOpacity(0.32), width: 1.4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      radioTheme: RadioThemeData(
        fillColor: MaterialStateProperty.resolveWith((states) {
          if (states.contains(MaterialState.selected)) {
            return _ToolbarTheme.blueColor;
          }
          return Colors.white.withOpacity(0.45);
        }),
      ),
      menuTheme: MenuThemeData(
        style: _ToolbarTheme.defaultMenuStyle(context),
      ),
      menuButtonTheme: MenuButtonThemeData(
        style: ButtonStyle(
          minimumSize: const MaterialStatePropertyAll(Size(64, 34)),
          padding: const MaterialStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          ),
          backgroundColor: MaterialStateProperty.resolveWith((states) {
            if (states.contains(MaterialState.hovered) ||
                states.contains(MaterialState.focused)) {
              return Colors.white.withOpacity(0.08);
            }
            return Colors.transparent;
          }),
          overlayColor:
              MaterialStatePropertyAll(Colors.white.withOpacity(0.06)),
          foregroundColor: MaterialStateProperty.resolveWith((states) {
            if (states.contains(MaterialState.disabled)) {
              return const Color(0xFF6B7280);
            }
            return const Color(0xFFE2E6F3);
          }),
          iconColor: MaterialStateProperty.resolveWith((states) {
            if (states.contains(MaterialState.disabled)) {
              return const Color(0xFF6B7280);
            }
            return const Color(0xFFB6BED6);
          }),
          textStyle: MaterialStatePropertyAll(
            TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              fontFamily: SolunarTheme.uiFont,
              fontFamilyFallback: SolunarTheme.uiFontFallback,
            ),
          ),
          shape: MaterialStatePropertyAll(RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8))),
        ),
      ),
      dividerTheme: DividerThemeData(
        space: _ToolbarTheme.dividerSpaceToAction,
        thickness: 1,
        color: Colors.white.withOpacity(0.10),
      ),
      menuBarTheme: const MenuBarThemeData(
        style: _ToolbarTheme.transparentMenuBarStyle,
      ),
    );
  }
}

class _PinMenu extends StatelessWidget {
  final ToolbarState state;
  const _PinMenu({Key? key, required this.state}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Obx(
      () => _IconMenuButton(
        iconData: state.pin ? Icons.push_pin_rounded : Icons.push_pin_outlined,
        tooltip: state.pin ? st('取消固定') : st('固定工具栏'),
        onPressed: state.switchPin,
        isActive: state.pin,
        color: Colors.transparent,
        hoverColor: Colors.white.withOpacity(0.10),
      ),
    );
  }
}

class _MobileActionMenu extends StatelessWidget {
  final FFI ffi;
  const _MobileActionMenu({Key? key, required this.ffi}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    if (!ffi.ffiModel.isPeerAndroid) return Offstage();
    return Obx(() => _IconMenuButton(
          assetName: 'assets/actions_mobile.svg',
          tooltip: 'Mobile Actions',
          onPressed: () => ffi.dialogManager.setMobileActionsOverlayVisible(
              !ffi.dialogManager.mobileActionsOverlayVisible.value),
          color: ffi.dialogManager.mobileActionsOverlayVisible.isTrue
              ? _ToolbarTheme.blueColor
              : _ToolbarTheme.inactiveColor,
          hoverColor: ffi.dialogManager.mobileActionsOverlayVisible.isTrue
              ? _ToolbarTheme.hoverBlueColor
              : _ToolbarTheme.hoverInactiveColor,
        ));
  }
}

class _MonitorCycle {
  final String id;
  final FFI ffi;
  const _MonitorCycle(this.id, this.ffi);

  PeerInfo get _pi => ffi.ffiModel.pi;
  int get total => _pi.displays.length;
  int get _current => CurrentDisplayState.find(id).value;
  bool get _inRange => _current >= 0 && _current < total;

  String get label => _inRange ? '${_current + 1}' : '*';
  String get tooltip => '${translate('Switch display')} ($label/$total)';

  void next() {
    final t = total;
    if (t < 2) return;
    final from = _inRange ? _current : -1;
    final target = (from + 1) % t;
    final isFullscreen = !isMainDesktopWindow ||
        (Get.isRegistered<SolunarAppState>()
            ? Get.find<SolunarAppState>().isRemoteFullscreen
            : stateGlobal.fullscreen.value);
    if (isFullscreen) {
      final allowMulti = bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
              sessionId: ffi.sessionId) ==
          'Y';
      if (!isMainDesktopWindow) {
        DesktopMultiWindow.invokeMethod(
          kMainWindowId,
          kWindowEventSolunarAuxDisplayPicked,
          jsonEncode({
            'fromWindowId': stateGlobal.windowId,
            'id': ffi.id,
            'display': target,
            'allowMultiDisplay': allowMulti,
          }),
        );
      } else {
        SolunarDisplayLayoutManager.instance.applyFullscreenDistribution(
          peerId: ffi.id,
          ffi: ffi,
          selectedRemoteDisplay: target,
          allowMultiDisplay: allowMulti,
        );
      }
    } else {
      openMonitorInTheSameTab(target, ffi, _pi, updateCursorPos: false);
      if (Get.isRegistered<SolunarAppState>()) {
        Get.find<SolunarAppState>()
            .syncActiveWindowedDisplayTab(ffi.id, target);
      }
    }
  }
}

class _MainMonitorSwitchButton extends StatelessWidget {
  final String id;
  final FFI ffi;

  const _MainMonitorSwitchButton({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final cycle = _MonitorCycle(id, ffi);
    return Obx(() {
      if (cycle.total < 2) return const Offstage();
      final label = cycle.label;

      return _IconMenuButton(
        tooltip: cycle.tooltip,
        color: _ToolbarTheme.blueColor,
        hoverColor: _ToolbarTheme.hoverBlueColor,
        onPressed: cycle.next,
        icon: SizedBox(
          width: _ToolbarTheme.buttonSize,
          height: _ToolbarTheme.buttonSize,
          child: Stack(
            alignment: const Alignment(0, -0.125),
            children: [
              SvgPicture.asset(
                'assets/display_switcher.svg',
                colorFilter:
                    const ColorFilter.mode(Colors.white, BlendMode.srcIn),
                width: _ToolbarTheme.buttonSize,
                height: _ToolbarTheme.buttonSize,
              ),
              Text(
                label,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.black,
                  fontSize: 11,
                  height: 1,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      );
    });
  }
}

class _MonitorMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  final _ToolbarEdge edge;
  final Function(VoidCallback) setRemoteState;
  const _MonitorMenu({
    Key? key,
    required this.id,
    required this.ffi,
    required this.edge,
    required this.setRemoteState,
  }) : super(key: key);

  bool get showMonitorsToolbar =>
      bind.mainGetUserDefaultOption(key: kKeyShowMonitorsToolbar) == 'Y';

  bool get supportIndividualWindows =>
      !isWeb && ffi.ffiModel.pi.isSupportMultiDisplay;

  bool get _isFullscreenMode =>
      !isMainDesktopWindow ||
      (Get.isRegistered<SolunarAppState>()
          ? Get.find<SolunarAppState>().isRemoteFullscreen
          : stateGlobal.fullscreen.value);

  @override
  Widget build(BuildContext context) {
    final child = showMonitorsToolbar
        ? buildMultiMonitorMenu(context)
        : Obx(() => buildMonitorMenu(context));
    final quarterTurns = _monitorMenuQuarterTurns(edge);
    if (quarterTurns == 0) return child;
    return RotatedBox(
      quarterTurns: quarterTurns,
      child: child,
    );
  }

  Widget buildMonitorMenu(BuildContext context) {
    final width = SimpleWrapper<double>(0);
    final monitorsIcon = globalMonitorsWidget(
      width,
      const Color(0xFFF1F4FD),
      const Color(0xFF818CF8).withOpacity(0.32),
    );
    return _IconSubmenuButton(
        tooltip: st('选择显示器'),
        icon: monitorsIcon,
        ffi: ffi,
        width: width.value,
        color: const Color(0xFF181E2E),
        hoverColor: Colors.white.withOpacity(0.12),
        menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
          padding: const MaterialStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
        ),
        menuChildrenGetter: (_) => [buildMonitorSubmenuWidget(context)]);
  }

  Widget buildMultiMonitorMenu(BuildContext context) {
    return Row(children: buildMonitorList(context, true));
  }

  Widget buildMonitorSubmenuWidget(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(children: buildMonitorList(context, false)),
        supportIndividualWindows ? Divider() : Offstage(),
        supportIndividualWindows ? chooseDisplayBehavior() : Offstage(),
      ],
    );
  }

  Widget chooseDisplayBehavior() {
    if (_isFullscreenMode) {
      final value = bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
              sessionId: ffi.sessionId) ==
          'Y';
      return CkbMenuButton(
        value: value,
        onChanged: (checked) async {
          if (checked == null) return;
          await bind.sessionSetUseAllMyDisplaysForTheRemoteSession(
              sessionId: ffi.sessionId, value: checked ? 'Y' : 'N');
          final pi = ffi.ffiModel.pi;
          if (pi.displays.length <= 1) return;
          final selected =
              pi.currentDisplay == kAllDisplayValue ? 0 : pi.currentDisplay;
          if (!isMainDesktopWindow) {
            await DesktopMultiWindow.invokeMethod(
              kMainWindowId,
              kWindowEventSolunarAuxDisplayPicked,
              jsonEncode({
                'fromWindowId': stateGlobal.windowId,
                'id': ffi.id,
                'display': selected,
                'allowMultiDisplay': checked,
              }),
            );
          } else {
            await SolunarDisplayLayoutManager.instance
                .applyFullscreenDistribution(
              peerId: ffi.id,
              ffi: ffi,
              selectedRemoteDisplay: selected,
              allowMultiDisplay: checked,
            );
          }
        },
        ffi: ffi,
        child: Text(st('全屏使用多台显示器')),
      );
    }
    final value =
        bind.sessionGetDisplaysAsIndividualWindows(sessionId: ffi.sessionId) ==
            'Y';
    return CkbMenuButton(
      value: value,
      onChanged: (checked) async {
        if (checked == null) return;
        await bind.sessionSetDisplaysAsIndividualWindows(
            sessionId: ffi.sessionId, value: checked ? 'Y' : 'N');
        if (!Get.isRegistered<SolunarAppState>()) return;
        final appState = Get.find<SolunarAppState>();
        final pi = ffi.ffiModel.pi;
        if (checked && pi.displays.length > 1) {
          final active =
              pi.currentDisplay == kAllDisplayValue ? 0 : pi.currentDisplay;
          if (pi.currentDisplay == kAllDisplayValue) {
            openMonitorInTheSameTab(0, ffi, pi, updateCursorPos: false);
          }
          appState.setWindowedDisplayTabs(
            peerId: ffi.id,
            displayCount: pi.displays.length,
            activeDisplay: active,
          );
        } else {
          appState.collapseWindowedDisplayTabs(ffi.id);
        }
      },
      ffi: ffi,
      child: Text(st('多屏分标签显示')),
    );
  }

  buildOneMonitorButton(i, curDisplay) => Text(
        '${i + 1}',
        style: TextStyle(
          color: i == curDisplay
              ? _ToolbarTheme.blueColor
              : _ToolbarTheme.inactiveColor,
          fontSize: 12,
          fontWeight: FontWeight.bold,
        ),
      );

  List<Widget> buildMonitorList(BuildContext context, bool isMulti) {
    final List<Widget> monitorList = [];
    final pi = ffi.ffiModel.pi;

    buildMonitorButton(int i) => Obx(() {
          RxInt display = CurrentDisplayState.find(id);

          final isAllMonitors = i == kAllDisplayValue;
          final width = SimpleWrapper<double>(0);
          Widget? monitorsIcon;
          if (isAllMonitors) {
            monitorsIcon = globalMonitorsWidget(
                width, Colors.white, _ToolbarTheme.blueColor);
          }
          return _IconMenuButton(
            tooltip: isMulti
                ? ''
                : isAllMonitors
                    ? 'All monitors'
                    : '#{${i + 1}} monitor',
            hMargin: isMulti ? null : 6,
            vMargin: isMulti ? null : 12,
            topLevel: false,
            color: i == display.value
                ? _ToolbarTheme.blueColor
                : _ToolbarTheme.inactiveColor,
            hoverColor: i == display.value
                ? _ToolbarTheme.hoverBlueColor
                : _ToolbarTheme.hoverInactiveColor,
            width: isAllMonitors ? width.value : null,
            icon: isAllMonitors
                ? monitorsIcon
                : Container(
                    alignment: AlignmentDirectional.center,
                    constraints:
                        const BoxConstraints(minHeight: _ToolbarTheme.height),
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SvgPicture.asset(
                          "assets/screen.svg",
                          colorFilter:
                              ColorFilter.mode(Colors.white, BlendMode.srcIn),
                        ),
                        Obx(() => buildOneMonitorButton(i, display.value)),
                      ],
                    ),
                  ),
            onPressed: () => onPressed(i, pi, isMulti),
          );
        });

    for (int i = 0; i < pi.displays.length; i++) {
      monitorList.add(buildMonitorButton(i));
    }
    if (supportIndividualWindows && pi.displays.length > 1) {
      monitorList.add(buildMonitorButton(kAllDisplayValue));
    }
    return monitorList;
  }

  globalMonitorsWidget(
      SimpleWrapper<double> width, Color activeTextColor, Color activeBgColor) {
    getMonitors() {
      final pi = ffi.ffiModel.pi;
      RxInt display = CurrentDisplayState.find(id);
      final rect = ffi.ffiModel.globalDisplaysRect();
      if (rect == null) {
        return Offstage();
      }

      final scale = _ToolbarTheme.buttonSize / rect.height * 0.75;
      final height = rect.height * scale;
      final startY = (_ToolbarTheme.buttonSize - height) * 0.5;
      final startX = startY;

      final children = <Widget>[];
      for (var i = 0; i < pi.displays.length; i++) {
        final d = pi.displays[i];
        double s = d.scale;
        int dWidth = d.width.toDouble() ~/ s;
        int dHeight = d.height.toDouble() ~/ s;
        final fontSize = (dWidth * scale < dHeight * scale
                ? dWidth * scale
                : dHeight * scale) *
            0.65;
        children.add(Positioned(
          left: (d.x - rect.left) * scale + startX,
          top: (d.y - rect.top) * scale + startY,
          width: dWidth * scale,
          height: dHeight * scale,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(3),
              border: Border.all(
                color: display.value == i
                    ? const Color(0xFF818CF8)
                    : Colors.white.withOpacity(0.18),
                width: 1.0,
              ),
              color: display.value == i
                  ? activeBgColor
                  : const Color(0xFF111521),
            ),
            child: Center(
                child: Text(
              '${i + 1}',
              style: TextStyle(
                color: display.value == i
                    ? activeTextColor
                    : const Color(0xFF8E96B0),
                fontSize: fontSize,
                fontWeight: FontWeight.w600,
              ),
            )),
          ),
        ));
      }
      width.value = rect.width * scale + startX * 2;
      return SizedBox(
        width: width.value,
        height: height + startY * 2,
        child: Stack(
          children: children,
        ),
      );
    }

    return Stack(
      alignment: Alignment.center,
      children: [
        SizedBox(height: _ToolbarTheme.buttonSize),
        getMonitors(),
      ],
    );
  }

  onPressed(int i, PeerInfo pi, bool isMulti) {
    if (!isMulti) {
      // If show monitors in toolbar(`buildMultiMonitorMenu()`), then the menu will dismiss automatically.
      _menuDismissCallback(ffi);
    }
    RxInt display = CurrentDisplayState.find(id);
    if (_isFullscreenMode) {
      final allowMulti = bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
              sessionId: ffi.sessionId) ==
          'Y';
      if (!isMainDesktopWindow) {
        DesktopMultiWindow.invokeMethod(
          kMainWindowId,
          kWindowEventSolunarAuxDisplayPicked,
          jsonEncode({
            'fromWindowId': stateGlobal.windowId,
            'id': ffi.id,
            'display': i,
            'allowMultiDisplay': allowMulti,
          }),
        );
      } else {
        SolunarDisplayLayoutManager.instance.applyFullscreenDistribution(
          peerId: ffi.id,
          ffi: ffi,
          selectedRemoteDisplay: i,
          allowMultiDisplay: allowMulti,
        );
      }
      return;
    }
    if (display.value != i) {
      openMonitorInTheSameTab(i, ffi, pi, updateCursorPos: !isMulti);
      if (Get.isRegistered<SolunarAppState>()) {
        Get.find<SolunarAppState>().syncActiveWindowedDisplayTab(ffi.id, i);
      }
    }
  }
}

class _ControlMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  final ToolbarState state;
  _ControlMenu(
      {Key? key, required this.id, required this.ffi, required this.state})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return _IconSubmenuButton(
      tooltip: st('操作'),
      iconData: Icons.tune_rounded,
      label: st('操作'),
      color: Colors.transparent,
      hoverColor: Colors.white.withOpacity(0.10),
      ffi: ffi,
      menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
        padding: const MaterialStatePropertyAll(EdgeInsets.zero),
        backgroundColor: const MaterialStatePropertyAll(Color(0xFF111521)),
        shape: MaterialStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: Colors.white.withOpacity(0.12)),
          ),
        ),
      ),
      menuChildrenGetter: (_) => [
        _SolunarControlPanel(id: id, ffi: ffi),
      ],
    );
  }
}

class _SolunarControlPanel extends StatefulWidget {
  final String id;
  final FFI ffi;

  const _SolunarControlPanel({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<_SolunarControlPanel> createState() => _SolunarControlPanelState();
}

class _SolunarControlPanelState extends State<_SolunarControlPanel> {
  late bool _disableClipboard;

  @override
  void initState() {
    super.initState();
    _disableClipboard = bind.sessionGetToggleOptionSync(
      sessionId: widget.ffi.sessionId,
      arg: 'disable-clipboard',
    );
  }

  Future<void> _sendClipboardKeystrokes() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) {
      bind.sessionInputString(sessionId: widget.ffi.sessionId, value: text);
    }
  }

  Future<void> _toggleClipboardSync(bool syncEnabled) async {
    setState(() => _disableClipboard = !syncEnabled);
    await bind.sessionToggleOption(
      sessionId: widget.ffi.sessionId,
      value: 'disable-clipboard',
    );
  }

  @override
  Widget build(BuildContext context) {
    const primaryText = Color(0xFFF1F4FD);
    const mutedText = Color(0xFF8E96B0);
    const tileBg = Color(0xFF181E2E);
    const accent = Color(0xFF818CF8);
    const warningText = Color(0xFFF59E0B);

    final ffi = widget.ffi;
    final ffiModel = ffi.ffiModel;
    final pi = ffiModel.pi;
    final perms = ffiModel.permissions;
    final sessionId = ffi.sessionId;
    final isDefaultConn = ffi.connType == ConnType.defaultConn;
    final viewOnly = ffiModel.viewOnly;
    final canKeyboard = isDefaultConn && !viewOnly && ffiModel.keyboard;

    final canCtrlAltDel =
        canKeyboard && (pi.platform == kPeerPlatformLinux || pi.sasEnabled);
    final canLock = canKeyboard;
    final canPasteKeystrokes = isDefaultConn &&
        pi.platform != kPeerPlatformAndroid &&
        perms['keyboard'] != false;
    final canSwitchSides = isDefaultConn &&
        isDesktop &&
        ffiModel.keyboard &&
        pi.platform != kPeerPlatformAndroid &&
        versionCmp(pi.version, '1.2.0') >= 0 &&
        bind.mainGetBuildinOption(key: kOptionHideToolbarSwitchSides) != 'Y';
    final canElevate = isDefaultConn &&
        perms['keyboard'] != false &&
        ffi.elevationModel.showRequestMenu;
    final canOsPassword = isDefaultConn &&
        perms['keyboard'] != false &&
        bind.mainGetBuildinOption(key: kOptionHideToolbarOsPassword) != 'Y';
    final canRefresh = pi.version.isNotEmpty;
    final canRestart = isDefaultConn &&
        perms['restart'] != false &&
        (pi.platform == kPeerPlatformLinux ||
            pi.platform == kPeerPlatformWindows ||
            pi.platform == kPeerPlatformMacOS);
    final canBlockInput = isDefaultConn &&
        ffiModel.keyboard &&
        perms['block_input'] != false &&
        pi.platform == kPeerPlatformWindows;

    Widget actionTile({
      required String label,
      required VoidCallback? onTap,
      bool isWarning = false,
    }) {
      final enabled = onTap != null;
      return SizedBox(
        width: 152,
        height: 42,
        child: Material(
          color: tileBg,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            hoverColor: Colors.white.withOpacity(0.08),
            onTap: !enabled
                ? null
                : () {
                    MenuController.maybeOf(context)?.close();
                    onTap();
                  },
            child: Container(
              height: 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: Colors.white.withOpacity(enabled ? 0.08 : 0.04),
                ),
              ),
              alignment: Alignment.centerLeft,
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: !enabled
                      ? mutedText.withOpacity(0.45)
                      : (isWarning ? warningText : primaryText),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget switchRow({
      required String label,
      required bool value,
      required ValueChanged<bool>? onChanged,
    }) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: onChanged == null
                      ? mutedText.withOpacity(0.5)
                      : primaryText,
                ),
              ),
            ),
            Transform.scale(
              scale: 0.78,
              alignment: Alignment.centerRight,
              child: Switch.adaptive(
                value: value,
                onChanged: onChanged,
                activeColor: accent,
              ),
            ),
          ],
        ),
      );
    }

    final privacyModeState = PrivacyModeState.find(widget.id);
    final blockInputState = BlockInputState.find(widget.id);
    final platform = pi.platform;

    return Container(
      width: 344,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF111521),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                st('远程控制操作'),
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: primaryText,
                ),
              ),
              const Spacer(),
              if (platform.isNotEmpty)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: accent.withOpacity(0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: accent.withOpacity(0.32)),
                  ),
                  child: Text(
                    platform,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              actionTile(
                label: 'Ctrl + Alt + Del',
                onTap: canCtrlAltDel
                    ? () => bind.sessionCtrlAltDel(sessionId: sessionId)
                    : null,
              ),
              actionTile(
                label: st('锁定屏幕'),
                onTap: canLock
                    ? () => bind.sessionLockScreen(sessionId: sessionId)
                    : null,
              ),
              actionTile(
                label: st('剪贴板模拟键入'),
                onTap: canPasteKeystrokes ? _sendClipboardKeystrokes : null,
              ),
              actionTile(
                label: st('交换控制方'),
                onTap: canSwitchSides
                    ? () => showConfirmSwitchSidesDialog(
                        sessionId, widget.id, ffi.dialogManager)
                    : null,
              ),
              actionTile(
                label: st('请求提权 (UAC)'),
                onTap: canElevate
                    ? () =>
                        showRequestElevationDialog(sessionId, ffi.dialogManager)
                    : null,
              ),
              actionTile(
                label: st('系统密码'),
                onTap: canOsPassword
                    ? () => handleOsPasswordAction(sessionId, ffi.dialogManager)
                    : null,
              ),
              actionTile(
                label: st('强制刷新画面'),
                onTap: canRefresh
                    ? () => sessionRefreshVideo(sessionId, pi)
                    : null,
              ),
              actionTile(
                label: st('重启远程设备'),
                isWarning: true,
                onTap: canRestart
                    ? () => showRestartRemoteDevice(
                        pi, widget.id, sessionId, ffi.dialogManager)
                    : null,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(height: 1, color: Colors.white.withOpacity(0.08)),
          const SizedBox(height: 8),
          Obx(() {
            final privacySupported = isDefaultConn &&
                (pi.features.privacyMode || privacyModeState.isNotEmpty) &&
                (ffiModel.keyboard || privacyModeState.isNotEmpty);
            final privacyItems = privacySupported
                ? toolbarPrivacyMode(
                    privacyModeState, context, widget.id, ffi)
                : const <TToggleMenu>[];
            final isOn = privacyModeState.isNotEmpty;
            TToggleMenu? activePrivacy;
            for (final item in privacyItems) {
              if (item.value) {
                activePrivacy = item;
                break;
              }
            }
            final targetPrivacy = activePrivacy ??
                (privacyItems.isNotEmpty ? privacyItems.first : null);
            final canToggle = (targetPrivacy != null &&
                    targetPrivacy.onChanged != null) ||
                (isOn && !viewOnly);
            return switchRow(
              label: st('隐私模式（对方黑屏）'),
              value: isOn,
              onChanged: canToggle
                  ? (v) {
                      if (!v && activePrivacy == null && isOn) {
                        togglePrivacyModeTime = DateTime.now();
                        bind.sessionTogglePrivacyMode(
                          sessionId: sessionId,
                          implKey: privacyModeState.value,
                          on: false,
                        );
                        bind.mainSetUserDefaultOption(
                          key: 'privacy_mode',
                          value: '',
                        );
                      } else if (targetPrivacy?.onChanged != null) {
                        targetPrivacy!.onChanged!(v);
                      }
                    }
                  : null,
            );
          }),
          Obx(() {
            final blocked = blockInputState.value;
            return switchRow(
              label: st('阻止对方键鼠输入'),
              value: blocked,
              onChanged: !canBlockInput
                  ? null
                  : (v) {
                      bind.sessionToggleOption(
                        sessionId: sessionId,
                        value: '${blocked ? 'un' : ''}block-input',
                      );
                      blockInputState.value = !blocked;
                    },
            );
          }),
          switchRow(
            label: st('同步双向剪贴板'),
            value: !_disableClipboard,
            onChanged: viewOnly ? null : _toggleClipboardSync,
          ),
        ],
      ),
    );
  }
}

class ScreenAdjustor {
  final String id;
  final FFI ffi;
  final VoidCallback cbExitFullscreen;
  window_size.Screen? _screen;
  Size? _waylandMaximizedWorkAreaSize;
  Rect? _waylandWorkAreaScreenFrame;
  double? _waylandWorkAreaScaleFactor;
  Rect? _x11WorkArea;
  Rect? _x11WorkAreaScreenFrame;
  double? _x11WorkAreaScaleFactor;

  ScreenAdjustor({
    required this.id,
    required this.ffi,
    required this.cbExitFullscreen,
  });

  bool get isFullscreen => stateGlobal.fullscreen.isTrue;
  int get windowId => stateGlobal.windowId;

  Future<bool?> isWindowMaximized() async {
    try {
      return await WindowController.fromWindowId(windowId).isMaximized();
    } catch (_) {
      // The delayed resolution callback may run after the window is disposed.
      return null;
    }
  }

  adjustWindow(BuildContext context) {
    return futureBuilder(
        future: isWindowCanBeAdjusted(context),
        hasData: (data) {
          final visible = data as bool;
          if (!visible) return Offstage();
          return Column(
            children: [
              MenuButton(
                  child: Text(translate('Adjust Window')),
                  onPressed: () => doAdjustWindow(context),
                  ffi: ffi),
              Divider(),
            ],
          );
        });
  }

  // Linux screen and work-area coordinates can use different units or become
  // unreliable across Wayland/X11 state changes, so normalize reported frames
  // and cache usable work-area measurements before sizing the window.

  Future<void> _updateLinuxWorkAreaCache({
    required window_size.Screen screen,
    required Rect wndRect,
    required bool isWayland,
    required bool isX11,
    required bool forMenu,
  }) async {
    if (isWayland &&
        (_waylandWorkAreaScreenFrame != screen.frame ||
            _waylandWorkAreaScaleFactor != screen.scaleFactor)) {
      _waylandMaximizedWorkAreaSize = null;
      _waylandWorkAreaScreenFrame = screen.frame;
      _waylandWorkAreaScaleFactor = screen.scaleFactor;
    }
    if (isWayland &&
        forMenu &&
        !isFullscreen &&
        await isWindowMaximized() == true) {
      _waylandMaximizedWorkAreaSize = wndRect.size;
    }
    if (isX11 &&
        (_x11WorkAreaScreenFrame != screen.frame ||
            _x11WorkAreaScaleFactor != screen.scaleFactor)) {
      _x11WorkArea = null;
      _x11WorkAreaScreenFrame = screen.frame;
      _x11WorkAreaScaleFactor = screen.scaleFactor;
    }
    if (isX11 && forMenu && !isFullscreen) {
      _x11WorkArea = screen.visibleFrame;
    }
  }

  Future<Rect?> _getEffectiveScreenFrame({
    required window_size.Screen screen,
    required bool isWayland,
    required bool isX11,
    required bool forMenu,
  }) async {
    Rect frameRect = screen.visibleFrame;
    if (isMacOS && forMenu && isFullscreen) {
      List<double>? workArea;
      try {
        workArea = await kMacOSPermChannel
            .invokeListMethod<double>('getMacOSWorkAreaSize');
      } catch (_) {
        return null;
      }
      if (workArea == null || workArea.length != 2) {
        return null;
      }
      frameRect = Rect.fromLTWH(
        frameRect.left,
        frameRect.top,
        workArea[0] < frameRect.width ? workArea[0] : frameRect.width,
        workArea[1] < frameRect.height ? workArea[1] : frameRect.height,
      );
    }
    final x11WorkArea = _x11WorkArea;
    if (isX11 &&
        forMenu &&
        isFullscreen &&
        x11WorkArea != null &&
        (x11WorkArea.width < frameRect.width ||
            x11WorkArea.height < frameRect.height)) {
      frameRect = x11WorkArea;
    }
    final screenScale = screen.scaleFactor;
    if (isWayland && screenScale > 1.01) {
      String monitorLayoutMode;
      try {
        monitorLayoutMode =
            await bind.mainGetCommon(key: 'gnome-monitor-layout-mode');
      } catch (_) {
        monitorLayoutMode = '';
      }
      if (monitorLayoutMode == 'physical') {
        frameRect = Rect.fromLTRB(
          frameRect.left / screenScale,
          frameRect.top / screenScale,
          frameRect.right / screenScale,
          frameRect.bottom / screenScale,
        );
      }
    }
    return frameRect;
  }

  Future<Rect?> _getAdjustedWindowFrame(Size mediaSize,
      {bool forMenu = false}) async {
    final screen = _screen;
    if (screen != null) {
      // Windows window frames use physical pixels while Flutter view sizes are
      // logical. macOS and Linux window frames use the same units as Flutter.
      double scale = isWindows ? screen.scaleFactor : 1.0;
      final Rect wndRect;
      try {
        wndRect = await WindowController.fromWindowId(windowId).getFrame();
      } catch (e) {
        debugPrint("Failed to get frame of window $windowId, it may be hidden");
        return null;
      }
      // On Windows, wndRect is GetWindowRect while mediaSize is GetClientRect.
      // https://stackoverflow.com/a/7561083
      double magicWidth =
          wndRect.right - wndRect.left - mediaSize.width * scale;
      double magicHeight =
          wndRect.bottom - wndRect.top - mediaSize.height * scale;
      final canvasModel = ffi.canvasModel;
      // canvasModel.scale is the rendered scale and already applies kIgnoreDpi.
      // Use it instead of the remote source resolution.
      final isWayland = isLinux && bind.mainCurrentIsWayland();
      final isX11 = isLinux && !isWayland;
      await _updateLinuxWorkAreaCache(
        screen: screen,
        wndRect: wndRect,
        isWayland: isWayland,
        isX11: isX11,
        forMenu: forMenu,
      );
      if (isWindows && forMenu && isFullscreen) {
        // desktop_multi_window's hidden title bar keeps 8 physical pixels on
        // each horizontal edge and at the bottom, plus up to 1px at the top.
        // Fullscreen removes these in WM_NCCALCSIZE, so predict the restored
        // frame's worst-case padding when deciding whether to show the menu.
        magicWidth = 16.0;
        magicHeight = 9.0;
      }
      double horizontalEdges;
      double verticalEdges;
      if (forMenu && (isLinux || ((isMacOS || isWindows) && isFullscreen))) {
        // Linux Adjust Window unmaximizes; macOS and Windows exit fullscreen
        // before resizing. Predict the restored normal-window edges when
        // deciding whether to show the menu item.
        final resizePadding = isLinux && !kUseCompatibleUiMode
            ? kDragToResizeAreaPaddingSize
            : 0.0;
        final windowEdge = kWindowBorderWidth + resizePadding;
        horizontalEdges = windowEdge * 2;
        verticalEdges = kDesktopRemoteTabBarHeight + windowEdge * 2;
      } else {
        horizontalEdges = CanvasModel.leftToEdge + CanvasModel.rightToEdge;
        verticalEdges = CanvasModel.topToEdge + CanvasModel.bottomToEdge;
      }
      final width = (canvasModel.getDisplayWidth() * canvasModel.scale +
                  horizontalEdges) *
              scale +
          magicWidth;
      final height =
          (canvasModel.getDisplayHeight() * canvasModel.scale + verticalEdges) *
                  scale +
              magicHeight;
      double left = wndRect.left + (wndRect.width - width) / 2;
      double top = wndRect.top + (wndRect.height - height) / 2;

      final frameRect = await _getEffectiveScreenFrame(
        screen: screen,
        isWayland: isWayland,
        isX11: isX11,
        forMenu: forMenu,
      );
      if (frameRect == null) {
        return null;
      }
      var availableSize = frameRect.size;
      if (isWayland && forMenu && _waylandMaximizedWorkAreaSize != null) {
        final cachedSize = _waylandMaximizedWorkAreaSize!;
        availableSize = Size(
          cachedSize.width < availableSize.width
              ? cachedSize.width
              : availableSize.width,
          cachedSize.height < availableSize.height
              ? cachedSize.height
              : availableSize.height,
        );
      }
      // A window frame cannot be smaller than its client area. Tolerate small
      // floating-point differences; larger negative values mean the native
      // frame and Flutter view metrics are not synchronized.
      if (magicWidth < -0.1 || magicHeight < -0.1) {
        return null;
      }
      // Reject implausibly small targets to avoid hiding the window.
      if (width < 300 || height < 300) {
        return null;
      }
      // The remote size may change after the menu is built. Reject targets
      // that exceed the available area.
      final exceedsScreen =
          width > availableSize.width || height > availableSize.height;
      if (exceedsScreen) {
        return null;
      }
      if (left < frameRect.left) {
        left = frameRect.left;
      }
      if (top < frameRect.top) {
        top = frameRect.top;
      }
      if ((left + width) > frameRect.right) {
        left = frameRect.right - width;
      }
      if ((top + height) > frameRect.bottom) {
        top = frameRect.bottom - height;
      }
      return Rect.fromLTWH(left, top, width, height);
    }
    return null;
  }

  doAdjustWindow([BuildContext? context]) async {
    // A resolution change is adjusted after a delay, when the menu context may
    // already be disposed. Each desktop_multi_window window has its own engine,
    // so that engine's first view is the current window.
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (context == null && views.isEmpty) {
      return;
    }
    final view = context != null ? View.of(context) : views.first;
    await updateScreen();
    if (_screen != null) {
      final wc = WindowController.fromWindowId(windowId);
      final wasFullscreen = isFullscreen;
      cbExitFullscreen();
      if (wasFullscreen) {
        // Wait for the native fullscreen exit to update the window frame.
        await Future.delayed(Duration(milliseconds: 700));
        await updateScreen();
      }
      if (isLinux) {
        final isMaximized = await isWindowMaximized();
        if (isMaximized == null) {
          return;
        }
        if (isMaximized == true) {
          // setFrame may be ignored while the native window is maximized.
          try {
            await wc.unmaximize();
          } catch (_) {
            return;
          }
          stateGlobal.setMaximized(false);
          // Wait for the window manager and Flutter view metrics to reflect
          // the restored window before calculating and setting its frame.
          await Future.delayed(Duration(milliseconds: 300));
          await updateScreen();
        }
      }
      final mediaSize = MediaQueryData.fromView(view).size;
      final frame = await _getAdjustedWindowFrame(mediaSize);
      if (frame == null) {
        return;
      }
      try {
        await wc.setFrame(frame);
      } catch (_) {
        return;
      }
      stateGlobal.setMaximized(false);
    }
  }

  updateScreen() async {
    _screen = await _getCurrentScreen();
  }

  Future<window_size.Screen?> _getCurrentScreen() async {
    try {
      return (await window_size.getWindowInfo()).screen;
    } catch (e) {
      debugPrint('Failed to get current window screen: $e');
      return null;
    }
  }

  Future<bool> isWindowCanBeAdjusted([BuildContext? context]) async {
    if (isWeb) {
      return false;
    }
    // Capture the view before awaiting because the menu context may be disposed.
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (context == null && views.isEmpty) {
      return false;
    }
    final view = context != null ? View.of(context) : views.first;
    final mediaSize = MediaQueryData.fromView(view).size;
    final viewStyle =
        await bind.sessionGetViewStyle(sessionId: ffi.sessionId) ?? '';
    if (viewStyle != kRemoteViewStyleOriginal) {
      return false;
    }
    final remoteCount = RemoteCountState.find().value;
    if (remoteCount != 1) {
      return false;
    }
    await updateScreen();
    if (_screen == null) {
      return false;
    }
    return await _getAdjustedWindowFrame(mediaSize, forMenu: true) != null;
  }
}

class _StreamQualityMenu extends StatelessWidget {
  final String id;
  final FFI ffi;

  const _StreamQualityMenu({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return _IconSubmenuButton(
      tooltip: st('串流与画质'),
      iconData: Icons.bolt_rounded,
      label: st('串流画质'),
      ffi: ffi,
      color: Colors.transparent,
      hoverColor: Colors.white.withOpacity(0.10),
      menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
        padding: const MaterialStatePropertyAll(EdgeInsets.zero),
        backgroundColor: const MaterialStatePropertyAll(Color(0xFF111521)),
        shape: MaterialStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: Colors.white.withOpacity(0.12)),
          ),
        ),
      ),
      menuChildrenGetter: (_) => [
        SolunarStreamQualityPanel(id: id, ffi: ffi),
      ],
    );
  }
}

class _DisplayMenu extends StatefulWidget {
  final String id;
  final FFI ffi;
  final ToolbarState state;
  final Function(bool) setFullscreen;
  const _DisplayMenu(
      {required this.id,
      required this.ffi,
      required this.state,
      required this.setFullscreen});

  @override
  State<_DisplayMenu> createState() => _DisplayMenuState();
}

class _DisplayMenuState extends State<_DisplayMenu> {
  final RxInt _customPercent = 100.obs;
  late final ScreenAdjustor _screenAdjustor = ScreenAdjustor(
    id: widget.id,
    ffi: widget.ffi,
    cbExitFullscreen: () => widget.setFullscreen(false),
  );

  int get windowId => stateGlobal.windowId;
  Map<String, bool> get perms => widget.ffi.ffiModel.permissions;
  PeerInfo get pi => widget.ffi.ffiModel.pi;
  FfiModel get ffiModel => widget.ffi.ffiModel;
  FFI get ffi => widget.ffi;
  String get id => widget.id;

  @override
  void initState() {
    super.initState();
    // Initialize custom percent from stored option once
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final v = await getSessionCustomScalePercent(widget.ffi.sessionId);
        if (_customPercent.value != v) {
          _customPercent.value = v;
        }
      } catch (_) {}
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    menuChildrenGetter(_IconSubmenuButtonState state) {
      final menuChildren = <Widget>[
        _screenAdjustor.adjustWindow(context),
        viewStyle(customPercent: _customPercent),
        scrollStyle(state, colorScheme),
        imageQuality(),
        codec(),
        if (ffi.connType == ConnType.defaultConn)
          _ResolutionsMenu(
            id: widget.id,
            ffi: widget.ffi,
            screenAdjustor: _screenAdjustor,
          ),
        if (showVirtualDisplayMenu(ffi) && ffi.connType == ConnType.defaultConn)
          _SubmenuButton(
            ffi: widget.ffi,
            menuChildren: getVirtualDisplayMenuChildren(ffi, id, null),
            child: Text(translate("Virtual display")),
          ),
        if (ffi.connType == ConnType.defaultConn) cursorToggles(),
        Divider(),
        toggles(),
      ];
      // privacy mode
      final privacyModeState = PrivacyModeState.find(id);
      if (ffi.connType == ConnType.defaultConn &&
          (pi.features.privacyMode || privacyModeState.isNotEmpty) &&
          (ffiModel.keyboard || privacyModeState.isNotEmpty)) {
        final privacyModeList =
            toolbarPrivacyMode(privacyModeState, context, id, ffi);
        if (privacyModeList.length == 1) {
          menuChildren.add(CkbMenuButton(
              value: privacyModeList[0].value,
              onChanged: privacyModeList[0].onChanged,
              child: privacyModeList[0].child,
              ffi: ffi));
        } else if (privacyModeList.length > 1) {
          menuChildren.addAll([
            Divider(),
            _SubmenuButton(
                ffi: widget.ffi,
                child: Text(translate('Privacy mode')),
                menuChildren: privacyModeList
                    .map((e) => CkbMenuButton(
                        value: e.value,
                        onChanged: e.onChanged,
                        child: e.child,
                        ffi: ffi))
                    .toList()),
          ]);
        }
      }
      return menuChildren;
    }

    return _IconSubmenuButton(
      tooltip: st('远程显示器'),
      iconData: Icons.desktop_windows_outlined,
      label: st('显示器'),
      ffi: widget.ffi,
      color: Colors.transparent,
      hoverColor: Colors.white.withOpacity(0.10),
      menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
        padding: const MaterialStatePropertyAll(EdgeInsets.zero),
        backgroundColor: const MaterialStatePropertyAll(Color(0xFF111521)),
        shape: MaterialStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: Colors.white.withOpacity(0.12)),
          ),
        ),
      ),
      menuChildrenGetter: (_) => [
        SolunarDisplayPanel(id: widget.id, ffi: widget.ffi),
      ],
    );
  }

  viewStyle({required RxInt customPercent}) {
    return futureBuilder(
        future: toolbarViewStyle(context, widget.id, widget.ffi),
        hasData: (data) {
          final v = data as List<TRadioMenu<String>>;
          final bool isCustomSelected = v.isNotEmpty
              ? v.first.groupValue == kRemoteViewStyleCustom
              : false;
          return Column(children: [
            ...v.map((e) {
              final isCustom = e.value == kRemoteViewStyleCustom;
              final child =
                  isCustom ? Text(translate('Scale custom')) : e.child;
              // Whether the current selection is already custom
              final bool isGroupCustomSelected =
                  e.groupValue == kRemoteViewStyleCustom;
              // Keep menu open when switching INTO custom so the slider is visible immediately
              final bool keepOpenForThisItem =
                  isCustom && !isGroupCustomSelected;
              return RdoMenuButton<String>(
                  value: e.value,
                  groupValue: e.groupValue,
                  onChanged: (value) {
                    // Perform the original change
                    e.onChanged?.call(value);
                    // Only force a rebuild when we keep the menu open to reveal the slider
                    if (keepOpenForThisItem) {
                      setState(() {});
                    }
                  },
                  child: child,
                  ffi: ffi,
                  // When entering custom, keep submenu open to show the slider controls
                  closeOnActivate: !keepOpenForThisItem);
            }).toList(),
            // Only show a divider when custom is NOT selected
            if (!isCustomSelected) Divider(),
            _customControlsIfCustomSelected(
                onChanged: (v) => customPercent.value = v),
          ]);
        });
  }

  Widget _customControlsIfCustomSelected({ValueChanged<int>? onChanged}) {
    return futureBuilder(future: () async {
      final current = await bind.sessionGetViewStyle(sessionId: ffi.sessionId);
      return current == kRemoteViewStyleCustom;
    }(), hasData: (data) {
      final isCustom = data as bool;
      return AnimatedSwitcher(
        duration: Duration(milliseconds: 220),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        child: isCustom
            ? _CustomScaleMenuControls(ffi: ffi, onChanged: onChanged)
            : SizedBox.shrink(),
      );
    });
  }

  scrollStyle(_IconSubmenuButtonState state, ColorScheme colorScheme) {
    return futureBuilder(future: () async {
      final viewStyle =
          await bind.sessionGetViewStyle(sessionId: ffi.sessionId) ?? '';
      final visible = viewStyle == kRemoteViewStyleOriginal ||
          viewStyle == kRemoteViewStyleCustom;
      final scrollStyle =
          await bind.sessionGetScrollStyle(sessionId: ffi.sessionId) ?? '';
      final edgeScrollEdgeThickness = await bind
          .sessionGetEdgeScrollEdgeThickness(sessionId: ffi.sessionId);
      return {
        'visible': visible,
        'scrollStyle': scrollStyle,
        'edgeScrollEdgeThickness': edgeScrollEdgeThickness,
      };
    }(), hasData: (data) {
      final visible = data['visible'] as bool;
      if (!visible) return Offstage();
      final groupValue = data['scrollStyle'] as String;
      final edgeScrollEdgeThickness = data['edgeScrollEdgeThickness'] as int;

      onChangeScrollStyle(String? value) async {
        if (value == null) return;
        await bind.sessionSetScrollStyle(
            sessionId: ffi.sessionId, value: value);
        widget.ffi.canvasModel.updateScrollStyle();
        state.setState(() {});
      }

      onChangeEdgeScrollEdgeThickness(double? value) async {
        if (value == null) return;
        final newThickness = value.round();
        await bind.sessionSetEdgeScrollEdgeThickness(
            sessionId: ffi.sessionId, value: newThickness);
        widget.ffi.canvasModel.updateEdgeScrollEdgeThickness(newThickness);
        state.setState(() {});
      }

      return Obx(() => Column(children: [
            RdoMenuButton<String>(
              child: Text(translate('ScrollAuto')),
              value: kRemoteScrollStyleAuto,
              groupValue: groupValue,
              onChanged: widget.ffi.canvasModel.imageOverflow.value
                  ? (value) => onChangeScrollStyle(value)
                  : null,
              closeOnActivate: groupValue != kRemoteScrollStyleEdge,
              ffi: widget.ffi,
            ),
            RdoMenuButton<String>(
              child: Text(translate('Scrollbar')),
              value: kRemoteScrollStyleBar,
              groupValue: groupValue,
              onChanged: widget.ffi.canvasModel.imageOverflow.value
                  ? (value) => onChangeScrollStyle(value)
                  : null,
              closeOnActivate: groupValue != kRemoteScrollStyleEdge,
              ffi: widget.ffi,
            ),
            if (!isWeb) ...[
              RdoMenuButton<String>(
                child: Text(translate('ScrollEdge')),
                value: kRemoteScrollStyleEdge,
                groupValue: groupValue,
                closeOnActivate: false,
                onChanged: widget.ffi.canvasModel.imageOverflow.value
                    ? (value) => onChangeScrollStyle(value)
                    : null,
                ffi: widget.ffi,
              ),
              Offstage(
                  offstage: groupValue != kRemoteScrollStyleEdge,
                  child: EdgeThicknessControl(
                    value: edgeScrollEdgeThickness.toDouble(),
                    onChanged: onChangeEdgeScrollEdgeThickness,
                    colorScheme: colorScheme,
                  )),
            ],
            Divider(),
          ]));
    });
  }

  imageQuality() {
    return futureBuilder(
        future: toolbarImageQuality(context, widget.id, widget.ffi),
        hasData: (data) {
          final v = data as List<TRadioMenu<String>>;
          return _SubmenuButton(
            ffi: widget.ffi,
            child: Text(translate('Image Quality')),
            menuChildren: v
                .map((e) => RdoMenuButton<String>(
                    value: e.value,
                    groupValue: e.groupValue,
                    onChanged: e.onChanged,
                    child: e.child,
                    ffi: ffi))
                .toList(),
          );
        });
  }

  codec() {
    return futureBuilder(
        future: toolbarCodec(context, id, ffi),
        hasData: (data) {
          final v = data as List<TRadioMenu<String>>;
          if (v.isEmpty) return Offstage();

          return _SubmenuButton(
              ffi: widget.ffi,
              child: Text(translate('Codec')),
              menuChildren: v
                  .map((e) => RdoMenuButton(
                      value: e.value,
                      groupValue: e.groupValue,
                      onChanged: e.onChanged,
                      child: e.child,
                      ffi: ffi))
                  .toList());
        });
  }

  cursorToggles() {
    return futureBuilder(
        future: toolbarCursor(context, id, ffi),
        hasData: (data) {
          final v = data as List<TToggleMenu>;
          if (v.isEmpty) return Offstage();
          return Column(children: [
            Divider(),
            ...v
                .map((e) => CkbMenuButton(
                    value: e.value,
                    onChanged: e.onChanged,
                    child: e.child,
                    ffi: ffi))
                .toList(),
          ]);
        });
  }

  toggles() {
    return futureBuilder(
        future: toolbarDisplayToggle(context, id, ffi),
        hasData: (data) {
          final v = data as List<TToggleMenu>;
          if (v.isEmpty) return Offstage();
          return Column(
              children: v
                  .map((e) => CkbMenuButton(
                      value: e.value,
                      onChanged: e.onChanged,
                      child: e.child,
                      ffi: ffi))
                  .toList());
        });
  }
}

class _CustomScaleMenuControls extends StatefulWidget {
  final FFI ffi;
  final ValueChanged<int>? onChanged;
  const _CustomScaleMenuControls({Key? key, required this.ffi, this.onChanged})
      : super(key: key);

  @override
  State<_CustomScaleMenuControls> createState() =>
      _CustomScaleMenuControlsState();
}

class _CustomScaleMenuControlsState
    extends CustomScaleControls<_CustomScaleMenuControls> {
  @override
  FFI get ffi => widget.ffi;

  @override
  ValueChanged<int>? get onScaleChanged => widget.onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const smallBtnConstraints = BoxConstraints(minWidth: 28, minHeight: 28);

    final sliderControl = Semantics(
      label: translate('Custom scale slider'),
      value: '$scaleValue%',
      child: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          activeTrackColor: colorScheme.primary,
          thumbColor: colorScheme.primary,
          overlayColor: colorScheme.primary.withOpacity(0.1),
          showValueIndicator: ShowValueIndicator.never,
          thumbShape: _RectValueThumbShape(
            min: CustomScaleControls.minPercent.toDouble(),
            max: CustomScaleControls.maxPercent.toDouble(),
            width: 52,
            height: 24,
            radius: 4,
            displayValueForNormalized: (t) => mapPosToPercent(t),
          ),
        ),
        child: Slider(
          value: scalePos,
          min: 0.0,
          max: 1.0,
          // Use a wide range of divisions (calculated as (CustomScaleControls.maxPercent - CustomScaleControls.minPercent)) to provide ~1% precision increments.
          // This allows users to set precise scale values. Lower values would require more fine-tuning via the +/- buttons, which is undesirable for big ranges.
          divisions:
              (CustomScaleControls.maxPercent - CustomScaleControls.minPercent)
                  .round(),
          onChanged: onSliderChanged,
        ),
      ),
    );

    return Column(children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12.0),
        child: Row(children: [
          Tooltip(
            message: translate('Decrease'),
            child: IconButton(
              iconSize: 16,
              padding: EdgeInsets.all(1),
              constraints: smallBtnConstraints,
              icon: const Icon(Icons.remove),
              onPressed: () => nudgeScale(-1),
            ),
          ),
          Expanded(child: sliderControl),
          Tooltip(
            message: translate('Increase'),
            child: IconButton(
              iconSize: 16,
              padding: EdgeInsets.all(1),
              constraints: smallBtnConstraints,
              icon: const Icon(Icons.add),
              onPressed: () => nudgeScale(1),
            ),
          ),
        ]),
      ),
      Divider(),
    ]);
  }
}

// Lightweight rectangular thumb that paints the current percentage.
// Stateless and uses only SliderTheme colors; avoids allocations beyond a TextPainter per frame.
class _RectValueThumbShape extends SliderComponentShape {
  final double min;
  final double max;
  final double width;
  final double height;
  final double radius;
  final String unit;
  // Optional mapper to compute display value from normalized position [0,1]
  // If null, falls back to linear interpolation between min and max.
  final int Function(double normalized)? displayValueForNormalized;

  const _RectValueThumbShape({
    required this.min,
    required this.max,
    required this.width,
    required this.height,
    required this.radius,
    this.displayValueForNormalized,
    this.unit = '%',
  });

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) {
    return Size(width, height);
  }

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final Canvas canvas = context.canvas;

    // Resolve color based on enabled/disabled animation, with safe fallbacks.
    final ColorTween colorTween = ColorTween(
      begin: sliderTheme.disabledThumbColor,
      end: sliderTheme.thumbColor,
    );
    final Color? evaluatedColor = colorTween.evaluate(enableAnimation);
    final Color? thumbColor = sliderTheme.thumbColor;
    final Color fillColor = evaluatedColor ?? thumbColor ?? Colors.blueAccent;

    final RRect rrect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: center, width: width, height: height),
      Radius.circular(radius),
    );
    final Paint paint = Paint()..color = fillColor;
    canvas.drawRRect(rrect, paint);

    // Compute displayed value from normalized slider value.
    final int displayValue = displayValueForNormalized != null
        ? displayValueForNormalized!(value)
        : (min + value * (max - min)).round();
    final TextSpan span = TextSpan(
      text: '$displayValue$unit',
      style: const TextStyle(
        color: Colors.white,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    );
    final TextPainter tp = TextPainter(
      text: span,
      textAlign: TextAlign.center,
      textDirection: textDirection,
    );
    tp.layout(maxWidth: width - 4);
    tp.paint(
        canvas, Offset(center.dx - tp.width / 2, center.dy - tp.height / 2));
  }
}

class _ResolutionsMenu extends StatefulWidget {
  final String id;
  final FFI ffi;
  final ScreenAdjustor screenAdjustor;

  _ResolutionsMenu({
    Key? key,
    required this.id,
    required this.ffi,
    required this.screenAdjustor,
  }) : super(key: key);

  @override
  State<_ResolutionsMenu> createState() => _ResolutionsMenuState();
}

const double _kCustomResolutionEditingWidth = 42;
const _kCustomResolutionValue = 'custom';

class _ResolutionsMenuState extends State<_ResolutionsMenu> {
  String _groupValue = '';
  Resolution? _localResolution;

  late final TextEditingController _customWidth =
      TextEditingController(text: rect?.width.toInt().toString() ?? '');
  late final TextEditingController _customHeight =
      TextEditingController(text: rect?.height.toInt().toString() ?? '');

  FFI get ffi => widget.ffi;
  PeerInfo get pi => widget.ffi.ffiModel.pi;
  FfiModel get ffiModel => widget.ffi.ffiModel;
  Rect? get rect => scaledRect();
  List<Resolution> get resolutions => pi.resolutions;
  bool get isWayland => bind.mainCurrentIsWayland();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _getLocalResolutionWayland();
    });
  }

  Rect? scaledRect() {
    final scale = pi.scaleOfDisplay(pi.currentDisplay);
    final rect = ffiModel.rect;
    if (rect == null) {
      return null;
    }
    return Rect.fromLTWH(
      rect.left,
      rect.top,
      rect.width / scale,
      rect.height / scale,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isVirtualDisplay = ffiModel.isVirtualDisplayResolution;
    final visible = ffiModel.keyboard &&
        (isVirtualDisplay || resolutions.length > 1) &&
        pi.currentDisplay != kAllDisplayValue;
    if (!visible) return Offstage();
    final showOriginalBtn =
        ffiModel.isOriginalResolutionSet && !ffiModel.isOriginalResolution;
    final showFitLocalBtn = !_isRemoteResolutionFitLocal();
    _setGroupValue();
    return _SubmenuButton(
      ffi: widget.ffi,
      menuChildren: <Widget>[
            _OriginalResolutionMenuButton(context, showOriginalBtn),
            _FitLocalResolutionMenuButton(context, showFitLocalBtn),
            _customResolutionMenuButton(context, isVirtualDisplay),
            _menuDivider(showOriginalBtn, showFitLocalBtn, isVirtualDisplay),
          ] +
          _supportedResolutionMenuButtons(),
      child: Text(translate("Resolution")),
    );
  }

  _setGroupValue() {
    if (pi.currentDisplay == kAllDisplayValue) {
      return;
    }
    final lastGroupValue =
        stateGlobal.getLastResolutionGroupValue(widget.id, pi.currentDisplay);
    if (lastGroupValue == _kCustomResolutionValue) {
      _groupValue = _kCustomResolutionValue;
    } else {
      _groupValue =
          '${(rect?.width ?? 0).toInt()}x${(rect?.height ?? 0).toInt()}';
    }
  }

  _menuDivider(
      bool showOriginalBtn, bool showFitLocalBtn, bool isVirtualDisplay) {
    return Offstage(
      offstage: !(showOriginalBtn || showFitLocalBtn || isVirtualDisplay),
      child: Divider(),
    );
  }

  Future<void> _getLocalResolutionWayland() async {
    if (!isWayland) return _getLocalResolution();
    try {
      final window = await window_size.getWindowInfo();
      final screen = window.screen;
      if (screen != null) {
        setState(() {
          _localResolution = Resolution(
            screen.frame.width.toInt(),
            screen.frame.height.toInt(),
          );
        });
      }
    } catch (e) {
      debugPrint('Failed to get local resolution on Wayland: $e');
    }
  }

  _getLocalResolution() {
    _localResolution = null;
    final String mainDisplay = bind.mainGetMainDisplay();
    if (mainDisplay.isNotEmpty) {
      try {
        final display = json.decode(mainDisplay);
        if (display['w'] != null && display['h'] != null) {
          _localResolution = Resolution(display['w'], display['h']);
          if (isWeb) {
            if (display['scaleFactor'] != null) {
              _localResolution = Resolution(
                (display['w'] / display['scaleFactor']).toInt(),
                (display['h'] / display['scaleFactor']).toInt(),
              );
            }
          }
        }
      } catch (e) {
        debugPrint('Failed to decode $mainDisplay, $e');
      }
    }
  }

  // This widget has been unmounted, so the State no longer has a context
  _onChanged(String? value) async {
    if (pi.currentDisplay == kAllDisplayValue) {
      return;
    }
    stateGlobal.setLastResolutionGroupValue(
        widget.id, pi.currentDisplay, value);
    if (value == null) return;

    int? w;
    int? h;
    if (value == _kCustomResolutionValue) {
      w = int.tryParse(_customWidth.text);
      h = int.tryParse(_customHeight.text);
    } else {
      final list = value.split('x');
      if (list.length == 2) {
        w = int.tryParse(list[0]);
        h = int.tryParse(list[1]);
      }
    }

    if (w != null && h != null) {
      if (w != rect?.width.toInt() || h != rect?.height.toInt()) {
        await _changeResolution(w, h);
      }
    }
  }

  _changeResolution(int w, int h) async {
    if (pi.currentDisplay == kAllDisplayValue) {
      return;
    }
    await bind.sessionChangeResolution(
      sessionId: ffi.sessionId,
      display: pi.currentDisplay,
      width: w,
      height: h,
    );
    Future.delayed(Duration(seconds: 3), () async {
      final rect = ffiModel.rect;
      if (rect == null) {
        return;
      }
      if (w == rect.width.toInt() && h == rect.height.toInt()) {
        if (!await widget.screenAdjustor.isWindowCanBeAdjusted()) {
          return;
        }
        if (widget.screenAdjustor.isFullscreen) {
          return;
        }
        if ((await widget.screenAdjustor.isWindowMaximized()) == false) {
          // This delayed callback can outlive the menu State, so its context
          // is unsafe.
          widget.screenAdjustor.doAdjustWindow();
        }
      }
    });
  }

  Widget _OriginalResolutionMenuButton(
      BuildContext context, bool showOriginalBtn) {
    final display = pi.tryGetDisplayIfNotAllDisplay();
    if (display == null) {
      return Offstage();
    }
    if (!resolutions.any((e) =>
        e.width == display.originalWidth &&
        e.height == display.originalHeight)) {
      return Offstage();
    }
    return Offstage(
      offstage: !showOriginalBtn,
      child: MenuButton(
        onPressed: () =>
            _changeResolution(display.originalWidth, display.originalHeight),
        ffi: widget.ffi,
        child: Text(
            '${translate('resolution_original_tip')} ${display.originalWidth}x${display.originalHeight}'),
      ),
    );
  }

  Widget _FitLocalResolutionMenuButton(
      BuildContext context, bool showFitLocalBtn) {
    return Offstage(
      offstage: !showFitLocalBtn,
      child: MenuButton(
        onPressed: () {
          final resolution = _getBestFitResolution();
          if (resolution != null) {
            _changeResolution(resolution.width, resolution.height);
          }
        },
        ffi: widget.ffi,
        child: Text(
            '${translate('resolution_fit_local_tip')} ${_localResolution?.width ?? 0}x${_localResolution?.height ?? 0}'),
      ),
    );
  }

  Widget _customResolutionMenuButton(BuildContext context, isVirtualDisplay) {
    return Offstage(
      offstage: !isVirtualDisplay,
      child: RdoMenuButton(
        value: _kCustomResolutionValue,
        groupValue: _groupValue,
        onChanged: (String? value) => _onChanged(value),
        ffi: widget.ffi,
        child: Row(
          children: [
            Text('${translate('resolution_custom_tip')} '),
            SizedBox(
              width: _kCustomResolutionEditingWidth,
              child: _resolutionInput(_customWidth),
            ),
            Text(' x '),
            SizedBox(
              width: _kCustomResolutionEditingWidth,
              child: _resolutionInput(_customHeight),
            ),
          ],
        ),
      ),
    );
  }

  Widget _resolutionInput(TextEditingController controller) {
    return TextField(
      decoration: InputDecoration(
        border: InputBorder.none,
        isDense: true,
        contentPadding: EdgeInsets.fromLTRB(3, 3, 3, 3),
      ),
      keyboardType: TextInputType.number,
      inputFormatters: <TextInputFormatter>[
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(4),
        FilteringTextInputFormatter.allow(RegExp(r'[0-9]')),
      ],
      controller: controller,
    ).workaroundFreezeLinuxMint();
  }

  List<Widget> _supportedResolutionMenuButtons() => resolutions
      .map((e) => RdoMenuButton(
          value: '${e.width}x${e.height}',
          groupValue: _groupValue,
          onChanged: (String? value) => _onChanged(value),
          ffi: widget.ffi,
          child: Text('${e.width}x${e.height}')))
      .toList();

  Resolution? _getBestFitResolution() {
    if (_localResolution == null) {
      return null;
    }

    if (ffiModel.isVirtualDisplayResolution) {
      return _localResolution!;
    }

    for (final r in resolutions) {
      if (r.width == _localResolution!.width &&
          r.height == _localResolution!.height) {
        return r;
      }
    }

    return null;
  }

  bool _isRemoteResolutionFitLocal() {
    if (_localResolution == null) {
      return true;
    }
    final bestFitResolution = _getBestFitResolution();
    if (bestFitResolution == null) {
      return true;
    }
    return bestFitResolution.width == rect?.width.toInt() &&
        bestFitResolution.height == rect?.height.toInt();
  }
}

class _KeyboardMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  _KeyboardMenu({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    var ffiModel = Provider.of<FfiModel>(context);
    if (!ffiModel.keyboard) return Offstage();
    return _IconSubmenuButton(
      tooltip: st('键鼠'),
      iconData: Icons.keyboard_outlined,
      label: st('键鼠'),
      ffi: ffi,
      color: Colors.transparent,
      hoverColor: Colors.white.withOpacity(0.10),
      menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
        padding: const MaterialStatePropertyAll(EdgeInsets.zero),
        backgroundColor: const MaterialStatePropertyAll(Color(0xFF111521)),
        shape: MaterialStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: Colors.white.withOpacity(0.12)),
          ),
        ),
      ),
      menuChildrenGetter: (_) => [
        _SolunarKeyboardPanel(id: id, ffi: ffi),
      ],
    );
  }
}

class _SolunarKeyboardPanel extends StatefulWidget {
  final String id;
  final FFI ffi;

  const _SolunarKeyboardPanel({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<_SolunarKeyboardPanel> createState() => _SolunarKeyboardPanelState();
}

class _SolunarKeyboardPanelState extends State<_SolunarKeyboardPanel> {
  String _keyboardMode = kKeyLegacyMode;

  PeerInfo get _pi => widget.ffi.ffiModel.pi;

  @override
  void initState() {
    super.initState();
    _loadMode();
  }

  Future<void> _loadMode() async {
    try {
      final mode = await bind.sessionGetKeyboardMode(
              sessionId: widget.ffi.sessionId) ??
          kKeyLegacyMode;
      if (mounted) {
        setState(() => _keyboardMode = mode);
      }
    } catch (_) {}
  }

  Future<void> _setKeyboardMode(String value) async {
    if (widget.ffi.ffiModel.viewOnly || _keyboardMode == value) return;
    setState(() => _keyboardMode = value);
    await bind.sessionSetKeyboardMode(
        sessionId: widget.ffi.sessionId, value: value);
    await widget.ffi.inputModel.updateKeyboardMode();
  }

  @override
  Widget build(BuildContext context) {
    const primaryText = Color(0xFFF1F4FD);
    const mutedText = Color(0xFF8E96B0);
    const segmentBg = Color(0xFF181E2E);
    const accent = Color(0xFF818CF8);

    final ffiModel = widget.ffi.ffiModel;
    final enabled = !ffiModel.viewOnly;
    final viewModeEnabled =
        versionCmp(_pi.version, '1.2.0') >= 0 && ffiModel.keyboard;

    final allModes = <InputModeMenu>[
      InputModeMenu(key: kKeyLegacyMode, menu: 'Legacy mode'),
      InputModeMenu(key: kKeyMapMode, menu: 'Map mode'),
      InputModeMenu(key: kKeyTranslateMode, menu: 'Translate mode'),
    ];
    String? modeOnly;
    if (isInputSourceFlutter && isDesktop) {
      if (bind.sessionIsKeyboardModeSupported(
          sessionId: widget.ffi.sessionId, mode: kKeyMapMode)) {
        modeOnly = kKeyMapMode;
      } else if (bind.sessionIsKeyboardModeSupported(
          sessionId: widget.ffi.sessionId, mode: kKeyLegacyMode)) {
        modeOnly = kKeyLegacyMode;
      }
    }
    final supportedModes = allModes.where((m) {
      if (modeOnly != null && m.key != modeOnly) return false;
      if (!bind.sessionIsKeyboardModeSupported(
          sessionId: widget.ffi.sessionId, mode: m.key)) return false;
      if (_pi.isWayland && m.key != kKeyMapMode) return false;
      return true;
    }).toList();

    final localPlatform = getLocalPlatformForKBLayoutType(_pi.platform);
    final extraToggles = toolbarKeyboardToggles(widget.ffi);
    final showDesktopCursor = [
      kPeerPlatformWindows,
      kPeerPlatformMacOS,
      kPeerPlatformLinux,
    ].contains(_pi.platform);

    return Container(
      width: 340,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF111521),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                st('键鼠与输入'),
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: primaryText,
                ),
              ),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.14),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: accent.withOpacity(0.32)),
                ),
                child: Text(
                  ffiModel.viewOnly ? translate('View Mode') : _keyboardMode,
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: accent,
                  ),
                ),
              ),
            ],
          ),
          if (supportedModes.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              translate('Keyboard mode'),
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: mutedText,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: segmentBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.white.withOpacity(0.08)),
              ),
              child: Row(
                children: [
                  for (final m in supportedModes)
                    Expanded(
                      child: GestureDetector(
                        onTap: enabled ? () => _setKeyboardMode(m.key) : null,
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          decoration: BoxDecoration(
                            color: _keyboardMode == m.key
                                ? accent.withOpacity(0.22)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: _keyboardMode == m.key
                                  ? accent.withOpacity(0.55)
                                  : Colors.transparent,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            translate(m.menu).replaceAll(' mode', ''),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: _keyboardMode == m.key
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: !enabled
                                  ? mutedText.withOpacity(0.5)
                                  : (_keyboardMode == m.key
                                      ? primaryText
                                      : mutedText),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Divider(height: 1, color: Colors.white.withOpacity(0.08)),
          const SizedBox(height: 6),
          _buildToggleRow(
            label: Text(translate('View Mode')),
            value: ffiModel.viewOnly,
            onChanged: viewModeEnabled
                ? (v) async {
                    await bind.sessionToggleOption(
                        sessionId: widget.ffi.sessionId,
                        value: kOptionToggleViewOnly);
                    final viewOnly = await bind.sessionGetToggleOption(
                        sessionId: widget.ffi.sessionId,
                        arg: kOptionToggleViewOnly);
                    ffiModel.setViewOnly(widget.id, viewOnly ?? v);
                    final showMyCursor = await bind.sessionGetToggleOption(
                        sessionId: widget.ffi.sessionId,
                        arg: kOptionToggleShowMyCursor);
                    ffiModel.setShowMyCursor(showMyCursor ?? v);
                    if (mounted) setState(() {});
                  }
                : null,
          ),
          if (showDesktopCursor)
            _buildToggleRow(
              label: Text(translate('Show my cursor')),
              value: ffiModel.showMyCursor,
              onChanged: (v) async {
                await bind.sessionToggleOption(
                    sessionId: widget.ffi.sessionId,
                    value: kOptionToggleShowMyCursor);
                final showMyCursor = await bind.sessionGetToggleOption(
                        sessionId: widget.ffi.sessionId,
                        arg: kOptionToggleShowMyCursor) ??
                    v;
                ffiModel.setShowMyCursor(showMyCursor);
                if (showMyCursor && !ffiModel.viewOnly) {
                  await bind.sessionToggleOption(
                      sessionId: widget.ffi.sessionId,
                      value: kOptionToggleViewOnly);
                  final viewOnly = await bind.sessionGetToggleOption(
                      sessionId: widget.ffi.sessionId,
                      arg: kOptionToggleViewOnly);
                  ffiModel.setViewOnly(widget.id, viewOnly ?? v);
                }
                if (mounted) setState(() {});
              },
            ),
          for (final t in extraToggles)
            _buildToggleRow(
              label: t.child,
              value: t.value,
              onChanged: t.onChanged == null
                  ? null
                  : (v) {
                      t.onChanged!(v);
                      if (mounted) setState(() {});
                      Future.delayed(const Duration(milliseconds: 60), () {
                        if (mounted) setState(() {});
                      });
                    },
            ),
          if (localPlatform != '') ...[
            const SizedBox(height: 8),
            _buildActionRow(
              context: context,
              icon: Icons.keyboard_alt_outlined,
              label:
                  '${translate('Local keyboard type')}: ${KBLayoutType.value}',
              enabled: enabled,
              onTap: () => showKBLayoutTypeChooser(
                  localPlatform, widget.ffi.dialogManager),
            ),
          ],
          if (isDesktop && ffiModel.keyboard) ...[
            const SizedBox(height: 8),
            _buildActionRow(
              context: context,
              icon: Icons.mouse_outlined,
              label: translate('Trackpad speed'),
              enabled: enabled,
              onTap: () =>
                  trackpadSpeedDialog(widget.ffi.sessionId, widget.ffi),
            ),
          ],
          if (_pi.platform == kPeerPlatformAndroid &&
              versionCmp(_pi.version, '1.2.7') >= 0) ...[
            const SizedBox(height: 10),
            Divider(height: 1, color: Colors.white.withOpacity(0.08)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _mobileTile('Back', () => widget.ffi.inputModel.onMobileBack()),
                _mobileTile('Home', () => widget.ffi.inputModel.onMobileHome()),
                _mobileTile('Apps', () => widget.ffi.inputModel.onMobileApps()),
                _mobileTile('Volume up',
                    () => widget.ffi.inputModel.onMobileVolumeUp()),
                _mobileTile('Volume down',
                    () => widget.ffi.inputModel.onMobileVolumeDown()),
                _mobileTile(
                    'Power', () => widget.ffi.inputModel.onMobilePower()),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionRow({
    required BuildContext context,
    required IconData icon,
    required String label,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Material(
      color: const Color(0xFF181E2E),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        hoverColor: Colors.white.withOpacity(0.08),
        onTap: enabled
            ? () {
                MenuController.maybeOf(context)?.close();
                onTap();
              }
            : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white.withOpacity(0.08)),
          ),
          child: Row(
            children: [
              Icon(icon, size: 16, color: const Color(0xFF8E96B0)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: enabled
                        ? const Color(0xFFF1F4FD)
                        : const Color(0xFF8E96B0),
                  ),
                ),
              ),
              const Icon(Icons.chevron_right_rounded,
                  size: 16, color: Color(0xFF8E96B0)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildToggleRow({
    required Widget label,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: DefaultTextStyle.merge(
              style: TextStyle(
                fontSize: 12.5,
                color: onChanged == null
                    ? const Color(0xFF8E96B0).withOpacity(0.55)
                    : const Color(0xFFF1F4FD),
              ),
              child: label,
            ),
          ),
          Transform.scale(
            scale: 0.78,
            alignment: Alignment.centerRight,
            child: Switch.adaptive(
              value: value,
              onChanged: onChanged,
              activeColor: const Color(0xFF818CF8),
            ),
          ),
        ],
      ),
    );
  }

  Widget _mobileTile(String labelKey, VoidCallback onTap) {
    return SizedBox(
      width: 96,
      child: Material(
        color: const Color(0xFF181E2E),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 7),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white.withOpacity(0.08)),
            ),
            child: Text(
              translate(labelKey),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11.5, color: Color(0xFFF1F4FD)),
            ),
          ),
        ),
      ),
    );
  }
}

class _ChatMenu extends StatefulWidget {
  final String id;
  final FFI ffi;
  _ChatMenu({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<_ChatMenu> createState() => _ChatMenuState();
}

class _ChatMenuState extends State<_ChatMenu> {
  final chatButtonKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    return _IconSubmenuButton(
      tooltip: st('聊天'),
      key: chatButtonKey,
      iconData: Icons.chat_bubble_outline_rounded,
      label: st('聊天'),
      ffi: widget.ffi,
      color: Colors.transparent,
      hoverColor: Colors.white.withOpacity(0.10),
      menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
        padding: const MaterialStatePropertyAll(EdgeInsets.zero),
        backgroundColor: const MaterialStatePropertyAll(Color(0xFF111521)),
        shape: MaterialStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: Colors.white.withOpacity(0.12)),
          ),
        ),
      ),
      menuChildrenGetter: (_) => [
        _SolunarChatPopover(id: widget.id, ffi: widget.ffi),
      ],
    );
  }
}

class _SolunarChatPopover extends StatefulWidget {
  const _SolunarChatPopover({
    required this.id,
    required this.ffi,
  });

  final String id;
  final FFI ffi;

  @override
  State<_SolunarChatPopover> createState() => _SolunarChatPopoverState();
}

class _SolunarChatPopoverState extends State<_SolunarChatPopover> {
  final TextEditingController _inputCtrl = TextEditingController();

  MessageKey get _chatKey =>
      MessageKey(widget.ffi.id, ChatModel.clientModeID);

  @override
  void initState() {
    super.initState();
    widget.ffi.chatModel.changeCurrentKey(_chatKey);
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  void _send() {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    widget.ffi.chatModel.changeCurrentKey(_chatKey);
    widget.ffi.chatModel.send(dash_chat.ChatMessage(
      text: text,
      user: widget.ffi.chatModel.me,
      createdAt: DateTime.now(),
    ));
    _inputCtrl.clear();
  }

  @override
  Widget build(BuildContext context) {
    const primaryText = Color(0xFFF1F4FD);
    const mutedText = Color(0xFF8E96B0);
    const accent = Color(0xFF818CF8);
    final showVoiceBtn = !isWeb &&
        bind.mainGetBuildinOption(key: kOptionHideToolbarVoiceCall) != 'Y';

    return Container(
      width: 348,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF111521),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                st('会话聊天'),
                style: const TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: primaryText,
                ),
              ),
              const Spacer(),
              if (showVoiceBtn)
                Obx(() {
                  final status = widget.ffi.chatModel.voiceCallStatus.value;
                  final isActive = status == VoiceCallStatus.connected ||
                      status == VoiceCallStatus.waitingForResponse;
                  final label = status == VoiceCallStatus.connected
                      ? st('挂断通话')
                      : status == VoiceCallStatus.waitingForResponse
                          ? st('呼叫中...')
                          : st('语音通话');
                  return Material(
                    color: isActive
                        ? const Color(0x26F87171)
                        : const Color(0xFF181E2E),
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      hoverColor: Colors.white.withOpacity(0.08),
                      onTap: () {
                        if (isActive) {
                          bind.sessionCloseVoiceCall(
                              sessionId: widget.ffi.sessionId);
                        } else {
                          bind.sessionRequestVoiceCall(
                              sessionId: widget.ffi.sessionId);
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 11, vertical: 7),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: isActive
                                ? const Color(0x66F87171)
                                : Colors.white.withOpacity(0.10),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isActive
                                  ? Icons.call_end_rounded
                                  : Icons.call_outlined,
                              size: 14,
                              color: isActive
                                  ? const Color(0xFFF87171)
                                  : primaryText,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              label,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: isActive
                                    ? const Color(0xFFF87171)
                                    : primaryText,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            height: 176,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFF0D111A),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white.withOpacity(0.06)),
            ),
            child: AnimatedBuilder(
              animation: widget.ffi.chatModel,
              builder: (context, _) {
                final body = widget.ffi.chatModel.messages[_chatKey];
                final msgs = body?.chatMessages ?? const [];
                if (msgs.isEmpty) {
                  return Center(
                    child: Text(
                      st('暂无消息，发送一条消息开始会话'),
                      style: TextStyle(
                        fontSize: 12,
                        color: mutedText.withOpacity(0.7),
                      ),
                    ),
                  );
                }
                return ListView.separated(
                  reverse: true,
                  itemCount: msgs.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, idx) {
                    final msg = msgs[idx];
                    final isMe = msg.user.id == widget.ffi.chatModel.me.id;
                    return Align(
                      alignment:
                          isMe ? Alignment.centerRight : Alignment.centerLeft,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 240),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 11, vertical: 7),
                          decoration: BoxDecoration(
                            color: isMe
                                ? const Color(0xFF1F2442)
                                : const Color(0xFF181E2E),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: isMe
                                  ? accent.withOpacity(0.28)
                                  : Colors.white.withOpacity(0.06),
                            ),
                          ),
                          child: Text(
                            msg.text,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.35,
                              color: isMe ? const Color(0xFFA5B4FC) : primaryText,
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _inputCtrl,
                  onSubmitted: (_) => _send(),
                  style: const TextStyle(fontSize: 12.5, color: primaryText),
                  decoration: InputDecoration(
                    hintText: st('发送消息给对方...'),
                    hintStyle:
                        TextStyle(fontSize: 12.5, color: mutedText.withOpacity(0.7)),
                    isDense: true,
                    filled: true,
                    fillColor: const Color(0xFF0D111A),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide:
                          BorderSide(color: Colors.white.withOpacity(0.10)),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(color: accent),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Material(
                color: const Color(0xFF6366F1),
                borderRadius: BorderRadius.circular(10),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  hoverColor: accent,
                  onTap: _send,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 9),
                    child: Text(
                      st('发送'),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RemoteSpeakerToggleButton extends StatefulWidget {
  const _RemoteSpeakerToggleButton({required this.ffi});
  final FFI ffi;

  @override
  State<_RemoteSpeakerToggleButton> createState() =>
      _RemoteSpeakerToggleButtonState();
}

class _RemoteSpeakerToggleButtonState
    extends State<_RemoteSpeakerToggleButton> {
  late RxBool _mutedState;

  @override
  void initState() {
    super.initState();
    _mutedState =
        PeerBoolOption.find(widget.ffi.id, 'solunar-mute-remote-speakers');
    _load();
  }

  @override
  void didUpdateWidget(covariant _RemoteSpeakerToggleButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi.sessionId != widget.ffi.sessionId ||
        oldWidget.ffi.id != widget.ffi.id) {
      _mutedState =
          PeerBoolOption.find(widget.ffi.id, 'solunar-mute-remote-speakers');
      _load();
    }
  }

  Future<void> _load() async {
    try {
      final raw = await bind.sessionGetOption(
        sessionId: widget.ffi.sessionId,
        arg: 'solunar-mute-remote-speakers',
      );
      if (mounted) {
        _mutedState.value = raw == 'Y';
      }
    } catch (_) {}
  }

  Future<void> _toggle() async {
    final next = !_mutedState.value;
    widget.ffi.qualityMonitorModel.expectHostMute(next);
    _mutedState.value = next;
    await bind.sessionPeerOption(
      sessionId: widget.ffi.sessionId,
      name: 'solunar-mute-remote-speakers',
      value: next ? 'Y' : 'N',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final muted = _mutedState.value;
      return _IconMenuButton(
        iconData: muted ? Icons.volume_off_outlined : Icons.volume_up_outlined,
        iconColor: muted ? const Color(0xFFF87171) : null,
        tooltip: muted
            ? st('开启远程声音（取消被控端静音）')
            : st('关闭远程声音（被控端静音）'),
        onPressed: widget.ffi.ffiModel.viewOnly ? null : _toggle,
        color: Colors.transparent,
        hoverColor: Colors.white.withOpacity(0.10),
      );
    });
  }
}

class _LocalAudioToggleButton extends StatefulWidget {
  const _LocalAudioToggleButton({required this.ffi});
  final FFI ffi;

  @override
  State<_LocalAudioToggleButton> createState() =>
      _LocalAudioToggleButtonState();
}

class _LocalAudioToggleButtonState extends State<_LocalAudioToggleButton> {
  late RxBool _mutedState;

  @override
  void initState() {
    super.initState();
    _mutedState = PeerBoolOption.find(widget.ffi.id, 'disable-audio');
    _syncFromSession();
  }

  @override
  void didUpdateWidget(covariant _LocalAudioToggleButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi.sessionId != widget.ffi.sessionId ||
        oldWidget.ffi.id != widget.ffi.id) {
      _mutedState = PeerBoolOption.find(widget.ffi.id, 'disable-audio');
      _syncFromSession();
    }
  }

  void _syncFromSession() {
    _mutedState.value = bind.sessionGetToggleOptionSync(
      sessionId: widget.ffi.sessionId,
      arg: 'disable-audio',
    );
  }

  Future<void> _toggle() async {
    _mutedState.value = !_mutedState.value;
    await bind.sessionToggleOption(
      sessionId: widget.ffi.sessionId,
      value: 'disable-audio',
    );
    if (mounted) {
      _syncFromSession();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final muted = _mutedState.value;
      return _IconMenuButton(
        iconData:
            muted ? Icons.headset_off_outlined : Icons.headphones_outlined,
        iconColor: muted ? const Color(0xFFF87171) : null,
        tooltip: muted
            ? st('开启本地声音（取消主控端静音）')
            : st('关闭本地声音（主控端静音）'),
        onPressed: _toggle,
        color: Colors.transparent,
        hoverColor: Colors.white.withOpacity(0.10),
      );
    });
  }
}

class _ScreenshotQuickButton extends StatefulWidget {
  const _ScreenshotQuickButton({required this.ffi});
  final FFI ffi;

  @override
  State<_ScreenshotQuickButton> createState() => _ScreenshotQuickButtonState();
}

class _ScreenshotQuickButtonState extends State<_ScreenshotQuickButton> {
  bool _coolingDown = false;

  void _takeScreenshot() {
    final ffi = widget.ffi;
    final pi = ffi.ffiModel.pi;
    if (ffi.ffiModel.timerScreenshot != null || _coolingDown) return;
    if (pi.currentDisplay == kAllDisplayValue) {
      showToast(translate('screenshot-merged-screen-not-supported-tip'));
      return;
    }
    bind.sessionTakeScreenshot(
      sessionId: ffi.sessionId,
      display: pi.currentDisplay,
    );
    setState(() => _coolingDown = true);
    ffi.ffiModel.timerScreenshot = Timer(const Duration(seconds: 30), () {
      ffi.ffiModel.timerScreenshot = null;
      if (mounted) {
        setState(() => _coolingDown = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final busy = _coolingDown || widget.ffi.ffiModel.timerScreenshot != null;
    return _IconMenuButton(
      iconData: Icons.photo_camera_outlined,
      iconColor: busy ? const Color(0xFF8E96B0) : null,
      tooltip: busy ? '${translate('Taking screenshot')} ...' : st('截屏'),
      onPressed: busy ? null : _takeScreenshot,
      color: Colors.transparent,
      hoverColor: Colors.white.withOpacity(0.10),
    );
  }
}

class _VoiceCallMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  _VoiceCallMenu({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    menuChildrenGetter(_IconSubmenuButtonState state) {
      final audioInput = AudioInput(
        builder: (devices, currentDevice, setDevice) {
          return Column(
            children: devices
                .map((d) => RdoMenuButton<String>(
                      child: Container(
                        child: Text(
                          d,
                          overflow: TextOverflow.ellipsis,
                        ),
                        constraints: BoxConstraints(maxWidth: 250),
                      ),
                      value: d,
                      groupValue: currentDevice,
                      onChanged: (v) {
                        if (v != null) setDevice(v);
                      },
                      ffi: ffi,
                    ))
                .toList(),
          );
        },
        isCm: false,
        isVoiceCall: true,
      );
      return [
        audioInput,
        Divider(),
        MenuButton(
          child: Text(translate('Stop voice call')),
          onPressed: () => bind.sessionCloseVoiceCall(sessionId: ffi.sessionId),
          ffi: ffi,
        ),
      ];
    }

    return Obx(
      () {
        switch (ffi.chatModel.voiceCallStatus.value) {
          case VoiceCallStatus.waitingForResponse:
            return buildCallWaiting(context);
          case VoiceCallStatus.connected:
            return _IconSubmenuButton(
              tooltip: 'Voice call',
              svg: 'assets/voice_call.svg',
              color: _ToolbarTheme.blueColor,
              hoverColor: _ToolbarTheme.hoverBlueColor,
              menuChildrenGetter: menuChildrenGetter,
              ffi: ffi,
            );
          default:
            return Offstage();
        }
      },
    );
  }

  Widget buildCallWaiting(BuildContext context) {
    return _IconMenuButton(
      assetName: "assets/call_wait.svg",
      tooltip: "Waiting",
      onPressed: () => bind.sessionCloseVoiceCall(sessionId: ffi.sessionId),
      color: _ToolbarTheme.redColor,
      hoverColor: _ToolbarTheme.hoverRedColor,
    );
  }
}

class _RecordMenu extends StatelessWidget {
  const _RecordMenu({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    var ffi = Provider.of<FfiModel>(context);
    var recordingModel = Provider.of<RecordingModel>(context);
    final hideRecordingButton =
        bind.mainGetLocalOption(key: kOptionHideRecordingButton) == 'Y';
    final visible = !hideRecordingButton &&
        (recordingModel.start || ffi.permissions['recording'] != false);
    if (!visible) return Offstage();
    final isRecording = recordingModel.start;
    final durationText = recordingModel.formattedDuration;
    return _IconMenuButton(
      iconData: isRecording
          ? Icons.stop_circle_outlined
          : Icons.fiber_manual_record_rounded,
      iconColor: const Color(0xFFEF4444),
      label: isRecording ? durationText : st('录屏'),
      isDanger: isRecording,
      isActive: isRecording,
      tooltip: isRecording ? '${st('停止')} ($durationText)' : st('录屏'),
      onPressed: () => recordingModel.toggle(),
      color: Colors.transparent,
      hoverColor: const Color(0x24EF4444),
    );
  }
}

class _CloseMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  const _CloseMenu({Key? key, required this.id, required this.ffi})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return _IconMenuButton(
      label: st('断开'),
      isDanger: true,
      tooltip: st('断开'),
      onPressed: () async {
        if (await showConnEndAuditDialogCloseCanceled(ffi: ffi)) {
          return;
        }
        if (!isMainDesktopWindow) {
          try {
            await DesktopMultiWindow.invokeMethod(
              kMainWindowId,
              kWindowEventSolunarDisconnectPeer,
              jsonEncode({'id': id}),
            );
          } catch (_) {}
        }
        closeConnection(id: id);
      },
      color: Colors.transparent,
      hoverColor: const Color(0x26F87171),
    );
  }
}

class _IconMenuButton extends StatefulWidget {
  final String? assetName;
  final Widget? icon;
  final IconData? iconData;
  final Color? iconColor;
  final String? label;
  final bool isDanger;
  final bool isActive;
  final String tooltip;
  final Color color;
  final Color hoverColor;
  final VoidCallback? onPressed;
  final double? hMargin;
  final double? vMargin;
  final bool topLevel;
  final double? width;
  const _IconMenuButton({
    Key? key,
    this.assetName,
    this.icon,
    this.iconData,
    this.iconColor,
    this.label,
    this.isDanger = false,
    this.isActive = false,
    required this.tooltip,
    required this.color,
    required this.hoverColor,
    required this.onPressed,
    this.hMargin,
    this.vMargin,
    this.topLevel = true,
    this.width,
  }) : super(key: key);

  @override
  State<_IconMenuButton> createState() => _IconMenuButtonState();
}

class _IconMenuButtonState extends State<_IconMenuButton> {
  bool hover = false;

  @override
  Widget build(BuildContext context) {
    final isSolunarPill = widget.iconData != null || widget.label != null;
    if (isSolunarPill) {
      final fg = widget.isDanger
          ? const Color(0xFFF87171)
          : widget.isActive
              ? const Color(0xFF8B9CFF)
              : (hover ? const Color(0xFFFFFFFF) : const Color(0xFFE2E6F3));
      final resolvedIconColor = widget.iconColor ?? fg;
      final bg = widget.isActive
          ? (widget.isDanger
              ? const Color(0x29F87171)
              : const Color(0x297C8CFF))
          : (hover
              ? (widget.isDanger
                  ? const Color(0x26F87171)
                  : widget.hoverColor)
              : Colors.transparent);
      final pill = MenuItemButton(
        style: _ToolbarTheme.defaultMenuButtonStyle.copyWith(
          minimumSize: const MaterialStatePropertyAll(Size(0, 28)),
        ),
        onHover: (value) => setState(() => hover = value),
        onPressed: widget.onPressed,
        child: Tooltip(
          message: widget.tooltip,
          child: Container(
            height: 28,
            padding: EdgeInsets.symmetric(
              horizontal: widget.label != null ? 8 : 6,
            ),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.iconData != null)
                  Icon(
                    widget.iconData,
                    size: widget.iconData == Icons.fiber_manual_record_rounded
                        ? 10
                        : 15,
                    color: resolvedIconColor,
                  ),
                if (widget.iconData != null && widget.label != null)
                  const SizedBox(width: 5),
                if (widget.label != null)
                  Text(
                    widget.label!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight:
                          widget.isDanger ? FontWeight.w600 : FontWeight.w500,
                      color: fg,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ).marginSymmetric(horizontal: 1, vertical: 2);
      if (widget.topLevel) {
        return MenuBar(
          style: _ToolbarTheme.transparentMenuBarStyle,
          children: [pill],
        );
      }
      return pill;
    }

    assert(widget.assetName != null || widget.icon != null);
    final icon = widget.icon ??
        SvgPicture.asset(
          widget.assetName!,
          colorFilter: ColorFilter.mode(Colors.white, BlendMode.srcIn),
          width: _ToolbarTheme.buttonSize,
          height: _ToolbarTheme.buttonSize,
        );
    var button = SizedBox(
      width: widget.width ?? _ToolbarTheme.buttonSize,
      height: _ToolbarTheme.buttonSize,
      child: MenuItemButton(
          style: _ToolbarTheme.defaultMenuButtonStyle,
          onHover: (value) => setState(() {
                hover = value;
              }),
          onPressed: widget.onPressed,
          child: Tooltip(
            message: translate(widget.tooltip),
            child: Material(
                type: MaterialType.transparency,
                child: Ink(
                    decoration: BoxDecoration(
                      borderRadius:
                          BorderRadius.circular(_ToolbarTheme.iconRadius),
                      color: hover ? widget.hoverColor : widget.color,
                    ),
                    child: icon)),
          )),
    ).marginSymmetric(
        horizontal: widget.hMargin ?? _ToolbarTheme.buttonHMargin,
        vertical: widget.vMargin ?? _ToolbarTheme.buttonVMargin);
    button = Tooltip(
      message: translate(widget.tooltip),
      child: button,
    );
    if (widget.topLevel) {
      return MenuBar(
        style: _ToolbarTheme.transparentMenuBarStyle,
        children: [button],
      );
    } else {
      return button;
    }
  }
}

class _IconSubmenuButton extends StatefulWidget {
  final String tooltip;
  final String? svg;
  final Widget? icon;
  final IconData? iconData;
  final String? label;
  final Color color;
  final Color hoverColor;
  final List<Widget> Function(_IconSubmenuButtonState state) menuChildrenGetter;
  final MenuStyle? menuStyle;
  final FFI? ffi;
  final double? width;

  _IconSubmenuButton({
    Key? key,
    this.svg,
    this.icon,
    this.iconData,
    this.label,
    required this.tooltip,
    required this.color,
    required this.hoverColor,
    required this.menuChildrenGetter,
    this.ffi,
    this.menuStyle,
    this.width,
  }) : super(key: key);

  @override
  State<_IconSubmenuButton> createState() => _IconSubmenuButtonState();
}

class _IconSubmenuButtonState extends State<_IconSubmenuButton> {
  bool hover = false;

  @override // discard @protected
  void setState(VoidCallback fn) {
    super.setState(fn);
  }

  @override
  Widget build(BuildContext context) {
    final isSolunarPill = widget.iconData != null || widget.label != null;
    if (isSolunarPill) {
      final fg = hover ? const Color(0xFFFFFFFF) : const Color(0xFFE2E6F3);
      final bg = hover ? Colors.white.withOpacity(0.10) : Colors.transparent;
      final button = SubmenuButton(
        alignmentOffset: const Offset(0, 12),
        onOpen: RemoteToolbar.onToolbarMenuOpened,
        onClose: RemoteToolbar.onToolbarMenuClosed,
        menuStyle: widget.menuStyle ?? _ToolbarTheme.defaultMenuStyle(context),
        style: _ToolbarTheme.defaultMenuButtonStyle.copyWith(
          minimumSize: const MaterialStatePropertyAll(Size(0, 28)),
        ),
        onHover: (value) => setState(() => hover = value),
        child: Tooltip(
          message: widget.tooltip,
          child: Container(
            height: 28,
            padding: EdgeInsets.symmetric(
              horizontal: widget.label != null ? 8 : 6,
            ),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.iconData != null)
                  Icon(widget.iconData, size: 15, color: fg),
                if (widget.iconData != null && widget.label != null)
                  const SizedBox(width: 5),
                if (widget.label != null)
                  Text(
                    widget.label!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: fg,
                    ),
                  ),
              ],
            ),
          ),
        ),
        menuChildren: widget
            .menuChildrenGetter(this)
            .map((e) => _buildPointerTrackWidget(e, widget.ffi))
            .toList(),
      );
      return MenuBar(
        style: _ToolbarTheme.transparentMenuBarStyle,
        children: [
          button.marginSymmetric(horizontal: 1, vertical: 2),
        ],
      );
    }

    assert(widget.svg != null || widget.icon != null);
    final icon = widget.icon ??
        SvgPicture.asset(
          widget.svg!,
          colorFilter: ColorFilter.mode(Colors.white, BlendMode.srcIn),
          width: _ToolbarTheme.buttonSize,
          height: _ToolbarTheme.buttonSize,
        );
    final button = SizedBox(
        width: widget.width ?? _ToolbarTheme.buttonSize,
        height: _ToolbarTheme.buttonSize,
        child: SubmenuButton(
            onOpen: RemoteToolbar.onToolbarMenuOpened,
            onClose: RemoteToolbar.onToolbarMenuClosed,
            menuStyle:
                widget.menuStyle ?? _ToolbarTheme.defaultMenuStyle(context),
            style: _ToolbarTheme.defaultMenuButtonStyle,
            onHover: (value) => setState(() {
                  hover = value;
                }),
            child: Tooltip(
                message: translate(widget.tooltip),
                child: Material(
                    type: MaterialType.transparency,
                    child: Ink(
                        decoration: BoxDecoration(
                          borderRadius:
                              BorderRadius.circular(_ToolbarTheme.iconRadius),
                          color: hover ? widget.hoverColor : widget.color,
                        ),
                        child: icon))),
            menuChildren: widget
                .menuChildrenGetter(this)
                .map((e) => _buildPointerTrackWidget(e, widget.ffi))
                .toList()));
    return MenuBar(
      style: _ToolbarTheme.transparentMenuBarStyle,
      children: [
        button.marginSymmetric(
            horizontal: _ToolbarTheme.buttonHMargin,
            vertical: _ToolbarTheme.buttonVMargin)
      ],
    );
  }
}

class _SubmenuButton extends StatelessWidget {
  final List<Widget> menuChildren;
  final Widget? child;
  final FFI ffi;
  const _SubmenuButton({
    Key? key,
    required this.menuChildren,
    required this.child,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SubmenuButton(
      key: key,
      child: child,
      menuChildren:
          menuChildren.map((e) => _buildPointerTrackWidget(e, ffi)).toList(),
      menuStyle: _ToolbarTheme.defaultMenuStyle(context),
    );
  }
}

class MenuButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final Widget? trailingIcon;
  final Widget? child;
  final FFI? ffi;
  MenuButton(
      {Key? key,
      this.onPressed,
      this.trailingIcon,
      required this.child,
      this.ffi})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return MenuItemButton(
        key: key,
        onPressed: onPressed != null
            ? () {
                if (ffi != null) {
                  _menuDismissCallback(ffi!);
                }
                onPressed?.call();
              }
            : null,
        trailingIcon: trailingIcon,
        child: child);
  }
}

class CkbMenuButton extends StatelessWidget {
  final bool? value;
  final ValueChanged<bool?>? onChanged;
  final Widget? child;
  final FFI? ffi;
  const CkbMenuButton(
      {Key? key,
      required this.value,
      required this.onChanged,
      required this.child,
      this.ffi})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return CheckboxMenuButton(
      key: key,
      value: value,
      child: child,
      onChanged: onChanged != null
          ? (bool? value) {
              if (ffi != null) {
                _menuDismissCallback(ffi!);
              }
              onChanged?.call(value);
            }
          : null,
    );
  }
}

class RdoMenuButton<T> extends StatelessWidget {
  final T value;
  final T? groupValue;
  final ValueChanged<T?>? onChanged;
  final Widget? child;
  final FFI? ffi;
  // When true, submenu will be dismissed on activate; when false, it stays open.
  final bool closeOnActivate;
  const RdoMenuButton({
    Key? key,
    required this.value,
    required this.groupValue,
    required this.child,
    this.ffi,
    this.onChanged,
    this.closeOnActivate = true,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return RadioMenuButton(
      value: value,
      groupValue: groupValue,
      child: child,
      closeOnActivate: closeOnActivate,
      onChanged: onChanged != null
          ? (T? value) {
              if (ffi != null && closeOnActivate) {
                _menuDismissCallback(ffi!);
              }
              onChanged?.call(value);
            }
          : null,
    );
  }
}

class _DraggableShowHide extends StatefulWidget {
  final String id;
  final FFI ffi;
  final SessionID sessionId;
  final RxDouble fraction;
  final Rx<_ToolbarEdge> edge;
  final Rxn<_ToolbarEdge> previewEdge;
  final Rxn<double> previewFraction;
  final Rxn<Size> toolbarSize;
  final VoidCallback markDragEpoch;
  final VoidCallback syncDockingOptionsAfterDragIfNeeded;
  final bool isHorizontal;
  // Whether multi-edge docking is enabled for this session (toggled in
  // Settings -> Other). When false, the drag handle slides the toolbar
  // horizontally on the top edge and never switches edges.
  final bool multiEdgeEnabled;
  final RxBool dragging;
  final ToolbarState toolbarState;
  final BorderRadius borderRadius;

  final Function(bool) setFullscreen;
  final Function() setMinimize;

  const _DraggableShowHide({
    Key? key,
    required this.id,
    required this.ffi,
    required this.sessionId,
    required this.fraction,
    required this.edge,
    required this.previewEdge,
    required this.previewFraction,
    required this.toolbarSize,
    required this.markDragEpoch,
    required this.syncDockingOptionsAfterDragIfNeeded,
    required this.isHorizontal,
    required this.multiEdgeEnabled,
    required this.dragging,
    required this.toolbarState,
    required this.setFullscreen,
    required this.setMinimize,
    required this.borderRadius,
  }) : super(key: key);

  @override
  State<_DraggableShowHide> createState() => _DraggableShowHideState();
}

class _DraggableShowHideState extends State<_DraggableShowHide> {
  double left = 0.0;
  double right = 1.0;
  Offset? _lastPointerDown;
  Offset? _dragGrabOffset;
  double? _dragLongAxisGrabOffset;
  Size? _dragToolbarSize;

  RxBool get collapse => widget.toolbarState.collapse;

  @override
  initState() {
    super.initState();

    final confLeft = double.tryParse(
        bind.mainGetLocalOption(key: kOptionRemoteMenubarDragLeft));
    if (confLeft == null) {
      bind.mainSetLocalOption(
          key: kOptionRemoteMenubarDragLeft, value: left.toString());
    } else {
      left = confLeft;
    }
    final confRight = double.tryParse(
        bind.mainGetLocalOption(key: kOptionRemoteMenubarDragRight));
    if (confRight == null) {
      bind.mainSetLocalOption(
          key: kOptionRemoteMenubarDragRight, value: right.toString());
    } else {
      right = confRight;
    }
  }

  // Bias applied to the currently-previewed edge so a drag hovering between
  // two edges doesn't flicker. Only relevant when multi-edge is enabled.
  static const double _switchHysteresisPx = 50.0;

  _ToolbarEdge _nearestToolbarEdge(Offset cursor, Size mediaSize) {
    if (!widget.multiEdgeEnabled) return widget.edge.value;

    double rawDist(_ToolbarEdge e) {
      switch (e) {
        case _ToolbarEdge.top:
          return cursor.dy;
        case _ToolbarEdge.bottom:
          return mediaSize.height - cursor.dy;
        case _ToolbarEdge.left:
          return cursor.dx;
        case _ToolbarEdge.right:
          return mediaSize.width - cursor.dx;
      }
    }

    final previewed = widget.previewEdge.value;
    var winner = widget.edge.value;
    var best = double.infinity;
    for (final e in _ToolbarEdge.values) {
      final biased =
          e == previewed ? rawDist(e) - _switchHysteresisPx : rawDist(e);
      if (biased < best) {
        best = biased;
        winner = e;
      }
    }
    return winner;
  }

  void _ensureDragGrabOffset(Offset cursor) {
    if (_dragGrabOffset != null) return;
    final mediaSize = MediaQueryData.fromView(View.of(context)).size;
    final toolbarSize =
        _toolbarSizeForEdge(widget.edge.value, widget.toolbarSize.value);
    _dragToolbarSize = toolbarSize;
    final toolbarOffset = _toolbarOffsetForEdge(
      edge: widget.edge.value,
      fraction: widget.fraction.value,
      parentSize: mediaSize,
      toolbarSize: toolbarSize,
    );
    _dragGrabOffset = cursor - toolbarOffset;
    _dragLongAxisGrabOffset = _isHorizontalEdge(widget.edge.value)
        ? _dragGrabOffset?.dx
        : _dragGrabOffset?.dy;
  }

  double _dragGrabOffsetForEdge(_ToolbarEdge edge, Size toolbarSize) {
    final offset = _dragLongAxisGrabOffset ?? 0;
    final extent =
        _isHorizontalEdge(edge) ? toolbarSize.width : toolbarSize.height;
    return _clampToolbarFraction(offset, 0, extent);
  }

  void _updatePreview(Offset cursor) {
    _ensureDragGrabOffset(cursor);
    final mediaSize = MediaQueryData.fromView(View.of(context)).size;
    final winner = _nearestToolbarEdge(cursor, mediaSize);
    widget.previewEdge.value = winner;

    final toolbarSize = _toolbarSizeForEdge(winner, _dragToolbarSize);
    final grabOffset = _dragGrabOffsetForEdge(winner, toolbarSize);
    final double frac;
    if (winner == _ToolbarEdge.top || winner == _ToolbarEdge.bottom) {
      frac = _fractionForAlignedDrag(
        cursor: cursor.dx,
        grabOffset: grabOffset,
        parentExtent: mediaSize.width,
        toolbarExtent: toolbarSize.width,
        left: left,
        right: right,
      );
    } else {
      final fractionBounds = _fractionBoundsForEdge(winner, left, right);
      frac = _fractionForAlignedDrag(
        cursor: cursor.dy,
        grabOffset: grabOffset,
        parentExtent: mediaSize.height,
        toolbarExtent: toolbarSize.height,
        left: fractionBounds.left,
        right: fractionBounds.right,
      );
    }
    widget.previewFraction.value = frac;
  }

  void _resetDragTracking() {
    _lastPointerDown = null;
    _dragGrabOffset = null;
    _dragLongAxisGrabOffset = null;
    _dragToolbarSize = null;
  }

  void _commitPreview() {
    final newEdge = widget.previewEdge.value;
    final frac = widget.previewFraction.value;
    widget.previewEdge.value = null;
    widget.previewFraction.value = null;
    widget.dragging.value = false;
    widget.markDragEpoch();
    _resetDragTracking();
    widget.syncDockingOptionsAfterDragIfNeeded();
    if (newEdge == null || frac == null) return;
    widget.edge.value = newEdge;
    widget.fraction.value = frac;
    _cacheToolbarDockingOptions(
      sessionId: widget.sessionId,
      edge: newEdge,
      fraction: frac,
      multiEdgeEnabled: widget.multiEdgeEnabled,
    );
    bind.sessionPeerOption(
      sessionId: widget.sessionId,
      name: kOptionRemoteMenubarEdge,
      value: _toolbarEdgeToString(newEdge),
    );
    bind.sessionPeerOption(
      sessionId: widget.sessionId,
      name: kOptionRemoteMenubarFraction,
      value: frac.toString(),
    );
    if (widget.multiEdgeEnabled) {
      return;
    }
    bind.sessionPeerOption(
      sessionId: widget.sessionId,
      name: _legacyRemoteMenubarDragX,
      value: frac.toString(),
    );
  }

  Widget _buildDraggable(BuildContext context) {
    return Listener(
      onPointerDown: (event) => _lastPointerDown = event.position,
      child: Draggable(
        // When multi-edge docking is off the toolbar stays on the top edge,
        // so lock the feedback to horizontal motion — otherwise the handle
        // floats away from the top while dragging and the toolbar looks
        // unmoored. When multi-edge is on we need 2D drag for snap-to-edge.
        axis: widget.multiEdgeEnabled ? null : Axis.horizontal,
        child: Icon(
          widget.isHorizontal ? Icons.drag_indicator : Icons.drag_handle,
          size: 20,
          color: MyTheme.color(context).drag_indicator,
        ),
        feedback: widget,
        onDragStarted: () {
          widget.markDragEpoch();
          final pointerDown = _lastPointerDown;
          if (pointerDown != null) {
            _ensureDragGrabOffset(pointerDown);
          }
          widget.dragging.value = true;
          // Seed the preview at the current docked edge/fraction so something
          // shows the instant the drag begins, before the first onDragUpdate.
          widget.previewEdge.value = widget.edge.value;
          widget.previewFraction.value = widget.fraction.value;
        },
        onDragUpdate: (details) {
          _updatePreview(details.globalPosition);
        },
        onDragEnd: (_) => _commitPreview(),
      ),
    );
  }

  bool _expandHover = false;

  Widget _buildCollapsedStatusContent(BuildContext context) {
    final pi = widget.ffi.ffiModel.pi;
    return ChangeNotifierProvider.value(
      value: widget.ffi.qualityMonitorModel,
      child: Consumer<QualityMonitorModel>(
        builder: (_, qm, __) {
          final peerLabel = pi.hostname.isNotEmpty ? pi.hostname : widget.id;
          final fps = (qm.data.fps ?? '').trim();
          final delay = qm.data.delay;
          final metricParts = <String>[];
          if (fps.isNotEmpty) metricParts.add('${fps}fps');
          if (delay != null) metricParts.add('${delay}ms');
          final metricText =
              metricParts.isEmpty ? st('已连接') : metricParts.join(' · ');
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Color(0xFF34D399),
                ),
              ),
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 140),
                child: Text(
                  peerLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFEEF1F8),
                  ),
                ),
              ),
              _SolunarProtocolBadge(id: widget.id, ffi: widget.ffi),
              const SizedBox(width: 8),
              Text(
                metricText,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF34D399),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCollapsedHorizontalPill(BuildContext context) {
    final statusContent = _buildCollapsedStatusContent(context);
    final feedbackPill = Material(
      color: Colors.transparent,
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: const Color(0xEB0E121D),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
            color: Colors.white.withOpacity(0.18),
            width: 1,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.45),
              blurRadius: 20,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [statusContent],
        ),
      ),
    );

    final draggableStatus = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: Listener(
        onPointerDown: (event) => _lastPointerDown = event.position,
        child: Draggable(
          axis: widget.multiEdgeEnabled ? null : Axis.horizontal,
          feedback: feedbackPill,
          onDragStarted: () {
            widget.markDragEpoch();
            final pointerDown = _lastPointerDown;
            if (pointerDown != null) {
              _ensureDragGrabOffset(pointerDown);
            }
            widget.dragging.value = true;
            widget.previewEdge.value = widget.edge.value;
            widget.previewFraction.value = widget.fraction.value;
          },
          onDragUpdate: (details) {
            _updatePreview(details.globalPosition);
          },
          onDragEnd: (_) => _commitPreview(),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: statusContent,
          ),
        ),
      ),
    );

    final expandChevron = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _expandHover = true),
      onExit: (_) => setState(() => _expandHover = false),
      child: Tooltip(
        message: st('展开工具栏'),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            widget.toolbarState.switchCollapse(widget.sessionId);
          },
          child: Container(
            width: 26,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _expandHover
                  ? Colors.white.withOpacity(0.10)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(99),
            ),
            child: Icon(
              widget.edge.value == _ToolbarEdge.bottom
                  ? Icons.keyboard_arrow_up_rounded
                  : Icons.keyboard_arrow_down_rounded,
              size: 16,
              color: _expandHover
                  ? const Color(0xFFFFFFFF)
                  : const Color(0xFFE2E6F3),
            ),
          ),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.only(left: 12, right: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          draggableStatus,
          Container(
            width: 1,
            height: 15,
            margin: const EdgeInsets.symmetric(horizontal: 8),
            color: Colors.white.withOpacity(0.14),
          ),
          expandChevron,
          if (isWebDesktop) ...[
            const SizedBox(width: 2),
            Tooltip(
              message: st('断开'),
              child: GestureDetector(
                onTap: () => closeConnection(id: widget.id),
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: Color(0xFFF87171),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isHorizontal && collapse.isTrue) {
      return _buildCollapsedHorizontalPill(context);
    }

    final ButtonStyle buttonStyle = ButtonStyle(
      minimumSize: MaterialStateProperty.all(const Size(0, 0)),
      padding: MaterialStateProperty.all(EdgeInsets.zero),
      backgroundColor: const MaterialStatePropertyAll(Colors.transparent),
      surfaceTintColor: const MaterialStatePropertyAll(Colors.transparent),
      overlayColor: const MaterialStatePropertyAll(Colors.transparent),
    );
    final isFullscreen = stateGlobal.fullscreen;
    const double iconSize = 18;

    buttonWrapper(VoidCallback? onPressed, Widget child,
        {Color? hoverColor}) {
      return TextButton(
        onPressed: onPressed,
        child: child,
        style: buttonStyle.copyWith(
          backgroundColor: MaterialStateProperty.resolveWith((states) {
            if (states.contains(MaterialState.hovered)) {
              return hoverColor ?? Colors.white.withOpacity(0.10);
            }
            return Colors.transparent;
          }),
        ),
      );
    }

    final axis = widget.isHorizontal ? Axis.horizontal : Axis.vertical;
    final child = Flex(
      direction: axis,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildDraggable(context),
        Obx(() => collapse.isTrue
            ? _MinimizedMonitorSwitchButton(id: widget.id, ffi: widget.ffi)
            : const Offstage()),
        Obx(() => buttonWrapper(
              () {
                widget.setFullscreen(!isFullscreen.value);
              },
              Tooltip(
                message: isFullscreen.isTrue ? st('退出全屏') : st('全屏'),
                child: Icon(
                  isFullscreen.isTrue
                      ? Icons.fullscreen_exit_rounded
                      : Icons.fullscreen_rounded,
                  size: iconSize,
                  color: const Color(0xFFE2E6F3),
                ),
              ),
            )),
        if (!isMacOS && !isWebDesktop)
          Obx(() => Offstage(
                offstage: isFullscreen.isFalse,
                child: buttonWrapper(
                  widget.setMinimize,
                  Tooltip(
                    message: translate('Minimize'),
                    child: const Icon(
                      Icons.remove,
                      size: iconSize,
                      color: Color(0xFFE2E6F3),
                    ),
                  ),
                ),
              )),
        buttonWrapper(
          () => setState(() {
            widget.toolbarState.switchCollapse(widget.sessionId);
          }),
          Obx((() => Tooltip(
                message: collapse.isFalse ? st('折叠') : st('展开工具栏'),
                child: Icon(
                  _toolbarCollapseIcon(widget.edge.value, collapse.isTrue),
                  size: iconSize,
                  color: const Color(0xFFE2E6F3),
                ),
              ))),
        ),
        if (isWebDesktop)
          Obx(() {
            if (collapse.isFalse) {
              return const Offstage();
            } else {
              return buttonWrapper(
                () => closeConnection(id: widget.id),
                Tooltip(
                  message: st('断开'),
                  child: const Icon(
                    Icons.close_rounded,
                    size: iconSize,
                    color: Color(0xFFF87171),
                  ),
                ),
                hoverColor: const Color(0x26F87171),
              ).paddingOnly(left: iconSize / 2);
            }
          })
      ],
    );
    return TextButtonTheme(
      data: TextButtonThemeData(style: buttonStyle),
      child: SizedBox(
        height: widget.isHorizontal ? 24 : null,
        width: widget.isHorizontal ? null : 24,
        child: child,
      ),
    );
  }
}

class _SolunarProtocolBadge extends StatelessWidget {
  final String id;
  final FFI ffi;

  const _SolunarProtocolBadge({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  Widget _buildBadge({
    required bool? isDirect,
    required bool isSecure,
    required String rawStreamType,
  }) {
    if (isDirect == null) {
      return const SizedBox.shrink();
    }

    final badgeText = formatSolunarTransportLabel(isDirect, rawStreamType);
    final securityLabel = isSecure ? st('端到端加密') : st('未加密');
    final tooltipText = '$badgeText · $securityLabel';

    final bg = isDirect ? const Color(0x2210B981) : const Color(0x24F59E0B);
    final border =
        isDirect ? const Color(0x4D34D399) : const Color(0x52FBBF24);
    final fg = isDirect ? const Color(0xFF34D399) : const Color(0xFFFBBF24);

    return Padding(
      padding: const EdgeInsets.only(left: 7),
      child: Tooltip(
        message: tooltipText,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(99),
            border: Border.all(color: border, width: 0.8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isSecure ? Icons.lock_rounded : Icons.lock_open_rounded,
                size: 10,
                color: fg,
              ),
              const SizedBox(width: 3),
              Text(
                badgeText,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tag = ConnectionTypeState.tag(id);
    if (!Get.isRegistered<ConnectionType>(tag: tag)) {
      return _buildBadge(
        isDirect: ffi.ffiModel.direct,
        isSecure: ffi.ffiModel.secure ?? true,
        rawStreamType: ffi.ffiModel.cachedPeerData.streamType,
      );
    }
    final ct = ConnectionTypeState.find(id);
    return Obx(() {
      final directVal = ct.direct.value;
      final secureVal = ct.secure.value;
      final streamVal = ct.stream_type.value;

      final isDirect = directVal != kInvalidValueStr
          ? directVal == ConnectionType.strDirect
          : ffi.ffiModel.direct;
      final isSecure = secureVal != kInvalidValueStr
          ? secureVal == ConnectionType.strSecure
          : (ffi.ffiModel.secure ?? true);
      final rawStreamType = streamVal != kInvalidValueStr
          ? streamVal
          : ffi.ffiModel.cachedPeerData.streamType;

      return _buildBadge(
        isDirect: isDirect,
        isSecure: isSecure,
        rawStreamType: rawStreamType,
      );
    });
  }
}

class InputModeMenu {
  final String key;
  final String menu;

  InputModeMenu({required this.key, required this.menu});
}

_menuDismissCallback(FFI ffi) => ffi.inputModel.refreshMousePos();

Widget _buildPointerTrackWidget(Widget child, FFI? ffi) {
  return Listener(
    onPointerHover: (PointerHoverEvent e) => {
      if (ffi != null) {ffi.inputModel.lastMousePos = e.position}
    },
    child: MouseRegion(
      child: child,
    ),
  );
}

class EdgeThicknessControl extends StatelessWidget {
  final double value;
  final ValueChanged<double>? onChanged;
  final ColorScheme? colorScheme;

  const EdgeThicknessControl({
    Key? key,
    required this.value,
    this.onChanged,
    this.colorScheme,
  }) : super(key: key);

  static const double kMin = 20;
  static const double kMax = 150;

  @override
  Widget build(BuildContext context) {
    final colorScheme = this.colorScheme ?? Theme.of(context).colorScheme;

    final slider = SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: colorScheme.primary,
        thumbColor: colorScheme.primary,
        overlayColor: colorScheme.primary.withOpacity(0.1),
        showValueIndicator: ShowValueIndicator.never,
        thumbShape: _RectValueThumbShape(
          min: EdgeThicknessControl.kMin,
          max: EdgeThicknessControl.kMax,
          width: 52,
          height: 24,
          radius: 4,
          unit: 'px',
        ),
      ),
      child: Semantics(
        value: value.toInt().toString(),
        child: Slider(
          value: value,
          min: EdgeThicknessControl.kMin,
          max: EdgeThicknessControl.kMax,
          divisions:
              (EdgeThicknessControl.kMax - EdgeThicknessControl.kMin).round(),
          semanticFormatterCallback: (double newValue) =>
              "${newValue.round()}px",
          onChanged: onChanged,
        ),
      ),
    );

    return slider;
  }
}

class _MinimizedMonitorSwitchButton extends StatelessWidget {
  final String id;
  final FFI ffi;

  const _MinimizedMonitorSwitchButton({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    const double iconSize = 20;
    final cycle = _MonitorCycle(id, ffi);

    return Obx(() {
      final label = cycle.label;
      if (!mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMainToolbar) ||
          !mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMinToolbar)) {
        return const Offstage();
      }
      if (cycle.total < 2) return const Offstage();
      final privacyModeState = PrivacyModeState.find(id);
      if (privacyModeState.isNotEmpty &&
          !allowDisplaySwitchInPrivacyMode(
              ffi.ffiModel.pi, privacyModeState.value)) {
        return const Offstage();
      }

      return Tooltip(
        message: cycle.tooltip,
        child: TextButton(
          onPressed: cycle.next,
          style: ButtonStyle(
            minimumSize: MaterialStateProperty.all(const Size(0, 0)),
            padding: MaterialStateProperty.all(EdgeInsets.zero),
            backgroundColor: MaterialStateProperty.resolveWith((states) {
              if (states.contains(MaterialState.hovered)) {
                return _ToolbarTheme.blueColor.withOpacity(0.15);
              }
              return null;
            }),
          ),
          child: Stack(
            alignment: const Alignment(0, -0.125),
            children: [
              SvgPicture.asset(
                'assets/display_switcher.svg',
                colorFilter:
                    ColorFilter.mode(_ToolbarTheme.blueColor, BlendMode.srcIn),
                width: iconSize,
                height: iconSize,
              ),
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 9,
                  height: 1,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      );
    });
  }
}
