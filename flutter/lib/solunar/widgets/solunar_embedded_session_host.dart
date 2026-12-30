import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desktop/pages/file_manager_page.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/pages/terminal_connection_manager.dart';
import 'package:flutter_hbb/desktop/pages/terminal_page.dart';
import 'package:flutter_hbb/desktop/pages/view_camera_page.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:xterm/xterm.dart' as xterm;
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../views/files_view.dart';
import '../views/terminal_view.dart';
import 'common_widgets.dart';
import 'solunar_terminal_themes.dart';

/// Custom [DesktopTabController] bridging RustDesk's embedded session pages
/// (`RemotePage`, `FileManagerPage`, `TerminalPage`, `ViewCameraPage`) into
/// SolunarDesk's single-window unified top-tab architecture.
///
/// Crucially, closing a session (via toolbar "Disconnect", connecting cancel,
/// or error dialog) closes ONLY that tab in [SolunarAppState] and NEVER closes
/// the main application window.
class _SolunarEmbeddedTabController extends DesktopTabController {
  _SolunarEmbeddedTabController(this.appState)
      : super(tabType: DesktopTabType.remoteScreen) {
    onRemoved = (_, key) => _closeMatchingKey(key);
    onCloseWindow = () async {
      final active = appState.activeSessionKey;
      if (active != null) {
        appState.closeEmbeddedSession(active);
      }
    };
    onOpenModeTab = (peerId, mode) {
      String? password;
      for (final s in appState.openSessions) {
        if (s.peerId == peerId &&
            s.password != null &&
            s.password!.isNotEmpty) {
          password = s.password;
          break;
        }
      }
      if (appState.isRemoteFullscreen) {
        appState.setRemoteFullscreen(false, notifyToast: false);
      }
      appState.openEmbeddedSession(
        peerId: peerId,
        mode: mode,
        password: password,
      );
    };
  }

  final SolunarAppState appState;
  List<String> _lastKeys = const [];
  int _lastSelected = -1;

  void _closeMatchingKey(String? key) {
    if (key == null || key.isEmpty) {
      final active = appState.activeSessionKey;
      if (active != null) {
        appState.closeEmbeddedSession(active);
      }
      return;
    }
    // 1. Exact tab key match (e.g. TerminalPage passes widget.tabKey).
    for (final s in appState.openSessions) {
      if (s.key == key) {
        appState.closeEmbeddedSession(s.key);
        return;
      }
    }
    // 2. Active tab matches bare peerId (e.g. RemoteToolbar Disconnect passes widget.id).
    final active = appState.activeSession;
    if (active != null && active.peerId == key) {
      if (active.mode == 'control') {
        appState.closeAllControlTabsForPeer(key);
      } else {
        appState.closeEmbeddedSession(active.key);
      }
      return;
    }
    // 3. Fallback: prefer closing control/camera tab for that peerId, else any.
    SolunarSessionTab? fallback;
    for (final s in appState.openSessions) {
      if (s.peerId == key) {
        if (s.mode == 'control') {
          appState.closeAllControlTabsForPeer(key);
          return;
        }
        if (s.mode == 'camera') {
          appState.closeEmbeddedSession(s.key);
          return;
        }
        fallback ??= s;
      }
    }
    if (fallback != null) {
      appState.closeEmbeddedSession(fallback.key);
    }
  }

  @override
  void closeBy(String? key) {
    _closeMatchingKey(key);
  }

  /// Keeps RustDesk's tab state (keys + selected index) aligned with
  /// [SolunarAppState] so macOS/Windows input focus hooks and Terminal focus
  /// management activate ONLY when their respective tab is selected.
  void syncFromAppState() {
    final sessions = appState.openSessions;
    final nextKeys = sessions
        .map((s) => (s.mode == 'control' || s.mode == 'camera')
            ? s.peerId
            : s.key)
        .toList(growable: false);
    final activeKey = appState.activeSessionKey;
    final nextSelected = activeKey == null
        ? -1
        : sessions.indexWhere((s) => s.key == activeKey);

    bool changed = nextSelected != _lastSelected ||
        nextKeys.length != _lastKeys.length;
    if (!changed) {
      for (int i = 0; i < nextKeys.length; i++) {
        if (nextKeys[i] != _lastKeys[i]) {
          changed = true;
          break;
        }
      }
    }
    if (!changed) return;

    _lastKeys = nextKeys;
    _lastSelected = nextSelected;

    state.update((val) {
      if (val == null) return;
      val.tabs
        ..clear()
        ..addAll([
          for (int i = 0; i < sessions.length; i++)
            TabInfo(
              key: nextKeys[i],
              label: sessions[i].peerName,
              page: const SizedBox.shrink(),
            ),
        ]);
      val.selected = nextSelected;
    });
  }
}

