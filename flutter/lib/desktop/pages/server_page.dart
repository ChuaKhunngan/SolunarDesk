// SolunarDesk Connection Manager (--cm) window — Host Security & Edge-Docked Control Drawer.

import 'dart:async';
import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/desktop/widgets/windows_cm_window_position.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/cm_file_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/theme/solunar_theme.dart';
import 'package:flutter_hbb/solunar/widgets/common_widgets.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:percent_indicator/linear_percent_indicator.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import '../../common.dart';
import '../../common/widgets/chat_page.dart';
import '../../models/file_model.dart';
import '../../models/platform_model.dart';
import '../../models/server_model.dart';

/// Set only by this window's own close control, and only once the user has confirmed. Any other
/// way the window can go - a session logout closing every window, the window manager, a native
/// title-bar button this app does not draw - leaves it false, which is the honest answer:
/// nothing in that close says who asked for it. It lives at file scope because the control that
/// sets it (`ConnectionManagerState`) and the handler that reads it (`_DesktopServerPageState`)
/// are different widgets.
bool _cmClosedByOperator = false;

class DesktopServerPage extends StatefulWidget {
  const DesktopServerPage({Key? key}) : super(key: key);

  @override
  State<DesktopServerPage> createState() => _DesktopServerPageState();
}

class _DesktopServerPageState extends State<DesktopServerPage>
    with WindowListener, WidgetsBindingObserver, AutomaticKeepAliveClientMixin {
  final tabController = gFFI.serverModel.tabController;
  ThemeMode _solunarThemeMode = ThemeMode.dark;

  _DesktopServerPageState() {
    gFFI.ffiModel.updateEventListener(gFFI.sessionId, "");
    Get.put<DesktopTabController>(tabController);
    tabController.onRemoved = (_, id) {
      onRemoveId(id);
    };
  }

  ThemeMode _parseThemeMode(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'light':
        return ThemeMode.light;
      case 'system':
        return ThemeMode.system;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.dark;
    }
  }

  ThemeMode _loadSavedSolunarThemeMode() {
    try {
      final solunarMode = bind.mainGetOptionSync(key: 'solunar-theme-mode');
      if (solunarMode.isNotEmpty) {
        return _parseThemeMode(solunarMode);
      }
    } catch (_) {}
    try {
      final localTheme = bind.mainGetLocalOption(key: 'theme');
      if (localTheme.isNotEmpty) {
        return _parseThemeMode(localTheme);
      }
    } catch (_) {}
    return ThemeMode.dark;
  }

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    WidgetsBinding.instance.addObserver(this);
    _solunarThemeMode = _loadSavedSolunarThemeMode();

    // Sync SolunarDesk language in the separate --cm process.
    try {
      final savedSolunarLang = bind.mainGetLocalOption(key: 'solunar-lang');
      final rawLang = bind.mainGetLocalOption(key: 'lang');
      SolunarI18n.initFromSaved(savedSolunarLang, rawLang);
    } catch (_) {}

    // Live-sync theme changes broadcast from the main Solunar window.
    platformFFI.registerEventHandler('theme', 'solunar_cm_theme', (evt) async {
      final raw = evt['dark']?.toString();
      if (raw != null && raw.isNotEmpty && mounted) {
        setState(() => _solunarThemeMode = _parseThemeMode(raw));
      }
    });
  }

  @override
  void dispose() {
    platformFFI.unregisterEventHandler('theme', 'solunar_cm_theme');
    WidgetsBinding.instance.removeObserver(this);
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    if (_solunarThemeMode == ThemeMode.system && mounted) {
      setState(() {});
    }
  }

  @override
  void onWindowClose() {
    // Other platforms keep the old behaviour exactly: the ambiguity this guards against is a
    // Linux session logout, which closes every window in the session.
    final byOperator = _cmClosedByOperator || !isLinux;
    Future.wait([
      gFFI.serverModel.closeAll(byOperator: byOperator),
      gFFI.close(),
    ]).then((_) {
      if (isMacOS) {
        RdPlatformChannel.instance.terminate();
      } else {
        windowManager.setPreventClose(false);
        windowManager.close();
      }
    });
    super.onWindowClose();
  }

  void onRemoveId(String id) {
    if (tabController.state.value.tabs.isEmpty) {
      windowManager.close();
    }
  }

  ThemeData _buildSolunarCmTheme(BuildContext context) {
    final isDark = _solunarThemeMode == ThemeMode.dark ||
        (_solunarThemeMode == ThemeMode.system &&
            WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                Brightness.dark);
    final c = isDark ? SolunarColors.lunar : SolunarColors.solar;
    final parentTheme = Theme.of(context);
    final baseSolunar = SolunarTheme.build(isDark);

    final cmTabbarTheme = TabbarTheme(
      selectedTabIconColor: c.accentPrimary,
      unSelectedTabIconColor: c.textTertiary,
      selectedTextColor: c.textPrimary,
      unSelectedTextColor: c.textSecondary,
      selectedIconColor: c.textPrimary,
      unSelectedIconColor: c.textSecondary,
      dividerColor: c.borderSubtle,
      hoverColor: c.bgSurfaceHover,
      closeHoverColor: c.statusDangerSoft,
      selectedTabBackgroundColor: c.bgSurface,
    );

    final overrideTypes = <Object>{SolunarColors, TabbarTheme};
    final mergedExtensions = parentTheme.extensions.values
        .where((ext) => !overrideTypes.contains(ext.type))
        .followedBy([c, cmTabbarTheme]);

    return baseSolunar.copyWith(
      scaffoldBackgroundColor: Colors.transparent,
      cardColor: c.bgSurface,
      hoverColor: c.bgSurfaceHover,
      extensions: mergedExtensions,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cmTheme = _buildSolunarCmTheme(context);

    return Theme(
      data: cmTheme,
      child: MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: gFFI.serverModel),
          ChangeNotifierProvider.value(value: gFFI.chatModel),
        ],
        child: Consumer<ServerModel>(
          builder: (context, serverModel, child) {
            return Scaffold(
              backgroundColor: Colors.transparent,
              body: ConnectionManager(),
            );
          },
        ),
      ),
    );
  }

  @override
  bool get wantKeepAlive => true;
}

class ConnectionManager extends StatefulWidget {
  @override
  State<StatefulWidget> createState() => ConnectionManagerState();
}

