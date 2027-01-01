import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/terminal_mouse_handler.dart';
import 'package:xterm/xterm.dart' as xterm;
import '../i18n/solunar_i18n.dart';
import '../services/solunar_ssh_service.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';
import '../widgets/solunar_dual_connect_panel.dart';
import '../widgets/solunar_ssh_host_key_dialog.dart';
import '../widgets/solunar_terminal_themes.dart';

class _FindInTerminalIntent extends Intent {
  const _FindInTerminalIntent();
}

class _ClearTerminalIntent extends Intent {
  const _ClearTerminalIntent();
}

class _ZoomInIntent extends Intent {
  const _ZoomInIntent();
}

class _ZoomOutIntent extends Intent {
  const _ZoomOutIntent();
}

class TerminalView extends StatefulWidget {
  const TerminalView({
    super.key,
    required this.state,
    this.initialConnection,
    this.onRequestClose,
  });

  final SolunarAppState state;

  /// When non-null, mounts directly as a persistent SSH session tab.
  final SolunarSshConnection? initialConnection;
  final VoidCallback? onRequestClose;

  @override
  State<TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<TerminalView> {
  SolunarToolTransport _transport = SolunarToolTransport.solunar;
  SolunarSshConnection? _sshConn;
  bool _sshConnecting = false;
  String? _sshError;

  final List<SolunarSshShellTab> _shells = [];
  int _activeShellIdx = 0;
  int _nextShellId = 1;

  // Modern terminal UX state
  String _themeId = SolunarTerminalThemes.lunarId;
  double _fontSize = 13.5;
  bool _splitPane = false;
  int? _secondaryShellIdx;
  bool _showSearch = false;
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    final initial = widget.initialConnection;
    if (initial != null) {
      _sshConn = initial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _shells.isEmpty) {
          _addShellTab();
        }
      });
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _teardownSsh(notify: false);
    super.dispose();
  }

  Future<void> _connectSsh(SshConnectionProfile profile) async {
    setState(() {
      _sshConnecting = true;
      _sshError = null;
    });
    try {
      final conn = await SolunarSshClientFactory.connect(
        profile,
        onVerifyHostKey: (prompt) => showSshHostKeyDialog(context, prompt),
      );
      if (!mounted) {
        await conn.disconnect();
        return;
      }
      final via = profile.jumpLabel != null ? ' (via ${profile.jumpLabel})' : '';
      if (widget.state.isLiveBackend && widget.initialConnection == null) {
        setState(() {
          _sshConnecting = false;
          _sshError = null;
        });
        widget.state.openSshSessionTab(
          profile: profile,
          connection: conn,
          mode: 'ssh_terminal',
        );
        widget.state.showToast(
          st('已通过 SSH 连接 {target}', {'target': '${profile.displayLabel}$via'}),
        );
        return;
      }
      _sshConn = conn;
      _shells.clear();
      _nextShellId = 1;
      _splitPane = false;
      _secondaryShellIdx = null;
      await _addShellTab();
      if (mounted) {
        setState(() {
          _sshConnecting = false;
          _activeShellIdx = 0;
        });
      }
      widget.state.showToast(
        st('已通过 SSH 连接 {target}', {'target': '${profile.displayLabel}$via'}),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sshConnecting = false;
        _sshError = e.toString();
      });
    }
  }

  Future<void> _addShellTab() async {
    final conn = _sshConn;
    if (conn == null) return;
    final id = _nextShellId++;
    final tab = SolunarSshShellTab(
      id: id,
      client: conn.client,
      label: 'SSH $id',
      onStateChanged: () {
        if (mounted) setState(() {});
      },
    );
    setState(() {
      _shells.add(tab);
      _activeShellIdx = _shells.length - 1;
    });
    await tab.start();
  }

  Future<void> _toggleSplitPane() async {
    if (_splitPane) {
      setState(() {
        _splitPane = false;
        _secondaryShellIdx = null;
      });
      return;
    }
    if (_shells.length < 2) {
      final prevIdx = _activeShellIdx;
      await _addShellTab();
      if (!mounted) return;
      setState(() {
        _splitPane = true;
        _activeShellIdx = prevIdx;
        _secondaryShellIdx = _shells.length - 1;
      });
    } else {
      final other = _activeShellIdx == 0 ? 1 : 0;
      setState(() {
        _splitPane = true;
        _secondaryShellIdx = other;
      });
    }
  }

  Future<void> _closeShellTab(int idx) async {
    if (_shells.length <= 1) return;
    final removed = _shells.removeAt(idx);
    if (_activeShellIdx >= _shells.length) {
      _activeShellIdx = _shells.length - 1;
    }
    if (_secondaryShellIdx != null) {
      if (_shells.length < 2 || _secondaryShellIdx == idx) {
        _splitPane = false;
        _secondaryShellIdx = null;
      } else if (_secondaryShellIdx! > idx) {
        _secondaryShellIdx = _secondaryShellIdx! - 1;
      }
    }
    setState(() {});
    await removed.dispose();
  }

  Future<void> _reconnectActiveShell() async {
    final conn = _sshConn;
    if (conn == null) return;
    final active = _activeShell;
    if (active != null && !conn.isClosed) {
      await active.dispose();
      await active.start();
      return;
    }
    final profile = conn.profile;
    await _teardownSsh(notify: false);
    await _connectSsh(profile);
  }

  Future<void> _teardownSsh({bool notify = true}) async {
    final oldShells = List<SolunarSshShellTab>.from(_shells);
    final oldConn = _sshConn;
    _shells.clear();
    _sshConn = null;
    _activeShellIdx = 0;
    _splitPane = false;
    _secondaryShellIdx = null;
    _showSearch = false;
    if (notify && mounted) setState(() {});
    for (final s in oldShells) {
      await s.dispose();
    }
    await oldConn?.release();
  }

  void _openSearch() {
    setState(() => _showSearch = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _runSearch(String query) {
    final shell = _activeShell;
    if (shell == null) return;
    if (query.trim().isEmpty) {
      shell.controller.clearSelection();
      return;
    }
    final lines = shell.terminal.buffer.lines;
    final needle = query.toLowerCase();
    for (int y = lines.length - 1; y >= 0; y--) {
      final rowText = lines[y].getText().toLowerCase();
      final col = rowText.indexOf(needle);
      if (col >= 0) {
        shell.controller.setSelection(
          shell.terminal.buffer.createAnchor(col, y),
          shell.terminal.buffer.createAnchor(col + needle.length, y),
        );
        return;
      }
    }
  }

  void _adjustFontSize(double delta) {
    setState(() {
      _fontSize = (_fontSize + delta).clamp(11.0, 20.0);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final shell in _shells) {
        shell.syncResize();
      }
    });
  }

  SolunarSshShellTab? get _activeShell => _shells.isEmpty
      ? null
      : _shells[_activeShellIdx.clamp(0, _shells.length - 1)];

  Widget _buildTerminalPane(
    SolunarSshShellTab shell,
    SolunarTerminalThemePreset preset, {
    required bool autofocus,
  }) {
    return Container(
      color: preset.surfaceColor,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: TerminalMouseInteraction(
        shell.terminal,
        controller: shell.controller,
        autofocus: autofocus,
        theme: preset.theme,
        cursorType: xterm.TerminalCursorType.block,
        backgroundOpacity: 1.0,
        textStyle: xterm.TerminalStyle(
          fontFamily: SolunarTheme.monoFont,
          fontFamilyFallback: SolunarTheme.monoFontFallback,
          fontSize: _fontSize,
          height: 1.35,
        ),
        onSecondaryTapDown: (_, __) async {
          final sel = shell.controller.selection;
          if (sel != null) {
            final text = shell.terminal.buffer.getText(sel);
            if (text.isNotEmpty) {
              await Clipboard.setData(ClipboardData(text: text));
              shell.controller.clearSelection();
              return;
            }
          }
          await shell.pasteClipboard();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final s = widget.state;

    if (_sshConn == null || _shells.isEmpty) {
      return SolunarDualConnectPanel(
        state: s,
        transport: _transport,
        onTransportChanged: (t) => setState(() {
          _transport = t;
          _sshError = null;
        }),
        title: st('远程终端'),
        subtitle: st('可选择 Solunar 加密通道，或直接通过标准 SSH / ProxyJump 连接服务器'),
        solunarMode: 'terminal',
        sshConnecting: _sshConnecting,
        sshError: _sshError,
        onConnectSsh: _connectSsh,
      );
    }

    final preset = SolunarTerminalThemes.byId(_themeId);
    final active = _activeShell!;
    final connected = active.connected;
    final profile = _sshConn!.profile;
    final targetLabel = profile.displayLabel;
    final jumpLabel = profile.jumpLabel;
    final secondary = (_splitPane &&
            _secondaryShellIdx != null &&
            _secondaryShellIdx! < _shells.length)
        ? _shells[_secondaryShellIdx!]
        : null;

    final isMac = Platform.isMacOS;
    final shortcuts = isMac
        ? const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.keyF, meta: true):
                _FindInTerminalIntent(),
            SingleActivator(LogicalKeyboardKey.keyK, meta: true):
                _ClearTerminalIntent(),
            SingleActivator(LogicalKeyboardKey.equal, meta: true):
                _ZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.numpadAdd, meta: true):
                _ZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.minus, meta: true):
                _ZoomOutIntent(),
            SingleActivator(LogicalKeyboardKey.numpadSubtract, meta: true):
                _ZoomOutIntent(),
          }
        : const <ShortcutActivator, Intent>{
            // On Windows/Linux use Ctrl+Shift+F/K so shell readline Ctrl+F/K
            // remains untouched.
            SingleActivator(LogicalKeyboardKey.keyF, control: true, shift: true):
                _FindInTerminalIntent(),
            SingleActivator(LogicalKeyboardKey.keyK, control: true, shift: true):
                _ClearTerminalIntent(),
            SingleActivator(LogicalKeyboardKey.equal, control: true):
                _ZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.numpadAdd, control: true):
                _ZoomInIntent(),
            SingleActivator(LogicalKeyboardKey.minus, control: true):
                _ZoomOutIntent(),
            SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true):
                _ZoomOutIntent(),
          };

    return Shortcuts(
      shortcuts: shortcuts,
      child: Actions(
        actions: {
          _FindInTerminalIntent: CallbackAction<_FindInTerminalIntent>(
            onInvoke: (_) {
              _openSearch();
              return null;
            },
          ),
          _ClearTerminalIntent: CallbackAction<_ClearTerminalIntent>(
            onInvoke: (_) {
              _activeShell?.clearScreen();
              return null;
            },
          ),
          _ZoomInIntent: CallbackAction<_ZoomInIntent>(
            onInvoke: (_) {
              _adjustFontSize(1);
              return null;
            },
          ),
          _ZoomOutIntent: CallbackAction<_ZoomOutIntent>(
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
              // Workspace header
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                targetLabel,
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
                              label: connected
                                  ? '● SSH'
                                  : '● ${st('已断开')}',
                              online: connected,
                            ),
                            if (jumpLabel != null) ...[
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
                                  'via $jumpLabel',
                                  style: TextStyle(
                                    fontFamily: SolunarTheme.monoFont,
                                    fontSize: 10.5,
                                    color: c.accentPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SolunarButton(
                    label: st('文件传输'),
                    small: true,
                    onPressed: () {
                      final conn = _sshConn;
                      if (conn != null && !conn.isClosed && s.isLiveBackend) {
                        s.openSshSessionTab(
                          profile: conn.profile,
                          connection: conn,
                          mode: 'sftp',
                        );
                      } else {
                        s.setView(AppView.files);
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: st('断开'),
                    small: true,
                    variant: SolunarButtonVariant.danger,
                    onPressed: () {
                      if (widget.onRequestClose != null) {
                        widget.onRequestClose!();
                      } else {
                        _teardownSsh();
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // Terminal card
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
                                    for (int i = 0; i < _shells.length; i++) ...[
                                      _SshShellTabItem(
                                        label: _shells[i].label,
                                        active: i == _activeShellIdx ||
                                            (_splitPane &&
                                                i == _secondaryShellIdx),
                                        connected: _shells[i].connected,
                                        closable: _shells.length > 1,
                                        preset: preset,
                                        onTap: () =>
                                            setState(() => _activeShellIdx = i),
                                        onClose: () => _closeShellTab(i),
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
                                      onPressed: _addShellTab,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            // Theme selector
                            PopupMenuButton<String>(
                              tooltip: st('终端配色'),
                              onSelected: (id) => setState(() => _themeId = id),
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
                            _TermActionButton(
                              label: 'A-',
                              preset: preset,
                              onTap: () => _adjustFontSize(-1),
                            ),
                            _TermActionButton(
                              label: 'A+',
                              preset: preset,
                              onTap: () => _adjustFontSize(1),
                            ),
                            _TermIconButton(
                              icon: Icons.vertical_split_rounded,
                              tooltip: _splitPane ? st('关闭分屏') : st('左右分屏'),
                              active: _splitPane,
                              preset: preset,
                              onTap: _toggleSplitPane,
                            ),
                            _TermIconButton(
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
                              child: _TermActionButton(
                                label: st('清屏'),
                                preset: preset,
                                onTap: () => active.clearScreen(),
                              ),
                            ),
                            _TermActionButton(
                              label: st('复制'),
                              preset: preset,
                              onTap: () => active.copySelection(),
                            ),
                            _TermActionButton(
                              label: st('粘贴'),
                              preset: preset,
                              onTap: () => active.pasteClipboard(),
                            ),
                            _TermActionButton(
                              label: st('重连'),
                              preset: preset,
                              onTap: _reconnectActiveShell,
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
                                  active.controller.clearSelection();
                                  setState(() => _showSearch = false);
                                },
                              ),
                            ],
                          ),
                        ),
                      // Terminal viewport (single or side-by-side split pane)
                      Expanded(
                        child: secondary != null
                            ? Row(
                                children: [
                                  Expanded(
                                    child: _buildTerminalPane(
                                      active,
                                      preset,
                                      autofocus: true,
                                    ),
                                  ),
                                  Container(width: 1, color: preset.borderColor),
                                  Expanded(
                                    child: _buildTerminalPane(
                                      secondary,
                                      preset,
                                      autofocus: false,
                                    ),
                                  ),
                                ],
                              )
                            : IndexedStack(
                                index: _activeShellIdx.clamp(
                                  0,
                                  _shells.length - 1,
                                ),
                                children: [
                                  for (final shell in _shells)
                                    _buildTerminalPane(
                                      shell,
                                      preset,
                                      autofocus: shell == active,
                                    ),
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

class _SshShellTabItem extends StatelessWidget {
  const _SshShellTabItem({
    required this.label,
    required this.active,
    required this.connected,
    required this.closable,
    required this.preset,
    required this.onTap,
    required this.onClose,
  });

  final String label;
  final bool active;
  final bool connected;
  final bool closable;
  final SolunarTerminalThemePreset preset;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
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

class _TermActionButton extends StatelessWidget {
  const _TermActionButton({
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

class _TermIconButton extends StatelessWidget {
  const _TermIconButton({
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
