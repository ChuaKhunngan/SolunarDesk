import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/terminal_model.dart';
import 'package:flutter_hbb/models/terminal_mouse_handler.dart';
import 'package:flutter_hbb/solunar/theme/solunar_theme.dart';
import 'package:xterm/xterm.dart';
import 'terminal_connection_manager.dart';

class TerminalPage extends StatefulWidget {
  TerminalPage({
    Key? key,
    required this.id,
    required this.password,
    this.loginMethod = '',
    required this.tabController,
    required this.isSharedPassword,
    required this.terminalId,
    required this.tabKey,
    this.forceRelay,
    this.connToken,
    this.onClipboardWriteBlocked,
    this.onClipboardWriteSucceeded,
    this.onOpenedChanged,
    this.theme,
    this.fontSize = 13.5,
    this.cursorType = TerminalCursorType.block,
  }) : super(key: key);
  final String id;
  final String? password;
  final String loginMethod;
  final DesktopTabController tabController;
  final bool? forceRelay;
  final bool? isSharedPassword;
  final String? connToken;
  final ValueChanged<String>? onClipboardWriteBlocked;
  final ValueChanged<String>? onClipboardWriteSucceeded;
  final ValueChanged<bool>? onOpenedChanged;
  final TerminalTheme? theme;
  final double fontSize;
  final TerminalCursorType cursorType;
  final int terminalId;

  /// Tab key for focus management, passed from parent to avoid duplicate construction
  final String tabKey;
  final SimpleWrapper<State<TerminalPage>?> _lastState = SimpleWrapper(null);

  FFI get ffi => (_lastState.value! as _TerminalPageState)._ffi;

  bool get isOpened {
    final s = _lastState.value;
    return s is _TerminalPageState && s.mounted && s._terminalModel.terminalOpened;
  }

  void sendCommand(String command) {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      s._terminalModel.terminal.onOutput?.call('$command\r');
    }
  }

  void clearScreen() {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      s._terminalModel.terminal.buffer.clear();
      s._terminalModel.terminal.buffer.setCursor(0, 0);
      s._terminalModel.terminal.onOutput?.call('\x0c');
    }
  }

  void syncResize() {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      s._terminalModel.syncResize();
    }
  }

  Future<void> copySelection() async {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      final sel = s._terminalModel.terminalController.selection;
      if (sel != null) {
        final text = s._terminalModel.terminal.buffer.getText(sel);
        if (text.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: text));
        }
      }
    }
  }

  Future<void> pasteClipboard() async {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      final data = await Clipboard.getData('text/plain');
      final text = data?.text;
      if (text != null && text.isNotEmpty) {
        await s._terminalModel.pasteText(text);
      }
    }
  }

  void reconnect() {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      s._terminalModel.openTerminal(force: true);
    }
  }

  void findInBuffer(String query) {
    final s = _lastState.value;
    if (s is! _TerminalPageState || !s.mounted) return;
    if (query.trim().isEmpty) {
      s._terminalModel.terminalController.clearSelection();
      return;
    }
    final lines = s._terminalModel.terminal.buffer.lines;
    final needle = query.toLowerCase();
    for (int y = lines.length - 1; y >= 0; y--) {
      final rowText = lines[y].getText().toLowerCase();
      final col = rowText.indexOf(needle);
      if (col >= 0) {
        s._terminalModel.terminalController.setSelection(
          s._terminalModel.terminal.buffer.createAnchor(col, y),
          s._terminalModel.terminal.buffer.createAnchor(col + needle.length, y),
        );
        return;
      }
    }
  }

  void clearSelection() {
    final s = _lastState.value;
    if (s is _TerminalPageState && s.mounted) {
      s._terminalModel.terminalController.clearSelection();
    }
  }

  @override
  State<TerminalPage> createState() {
    final state = _TerminalPageState();
    _lastState.value = state;
    return state;
  }
}