class ConnectionManagerState extends State<ConnectionManager>
    with WidgetsBindingObserver {
  final RxBool _controlPageBlock = false.obs;
  final RxBool _sidePageBlock = false.obs;

  ConnectionManagerState() {
    gFFI.serverModel.tabController.onSelected = (clientIdStr) {
      final clientId = int.tryParse(clientIdStr);
      if (clientId != null) {
        final client =
            gFFI.serverModel.clients.firstWhereOrNull((e) => e.id == clientId);
        if (client != null) {
          gFFI.chatModel.changeCurrentKey(MessageKey(client.peerId, client.id));
          if (client.unreadChatMessageCount.value > 0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              client.unreadChatMessageCount.value = 0;
              gFFI.chatModel.showChatPage(MessageKey(client.peerId, client.id));
            });
          }
          windowManager.setTitle(getWindowNameWithId(client.peerId));
          gFFI.cmFileModel.updateCurrentClientId(client.id);
        }
      }
    };
    gFFI.chatModel.isConnManager = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      if (!allowRemoteCMModification()) {
        shouldBeBlocked(_controlPageBlock, null);
        shouldBeBlocked(_sidePageBlock, null);
      }
    }
  }

  @override
  void initState() {
    gFFI.serverModel.updateClientState();
    WidgetsBinding.instance.addObserver(this);
    super.initState();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Client? _activeClient(ServerModel serverModel) {
    if (serverModel.clients.isEmpty) return null;
    final selectedIdx = serverModel.tabController.state.value.selected;
    if (selectedIdx >= 0 && selectedIdx < serverModel.clients.length) {
      return serverModel.clients[selectedIdx];
    }
    return serverModel.clients.first;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final serverModel = Provider.of<ServerModel>(context);

    void pointerHandler(PointerEvent e) {
      if (serverModel.cmHiddenTimer != null) {
        serverModel.cmHiddenTimer!.cancel();
        serverModel.cmHiddenTimer = null;
        debugPrint("CM hidden timer has been canceled");
      }
    }

    if (serverModel.clients.isEmpty) {
      return _buildShellContainer(
        c,
        docked: false,
        child: Column(
          children: [
            _buildDrawerHeader(
              c,
              serverModel: serverModel,
              client: null,
            ),
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SolunarBrandMark(size: 26),
                    const SizedBox(height: 10),
                    Text(
                      st('等待连接...'),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: c.textSecondary,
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

    return Obx(() {
      final docked = serverModel.cmDocked.value;
      final client = _activeClient(serverModel)!;

      if (docked) {
        return _EdgeSunriseAura(
          serverModel: serverModel,
          activeClient: client,
          onExpand: () {
            serverModel.clearChatActivityPulse();
            final incomingVoice = serverModel.clients.firstWhereOrNull(
                (c) => !c.disconnected && c.incomingVoiceCall);
            if (incomingVoice != null) {
              serverModel.jumpTo(incomingVoice.id);
              serverModel.cmActiveTab.value = 'control';
            } else {
              final unreadChat = serverModel.clients.firstWhereOrNull((c) =>
                  !c.disconnected &&
                  c.type_() != ClientType.file &&
                  c.unreadChatMessageCount.value > 0);
              if (unreadChat != null) {
                serverModel.jumpTo(unreadChat.id);
                unreadChat.unreadChatMessageCount.value = 0;
                gFFI.chatModel.changeCurrentKey(
                    MessageKey(unreadChat.peerId, unreadChat.id));
                serverModel.cmActiveTab.value = 'chat';
                gFFI.chatModel.requestChatInputFocus();
              } else {
                final terminalClient = serverModel.clients.firstWhereOrNull(
                    (c) => !c.disconnected && c.type_() == ClientType.terminal);
                final fileClient = serverModel.clients.firstWhereOrNull(
                    (c) => !c.disconnected && c.type_() == ClientType.file);
                if (terminalClient != null) {
                  serverModel.jumpTo(terminalClient.id);
                  serverModel.cmActiveTab.value = 'control';
                } else if (fileClient != null) {
                  serverModel.jumpTo(fileClient.id);
                  gFFI.cmFileModel.updateCurrentClientId(fileClient.id);
                  serverModel.cmActiveTab.value = 'file';
                } else if (gFFI.cmFileModel.activeTransferCount.value > 0) {
                  serverModel.cmActiveTab.value = 'file';
                }
              }
            }
            serverModel.setCmDocked(false);
          },
        );
      }

      final drawerContent = _CmDrawerBody(
        key: ValueKey('cm_drawer_${client.id}'),
        client: client,
        serverModel: serverModel,
        sidePageBlock: _sidePageBlock,
      );

      return Listener(
        onPointerDown: pointerHandler,
        onPointerMove: pointerHandler,
        child: _buildShellContainer(
          c,
          docked: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildDrawerHeader(
                c,
                serverModel: serverModel,
                client: client,
              ),
              if (serverModel.clients.length > 1)
                _MultiClientStrip(
                  serverModel: serverModel,
                  activeClientId: client.id,
                  onSelect: (index) {
                    serverModel.tabController.jumpTo(index);
                    final target = serverModel.clients[index];
                    gFFI.chatModel.changeCurrentKey(
                        MessageKey(target.peerId, target.id));
                    gFFI.cmFileModel.updateCurrentClientId(target.id);
                    if (target.type_() == ClientType.file) {
                      serverModel.cmActiveTab.value = 'file';
                    } else if (serverModel.cmActiveTab.value == 'file' &&
                        target.type_() != ClientType.file) {
                      serverModel.cmActiveTab.value = 'control';
                    }
                    setState(() {});
                  },
                ),
              Expanded(
                child: allowRemoteCMModification()
                    ? drawerContent
                    : buildRemoteBlock(
                        child: _buildKeyEventBlock(drawerContent),
                        block: _controlPageBlock,
                        mask: false,
                      ),
              ),
            ],
          ),
        ),
      );
    });
  }

  Widget _buildShellContainer(
    SolunarColors c, {
    required bool docked,
    required Widget child,
  }) {
    final radius = docked
        ? const BorderRadius.horizontal(left: Radius.circular(14))
        : const BorderRadius.horizontal(left: Radius.circular(16));
    return Container(
      decoration: BoxDecoration(
        color: c.bgWindow,
        borderRadius: radius,
        border: Border.all(color: c.borderDefault, width: 1),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: child,
      ),
    );
  }

  Widget _buildKeyEventBlock(Widget child) {
    return ExcludeFocus(child: child, excluding: true);
  }

  Widget _buildDrawerHeader(
    SolunarColors c, {
    required ServerModel serverModel,
    required Client? client,
  }) {
    final isWaiting = client != null && !client.authorized;
    final canDock = client != null && client.authorized && !client.disconnected;
    final statusColor = client == null
        ? c.textTertiary
        : (isWaiting
            ? c.accentSolar
            : (client.disconnected ? c.statusOffline : c.statusOnline));

    return Container(
      height: 40,
      padding: const EdgeInsets.only(left: 12, right: 8),
      decoration: BoxDecoration(
        color: c.bgSidebar,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        children: [
          const SolunarBrandMark(size: 18),
          const SizedBox(width: 8),
          Text(
            st('被控保护'),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
              letterSpacing: 0.1,
            ),
          ),
          if (client != null) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: statusColor.withOpacity(c.isDark ? 0.16 : 0.12),
                borderRadius: BorderRadius.circular(99),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    isWaiting
                        ? st('等待确认')
                        : (client.disconnected ? st('已断开') : st('已连接')),
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ),
                ],
              ),
            ),
          ],
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => windowManager.startDragging(),
              child: const SizedBox.expand(),
            ),
          ),
          if (canDock) ...[
            SolunarIconButton(
              icon: Icons.keyboard_double_arrow_right_rounded,
              size: 26,
              iconSize: 16,
              tooltip: '贴边隐藏',
              onPressed: () => serverModel.setCmDocked(true),
            ),
            const SizedBox(width: 2),
          ],
          SolunarIconButton(
            icon: Icons.close_rounded,
            size: 26,
            iconSize: 15,
            tooltip: '断开并关闭',
            onPressed: handleWindowCloseButton,
          ),
        ],
      ),
    );
  }

  Future<bool> handleWindowCloseButton() async {
    final tabController = gFFI.serverModel.tabController;
    final connLength = tabController.length;
    if (connLength <= 1) {
      _cmClosedByOperator = true;
      windowManager.close();
      return true;
    } else {
      final bool res;
      if (!option2bool(kOptionEnableConfirmClosingTabs,
          bind.mainGetLocalOption(key: kOptionEnableConfirmClosingTabs))) {
        res = true;
      } else {
        res = await closeConfirmDialog();
      }
      if (res) {
        // After the dialog, never before it: an external close while it is open must not
        // inherit an intent the user had not expressed yet.
        _cmClosedByOperator = true;
        windowManager.close();
      }
      return res;
    }
  }
}

enum _AuraAlertMode {
  none,
  /// Incoming voice call ringing — radiant coral-rose crimson gradient pulse.
  voiceIncoming,
  /// Unread/recent chat message or active voice call — aurora emerald-teal gradient pulse.
  chatOrVoiceActive,
  /// Active remote terminal session — solar amber-violet gradient pulse.
  terminalActive,
  /// Active file transfer session or in-progress transfer job — celestial cyan-sapphire gradient pulse.
  fileTransferActive,
}

