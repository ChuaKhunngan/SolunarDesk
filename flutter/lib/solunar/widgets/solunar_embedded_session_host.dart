import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/pages/file_manager_page.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/pages/terminal_connection_manager.dart';
import 'package:flutter_hbb/desktop/pages/terminal_page.dart';
import 'package:flutter_hbb/desktop/pages/view_camera_page.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import 'common_widgets.dart';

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
                              color: c.statusOnline.withOpacity(0.14),
                              borderRadius: BorderRadius.circular(99),
                              border: Border.all(
                                color: c.statusOnline.withOpacity(0.28),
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

/// Full Remote Terminal workspace matching the SolunarUI design mockup
/// (`.term-wrap` + `.workspace-header` + `.term-box`), hosting multiple real
/// [TerminalPage] shells multiplexed over the same peer connection.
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

  static String _formatPeerId(String raw) {
    final digits = raw.replaceAll(RegExp(r'\s+'), '');
    if (digits.length == 9 && RegExp(r'^\d{9}$').hasMatch(digits)) {
      return '${digits.substring(0, 3)} ${digits.substring(3, 6)} ${digits.substring(6, 9)}';
    }
    return raw;
  }

  TerminalPage _pageFor(int shellId) {
    return _pages.putIfAbsent(
      shellId,
      () => TerminalPage(
        key: ValueKey('${widget.tab.peerId}_shell_$shellId'),
        id: widget.tab.peerId,
        password: widget.tab.password,
        tabController: widget.tabController,
        isSharedPassword: false,
        terminalId: shellId,
        tabKey: widget.tab.key,
        onOpenedChanged: (opened) {
          if (!mounted) return;
          if (_shellOpened[shellId] != opened) {
            setState(() => _shellOpened[shellId] = opened);
          }
        },
      ),
    );
  }

  void _addShell() {
    setState(() {
      final id = _nextShellId++;
      _shellIds.add(id);
      _activeShellId = id;
    });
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
    });
  }

  TerminalPage? get _activePage => _pages[_activeShellId];
  bool get _isActiveShellOpened => _shellOpened[_activeShellId] ?? false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final activeIdx =
        _shellIds.indexOf(_activeShellId).clamp(0, _shellIds.length - 1);
    final isConnected = _isActiveShellOpened;
    final formattedId = _formatPeerId(widget.tab.peerId);

    return Container(
      color: c.bgWindow,
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
      child: Column(
        children: [
          // Workspace header matching SolunarUI `.workspace-header`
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
                              fontSize: 19,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.35,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: isConnected
                                ? c.statusOnlineSoft
                                : c.accentSolarSoft,
                            borderRadius: BorderRadius.circular(99),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: isConnected
                                      ? c.statusOnline
                                      : c.accentSolar,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                isConnected ? st('已连接') : st('连接中'),
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: isConnected
                                      ? c.statusOnline
                                      : c.accentSolar,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text.rich(
                      TextSpan(
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textTertiary,
                        ),
                        children: [
                          TextSpan(text: '${st('目标 ID')}：'),
                          TextSpan(
                            text: formattedId,
                            style: TextStyle(
                              fontFamily: SolunarTheme.monoFont,
                              color: c.textSecondary,
                            ),
                          ),
                          TextSpan(
                            text:
                                ' · ${st('无需开启 SSH，直接通过端到端加密通道交互 Shell')}',
                          ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              SolunarButton(
                label: '文件传输',
                small: true,
                variant: SolunarButtonVariant.secondary,
                onPressed: () => widget.state.openEmbeddedSession(
                  peerId: widget.tab.peerId,
                  mode: 'file',
                  password: widget.tab.password,
                ),
              ),
              const SizedBox(width: 8),
              SolunarButton(
                label: '切回远程桌面',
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
          const SizedBox(height: 14),
          // Terminal card matching SolunarUI `.term-box`
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF090C12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.borderDefault),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  // Multi-terminal tab bar matching `.term-tabs-bar`
                  Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF10141F),
                      border: Border(
                        bottom: BorderSide(
                          color: Colors.white.withOpacity(0.06),
                        ),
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
                                    active: _shellIds[i] == _activeShellId,
                                    connected:
                                        _shellOpened[_shellIds[i]] ?? false,
                                    closable: _shellIds.length > 1,
                                    onSelect: () => setState(
                                        () => _activeShellId = _shellIds[i]),
                                    onClose: () => _closeShell(_shellIds[i]),
                                  ),
                                  const SizedBox(width: 4),
                                ],
                                _TermAddTabButton(
                                  tooltip: st('新建终端'),
                                  onTap: _addShell,
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        _TermToolButton(
                          label: st('清屏'),
                          onTap: () => _activePage?.clearScreen(),
                        ),
                        const SizedBox(width: 4),
                        _TermToolButton(
                          label: st('复制'),
                          onTap: () => _activePage?.copySelection(),
                        ),
                        const SizedBox(width: 4),
                        _TermToolButton(
                          label: st('粘贴'),
                          onTap: () => _activePage?.pasteClipboard(),
                        ),
                        const SizedBox(width: 4),
                        _TermToolButton(
                          label: st('重连'),
                          onTap: () => _activePage?.reconnect(),
                        ),
                      ],
                    ),
                  ),
                  // Active PTY shells kept alive via IndexedStack
                  Expanded(
                    child: IndexedStack(
                      index: activeIdx,
                      children: [
                        for (final shellId in _shellIds) _pageFor(shellId),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TermShellTab extends StatefulWidget {
  const _TermShellTab({
    required this.label,
    required this.active,
    required this.connected,
    required this.closable,
    required this.onSelect,
    required this.onClose,
  });

  final String label;
  final bool active;
  final bool connected;
  final bool closable;
  final VoidCallback onSelect;
  final VoidCallback onClose;

  @override
  State<_TermShellTab> createState() => _TermShellTabState();
}

class _TermShellTabState extends State<_TermShellTab> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.active
        ? const Color(0xFF1A2133)
        : (_hovered ? Colors.white.withOpacity(0.06) : Colors.transparent);
    final fg = widget.active
        ? const Color(0xFFEEF1F8)
        : (_hovered ? const Color(0xFFD5DDF0) : const Color(0xFF8C96AC));

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onSelect,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.active) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: widget.connected
                        ? const Color(0xFF34D399)
                        : const Color(0xFFF5B963),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                widget.label,
                style: TextStyle(
                  fontFamily: SolunarTheme.monoFont,
                  fontSize: 11.5,
                  fontWeight: widget.active ? FontWeight.w500 : FontWeight.w400,
                  color: fg,
                ),
              ),
              if (widget.closable) ...[
                const SizedBox(width: 6),
                GestureDetector(
                  onTap: widget.onClose,
                  child: Icon(
                    Icons.close_rounded,
                    size: 12,
                    color: widget.active || _hovered
                        ? const Color(0xFF8C96AC)
                        : const Color(0xFF616B82),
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

class _TermAddTabButton extends StatefulWidget {
  const _TermAddTabButton({required this.tooltip, required this.onTap});

  final String tooltip;
  final VoidCallback onTap;

  @override
  State<_TermAddTabButton> createState() => _TermAddTabButtonState();
}

class _TermAddTabButtonState extends State<_TermAddTabButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _hovered
                  ? Colors.white.withOpacity(0.08)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(
              Icons.add_rounded,
              size: 15,
              color: _hovered ? Colors.white : const Color(0xFF8C96AC),
            ),
          ),
        ),
      ),
    );
  }
}

class _TermToolButton extends StatefulWidget {
  const _TermToolButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  State<_TermToolButton> createState() => _TermToolButtonState();
}

class _TermToolButtonState extends State<_TermToolButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color:
                _hovered ? Colors.white.withOpacity(0.08) : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color:
                  _hovered ? const Color(0xFFEEF1F8) : const Color(0xFF8C96AC),
            ),
          ),
        ),
      ),
    );
  }
}