/// Hosts all live embedded sessions (`RemotePage`, `FileManagerPage`,
/// `TerminalPage`, `ViewCameraPage`) inside an [IndexedStack] so switching
/// between tabs or back to Console/Settings keeps every session alive without
/// disconnecting.
class SolunarEmbeddedSessionHost extends StatefulWidget {
  const SolunarEmbeddedSessionHost({
    super.key,
    required this.state,
  });

  final SolunarAppState state;

  @override
  State<SolunarEmbeddedSessionHost> createState() =>
      _SolunarEmbeddedSessionHostState();
}

class _SolunarEmbeddedSessionHostState
    extends State<SolunarEmbeddedSessionHost> {
  late final _SolunarEmbeddedTabController _tabController;
  final Map<String, ToolbarState> _toolbarStates = {};
  final Map<String, Widget> _cachedTabWidgets = {};
  final Map<String, SolunarSessionTab> _cachedTabMeta = {};
  StreamSubscription<bool>? _fullscreenSub;

  /// All display-split control tabs for the same peer share ONE mounted
  /// `RemotePage` / `FFI` instance so switching display tabs in windowed mode
  /// is instant (0ms) with zero reconnect and zero `Get.put<FFI>` collision.
  String _widgetKeyFor(SolunarSessionTab tab) =>
      tab.mode == 'control' ? 'control_${tab.peerId}' : tab.key;

  @override
  void initState() {
    super.initState();
    _tabController = _SolunarEmbeddedTabController(widget.state);
    if (Get.isRegistered<DesktopTabController>()) {
      Get.delete<DesktopTabController>(force: true);
    }
    Get.put<DesktopTabController>(_tabController);
    widget.state.addListener(_onAppStateChanged);
    for (final s in widget.state.openSessions) {
      _cachedTabMeta[_widgetKeyFor(s)] = s;
    }
    _tabController.syncFromAppState();
    _fullscreenSub = stateGlobal.fullscreen.listen((isFs) {
      widget.state.setRemoteFullscreen(isFs, notifyToast: false);
    });
  }

  @override
  void dispose() {
    widget.state.removeListener(_onAppStateChanged);
    _fullscreenSub?.cancel();
    if (Get.isRegistered<DesktopTabController>() &&
        identical(Get.find<DesktopTabController>(), _tabController)) {
      Get.delete<DesktopTabController>(force: true);
    }
    super.dispose();
  }

  void _onAppStateChanged() {
    final openKeys = widget.state.openSessions.map(_widgetKeyFor).toSet();
    final prevLen = _cachedTabWidgets.length;
    final removedKeys =
        _cachedTabWidgets.keys.where((k) => !openKeys.contains(k)).toList();
    _toolbarStates.removeWhere((k, _) => !openKeys.contains(k));
    _cachedTabWidgets.removeWhere((k, _) => !openKeys.contains(k));
    for (final k in removedKeys) {
      final meta = _cachedTabMeta.remove(k);
      if (meta != null && meta.mode == 'terminal') {
        final stillHasTerminal = widget.state.openSessions
            .any((s) => s.mode == 'terminal' && s.peerId == meta.peerId);
        if (!stillHasTerminal) {
          TerminalConnectionManager.forceCloseConnection(meta.peerId);
        }
      }
    }
    for (final s in widget.state.openSessions) {
      _cachedTabMeta[_widgetKeyFor(s)] = s;
    }
    if (_cachedTabWidgets.length < prevLen) {
      RemoteToolbar.resetOpenMenuCount();
    }
    _tabController.syncFromAppState();
    if (stateGlobal.fullscreen.value != widget.state.isRemoteFullscreen) {
      stateGlobal.setFullscreen(widget.state.isRemoteFullscreen,
          procWnd: false);
    }
  }

  ToolbarState _toolbarStateFor(String tabKey) {
    return _toolbarStates.putIfAbsent(tabKey, () => ToolbarState());
  }

  @override
  Widget build(BuildContext context) {
    final sessions = widget.state.openSessions;
    if (sessions.isEmpty) {
      return const SizedBox.shrink();
    }
    final uniqueTabs = <SolunarSessionTab>[];
    final seenWidgetKeys = <String>{};
    for (final tab in sessions) {
      final wk = _widgetKeyFor(tab);
      if (seenWidgetKeys.add(wk)) {
        uniqueTabs.add(tab);
      }
    }
    final activeSession = widget.state.activeSession;
    final activeWidgetKey =
        activeSession == null ? null : _widgetKeyFor(activeSession);
    final rawIdx = activeWidgetKey == null
        ? 0
        : uniqueTabs.indexWhere((s) => _widgetKeyFor(s) == activeWidgetKey);
    final activeIndex = rawIdx < 0 ? 0 : rawIdx;

    return IndexedStack(
      index: activeIndex,
      children: [
        for (final tab in uniqueTabs)
          KeyedSubtree(
            key: ValueKey('solunar_embedded_${_widgetKeyFor(tab)}'),
            child: _cachedTabWidgets.putIfAbsent(
              _widgetKeyFor(tab),
              () => _buildSessionTab(context, tab),
            ),
          ),
      ],
    );
  }

  Widget _buildSessionTab(BuildContext context, SolunarSessionTab tab) {
    switch (tab.mode) {
      case 'file':
        return _SolunarEmbeddedChromeWrapper(
          state: widget.state,
          tab: tab,
          title: '${st('文件传输')} · ${tab.peerName}',
          subtitle: '${st('目标 ID')} ${tab.peerId}',
          secondaryActionLabel: st('远程终端'),
          secondaryActionIcon: Icons.terminal_rounded,
          onSecondaryAction: () => widget.state.openEmbeddedSession(
            peerId: tab.peerId,
            mode: 'terminal',
            password: tab.password,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: FileManagerPage(
              key: ValueKey(tab.key),
              id: tab.peerId,
              password: tab.password,
              isSharedPassword: false,
              tabController: _tabController,
            ),
          ),
        );
      case 'terminal':
        return _SolunarEmbeddedTerminalPanel(
          state: widget.state,
          tab: tab,
          tabController: _tabController,
        );
      case 'ssh_terminal':
        return TerminalView(
          key: ValueKey(tab.key),
          state: widget.state,
          initialConnection: tab.sshConnection,
          onRequestClose: () => widget.state.closeEmbeddedSession(tab.key),
        );
      case 'sftp':
        return FilesView(
          key: ValueKey(tab.key),
          state: widget.state,
          initialConnection: tab.sshConnection,
          onRequestClose: () => widget.state.closeEmbeddedSession(tab.key),
        );
      case 'camera':
        return ViewCameraPage(
          key: ValueKey(tab.key),
          id: tab.peerId,
          password: tab.password,
          toolbarState: _toolbarStateFor(tab.key),
          tabController: _tabController,
          isSharedPassword: false,
        );
      default:
        final wk = _widgetKeyFor(tab);
        return RemotePage(
          key: ValueKey(wk),
          id: tab.peerId,
          password: tab.password,
          toolbarState: _toolbarStateFor(wk),
          tabController: _tabController,
          isSharedPassword: false,
        );
    }
  }
}