/// Invisible right-edge sunrise aura (`76 x 220` transparent canvas).
///
/// - **Idle & cursor far**: 100% invisible (`opacity = 0`) and click-through
///   (`ignoreMouseEvents = true`), preserving full-screen remote desktop integrity.
/// - **Cursor approaching right edge**: Soft concentric sunrise halo (warm dawn
///   gold + iridescent Solunar violet/indigo) blooms progressively from the edge;
///   clicking the glowing core expands the full `348 x 490` Security Drawer.
/// - **Alerts**: Gently pulses in distinct Solunar gradient palettes so a local
///   host user immediately notices high-attention activity and can click to view:
///   - Incoming voice call: coral-rose crimson
///   - Chat send/receive & active mic: aurora emerald-teal
///   - Remote terminal mode: solar amber-violet
///   - File transfer mode / active transfer: celestial cyan-sapphire
class _EdgeSunriseAura extends StatefulWidget {
  const _EdgeSunriseAura({
    required this.serverModel,
    required this.activeClient,
    required this.onExpand,
  });

  final ServerModel serverModel;
  final Client activeClient;
  final VoidCallback onExpand;

  @override
  State<_EdgeSunriseAura> createState() => _EdgeSunriseAuraState();
}

class _EdgeSunriseAuraState extends State<_EdgeSunriseAura>
    with TickerProviderStateMixin {
  late final AnimationController _proximityCtrl;
  late final AnimationController _pulseCtrl;

  Timer? _pollTimer;
  bool _polling = false;
  bool _fallbackHoverMode = false;
  bool _cursorUnavailable = false;
  bool _inClickableCore = false;
  bool _windowVisible = true;
  bool _ignoringMouse = true;
  double _targetProximity = 0.0;
  _AuraAlertMode _lastAlertMode = _AuraAlertMode.none;

  static const double _senseRadius = 165.0;
  static const double _coreMaxDistX = 44.0;
  static const double _coreMaxDistY = 68.0;

  @override
  void initState() {
    super.initState();
    _proximityCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      value: 0.0,
    )..addStatusListener(_handleProximityAnimStatus);

    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );

    _initWindowState();
    _schedulePoll(const Duration(milliseconds: 50));
  }

  Future<void> _initWindowState() async {
    final alert = _computeAlertMode();
    _syncPulseController(alert);
    if (alert == _AuraAlertMode.none) {
      await _setWindowVisible(false);
    } else {
      await _setWindowVisible(true);
    }
    await _setIgnoreMouse(true);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _proximityCtrl.removeStatusListener(_handleProximityAnimStatus);
    _proximityCtrl.dispose();
    _pulseCtrl.dispose();
    super.dispose();
  }

  _AuraAlertMode _computeAlertMode() {
    final activeClients = widget.serverModel.clients
        .where((e) => !e.disconnected)
        .toList(growable: false);
    if (activeClients.any((e) => e.incomingVoiceCall)) {
      return _AuraAlertMode.voiceIncoming;
    }
    final unreadChat = activeClients
        .where((e) => e.type_() != ClientType.file)
        .fold<int>(0, (sum, e) => sum + e.unreadChatMessageCount.value);
    final anyInVoice = activeClients.any((e) => e.inVoiceCall);
    final recentChat = widget.serverModel.cmRecentChatActivity.value;
    if (unreadChat > 0 || anyInVoice || recentChat) {
      return _AuraAlertMode.chatOrVoiceActive;
    }
    if (activeClients.any((e) => e.type_() == ClientType.terminal)) {
      return _AuraAlertMode.terminalActive;
    }
    if (activeClients.any((e) => e.type_() == ClientType.file) ||
        gFFI.cmFileModel.activeTransferCount.value > 0) {
      return _AuraAlertMode.fileTransferActive;
    }
    return _AuraAlertMode.none;
  }

  void _syncPulseController(_AuraAlertMode mode) {
    if (mode != _lastAlertMode) {
      _lastAlertMode = mode;
      if (mode == _AuraAlertMode.none) {
        _pulseCtrl.stop();
        _pulseCtrl.value = 0.0;
        if (_targetProximity <= 0.005 && _proximityCtrl.value <= 0.005) {
          _setWindowVisible(false);
        }
      } else {
        switch (mode) {
          case _AuraAlertMode.voiceIncoming:
            _pulseCtrl.duration = const Duration(milliseconds: 1600);
            break;
          case _AuraAlertMode.chatOrVoiceActive:
            _pulseCtrl.duration = const Duration(milliseconds: 2300);
            break;
          case _AuraAlertMode.terminalActive:
            _pulseCtrl.duration = const Duration(milliseconds: 2400);
            break;
          case _AuraAlertMode.fileTransferActive:
            _pulseCtrl.duration = const Duration(milliseconds: 2500);
            break;
          case _AuraAlertMode.none:
            break;
        }
        _setWindowVisible(true);
        if (!_pulseCtrl.isAnimating) {
          _pulseCtrl.repeat();
        }
      }
    }
  }

  void _handleProximityAnimStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.dismissed &&
        _targetProximity <= 0.005 &&
        _computeAlertMode() == _AuraAlertMode.none) {
      _setWindowVisible(false);
    }
  }

  Future<void> _setWindowVisible(bool visible) async {
    if (_windowVisible == visible) return;
    _windowVisible = visible;
    try {
      if (isWindows) {
        await RdPlatformChannel.instance.setCmAuraVisible(visible);
      } else {
        await windowManager.setOpacity(visible ? 1.0 : 0.0);
      }
    } catch (_) {}
  }

  Future<void> _setIgnoreMouse(bool ignore) async {
    if (isWindows) return;
    if (_fallbackHoverMode) ignore = false;
    if (_ignoringMouse == ignore) return;
    _ignoringMouse = ignore;
    try {
      await windowManager.setIgnoreMouseEvents(ignore);
    } catch (_) {}
  }

  void _schedulePoll(Duration delay) {
    _pollTimer?.cancel();
    _pollTimer = Timer(delay, _pollCursor);
  }

  Future<void> _pollCursor() async {
    if (!mounted || _polling) return;
    _polling = true;
    Duration nextDelay = const Duration(milliseconds: 55);
    try {
      final pos = await RdPlatformChannel.instance.getCursorRelativeToWindow();
      if (!mounted) return;
      final bool isTransientlyUnavailable =
          (pos != null && pos.containsKey('unavailable')) ||
          (isWindows && pos == null);
      if (isTransientlyUnavailable) {
        _cursorUnavailable = true;
        _targetProximity = 0.0;
        if (_proximityCtrl.value > 0.0) {
          _proximityCtrl.value = 0.0;
        }
        if (_inClickableCore) {
          setState(() => _inClickableCore = false);
        }
        await _setWindowVisible(false);
        nextDelay = const Duration(milliseconds: 250);
        return;
      }
      if (pos == null) {
        if (!_fallbackHoverMode) {
          _fallbackHoverMode = true;
          await _setIgnoreMouse(false);
          await _setWindowVisible(true);
        }
        return;
      }

      if (_cursorUnavailable) {
        _cursorUnavailable = false;
        if (isWindows) {
          // Recover DWM transparency, bounds, and child surface after Windows
          // unlocks from the Winlogon secure desktop.
          await RdPlatformChannel.instance.setCmAuraMode(true);
          await applyCmWindowBounds(kConnectionManagerWindowSizeDocked);
        }
      }

      final dx = pos['dx']!;
      final dy = pos['dy']!;
      final width = pos['width']!;
      final height = pos['height']!;
      if (width <= 0 || height <= 0) {
        nextDelay = const Duration(milliseconds: 200);
        return;
      }

      // Distance from the right screen edge anchor `(width, height / 2)`.
      final distX = (width - dx).abs();
      final distY = (dy - height / 2.0).abs();
      final dist = sqrt(distX * distX + (distY * 0.78) * (distY * 0.78));

      final rawProx = (1.0 - dist / _senseRadius).clamp(0.0, 1.0);
      final curvedProx = pow(rawProx, 1.45).toDouble();
      final inCore = distX <= _coreMaxDistX && distY <= _coreMaxDistY;

      final alert = _computeAlertMode();
      _syncPulseController(alert);

      if ((curvedProx - _targetProximity).abs() > 0.008) {
        _targetProximity = curvedProx;
        if (curvedProx > 0.005) {
          await _setWindowVisible(true);
        }
        _proximityCtrl.animateTo(
          curvedProx,
          duration: Duration(
              milliseconds: curvedProx > _proximityCtrl.value ? 110 : 180),
          curve: Curves.easeOutCubic,
        );
      } else if (curvedProx <= 0.005 &&
          _proximityCtrl.value <= 0.005 &&
          alert == _AuraAlertMode.none) {
        await _setWindowVisible(false);
      }

      if (inCore != _inClickableCore) {
        setState(() => _inClickableCore = inCore);
      }
      await _setIgnoreMouse(!inCore);

      if (dist < _senseRadius + 40.0) {
        nextDelay = const Duration(milliseconds: 24);
      }
    } finally {
      _polling = false;
      if (mounted && !_fallbackHoverMode) {
        _schedulePoll(nextDelay);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Obx(() {
      // Subscribe to reactive unread counts, recent chat pulse & active file transfers.
      for (final client in widget.serverModel.clients) {
        client.unreadChatMessageCount.value;
      }
      widget.serverModel.cmRecentChatActivity.value;
      gFFI.cmFileModel.activeTransferCount.value;

      final alertMode = _computeAlertMode();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncPulseController(alertMode);
      });

      return MouseRegion(
        cursor: _inClickableCore || _fallbackHoverMode
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: _fallbackHoverMode
            ? (_) {
                setState(() => _inClickableCore = true);
                _targetProximity = 1.0;
                _proximityCtrl.animateTo(1.0,
                    duration: const Duration(milliseconds: 160),
                    curve: Curves.easeOutCubic);
              }
            : null,
        onExit: _fallbackHoverMode
            ? (_) {
                setState(() => _inClickableCore = false);
                _targetProximity = 0.0;
                _proximityCtrl.animateTo(0.0,
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic);
              }
            : null,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            if (event.buttons == kPrimaryMouseButton &&
                (isWindows || _inClickableCore || _fallbackHoverMode)) {
              widget.onExpand();
            }
          },
          child: AnimatedBuilder(
            animation: Listenable.merge([_proximityCtrl, _pulseCtrl]),
            builder: (context, _) {
              final prox = _proximityCtrl.value;
              final pulsePhase = _pulseCtrl.value;
              final hasAlert = alertMode != _AuraAlertMode.none;
              if (prox <= 0.002 && !hasAlert) {
                return const SizedBox.expand();
              }
              return CustomPaint(
                size: Size.infinite,
                painter: _SunriseAuraPainter(
                  proximity: prox,
                  pulsePhase: pulsePhase,
                  alertMode: alertMode,
                  isDark: c.isDark,
                  hoverCore: _inClickableCore,
                ),
              );
            },
          ),
        ),
      );
    });
  }
}

