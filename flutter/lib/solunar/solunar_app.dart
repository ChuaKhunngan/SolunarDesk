import 'dart:convert';
import 'dart:io' show exit;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;
import 'backend/mock_solunar_backend.dart';
import 'backend/rust_solunar_backend.dart';
import 'backend/solunar_backend.dart';
import 'services/solunar_display_layout_manager.dart';
import 'package:flutter_hbb/solunar/canvas/solunar_canvas_compositor.dart';
import 'state/app_state.dart';
import 'theme/solunar_theme.dart';
import 'views/files_view.dart';
import 'views/home_view.dart';
import 'views/remote_view.dart';
import 'views/settings_view.dart';
import 'views/terminal_view.dart';
import 'widgets/modals.dart';
import 'widgets/sidebar.dart';
import 'widgets/solunar_embedded_session_host.dart';
import 'widgets/titlebar.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // 切换至真实 Rust 后端时，只需将此处改为：
  // runApp(SolunarDeskApp(backend: RustSolunarBackend()));
  runApp(SolunarDeskApp(backend: MockSolunarBackend()));
}

class SolunarDeskApp extends StatefulWidget {
  const SolunarDeskApp({super.key, this.backend});

  final SolunarBackend? backend;

  @override
  State<SolunarDeskApp> createState() => _SolunarDeskAppState();
}

class _SolunarDeskAppState extends State<SolunarDeskApp> {
  late final SolunarAppState _state = SolunarAppState(backend: widget.backend);

  @override
  void dispose() {
    _state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _state,
      builder: (context, _) {
        return MaterialApp(
          title: 'SolunarDesk',
          debugShowCheckedModeBanner: false,
          theme: SolunarTheme.build(false),
          darkTheme: SolunarTheme.build(true),
          themeMode: _state.themeMode,
          home: _SolunarShell(state: _state),
        );
      },
    );
  }
}

/// Embeddable shell host for mounting inside the existing host `GetMaterialApp`
/// without nesting a second `MaterialApp`.
class SolunarDeskShellHost extends StatefulWidget {
  const SolunarDeskShellHost({super.key, this.backend});

  final SolunarBackend? backend;

  @override
  State<SolunarDeskShellHost> createState() => _SolunarDeskShellHostState();
}