class _TerminalPageState extends State<TerminalPage>
    with AutomaticKeepAliveClientMixin {
  static const EdgeInsets _defaultTerminalPadding =
      EdgeInsets.symmetric(horizontal: 14.0, vertical: 8.0);

  late FFI _ffi;
  late TerminalModel _terminalModel;
  double? _cellHeight;
  bool _lastReportedOpened = false;
  final FocusNode _terminalFocusNode = FocusNode(canRequestFocus: false);
  StreamSubscription<DesktopTabState>? _tabStateSubscription;

  @override
  void didUpdateWidget(covariant TerminalPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Keep the latest widget instance bound to this live State so toolbar
    // buttons (clear, copy, paste, reconnect, search) never hit a null handle
    // after parent rebuilds.
    widget._lastState.value = this;
    if (oldWidget._lastState.value == this) {
      oldWidget._lastState.value = null;
    }
    if (oldWidget.fontSize != widget.fontSize) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _terminalModel.syncResize();
      });
    }
  }

  @override
  void initState() {
    super.initState();
    widget._lastState.value = this;

    // Listen for tab selection changes to request focus
    _tabStateSubscription = widget.tabController.state.listen(_onTabStateChanged);

    // Use shared FFI instance from connection manager
    _ffi = TerminalConnectionManager.getConnection(
      peerId: widget.id,
      password: widget.password,
      loginMethod: widget.loginMethod,
      isSharedPassword: widget.isSharedPassword,
      forceRelay: widget.forceRelay,
      connToken: widget.connToken,
    );

    // Create terminal model with specific terminal ID
    _terminalModel = TerminalModel(_ffi, widget.terminalId);
    _terminalModel.onClipboardWriteBlocked = widget.onClipboardWriteBlocked;
    _terminalModel.onClipboardWriteSucceeded = widget.onClipboardWriteSucceeded;
    _terminalModel.addListener(_onTerminalModelChanged);
    debugPrint(
        '[TerminalPage] Terminal model created for terminal ${widget.terminalId}');

    _terminalModel.onResizeExternal = (w, h, pw, ph) {
      _cellHeight = ph * 1.0;

      // Enable focus once terminal has valid dimensions (first valid resize)
      if (!_terminalFocusNode.canRequestFocus && w > 0 && h > 0) {
        _terminalFocusNode.canRequestFocus = true;
        // Auto-focus if this tab is currently selected
        _requestFocusIfSelected();
      }

      // Schedule the setState for the next frame
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          setState(() {});
        }
      });
    };

    // Register this terminal model with FFI for event routing
    _ffi.registerTerminalModel(widget.terminalId, _terminalModel);

    // Auto-close tab when shell exits
    _terminalModel.onClosed = () {
      if (mounted) {
        widget.tabController.closeBy(widget.tabKey);
      }
    };

    // Initialize terminal connection
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.tabController.onSelected?.call(widget.id);

      // Check if this is a new connection or additional terminal
      // Note: When a connection exists, the ref count will be > 1 after this terminal is added
      final isExistingConnection =
          TerminalConnectionManager.hasConnection(widget.id) &&
              TerminalConnectionManager.getTerminalCount(widget.id) > 1;

      if (!isExistingConnection) {
        // First terminal - show loading dialog, wait for onReady
        _ffi.dialogManager
            .showLoading(translate('Connecting...'), onCancel: closeConnection);
      } else {
        // Additional terminal - connection already established
        // Open the terminal directly
        _terminalModel.openTerminal();
      }
    });
  }

  void _onTerminalModelChanged() {
    final opened = _terminalModel.terminalOpened;
    if (opened != _lastReportedOpened) {
      _lastReportedOpened = opened;
      widget.onOpenedChanged?.call(opened);
    }
  }

  @override
  void dispose() {
    // Cancel tab state subscription to prevent memory leak
    _tabStateSubscription?.cancel();
    _terminalModel.removeListener(_onTerminalModelChanged);
    // Unregister terminal model from FFI
    _ffi.unregisterTerminalModel(widget.terminalId);
    _terminalModel.dispose();
    _terminalFocusNode.dispose();
    // Release connection reference instead of closing directly
    TerminalConnectionManager.releaseConnection(widget.id);
    super.dispose();
  }

  void _onTabStateChanged(DesktopTabState state) {
    // Check if this tab is now selected and request focus
    if (state.selected >= 0 && state.selected < state.tabs.length) {
      final selectedTab = state.tabs[state.selected];
      if (selectedTab.key == widget.tabKey && mounted) {
        _requestFocusIfSelected();
      }
    }
  }

  void _requestFocusIfSelected() {
    if (!mounted || !_terminalFocusNode.canRequestFocus) return;
    // Use post-frame callback to ensure widget is fully laid out in focus tree
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Re-check conditions after frame: mounted, focusable, still selected, not already focused
      if (!mounted || !_terminalFocusNode.canRequestFocus || _terminalFocusNode.hasFocus) return;
      final state = widget.tabController.state.value;
      if (state.selected >= 0 && state.selected < state.tabs.length) {
        if (state.tabs[state.selected].key == widget.tabKey) {
          _terminalFocusNode.requestFocus();
        }
      }
    });
  }

  // This method ensures that the number of visible rows is an integer by computing the
  // extra space left after dividing the available height by the height of a single
  // terminal row (`_cellHeight`) and distributing it evenly as top and bottom padding.
  EdgeInsets _calculatePadding(double heightPx) {
    final cellHeight = _cellHeight;
    if (!heightPx.isFinite ||
        heightPx <= 0 ||
        cellHeight == null ||
        !cellHeight.isFinite ||
        cellHeight <= 0) {
      return _defaultTerminalPadding;
    }
    const minVertical = 8.0;
    final usableHeight = heightPx - minVertical * 2;
    if (!usableHeight.isFinite || usableHeight <= cellHeight) {
      return _defaultTerminalPadding;
    }
    final rows = (usableHeight / cellHeight).floor();
    if (rows <= 0) {
      return _defaultTerminalPadding;
    }
    final extraSpace = usableHeight - rows * cellHeight;
    if (!extraSpace.isFinite || extraSpace < 0) {
      return _defaultTerminalPadding;
    }
    final topBottom = minVertical + extraSpace / 2.0;
    return EdgeInsets.symmetric(
      horizontal: _defaultTerminalPadding.horizontal / 2,
      vertical: topBottom,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final bg = widget.theme?.background ?? const Color(0xFF0B0F19);
    return Scaffold(
      backgroundColor: bg,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final heightPx = constraints.maxHeight;
          return TerminalMouseInteraction(
            _terminalModel.terminal,
            controller: _terminalModel.terminalController,
            focusNode: _terminalFocusNode,
            theme: widget.theme,
            cursorType: widget.cursorType,
            textStyle: TerminalStyle(
              fontFamily: SolunarTheme.monoFont,
              fontFamilyFallback: SolunarTheme.monoFontFallback,
              fontSize: widget.fontSize,
              height: 1.35,
            ),
            // Note: autofocus is not used here because focus is managed manually
            // via _onTabStateChanged() to handle tab switching properly.
            backgroundOpacity: 0.0,
            padding: _calculatePadding(heightPx),
            onSecondaryTapDown: (details, offset) async {
              final selection = _terminalModel.terminalController.selection;
              if (selection != null) {
                final text = _terminalModel.terminal.buffer.getText(selection);
                _terminalModel.terminalController.clearSelection();
                await Clipboard.setData(ClipboardData(text: text));
              } else {
                final data = await Clipboard.getData('text/plain');
                final text = data?.text;
                if (text != null) {
                  _terminalModel.terminal.paste(text);
                }
              }
            },
          );
        },
      ),
    );
  }

  @override
  bool get wantKeepAlive => true;
}