class _SunriseAuraPainter extends CustomPainter {
  _SunriseAuraPainter({
    required this.proximity,
    required this.pulsePhase,
    required this.alertMode,
    required this.isDark,
    required this.hoverCore,
  });

  final double proximity;
  final double pulsePhase;
  final _AuraAlertMode alertMode;
  final bool isDark;
  final bool hoverCore;

  @override
  void paint(Canvas canvas, Size size) {
    final bool hasAlert = alertMode != _AuraAlertMode.none;
    // Smooth sine breathing wave [0.0 .. 1.0] when an alert is active.
    final double pulseWave =
        hasAlert ? (0.5 - 0.5 * cos(pulsePhase * 2 * pi)) : 0.0;

    // Elevated breathing baseline so alerts remain clearly legible on both dark & light desktops.
    final double alertMin = isDark ? 0.40 : 0.52;
    final double alertSpan = isDark ? 0.44 : 0.42;
    final double alertStrength =
        hasAlert ? (alertMin + alertSpan * pulseWave) : 0.0;
    final double strength = max(proximity, alertStrength).clamp(0.0, 1.0);
    if (strength <= 0.004) return;

    // Select Solunar-aligned iridescent palettes.
    // Light mode uses deeper, higher-chroma jewel tones so the glow stays vivid on pure white.
    late final Color coreTint;
    late final Color innerRingTint;
    late final Color midRingTint;
    late final Color outerMistTint;

    switch (alertMode) {
      case _AuraAlertMode.voiceIncoming:
        // Radiant coral-rose crimson sunrise (incoming voice call).
        coreTint = isDark ? const Color(0xFFFFD6DF) : const Color(0xFFFB7185);
        innerRingTint =
            isDark ? const Color(0xFFFB7185) : const Color(0xFFE11D48);
        midRingTint =
            isDark ? const Color(0xFFF43F5E) : const Color(0xFFBE123C);
        outerMistTint =
            isDark ? const Color(0xFFF59E0B) : const Color(0xFFEA580C);
        break;
      case _AuraAlertMode.chatOrVoiceActive:
        // Aurora emerald-teal sunrise (chat message / active mic).
        coreTint = isDark ? const Color(0xFFD1FAE5) : const Color(0xFF10B981);
        innerRingTint =
            isDark ? const Color(0xFF34D399) : const Color(0xFF059669);
        midRingTint =
            isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488);
        outerMistTint =
            isDark ? const Color(0xFF7C8CFF) : const Color(0xFF4F46E5);
        break;
      case _AuraAlertMode.terminalActive:
        // Electric orchid-violet sunrise (active remote terminal session).
        coreTint = isDark ? const Color(0xFFF5D0FE) : const Color(0xFFD946EF);
        innerRingTint =
            isDark ? const Color(0xFFE879F9) : const Color(0xFFC026D3);
        midRingTint =
            isDark ? const Color(0xFFA855F7) : const Color(0xFF9333EA);
        outerMistTint =
            isDark ? const Color(0xFF6366F1) : const Color(0xFF4F46E5);
        break;
      case _AuraAlertMode.fileTransferActive:
        // Celestial cyan-sapphire sunrise (file transfer mode / active transfer).
        coreTint = isDark ? const Color(0xFFCCF2FF) : const Color(0xFF0EA5E9);
        innerRingTint =
            isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7);
        midRingTint =
            isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB);
        outerMistTint =
            isDark ? const Color(0xFF818CF8) : const Color(0xFF4F46E5);
        break;
      case _AuraAlertMode.none:
        // Solunar dawn: warm sunlight core + iridescent violet + celestial indigo.
        coreTint = isDark ? const Color(0xFFFFE5B8) : const Color(0xFFF59E0B);
        innerRingTint =
            isDark ? const Color(0xFFF5B963) : const Color(0xFFD97706);
        midRingTint =
            isDark ? const Color(0xFFA47CFF) : const Color(0xFF7C3AED);
        outerMistTint =
            isDark ? const Color(0xFF7C8CFF) : const Color(0xFF4338CA);
        break;
    }

    // Center slightly behind the right edge so the light emerges organically like a sunrise.
    // Keep visual radius (~73px) matching the HTML prototype while leaving ample
    // margin inside the 108x240 transparent canvas so radial blur never clips.
    final Offset origin = Offset(size.width + 5.0, size.height * 0.5);
    final double baseMaxRadius = min(size.width * 0.68, size.height * 0.34);
    final double maxRadius = baseMaxRadius * (0.68 + 0.32 * strength);

    // Boosted translucency on light desktops so soft glows never wash out against white.
    final double alphaScale = isDark ? (hasAlert ? 1.0 : 0.94) : 1.0;
    final double washInnerOp = isDark ? 0.34 : 0.48;
    final double washMidOp = isDark ? 0.23 : 0.34;
    final double washOuterOp = isDark ? 0.10 : 0.16;

    // 1. Wide outer atmospheric wash (fades smoothly to 0 well before canvas edges).
    final Rect washRect = Rect.fromCircle(center: origin, radius: maxRadius);
    final Paint washPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          innerRingTint
              .withOpacity((washInnerOp * strength * alphaScale).clamp(0.0, 0.92)),
          midRingTint
              .withOpacity((washMidOp * strength * alphaScale).clamp(0.0, 0.92)),
          outerMistTint
              .withOpacity((washOuterOp * strength * alphaScale).clamp(0.0, 0.92)),
          outerMistTint.withOpacity(0.0),
        ],
        stops: const [0.0, 0.38, 0.72, 1.0],
      ).createShader(washRect)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 9.0);
    canvas.drawCircle(origin, maxRadius, washPaint);

    // 2. Three concentric sunrise corona rings ("一圈一圈" optical light ripples).
    final double rippleExpand =
        hasAlert ? (pulseWave * 8.0) : (proximity * 5.5);
    final List<
            ({double ratio, double width, double opacity, Color color, double blur})>
        rings = [
      (
        ratio: 0.31,
        width: isDark ? 2.4 : 2.7,
        opacity: isDark ? 0.64 : 0.82,
        color: innerRingTint,
        blur: isDark ? 1.2 : 1.0,
      ),
      (
        ratio: 0.55,
        width: isDark ? 1.9 : 2.1,
        opacity: isDark ? 0.46 : 0.62,
        color: midRingTint,
        blur: isDark ? 1.8 : 1.5,
      ),
      (
        ratio: 0.79,
        width: isDark ? 1.4 : 1.6,
        opacity: isDark ? 0.28 : 0.40,
        color: outerMistTint,
        blur: isDark ? 2.4 : 2.1,
      ),
    ];

    for (final ring in rings) {
      final double r = maxRadius * ring.ratio + rippleExpand * ring.ratio;
      if (r <= 4.0) continue;
      final Rect arcRect = Rect.fromCircle(center: origin, radius: r);
      final double ringAlpha =
          (ring.opacity * strength * alphaScale).clamp(0.0, 0.95);
      final Paint ringPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ring.width
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            ring.color.withOpacity(0.0),
            ring.color.withOpacity(ringAlpha),
            ring.color.withOpacity(0.0),
          ],
          stops: const [0.06, 0.5, 0.94],
        ).createShader(arcRect)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, ring.blur);

      // Left-facing semicircle emerging from the right screen edge.
      canvas.drawArc(arcRect, pi * 0.56, pi * 0.88, false, ringPaint);
    }

    // 3. Luminous inner sunrise core hugging the horizon edge.
    final double coreRadius = 16.0 + 12.0 * strength;
    final Rect coreRect = Rect.fromCircle(center: origin, radius: coreRadius);
    final Paint corePaint = Paint()
      ..shader = RadialGradient(
        colors: [
          coreTint.withOpacity(
              ((isDark ? 0.66 : 0.82) * strength * alphaScale).clamp(0.0, 0.95)),
          innerRingTint.withOpacity(
              ((isDark ? 0.40 : 0.56) * strength * alphaScale).clamp(0.0, 0.92)),
          midRingTint.withOpacity(0.0),
        ],
        stops: const [0.0, 0.48, 1.0],
      ).createShader(coreRect)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6.5);
    canvas.drawCircle(origin, coreRadius, corePaint);

    // 4. Crisp-soft interactive horizon rim when the cursor is over the clickable core.
    if (hoverCore) {
      final double cueHalfH = 16.0 + 5.0 * proximity;
      final Color cueColor = isDark ? coreTint : innerRingTint;
      final Rect cueRect = Rect.fromLTRB(
        size.width - 5.5,
        size.height * 0.5 - cueHalfH,
        size.width - 2.5,
        size.height * 0.5 + cueHalfH,
      );
      final Paint cuePaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            cueColor.withOpacity(0.0),
            cueColor.withOpacity(isDark ? 0.78 : 0.88),
            cueColor.withOpacity(0.0),
          ],
        ).createShader(cueRect)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.3);
      canvas.drawRRect(
        RRect.fromRectAndRadius(cueRect, const Radius.circular(99)),
        cuePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SunriseAuraPainter oldDelegate) {
    return oldDelegate.proximity != proximity ||
        oldDelegate.pulsePhase != pulsePhase ||
        oldDelegate.alertMode != alertMode ||
        oldDelegate.isDark != isDark ||
        oldDelegate.hoverCore != hoverCore;
  }
}

