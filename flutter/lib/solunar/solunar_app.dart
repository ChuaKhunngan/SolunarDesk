import 'dart:io' show exit;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:window_manager/window_manager.dart';
import 'backend/mock_solunar_backend.dart';
import 'backend/solunar_backend.dart';
import 'state/app_state.dart';
import 'theme/solunar_theme.dart';
import 'views/files_view.dart';
import 'views/home_view.dart';
import 'views/remote_view.dart';
import 'views/settings_view.dart';
import 'views/terminal_view.dart';
import 'widgets/modals.dart';
import 'widgets/sidebar.dart';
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
    with WindowListener {
  late final SolunarAppState _state = SolunarAppState(backend: widget.backend);

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    _state.dispose();
    super.dispose();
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
          data: SolunarTheme.build(isDark),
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
    final hideChrome =
        state.currentView == AppView.remote && state.isRemoteFullscreen;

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
              if (state.currentView == AppView.remote) {
                state.toggleRemoteFullscreen();
              }
              return null;
            },
          ),
          _ExitFullscreenIntent: CallbackAction<_ExitFullscreenIntent>(
            onInvoke: (_) {
              if (state.currentView == AppView.remote &&
                  state.isRemoteFullscreen) {
                state.setRemoteFullscreen(false);
              }
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: c.bgWindow,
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
                          if (!hideChrome)
                            SolunarSidebar(
                              state: state,
                              onOpenSetPassword: () =>
                                  showSetPasswordModal(context, state),
                            ),
                          Expanded(
                            child: switch (state.currentView) {
                              AppView.home => HomeView(
                                  state: state,
                                  onOpenConnect: () =>
                                      showConnectModal(context, state),
                                  onOpenAuth: (id) =>
                                      showAuthModal(context, state, id),
                                ),
                              AppView.remote => RemoteView(state: state),
                              AppView.terminal => TerminalView(state: state),
                              AppView.files => FilesView(state: state),
                              AppView.settings => SettingsView(
                                  state: state,
                                  onOpenSetPassword: () =>
                                      showSetPasswordModal(context, state),
                                ),
                            },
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
          ),
        ),
      ),
    );
  }
}