/// Solunar dark-glass header wrapper for embedded File Transfer & Remote
/// Terminal tabs, matching the SolunarDesk desktop design language.
class _SolunarEmbeddedChromeWrapper extends StatelessWidget {
  const _SolunarEmbeddedChromeWrapper({
    required this.state,
    required this.tab,
    required this.title,
    required this.subtitle,
    required this.secondaryActionLabel,
    required this.secondaryActionIcon,
    required this.onSecondaryAction,
    required this.child,
  });

  final SolunarAppState state;
  final SolunarSessionTab tab;
  final String title;
  final String subtitle;
  final String secondaryActionLabel;
  final IconData secondaryActionIcon;
  final VoidCallback onSecondaryAction;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      color: c.bgWindow,
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
            decoration: BoxDecoration(
              color: c.bgWindow,
              border: Border(bottom: BorderSide(color: c.borderSubtle)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.2,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: c.statusOnline.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(99),
                              border: Border.all(
                                color: c.statusOnline.withValues(alpha: 0.28),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 5,
                                  height: 5,
                                  decoration: BoxDecoration(
                                    color: c.statusOnline,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  st('已连接'),
                                  style: TextStyle(
                                    fontFamily: SolunarTheme.monoFont,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.statusOnline,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 11.5,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                SolunarButton(
                  label: secondaryActionLabel,
                  icon: secondaryActionIcon,
                  small: true,
                  variant: SolunarButtonVariant.secondary,
                  onPressed: onSecondaryAction,
                ),
                const SizedBox(width: 8),
                SolunarButton(
                  label: st('切回远程桌面'),
                  small: true,
                  variant: SolunarButtonVariant.primary,
                  onPressed: () => state.openEmbeddedSession(
                    peerId: tab.peerId,
                    mode: 'control',
                    password: tab.password,
                  ),
                ),
                const SizedBox(width: 6),
                SolunarIconButton(
                  icon: state.isRemoteFullscreen
                      ? Icons.fullscreen_exit_rounded
                      : Icons.fullscreen_rounded,
                  tooltip: state.isRemoteFullscreen ? st('退出全屏') : st('全屏'),
                  onPressed: state.toggleRemoteFullscreen,
                ),
              ],
            ),
          ),
          Expanded(
            child: ClipRect(
              child: child,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmbeddedFindIntent extends Intent {
  const _EmbeddedFindIntent();
}

class _EmbeddedClearIntent extends Intent {
  const _EmbeddedClearIntent();
}

class _EmbeddedZoomInIntent extends Intent {
  const _EmbeddedZoomInIntent();
}

class _EmbeddedZoomOutIntent extends Intent {
  const _EmbeddedZoomOutIntent();
}

/// Full Remote Terminal workspace unified with the modern SSH `TerminalView`
/// design (4 TrueColor themes, font zoom, `Cmd/Ctrl+F` buffer search, Split
/// Pane, vertical bar cursor), hosting multiple real [TerminalPage] shells
/// multiplexed over the same peer connection.
class _SolunarEmbeddedTerminalPanel extends StatefulWidget {
  const _SolunarEmbeddedTerminalPanel({
    required this.state,
    required this.tab,
    required this.tabController,
  });

  final SolunarAppState state;
  final SolunarSessionTab tab;
  final DesktopTabController tabController;

  @override
  State<_SolunarEmbeddedTerminalPanel> createState() =>
      _SolunarEmbeddedTerminalPanelState();
}

class _SolunarEmbeddedTerminalPanelState
    extends State<_SolunarEmbeddedTerminalPanel> {
  late final List<int> _shellIds = [widget.tab.terminalId];
  late int _activeShellId = widget.tab.terminalId;
  late int _nextShellId = widget.tab.terminalId + 1;
  final Map<int, TerminalPage> _pages = {};
  final Map<int, bool> _shellOpened = {};

  // Modern terminal UX state unified with SSH `TerminalView`.
  String _themeId = SolunarTerminalThemes.lunarId;
  double _fontSize = 13.5;
  bool _splitPane = false;
  int? _secondaryShellId;
  bool _showSearch = false;
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  static String _formatPeerId(String raw) {
    final digits = raw.replaceAll(RegExp(r'\s+'), '');
    if (digits.length == 9 && RegExp(r'^\d{9}$').hasMatch(digits)) {
      return '${digits.substring(0, 3)} ${digits.substring(3, 6)} ${digits.substring(6, 9)}';
    }
    return raw;
  }

  TerminalPage _buildPage(int shellId, SolunarTerminalThemePreset preset) {
    final page = TerminalPage(
      key: ValueKey('${widget.tab.peerId}_shell_$shellId'),
      id: widget.tab.peerId,
      password: widget.tab.password,
      tabController: widget.tabController,
      isSharedPassword: false,
      terminalId: shellId,
      tabKey: widget.tab.key,
      theme: preset.theme,
      fontSize: _fontSize,
      cursorType: xterm.TerminalCursorType.block,
      onOpenedChanged: (opened) {
        if (!mounted) return;
        if (_shellOpened[shellId] != opened) {
          setState(() => _shellOpened[shellId] = opened);
        }
      },
    );
    _pages[shellId] = page;
    return page;
  }

  void _addShell() {
    setState(() {
      final id = _nextShellId++;
      _shellIds.add(id);
      _activeShellId = id;
    });
  }

  void _toggleSplitPane() {
    if (_splitPane) {
      setState(() {
        _splitPane = false;
        _secondaryShellId = null;
      });
      return;
    }
    if (_shellIds.length < 2) {
      final prevId = _activeShellId;
      final id = _nextShellId++;
      setState(() {
        _shellIds.add(id);
        _splitPane = true;
        _activeShellId = prevId;
        _secondaryShellId = id;
      });
    } else {
      final other = _shellIds.firstWhere(
        (id) => id != _activeShellId,
        orElse: () => _shellIds.first,
      );
      setState(() {
        _splitPane = true;
        _secondaryShellId = other;
      });
    }
  }

  void _closeShell(int shellId) {
    if (_shellIds.length <= 1) return;
    setState(() {
      final idx = _shellIds.indexOf(shellId);
      _shellIds.remove(shellId);
      _pages.remove(shellId);
      _shellOpened.remove(shellId);
      if (_activeShellId == shellId) {
        _activeShellId = _shellIds[(idx - 1).clamp(0, _shellIds.length - 1)];
      }
      if (_shellIds.length < 2 || _secondaryShellId == shellId) {
        _splitPane = false;
        _secondaryShellId = null;
      }
    });
  }

  void _openSearch() {
    setState(() => _showSearch = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _runSearch(String query) {
    final page = _activePage;
    if (page == null) return;
    if (query.trim().isEmpty) {
      page.clearSelection();
      return;
    }
    page.findInBuffer(query);
  }

  void _adjustFontSize(double delta) {
    setState(() {
      _fontSize = (_fontSize + delta).clamp(11.0, 20.0);
    });
  }

  TerminalPage? get _activePage => _pages[_activeShellId];
  bool get _isActiveShellOpened => _shellOpened[_activeShellId] ?? false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final preset = SolunarTerminalThemes.byId(_themeId);
    final activeIdx =
        _shellIds.indexOf(_activeShellId).clamp(0, _shellIds.length - 1);
    final isConnected = _isActiveShellOpened;
    final formattedId = _formatPeerId(widget.tab.peerId);
    final secondaryId = (_splitPane &&
            _secondaryShellId != null &&
            _shellIds.contains(_secondaryShellId))
        ? _secondaryShellId
        : null;

    final isMac = Platform.isMacOS;
    final shortcuts = isMac
        ? const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.keyF, meta: true):
                _EmbeddedFindIntent(),
            SingleActivator(LogicalKeyboardKey.keyK, meta: true):
                _EmbeddedClearIntent(),
            SingleActivator(LogicalKeyboardKey.equal, meta: true):
                _EmbeddedZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.numpadAdd, meta: true):
                _EmbeddedZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.minus, meta: true):
                _EmbeddedZoomOutIntent(),
            SingleActivator(LogicalKeyboardKey.numpadSubtract, meta: true):
                _EmbeddedZoomOutIntent(),
          }
        : const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.keyF, control: true, shift: true):
                _EmbeddedFindIntent(),
            SingleActivator(LogicalKeyboardKey.keyK, control: true, shift: true):
                _EmbeddedClearIntent(),
            SingleActivator(LogicalKeyboardKey.equal, control: true):
                _EmbeddedZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.numpadAdd, control: true):
                _EmbeddedZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.minus, control: true):
                _EmbeddedZoomOutIntent(),
            SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true):
                _EmbeddedZoomOutIntent(),
          };

    return Shortcuts(
      shortcuts: shortcuts,
      child: Actions(
        actions: {
          _EmbeddedFindIntent: CallbackAction<_EmbeddedFindIntent>(
            onInvoke: (_) {
              _openSearch();
              return null;
            },
          ),
          _EmbeddedClearIntent: CallbackAction<_EmbeddedClearIntent>(
            onInvoke: (_) {
              _activePage?.clearScreen();
              return null;
            },
          ),
          _EmbeddedZoomInIntent: CallbackAction<_EmbeddedZoomInIntent>(
            onInvoke: (_) {
              _adjustFontSize(1);
              return null;
            },
          ),
          _EmbeddedZoomOutIntent: CallbackAction<_EmbeddedZoomOutIntent>(
            onInvoke: (_) {
              _adjustFontSize(-1);
              return null;
            },
          ),
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 18, 24, 18),
          child: Column(
            children: [
              // Workspace header unified with SSH TerminalView
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                '${st('远程终端')} · ${widget.tab.peerName}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: SolunarTheme.monoFont,
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            PillTag(
                              label: isConnected
                                  ? '● ${st('已连接')}'
                                  : '● ${st('连接中')}',
                              online: isConnected,
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: c.accentPrimarySoft,
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(color: c.borderAccent),
                              ),
                              child: Text(
                                formattedId,
                                style: TextStyle(
                                  fontFamily: SolunarTheme.monoFont,
                                  fontSize: 10.5,
                                  color: c.accentPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SolunarButton(
                    label: st('文件传输'),
                    small: true,
                    onPressed: () => widget.state.openEmbeddedSession(
                      peerId: widget.tab.peerId,
                      mode: 'file',
                      password: widget.tab.password,
                    ),
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: st('切回远程桌面'),
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: () => widget.state.openEmbeddedSession(
                      peerId: widget.tab.peerId,
                      mode: 'control',
                      password: widget.tab.password,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // Modern themed terminal card
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: preset.surfaceColor,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: preset.borderColor),
                    boxShadow: [
                      BoxShadow(
                        color: preset.isDark
                            ? const Color(0x70000000)
                            : const Color(0x140F172A),
                        blurRadius: 22,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      // Modern multi-tab & tool chrome bar
                      Container(
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: preset.chromeColor,
                          border: Border(
                            bottom: BorderSide(color: preset.borderColor),
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: [
                                    for (int i = 0; i < _shellIds.length; i++) ...[
                                      _TermShellTab(
                                        label: 'Shell ${i + 1}',
                                        active:
                                            _shellIds[i] == _activeShellId ||
                                                (_splitPane &&
                                                    _shellIds[i] ==
                                                        secondaryId),
                                        connected:
                                            _shellOpened[_shellIds[i]] ?? false,
                                        closable: _shellIds.length > 1,
                                        preset: preset,
                                        onSelect: () => setState(() =>
                                            _activeShellId = _shellIds[i]),
                                        onClose: () =>
                                            _closeShell(_shellIds[i]),
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    IconButton(
                                      icon: Icon(
                                        Icons.add_rounded,
                                        size: 16,
                                        color: preset.mutedColor,
                                      ),
                                      tooltip: st('新建终端'),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 26,
                                        minHeight: 26,
                                      ),
                                      onPressed: _addShell,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            // Theme selector
                            PopupMenuButton<String>(
                              tooltip: st('终端配色'),
                              onSelected: (id) =>
                                  setState(() => _themeId = id),
                              itemBuilder: (_) => [
                                for (final p in SolunarTerminalThemes.presets)
                                  PopupMenuItem(
                                    value: p.id,
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 12,
                                          height: 12,
                                          decoration: BoxDecoration(
                                            color: p.surfaceColor,
                                            borderRadius:
                                                BorderRadius.circular(3),
                                            border: Border.all(
                                              color: p.borderColor,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          p.label,
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 6),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.palette_outlined,
                                      size: 14,
                                      color: preset.mutedColor,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      preset.label.replaceFirst('Solunar ', ''),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: preset.mutedColor,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            _TermToolButton(
                              label: 'A-',
                              preset: preset,
                              onTap: () => _adjustFontSize(-1),
                            ),
                            _TermToolButton(
                              label: 'A+',
                              preset: preset,
                              onTap: () => _adjustFontSize(1),
                            ),
                            _TermChromeIconButton(
                              icon: Icons.vertical_split_rounded,
                              tooltip:
                                  _splitPane ? st('关闭分屏') : st('左右分屏'),
                              active: _splitPane,
                              preset: preset,
                              onTap: _toggleSplitPane,
                            ),
                            _TermChromeIconButton(
                              icon: Icons.search_rounded,
                              tooltip: isMac
                                  ? st('搜索 (⌘F)')
                                  : st('搜索 (Ctrl+Shift+F)'),
                              active: _showSearch,
                              preset: preset,
                              onTap: () => _showSearch
                                  ? setState(() => _showSearch = false)
                                  : _openSearch(),
                            ),
                            Tooltip(
                              message: isMac
                                  ? st('清屏 (⌘K)')
                                  : st('清屏 (Ctrl+Shift+K)'),
                              child: _TermToolButton(
                                label: st('清屏'),
                                preset: preset,
                                onTap: () => _activePage?.clearScreen(),
                              ),
                            ),
                            _TermToolButton(
                              label: st('复制'),
                              preset: preset,
                              onTap: () => _activePage?.copySelection(),
                            ),
                            _TermToolButton(
                              label: st('粘贴'),
                              preset: preset,
                              onTap: () => _activePage?.pasteClipboard(),
                            ),
                            _TermToolButton(
                              label: st('重连'),
                              preset: preset,
                              onTap: () => _activePage?.reconnect(),
                            ),
                          ],
                        ),
                      ),
                      if (_showSearch)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: preset.chromeColor,
                            border: Border(
                              bottom: BorderSide(color: preset.borderColor),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.search_rounded,
                                size: 14,
                                color: preset.mutedColor,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: TextField(
                                  controller: _searchCtrl,
                                  focusNode: _searchFocus,
                                  onChanged: _runSearch,
                                  onSubmitted: _runSearch,
                                  style: TextStyle(
                                    fontFamily: SolunarTheme.monoFont,
                                    fontSize: 12,
                                    color: preset.textColor,
                                  ),
                                  decoration: InputDecoration(
                                    isDense: true,
                                    border: InputBorder.none,
                                    hintText: st('在当前终端缓冲区中搜索...'),
                                    hintStyle: TextStyle(
                                      fontSize: 12,
                                      color: preset.mutedColor,
                                    ),
                                  ),
                                ),
                              ),
                              IconButton(
                                icon: Icon(
                                  Icons.close_rounded,
                                  size: 15,
                                  color: preset.mutedColor,
                                ),
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 24,
                                  minHeight: 24,
                                ),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  _activePage?.clearSelection();
                                  setState(() => _showSearch = false);
                                },
                              ),
                            ],
                          ),
                        ),
                      // Active PTY shells (single or side-by-side split pane)
                      Expanded(
                        child: secondaryId != null
                            ? Row(
                                children: [
                                  Expanded(
                                    child: Container(
                                      color: preset.surfaceColor,
                                      child: _buildPage(_activeShellId, preset),
                                    ),
                                  ),
                                  Container(
                                    width: 1,
                                    color: preset.borderColor,
                                  ),
                                  Expanded(
                                    child: Container(
                                      color: preset.surfaceColor,
                                      child: _buildPage(secondaryId, preset),
                                    ),
                                  ),
                                ],
                              )
                            : IndexedStack(
                                index: activeIdx,
                                children: [
                                  for (final shellId in _shellIds)
                                    _buildPage(shellId, preset),
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TermShellTab extends StatelessWidget {
  const _TermShellTab({
    required this.label,
    required this.active,
    required this.connected,
    required this.closable,
    required this.preset,
    required this.onSelect,
    required this.onClose,
  });

  final String label;
  final bool active;
  final bool connected;
  final bool closable;
  final SolunarTerminalThemePreset preset;
  final VoidCallback onSelect;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onSelect,
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: active ? preset.surfaceColor : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            border: active ? Border.all(color: preset.borderColor) : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (active) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: connected
                        ? const Color(0xFF34D399)
                        : const Color(0xFFF5B963),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontFamily: SolunarTheme.monoFont,
                  fontSize: 11.5,
                  color: active ? preset.textColor : preset.mutedColor,
                ),
              ),
              if (closable) ...[
                const SizedBox(width: 6),
                GestureDetector(
                  onTap: onClose,
                  child: Icon(
                    Icons.close_rounded,
                    size: 12,
                    color: preset.mutedColor,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TermToolButton extends StatelessWidget {
  const _TermToolButton({
    required this.label,
    required this.preset,
    required this.onTap,
  });

  final String label;
  final SolunarTerminalThemePreset preset;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 7),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: preset.mutedColor,
            ),
          ),
        ),
      ),
    );
  }
}

class _TermChromeIconButton extends StatelessWidget {
  const _TermChromeIconButton({
    required this.icon,
    required this.tooltip,
    required this.active,
    required this.preset,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool active;
  final SolunarTerminalThemePreset preset;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: 26,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? preset.surfaceColor : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Icon(
              icon,
              size: 14,
              color: active ? preset.textColor : preset.mutedColor,
            ),
          ),
        ),
      ),
    );
  }
}