/// Compact horizontal peer switcher rendered only when 2+ peers are connected.
class _MultiClientStrip extends StatelessWidget {
  const _MultiClientStrip({
    required this.serverModel,
    required this.activeClientId,
    required this.onSelect,
  });

  final ServerModel serverModel;
  final int activeClientId;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: c.bgSidebar,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: serverModel.clients.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, index) {
          final peer = serverModel.clients[index];
          final active = peer.id == activeClientId;
          final dotColor = !peer.authorized
              ? c.accentSolar
              : (peer.disconnected ? c.statusOffline : c.statusOnline);
          return Obx(() {
            final unread = peer.unreadChatMessageCount.value;
            return MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => onSelect(index),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 130),
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: active
                        ? c.bgSurface
                        : c.bgSurface.withOpacity(0),
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: active
                          ? c.borderAccent
                          : c.borderAccent.withOpacity(0),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 96),
                        child: Text(
                          peer.name.isNotEmpty ? peer.name : peer.peerId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight:
                                active ? FontWeight.w600 : FontWeight.w500,
                            color: active ? c.textPrimary : c.textSecondary,
                          ),
                        ),
                      ),
                      if (unread > 0) ...[
                        const SizedBox(width: 5),
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: c.statusDanger,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          });
        },
      ),
    );
  }
}

/// Kept for compatibility with `ServerModel._addTab`.
Widget buildConnectionCard(Client client) {
  return Consumer<ServerModel>(
    builder: (context, serverModel, _) => _CmDrawerBody(
      key: ValueKey('cm_card_${client.id}'),
      client: client,
      serverModel: serverModel,
      sidePageBlock: false.obs,
    ),
  );
}

class _CmDrawerBody extends StatelessWidget {
  const _CmDrawerBody({
    super.key,
    required this.client,
    required this.serverModel,
    required this.sidePageBlock,
  });

  final Client client;
  final ServerModel serverModel;
  final RxBool sidePageBlock;

  bool get _hasPermissions =>
      client.type_() == ClientType.remote ||
      client.type_() == ClientType.camera;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final canElevate = bind.cmCanElevate();
    final showElevationBanner = canElevate &&
        serverModel.showElevation &&
        client.type_() == ClientType.remote &&
        client.authorized &&
        !client.disconnected;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _CmHeader(client: client),
          if (showElevationBanner) ...[
            const SizedBox(height: 8),
            _PortableUacBanner(
              client: client,
              onElevate: () {
                serverModel.setShowElevation(false);
                bind.cmElevatePortable(connId: client.id);
                serverModel.setCmDocked(true);
              },
            ),
          ],
          if (client.authorized && !client.disconnected) ...[
            const SizedBox(height: 9),
            _CmInnerTabBar(
              client: client,
              serverModel: serverModel,
              hasPermissions: _hasPermissions,
            ),
            const SizedBox(height: 9),
            Expanded(
              child: Obx(() {
                var tab = serverModel.cmActiveTab.value;
                if (tab == 'control' &&
                    client.type_() == ClientType.file) {
                  tab = 'file';
                }
                if (tab == 'chat') {
                  final chatWidget = Container(
                    decoration: BoxDecoration(
                      color: c.bgSurface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ChatPage(type: ChatPageType.desktopCM),
                  );
                  return allowRemoteCMModification()
                      ? chatWidget
                      : buildRemoteBlock(
                          child: chatWidget,
                          block: sidePageBlock,
                          mask: true,
                        );
                }
                if (tab == 'file') {
                  return Container(
                    decoration: BoxDecoration(
                      color: c.bgSurface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: _FileTransferLogPage(),
                  );
                }
                // Default 'control' tab
                if (_hasPermissions) {
                  return SingleChildScrollView(
                    child: _PrivilegeBoard(client: client),
                  );
                }
                return _SessionTypeInfoCard(client: client);
              }),
            ),
          ] else if (!client.authorized && _hasPermissions) ...[
            const SizedBox(height: 10),
            Expanded(
              child: SingleChildScrollView(
                child: _PrivilegeBoard(client: client),
              ),
            ),
          ] else ...[
            const Spacer(),
          ],
          const SizedBox(height: 10),
          _CmControlPanel(client: client),
        ],
      ),
    );
  }
}