class _SolunarDeskShellHostState extends State<SolunarDeskShellHost>
    with WindowListener, WidgetsBindingObserver {
  late final SolunarAppState _state = SolunarAppState(backend: widget.backend);
  late final ThemeData _darkTheme = SolunarTheme.build(true).copyWith(
    cardColor: const Color(0xFF131826),
    extensions: <ThemeExtension<dynamic>>[
      SolunarColors.lunar,
      ColorThemeExtension.dark,
      TabbarTheme.dark,
    ],
  );
  late final ThemeData _lightTheme = SolunarTheme.build(false).copyWith(
    extensions: <ThemeExtension<dynamic>>[
      SolunarColors.solar,
      ColorThemeExtension.light,
      TabbarTheme.light,
    ],
  );

  @override
  void initState() {
    super.initState();
    if (Get.isRegistered<SolunarAppState>()) {
      Get.delete<SolunarAppState>(force: true);
    }
    Get.put<SolunarAppState>(_state);
    WidgetsBinding.instance.addObserver(this);
    windowManager.addListener(this);
    if (isDesktop && isMainDesktopWindow) {
      rustDeskWinManager.registerActiveWindow(kMainWindowId);
      rustDeskWinManager.setMethodHandler(_handleMultiWindowMethod);
    }
  }

  @override
  void dispose() {
    if (isDesktop && isMainDesktopWindow) {
      rustDeskWinManager.setMethodHandler(null);
    }
    windowManager.removeListener(this);
    WidgetsBinding.instance.removeObserver(this);
    if (Get.isRegistered<SolunarAppState>() &&
        identical(Get.find<SolunarAppState>(), _state)) {
      Get.delete<SolunarAppState>(force: true);
    }
    _state.dispose();
    super.dispose();
  }

  @override
  void onWindowFocus() {
    RustSolunarBackend.setWindowForeground(true);
  }

  @override
  void onWindowBlur() {
    RustSolunarBackend.setWindowForeground(false);
  }

  @override
  void onWindowMinimize() {
    RustSolunarBackend.setWindowForeground(false);
  }

  @override
  void onWindowRestore() {
    RustSolunarBackend.setWindowForeground(true, isRestore: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (isDesktop) return;
    RustSolunarBackend.setWindowForeground(state == AppLifecycleState.resumed);
  }

  Future<dynamic> _handleMultiWindowMethod(
      MethodCall call, int fromWindowId) async {
    switch (call.method) {
      case kWindowEventOpenMonitorSession:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final int windowId =
            (params['window_id'] as num?)?.toInt() ?? fromWindowId;
        final String peerId = params['peer_id'] as String;
        final int display = (params['display'] as num).toInt();
        final int displayCount = (params['display_count'] as num).toInt();
        final int windowType = (params['window_type'] as num?)?.toInt() ??
            WindowType.RemoteDesktop.index;
        final Rect? screenRect = parseParamScreenRect(params);
        await rustDeskWinManager.openMonitorSession(
          windowId,
          peerId,
          display,
          displayCount,
          screenRect,
          windowType,
        );
        return true;
      case kWindowEventGetCachedSessionData:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final String peerId = params['id'] as String;
        final bool close = params['close'] == true;
        String? cached;
        if (Get.isRegistered<FFI>(tag: peerId)) {
          cached =
              Get.find<FFI>(tag: peerId).ffiModel.cachedPeerData.toString();
        }
        if (close) {
          final target = _state.openSessions
              .where((s) => s.peerId == peerId && s.mode == 'control')
              .firstOrNull;
          if (target != null) {
            _state.closeEmbeddedSession(target.key);
          }
        }
        return cached;
      case kWindowEventMoveTabToNewWindow:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final int windowId =
            (params['window_id'] as num?)?.toInt() ?? fromWindowId;
        final String peerId = params['peer_id'] as String;
        final String sessionId = params['session_id'] as String;
        final int wtIdx = (params['window_type'] as num?)?.toInt() ??
            WindowType.RemoteDesktop.index;
        await rustDeskWinManager.moveTabToNewWindow(
          windowId,
          peerId,
          sessionId,
          wtIdx.windowType,
        );
        return true;
      case kWindowEventHide:
        final id =
            (call.arguments is Map) ? (call.arguments['id'] as int?) : null;
        if (id != null) {
          await rustDeskWinManager.unregisterActiveWindow(id);
        }
        return true;
      case kWindowEventShow:
        final id =
            (call.arguments is Map) ? (call.arguments['id'] as int?) : null;
        if (id != null) {
          await rustDeskWinManager.registerActiveWindow(id);
        }
        return true;
      case kWindowGetScreenList:
        final screens = await window_size.getScreenList();
        return jsonEncode(screens
            .map((s) => {
                  'scaleFactor': s.scaleFactor,
                  'frame': {
                    'l': s.frame.left,
                    't': s.frame.top,
                    'r': s.frame.right,
                    'b': s.frame.bottom,
                  },
                })
            .toList());
      case kWindowEventRemoteWindowCoords:
        final wId =
            int.tryParse(call.arguments?.toString() ?? '') ?? fromWindowId;
        final coords =
            await rustDeskWinManager.getOtherRemoteWindowCoords(wId);
        return jsonEncode(coords);
      case kWindowBumpMouse:
        try {
          return await kMacOSPermChannel.invokeMethod(
              'bumpMouse', call.arguments);
        } catch (_) {
          return false;
        }
      case kWindowConnect:
        if (call.arguments is Map) {
          final m = call.arguments as Map;
          final id = (m['id'] ?? '').toString();
          if (id.isNotEmpty) {
            final mode = m['isFileTransfer'] == true
                ? 'file'
                : (m['isTerminal'] == true
                    ? 'terminal'
                    : (m['isViewCamera'] == true ? 'camera' : 'control'));
            await _state.connectToPeer(
              id,
              password: (m['password'] ?? '').toString(),
              mode: mode,
            );
          }
        }
        return true;
      case kWindowEventSolunarAuxDisplayPicked:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final String peerId =
            (params['id'] ?? params['peer_id']) as String? ?? '';
        final int pickedDisplay = (params['display'] as num).toInt();
        final bool allowMulti =
            (params['allowMultiDisplay'] ?? params['allow_multi']) == true;
        final int effectiveFromWindowId =
            (params['fromWindowId'] as num?)?.toInt() ?? fromWindowId;
        if (peerId.isNotEmpty && Get.isRegistered<FFI>(tag: peerId)) {
          await SolunarDisplayLayoutManager.instance
              .handleAuxWindowDisplayPicked(
            fromWindowId: effectiveFromWindowId,
            peerId: peerId,
            pickedDisplay: pickedDisplay,
            ffi: Get.find<FFI>(tag: peerId),
            allowMultiDisplay: allowMulti,
          );
          return true;
        }
        return false;
      case kWindowEventSolunarGetArrangement:
        final mgr = SolunarDisplayLayoutManager.instance;
        final src = mgr.customArrangement ?? mgr.activeAssignments;
        return jsonEncode({
          for (final e in src.entries) e.key.toString(): e.value,
        });
      case kWindowEventSolunarApplyArrangement:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final String peerId =
            (params['id'] ?? params['peer_id']) as String? ?? '';
        final rawMap = params['arrangement'] as Map<String, dynamic>? ?? {};
        final arrangement = <int, List<int>>{
          for (final e in rawMap.entries)
            if (int.tryParse(e.key) != null && e.value is List)
              int.parse(e.key):
                  (e.value as List).map((v) => (v as num).toInt()).toList(),
        };
        if (peerId.isNotEmpty && Get.isRegistered<FFI>(tag: peerId)) {
          await SolunarDisplayLayoutManager.instance.applyCustomArrangement(
            peerId: peerId,
            ffi: Get.find<FFI>(tag: peerId),
            arrangement: arrangement,
          );
          return true;
        }
        return false;
      case kWindowEventSolunarGetLayers:
        final mgr = SolunarDisplayLayoutManager.instance;
        final layers = mgr.customLayers;
        final viewportsMm = mgr.customPhysicalViewportsMm;
        final src = mgr.customArrangement ?? mgr.activeAssignments;
        return jsonEncode({
          if (layers != null)
            'layers': layers.map((l) => l.toJson()).toList(),
          if (viewportsMm != null && viewportsMm.isNotEmpty)
            'physicalViewportsMm': {
              for (final e in viewportsMm.entries)
                e.key.toString(): {
                  'l': e.value.left,
                  't': e.value.top,
                  'w': e.value.width,
                  'h': e.value.height,
                },
            },
          'assignments': {
            for (final e in src.entries) e.key.toString(): e.value,
          },
        });
      case kWindowEventSolunarApplyLayers:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final String peerId =
            (params['id'] ?? params['peer_id']) as String? ?? '';
        final rawLayers = params['layers'] as List<dynamic>? ?? const [];
        final parsedLayers = rawLayers
            .whereType<Map<String, dynamic>>()
            .map(SolunarCanvasLayer.fromJson)
            .toList();
        Map<int, Rect>? parsedViewportsMm;
        final rawVps = params['physicalViewportsMm'];
        if (rawVps is Map<String, dynamic> && rawVps.isNotEmpty) {
          parsedViewportsMm = {};
          for (final e in rawVps.entries) {
            final k = int.tryParse(e.key);
            final v = e.value;
            if (k != null && v is Map<String, dynamic>) {
              parsedViewportsMm[k] = Rect.fromLTWH(
                (v['l'] as num).toDouble(),
                (v['t'] as num).toDouble(),
                (v['w'] as num).toDouble(),
                (v['h'] as num).toDouble(),
              );
            }
          }
        }
        if (peerId.isNotEmpty && Get.isRegistered<FFI>(tag: peerId)) {
          await SolunarDisplayLayoutManager.instance.applyFreeCanvasLayers(
            peerId: peerId,
            ffi: Get.find<FFI>(tag: peerId),
            layers: parsedLayers,
            physicalViewportsMm: parsedViewportsMm,
          );
          return true;
        }
        return false;
      case kWindowEventSolunarDisconnectPeer:
        final params =
            jsonDecode(call.arguments as String) as Map<String, dynamic>;
        final String peerId =
            (params['id'] ?? params['peer_id']) as String? ?? '';
        if (peerId.isNotEmpty) {
          _state.closeAllControlTabsForPeer(peerId);
          return true;
        }
        return false;
      default:
        return null;
    }
  }

  @override
  void onWindowEnterFullScreen() {
    if (SolunarDisplayLayoutManager.instance.isRelocatingMainWindow) return;
    _state.syncNativeFullscreenState(true);
  }

  @override
  void onWindowLeaveFullScreen() {
    if (SolunarDisplayLayoutManager.instance.isRelocatingMainWindow) return;
    _state.syncNativeFullscreenState(false);
  }

  @override
  void onWindowClose() async {
    try {
      await saveWindowPosition(WindowType.Main);
    } catch (_) {}
    try {
      await rustDeskWinManager.closeAllSubWindows();
    } catch (_) {}
    final isPreventClose = await windowManager.isPreventClose();
    if (isPreventClose) {
      await windowManager.setPreventClose(false);
    }
    await windowManager.destroy();
    exit(0);
  }

  @override
  Widget build(BuildContext context) {
    final platformBrightness = MediaQuery.platformBrightnessOf(context);
    return ListenableBuilder(
      listenable: _state,
      builder: (context, _) {
        final isDark = _state.resolveIsDark(platformBrightness);
        return Theme(
          data: isDark ? _darkTheme : _lightTheme,
          child: KeyedSubtree(
            key: ValueKey(_state.appLanguage),
            child: _SolunarShell(state: _state),
          ),
        );
      },
    );
  }
}

class _OpenConnectIntent extends Intent {
  const _OpenConnectIntent();
}

class _ToggleFullscreenIntent extends Intent {
  const _ToggleFullscreenIntent();
}

class _ExitFullscreenIntent extends Intent {
  const _ExitFullscreenIntent();
}

class _SolunarShell extends StatelessWidget {
  const _SolunarShell({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final activeSession = state.activeSession;
    final hasSessionView = state.hasActiveEmbeddedSession;
    final hideChrome = state.isRemoteFullscreen &&
        (hasSessionView || state.currentView == AppView.remote);
    final hideSidebar = hideChrome ||
        (hasSessionView &&
            (activeSession!.mode == 'control' ||
                activeSession.mode == 'camera'));

    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.keyK, meta: true):
            _OpenConnectIntent(),
        SingleActivator(LogicalKeyboardKey.keyK, control: true):
            _OpenConnectIntent(),
        SingleActivator(LogicalKeyboardKey.keyF, control: true, meta: true):
            _ToggleFullscreenIntent(),
        SingleActivator(LogicalKeyboardKey.f11): _ToggleFullscreenIntent(),
        SingleActivator(LogicalKeyboardKey.escape): _ExitFullscreenIntent(),
      },
      child: Actions(
        actions: {
          _OpenConnectIntent: CallbackAction<_OpenConnectIntent>(
            onInvoke: (_) => showConnectModal(context, state),
          ),
          _ToggleFullscreenIntent: CallbackAction<_ToggleFullscreenIntent>(
            onInvoke: (_) {
              if (hasSessionView || state.currentView == AppView.remote) {
                state.toggleRemoteFullscreen();
              }
              return null;
            },
          ),
          _ExitFullscreenIntent: CallbackAction<_ExitFullscreenIntent>(
            onInvoke: (_) {
              if (state.isRemoteFullscreen) {
                state.setRemoteFullscreen(false);
              }
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: true,
          child: Obx(() {
            final directMetalActive = SolunarDirectMetalBridge.active.value;
            final transparentForDirectMetal = hideChrome && directMetalActive;
            return Scaffold(
            backgroundColor:
                transparentForDirectMetal ? Colors.transparent : c.bgWindow,
            body: Stack(
              children: [
                Column(
                  children: [
                    if (!hideChrome)
                      SolunarTitlebar(
                        state: state,
                        onShowIncomingDemo: () =>
                            showIncomingModal(context, state),
                        onOpenUpdate: () => showUpdateModal(context, state),
                      ),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!hideSidebar)
                            SolunarSidebar(
                              state: state,
                              onOpenSetPassword: () =>
                                  showSetPasswordModal(context, state),
                            ),
                          Expanded(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Offstage(
                                  offstage: hasSessionView,
                                  child: switch (state.currentView) {
                                    AppView.home => HomeView(
                                        state: state,
                                        onOpenConnect: () =>
                                            showConnectModal(context, state),
                                        onOpenAuth: (id) =>
                                            showAuthModal(context, state, id),
                                      ),
                                    AppView.remote => RemoteView(state: state),
                                    AppView.terminal =>
                                      TerminalView(state: state),
                                    AppView.files => FilesView(state: state),
                                    AppView.settings => SettingsView(
                                        state: state,
                                        onOpenSetPassword: () =>
                                            showSetPasswordModal(
                                                context, state),
                                      ),
                                  },
                                ),
                                if (state.isLiveBackend &&
                                    state.openSessions.isNotEmpty)
                                  Offstage(
                                    offstage: !hasSessionView,
                                    child: SolunarEmbeddedSessionHost(
                                        state: state),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),

                // Floating Toast Feedback
                Positioned(
                  bottom: 20,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    child: Center(
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 180),
                        opacity: state.toastMessage != null ? 1.0 : 0.0,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: c.bgGlass,
                            borderRadius: BorderRadius.circular(99),
                            border: Border.all(color: c.borderDefault),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.4),
                                blurRadius: 20,
                                offset: const Offset(0, 8),
                              )
                            ],
                          ),
                          child: Text(
                            state.toastMessage ?? '',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
          }),
        ),
      ),
    );
  }
}