class _PortableUacBanner extends StatelessWidget {
  const _PortableUacBanner({
    required this.client,
    required this.onElevate,
  });

  final Client client;
  final VoidCallback onElevate;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.accentSolarSoft,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: c.accentSolar.withOpacity(c.isDark ? 0.42 : 0.48),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: c.accentSolar.withOpacity(0.18),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.security_rounded,
              size: 15,
              color: c.accentSolar,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  st('便携版标准权限'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  st('无法操作管理员窗口，点击通过 UAC 提权'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.3,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SolunarButton(
            label: 'UAC 提权',
            small: true,
            variant: SolunarButtonVariant.primary,
            onPressed: () => checkClickTime(client.id, onElevate),
          ),
        ],
      ),
    );
  }
}

class _CmInnerTabBar extends StatelessWidget {
  const _CmInnerTabBar({
    required this.client,
    required this.serverModel,
    required this.hasPermissions,
  });

  final Client client;
  final ServerModel serverModel;
  final bool hasPermissions;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final showFileTab = client.type_() == ClientType.file ||
        client.type_() == ClientType.remote;

    return Obx(() {
      var active = serverModel.cmActiveTab.value;
      if (active == 'control' && client.type_() == ClientType.file) {
        active = 'file';
      }
      final unread = client.unreadChatMessageCount.value;
      final fileJobs = gFFI.cmFileModel.currentJobTable
          .where((j) => j.state == JobState.inProgress)
          .length;

      Widget tabPill({
        required String id,
        required IconData icon,
        required String label,
        int badgeCount = 0,
      }) {
        final isSel = active == id;
        return Expanded(
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => checkClickTime(client.id, () {
                serverModel.cmActiveTab.value = id;
                if (id == 'chat') {
                  client.unreadChatMessageCount.value = 0;
                  gFFI.chatModel
                      .changeCurrentKey(MessageKey(client.peerId, client.id));
                  gFFI.chatModel.requestChatInputFocus();
                } else if (id == 'file') {
                  gFFI.cmFileModel.updateCurrentClientId(client.id);
                }
              }),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 130),
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: isSel
                      ? c.bgSurfaceElevated
                      : c.bgSurfaceElevated.withOpacity(0),
                  borderRadius: BorderRadius.circular(7),
                  boxShadow: isSel
                      ? [
                          BoxShadow(
                            color: Colors.black
                                .withOpacity(c.isDark ? 0.24 : 0.07),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ]
                      : null,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      icon,
                      size: 13.5,
                      color: isSel ? c.accentPrimary : c.textSecondary,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      st(label),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: isSel ? FontWeight.w600 : FontWeight.w500,
                        color: isSel ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                    if (badgeCount > 0) ...[
                      const SizedBox(width: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 4.5, vertical: 0.5),
                        decoration: BoxDecoration(
                          color: id == 'chat'
                              ? c.statusDanger
                              : c.accentPrimary,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          badgeCount > 9 ? '9+' : '$badgeCount',
                          style: const TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      }

      return Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: c.bgInput,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: c.borderSubtle),
        ),
        child: Row(
          children: [
            if (client.type_() != ClientType.file)
              tabPill(
                id: 'control',
                icon: hasPermissions
                    ? Icons.tune_rounded
                    : Icons.info_outline_rounded,
                label: hasPermissions ? '权限' : '连接方式',
              ),
            tabPill(
              id: 'chat',
              icon: Icons.chat_bubble_outline_rounded,
              label: '聊天',
              badgeCount: unread,
            ),
            if (showFileTab)
              tabPill(
                id: 'file',
                icon: Icons.swap_vert_rounded,
                label: '传输',
                badgeCount: fileJobs,
              ),
          ],
        ),
      );
    });
  }
}

class _SessionTypeInfoCard extends StatelessWidget {
  const _SessionTypeInfoCard({required this.client});
  final Client client;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final isTerminal = client.type_() == ClientType.terminal;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: c.accentPrimarySoft,
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(
              isTerminal ? Icons.terminal_rounded : Icons.hub_outlined,
              size: 20,
              color: c.accentPrimary,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            isTerminal
                ? st('远端正在使用本机终端会话')
                : st('远端正在使用本机端口转发隧道'),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          if (client.portForward.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              'TCP: ${client.portForward}',
              style: TextStyle(
                fontFamily: SolunarTheme.monoFont,
                fontSize: 11.5,
                color: c.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CmHeader extends StatefulWidget {
  final Client client;

  const _CmHeader({Key? key, required this.client}) : super(key: key);

  @override
  State<_CmHeader> createState() => _CmHeaderState();
}

class _CmHeaderState extends State<_CmHeader>
    with AutomaticKeepAliveClientMixin {
  Client get client => widget.client;

  final _time = 0.obs;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (client.authorized && !client.disconnected) {
        _time.value = _time.value + 1;
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      gFFI.serverModel.tabController.onSelected?.call(client.id.toString());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _sessionTypeLabel() {
    switch (client.type_()) {
      case ClientType.terminal:
        return st('远程终端');
      case ClientType.file:
        return st('文件传输');
      case ClientType.camera:
        return st('查看摄像头');
      case ClientType.portForward:
        return client.portForward.isNotEmpty
            ? 'TCP ${client.portForward}'
            : st('TCP 隧道');
      case ClientType.remote:
        return st('桌面控制');
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.solunar;
    final isConnected = client.authorized && !client.disconnected;
    final isWaitingApproval = !client.authorized;
    final statusColor = isConnected
        ? c.statusOnline
        : (isWaitingApproval ? c.accentSolar : c.statusOffline);

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: c.borderDefault),
        gradient: RadialGradient(
          center: const Alignment(0.95, -0.9),
          radius: 1.5,
          colors: [
            c.accentPrimary.withOpacity(c.isDark ? 0.14 : 0.07),
            c.bgSurface,
          ],
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _buildClientAvatar(c),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        client.name.isNotEmpty ? client.name : client.peerId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                          height: 1.2,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: c.accentPrimarySoft,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        _sessionTypeLabel(),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: c.accentPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Text(
                      client.peerId,
                      style: TextStyle(
                        fontFamily: SolunarTheme.monoFont,
                        fontSize: 11.5,
                        color: c.textSecondary,
                        letterSpacing: 0.3,
                      ),
                    ),
                    const Spacer(),
                    if (client.authorized)
                      Obx(
                        () => Text(
                          formatDurationToTime(
                            Duration(seconds: _time.value),
                          ),
                          style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: statusColor,
                          ),
                        ),
                      )
                    else
                      Text(
                        st('请求控制你的设备...'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: c.accentSolar,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  bool get wantKeepAlive => true;

  Widget _buildClientAvatar(SolunarColors c) {
    return buildAvatarWidget(
          avatar: client.avatar,
          size: 40,
          borderRadius: 10,
          fallback: _buildInitialAvatar(c),
        ) ??
        _buildInitialAvatar(c);
  }

  Widget _buildInitialAvatar(SolunarColors c) {
    final initial =
        client.name.isNotEmpty ? client.name[0].toUpperCase() : '?';
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        gradient: c.primaryBtnGradient,
        borderRadius: BorderRadius.circular(10),
        boxShadow: [
          BoxShadow(
            color: c.accentPrimary.withOpacity(0.24),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Text(
        initial,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          color: Colors.white,
          fontSize: 18,
        ),
      ),
    );
  }
}

class _PrivilegeBoard extends StatefulWidget {
  final Client client;

  const _PrivilegeBoard({Key? key, required this.client}) : super(key: key);

  @override
  State<StatefulWidget> createState() => _PrivilegeBoardState();
}

class _PrivilegeBoardState extends State<_PrivilegeBoard> {
  late final client = widget.client;

  Widget _buildPermissionTile(
    SolunarColors c, {
    required bool enabled,
    required IconData iconData,
    required ValueChanged<bool> onTap,
    required String shortLabelKey,
    required String fullLabelKey,
    required bool canModify,
  }) {
    final tooltip =
        '${st(fullLabelKey)}: ${enabled ? st('已开启') : st('已关闭')}';
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 350),
      child: MouseRegion(
        cursor: canModify ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          onTap: canModify
              ? () => checkClickTime(widget.client.id, () => onTap(!enabled))
              : null,
          child: Opacity(
            opacity: canModify ? 1.0 : 0.65,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: enabled ? c.accentPrimarySoft : c.bgInput,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: enabled ? c.borderAccent : c.borderSubtle,
                  width: 1,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    iconData,
                    size: 16,
                    color: enabled ? c.accentPrimary : c.textTertiary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      st(shortLabelKey),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            enabled ? FontWeight.w600 : FontWeight.w500,
                        color: enabled ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: enabled
                          ? c.accentPrimary
                          : c.textTertiary.withOpacity(0.28),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final canModifyPermission =
        bind.mainGetBuildinOption(key: kOptionEnablePermChangeInAcceptWindow) !=
            'N';

    final tiles = client.type_() == ClientType.camera
        ? [
            _buildPermissionTile(
              c,
              enabled: client.audio,
              iconData: Icons.volume_up_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "audio", enabled: enabled);
                setState(() => client.audio = enabled);
              },
              shortLabelKey: '系统音频',
              fullLabelKey: '允许音频',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.recording,
              iconData: Icons.videocam_outlined,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "recording", enabled: enabled);
                setState(() => client.recording = enabled);
              },
              shortLabelKey: '会话录制',
              fullLabelKey: '允许录制会话',
              canModify: canModifyPermission,
            ),
          ]
        : [
            _buildPermissionTile(
              c,
              enabled: client.keyboard,
              iconData: Icons.keyboard_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "keyboard", enabled: enabled);
                setState(() => client.keyboard = enabled);
              },
              shortLabelKey: '键鼠控制',
              fullLabelKey: '允许键盘与鼠标',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.clipboard,
              iconData: Icons.content_paste_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "clipboard", enabled: enabled);
                setState(() => client.clipboard = enabled);
              },
              shortLabelKey: '剪贴板',
              fullLabelKey: '允许剪贴板',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.audio,
              iconData: Icons.volume_up_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "audio", enabled: enabled);
                setState(() => client.audio = enabled);
              },
              shortLabelKey: '系统音频',
              fullLabelKey: '允许音频',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.file,
              iconData: Icons.folder_outlined,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "file", enabled: enabled);
                setState(() => client.file = enabled);
              },
              shortLabelKey: '文件传输',
              fullLabelKey: '允许文件传输',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.restart,
              iconData: Icons.restart_alt_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "restart", enabled: enabled);
                setState(() => client.restart = enabled);
              },
              shortLabelKey: '远程重启',
              fullLabelKey: '允许远程重启',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.recording,
              iconData: Icons.videocam_outlined,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "recording", enabled: enabled);
                setState(() => client.recording = enabled);
              },
              shortLabelKey: '会话录制',
              fullLabelKey: '允许录制会话',
              canModify: canModifyPermission,
            ),
            // only windows support block input
            if (isWindows)
              _buildPermissionTile(
                c,
                enabled: client.blockInput,
                iconData: Icons.block_rounded,
                onTap: (enabled) {
                  bind.cmSwitchPermission(
                      connId: client.id, name: "block_input", enabled: enabled);
                  setState(() => client.blockInput = enabled);
                },
                shortLabelKey: '锁定输入',
                fullLabelKey: '允许锁定用户输入',
                canModify: canModifyPermission,
              ),
            if (bind.mainSupportedPrivacyModeImpls() != '[]')
              _buildPermissionTile(
                c,
                enabled: client.privacyMode,
                iconData: Icons.visibility_off_outlined,
                onTap: (enabled) {
                  bind.cmSwitchPermission(
                      connId: client.id,
                      name: "privacy_mode",
                      enabled: enabled);
                  setState(() => client.privacyMode = enabled);
                },
                shortLabelKey: '隐私黑屏',
                fullLabelKey: '允许隐私模式',
                canModify: canModifyPermission,
              ),
          ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 11),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                st('权限控制'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: c.textTertiary,
                  letterSpacing: 0.3,
                ),
              ),
              Text(
                canModifyPermission ? st('点击切换') : st('只读'),
                style: TextStyle(
                  fontSize: 10.5,
                  color: c.textTertiary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 3.15,
            children: tiles,
          ),
        ],
      ),
    );
  }
}

class _CmControlPanel extends StatelessWidget {
  final Client client;

  const _CmControlPanel({Key? key, required this.client}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return client.authorized
        ? client.disconnected
            ? _buildDisconnected(context)
            : _buildAuthorized(context)
        : _buildUnAuthorized(context);
  }

  Widget _actionBtn({
    required String label,
    required VoidCallback onPressed,
    IconData? icon,
    SolunarButtonVariant variant = SolunarButtonVariant.secondary,
    String? tooltip,
  }) {
    final btn = SizedBox(
      width: double.infinity,
      child: SolunarButton(
        label: label,
        icon: icon,
        variant: variant,
        small: true,
        onPressed: () => checkClickTime(client.id, onPressed),
      ),
    );
    if (tooltip != null && tooltip.isNotEmpty) {
      return Tooltip(message: tooltip, child: btn);
    }
    return btn;
  }

  Widget _buildAudioInputBtn(BuildContext context) {
    final c = context.solunar;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTapDown: (details) => checkClickTime(client.id, () async {
          final devicesInfo = await AudioInput.getDevicesInfo(true, true);
          List<String> devices = devicesInfo['devices'] as List<String>;
          if (devices.isEmpty) {
            msgBox(
              gFFI.sessionId,
              'custom-nocancel-info',
              'Prompt',
              'no_audio_input_device_tip',
              '',
              gFFI.dialogManager,
            );
            return;
          }

          String currentDevice = devicesInfo['current'] as String;
          final x = details.globalPosition.dx;
          final y = details.globalPosition.dy;
          final position = RelativeRect.fromLTRB(x, y, x, y);
          showMenu(
            context: context,
            position: position,
            color: c.bgSurfaceElevated,
            items: devices
                .map((d) => PopupMenuItem<String>(
                      value: d,
                      height: 28,
                      padding: EdgeInsets.zero,
                      onTap: () => AudioInput.setDevice(d, true, true),
                      child: IgnorePointer(
                        child: RadioMenuButton(
                          value: d,
                          groupValue: currentDevice,
                          onChanged: (v) {
                            if (v != null) {
                              AudioInput.setDevice(v, true, true);
                            }
                          },
                          child: Container(
                            constraints: BoxConstraints(
                              maxWidth:
                                  kConnectionManagerWindowSizeClosedChat.width -
                                      80,
                            ),
                            child: Text(
                              d,
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ))
                .toList(),
          );
        }),
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            gradient: c.primaryBtnGradient,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.mic_rounded, size: 14, color: Colors.white),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  st('音频输入'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAuthorized(BuildContext context) {
    final c = context.solunar;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (client.inVoiceCall) ...[
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: c.statusOnlineSoft,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.statusOnline.withOpacity(0.35)),
            ),
            child: Row(
              children: [
                Expanded(child: _buildAudioInputBtn(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: _actionBtn(
                    label: '结束语音',
                    icon: Icons.call_end_rounded,
                    variant: SolunarButtonVariant.danger,
                    onPressed: closeVoiceCall,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (client.incomingVoiceCall) ...[
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: c.accentSolarSoft,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.accentSolar.withOpacity(0.42)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  st('语音通话请求'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: c.accentSolar,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: _actionBtn(
                        label: '允许',
                        icon: Icons.call_rounded,
                        variant: SolunarButtonVariant.primary,
                        onPressed: () => handleVoiceCall(true),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _actionBtn(
                        label: '拒绝',
                        icon: Icons.phone_disabled_rounded,
                        variant: SolunarButtonVariant.danger,
                        onPressed: () => handleVoiceCall(false),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (client.fromSwitch) ...[
          _actionBtn(
            label: '交换控制方',
            icon: Icons.reply_rounded,
            variant: SolunarButtonVariant.secondary,
            onPressed: () => handleSwitchBack(context),
          ),
          const SizedBox(height: 8),
        ],
        _actionBtn(
          label: '断开连接',
          icon: Icons.link_off_rounded,
          variant: SolunarButtonVariant.danger,
          onPressed: handleDisconnect,
        ),
      ],
    );
  }

  Widget _buildDisconnected(BuildContext context) {
    return _actionBtn(
      label: '关闭',
      variant: SolunarButtonVariant.secondary,
      onPressed: handleClose,
    );
  }

  Widget _buildUnAuthorized(BuildContext context) {
    final bool canElevate = bind.cmCanElevate();
    final model = Provider.of<ServerModel>(context);
    final showElevation = canElevate &&
        model.showElevation &&
        client.type_() == ClientType.remote &&
        bind.mainGetBuildinOption(
                key: kOptionHideElevateButtonInAcceptWindow) !=
            'Y';
    final showAccept = model.approveMode != 'password';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showElevation && showAccept) ...[
          _actionBtn(
            label: '允许并 UAC 提权',
            icon: Icons.security_rounded,
            variant: SolunarButtonVariant.primary,
            tooltip: translate('accept_and_elevate_btn_tooltip'),
            onPressed: () {
              handleAccept(context);
              handleElevate(context);
              model.setCmDocked(true);
            },
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            if (showAccept) ...[
              Expanded(
                child: _actionBtn(
                  label: '允许',
                  variant: showElevation
                      ? SolunarButtonVariant.secondary
                      : SolunarButtonVariant.primary,
                  onPressed: () {
                    handleAccept(context);
                    model.setCmDocked(true);
                  },
                ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: _actionBtn(
                label: '拒绝',
                variant: SolunarButtonVariant.danger,
                onPressed: handleDisconnect,
              ),
            ),
          ],
        ),
      ],
    );
  }

  void handleDisconnect() {
    bind.cmCloseConnection(connId: client.id);
  }

  void handleAccept(BuildContext context) {
    final model = Provider.of<ServerModel>(context, listen: false);
    model.sendLoginResponse(client, true);
  }

  void handleElevate(BuildContext context) {
    final model = Provider.of<ServerModel>(context, listen: false);
    model.setShowElevation(false);
    bind.cmElevatePortable(connId: client.id);
  }

  void handleClose() async {
    await bind.cmRemoveDisconnectedConnection(connId: client.id);
    if (await bind.cmGetClientsLength() == 0) {
      windowManager.close();
    }
  }

  void handleSwitchBack(BuildContext context) {
    bind.cmSwitchBack(connId: client.id);
  }

  void handleVoiceCall(bool accept) {
    bind.cmHandleIncomingVoiceCall(id: client.id, accept: accept);
  }

  void closeVoiceCall() {
    bind.cmCloseVoiceCall(id: client.id);
  }
}

void checkClickTime(int id, Function() callback) async {
  if (allowRemoteCMModification()) {
    callback();
    return;
  }
  var clickCallbackTime = DateTime.now().millisecondsSinceEpoch;
  await bind.cmCheckClickTime(connId: id);
  Timer(const Duration(milliseconds: 120), () async {
    var d = clickCallbackTime - await bind.cmGetClickTime();
    if (d > 120) callback();
  });
}

bool allowRemoteCMModification() {
  return option2bool(kOptionAllowRemoteCmModification,
      bind.mainGetLocalOption(key: kOptionAllowRemoteCmModification));
}

class _FileTransferLogPage extends StatefulWidget {
  _FileTransferLogPage({Key? key}) : super(key: key);

  @override
  State<_FileTransferLogPage> createState() => __FileTransferLogPageState();
}

class __FileTransferLogPageState extends State<_FileTransferLogPage> {
  @override
  Widget build(BuildContext context) {
    return statusList();
  }

  Widget generateCard(SolunarColors c, Widget child) {
    return Container(
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: const BorderRadius.all(Radius.circular(10)),
        border: Border.all(color: c.borderSubtle),
      ),
      child: child,
    );
  }

  Widget iconLabel(SolunarColors c, CmFileLog item) {
    switch (item.action) {
      case CmFileAction.none:
        return const SizedBox.shrink();
      case CmFileAction.localToRemote:
      case CmFileAction.remoteToLocal:
        return Column(
          children: [
            Transform.rotate(
              angle: item.action == CmFileAction.remoteToLocal ? 0 : pi,
              child: SvgPicture.asset(
                "assets/arrow.svg",
                colorFilter: svgColor(c.textSecondary),
              ),
            ),
            Text(
              item.action == CmFileAction.remoteToLocal
                  ? translate('Send')
                  : translate('Receive'),
              style: TextStyle(fontSize: 10.5, color: c.textSecondary),
            ),
          ],
        );
      case CmFileAction.remove:
        return Column(
          children: [
            Icon(Icons.delete_outline_rounded, size: 18, color: c.statusDanger),
            Text(
              translate('Delete'),
              style: TextStyle(fontSize: 10.5, color: c.textSecondary),
            ),
          ],
        );
      case CmFileAction.createDir:
        return Column(
          children: [
            Icon(Icons.create_new_folder_outlined,
                size: 18, color: c.accentPrimary),
            Text(
              translate('Create Folder'),
              style: TextStyle(fontSize: 10.5, color: c.textSecondary),
            ),
          ],
        );
      case CmFileAction.rename:
        return Column(
          children: [
            Icon(Icons.drive_file_move_outlined,
                size: 18, color: c.textSecondary),
            Text(
              translate('Rename'),
              style: TextStyle(fontSize: 10.5, color: c.textSecondary),
            ),
          ],
        );
    }
  }

  Widget statusList() {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.all(10.0),
      child: Obx(() {
        final jobTable = gFFI.cmFileModel.currentJobTable;
        if (jobTable.isEmpty) {
          return Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SvgPicture.asset(
                  "assets/transfer.svg",
                  colorFilter: svgColor(c.textTertiary),
                  height: 30,
                ).paddingOnly(bottom: 8),
                Text(
                  st('暂无传输任务'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          );
        }

        return ListView.builder(
          controller: ScrollController(),
          itemCount: jobTable.length,
          itemBuilder: (BuildContext context, int index) {
            final item = jobTable[index];
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: generateCard(
                c,
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 48,
                      child: iconLabel(c, item),
                    ).paddingOnly(left: 8),
                    const SizedBox(width: 8.0),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ).paddingSymmetric(vertical: 6),
                          if (item.totalSize > 0)
                            Text(
                              '${translate("Total")} ${readableFileSize(item.totalSize.toDouble())}',
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textSecondary,
                              ),
                            ),
                          if (item.totalSize > 0)
                            Offstage(
                              offstage: item.state != JobState.inProgress,
                              child: Text(
                                '${translate("Speed")} ${readableFileSize(item.speed)}/s',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textSecondary,
                                ),
                              ),
                            ),
                          Offstage(
                            offstage: !(item.isTransfer() &&
                                item.state != JobState.inProgress),
                            child: Text(
                              translate(item.display()),
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textSecondary,
                              ),
                            ),
                          ),
                          if (item.totalSize > 0)
                            Offstage(
                              offstage: item.state != JobState.inProgress,
                              child: LinearPercentIndicator(
                                padding: const EdgeInsets.only(right: 12),
                                animateFromLastPercent: true,
                                center: Text(
                                  '${(item.finishedSize / item.totalSize * 100).toStringAsFixed(0)}%',
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: Colors.white,
                                  ),
                                ),
                                barRadius: const Radius.circular(99),
                                percent: (item.finishedSize / item.totalSize)
                                    .clamp(0.0, 1.0),
                                progressColor: c.accentPrimary,
                                backgroundColor: c.bgSurface,
                                lineHeight: 16,
                              ).paddingSymmetric(vertical: 8),
                            ),
                        ],
                      ),
                    ),
                  ],
                ).paddingSymmetric(vertical: 6),
              ),
            );
          },
        );
      }),
    );
  }
}
