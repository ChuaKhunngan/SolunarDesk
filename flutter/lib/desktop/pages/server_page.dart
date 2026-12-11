// SolunarDesk Connection Manager (--cm) window.

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/cm_file_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/theme/solunar_theme.dart';
import 'package:flutter_hbb/solunar/widgets/common_widgets.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:get/get.dart';
import 'package:percent_indicator/linear_percent_indicator.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_svg/flutter_svg.dart';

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
    with WindowListener, AutomaticKeepAliveClientMixin {
  final tabController = gFFI.serverModel.tabController;

  _DesktopServerPageState() {
    gFFI.ffiModel.updateEventListener(gFFI.sessionId, "");
    Get.put<DesktopTabController>(tabController);
    tabController.onRemoved = (_, id) {
      onRemoveId(id);
    };
  }

  @override
  void initState() {
    windowManager.addListener(this);
    // Sync SolunarDesk language in the separate --cm process.
    try {
      final rawLang = bind.mainGetLocalOption(key: 'lang');
      if (rawLang.isNotEmpty) {
        SolunarI18n.setLanguage(SolunarI18n.displayFromCode(rawLang));
      }
    } catch (_) {}
    super.initState();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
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
    final pref = MyTheme.getThemeModePreference();
    final isDark = pref == ThemeMode.dark ||
        (pref == ThemeMode.system &&
            MediaQuery.platformBrightnessOf(context) == Brightness.dark);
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
    final mergedExtensions = <ThemeExtension<dynamic>>[
      for (final ext in parentTheme.extensions.values)
        if (!overrideTypes.contains(ext.type)) ext,
      c,
      cmTabbarTheme,
    ];

    return baseSolunar.copyWith(
      scaffoldBackgroundColor: c.bgWindow,
      cardColor: c.bgSurface,
      hoverColor: c.bgSurfaceHover,
      extensions: mergedExtensions,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cmTheme = _buildSolunarCmTheme(context);
    final c = cmTheme.extension<SolunarColors>() ?? SolunarColors.lunar;

    return Theme(
      data: cmTheme,
      child: MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: gFFI.serverModel),
          ChangeNotifierProvider.value(value: gFFI.chatModel),
        ],
        child: Consumer<ServerModel>(
          builder: (context, serverModel, child) {
            final body = Scaffold(
              backgroundColor: c.bgWindow,
              body: ConnectionManager(),
            );
            return isLinux
                ? buildVirtualWindowFrame(context, body)
                : workaroundWindowBorder(
                    context,
                    Container(
                      decoration: BoxDecoration(
                        color: c.bgWindow,
                        border: Border.all(color: c.borderDefault),
                      ),
                      child: body,
                    ),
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
    gFFI.serverModel.tabController.onSelected = (client_id_str) {
      final client_id = int.tryParse(client_id_str);
      if (client_id != null) {
        final client =
            gFFI.serverModel.clients.firstWhereOrNull((e) => e.id == client_id);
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

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final serverModel = Provider.of<ServerModel>(context);
    pointerHandler(PointerEvent e) {
      if (serverModel.cmHiddenTimer != null) {
        serverModel.cmHiddenTimer!.cancel();
        serverModel.cmHiddenTimer = null;
        debugPrint("CM hidden timer has been canceled");
      }
    }

    return serverModel.clients.isEmpty
        ? Column(
            children: [
              buildTitleBar(),
              Expanded(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SolunarBrandMark(),
                      const SizedBox(height: 10),
                      Text(
                        st('等待连接...'),
                        style: TextStyle(
                          fontSize: 13,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          )
        : Listener(
            onPointerDown: pointerHandler,
            onPointerMove: pointerHandler,
            child: DesktopTab(
              showLogo: false,
              showTitle: false,
              showMaximize: false,
              showMinimize: true,
              showClose: true,
              onWindowCloseButton: handleWindowCloseButton,
              controller: serverModel.tabController,
              selectedBorderColor: c.accentPrimary,
              selectedTabBackgroundColor: c.bgSurface,
              unSelectedTabBackgroundColor: c.bgSidebar,
              maxLabelWidth: 112,
              tail: null,
              tabBuilder: (key, icon, label, themeConf) {
                final client = serverModel.clients
                    .firstWhereOrNull((client) => client.id.toString() == key);
                return Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(right: 6),
                      child: SolunarBrandMark(),
                    ),
                    Tooltip(
                      message: key,
                      waitDuration: const Duration(seconds: 1),
                      child: label,
                    ),
                    unreadMessageCountBuilder(client?.unreadChatMessageCount)
                        .marginOnly(left: 4),
                  ],
                );
              },
              pageViewBuilder: (pageView) => LayoutBuilder(
                builder: (context, constrains) {
                  var borderWidth = 0.0;
                  if (constrains.maxWidth >
                      kConnectionManagerWindowSizeClosedChat.width) {
                    borderWidth = kConnectionManagerWindowSizeOpenChat.width -
                        constrains.maxWidth;
                  } else {
                    borderWidth = kConnectionManagerWindowSizeClosedChat.width -
                        constrains.maxWidth;
                  }
                  if (borderWidth < 0 || borderWidth > 50) {
                    borderWidth = 0;
                  }
                  final realClosedWidth =
                      kConnectionManagerWindowSizeClosedChat.width -
                          borderWidth;
                  final realChatPageWidth =
                      constrains.maxWidth - realClosedWidth;
                  final row = Row(children: [
                    if (constrains.maxWidth >
                        kConnectionManagerWindowSizeClosedChat.width)
                      Consumer<ChatModel>(
                        builder: (_, model, child) => SizedBox(
                          width: realChatPageWidth,
                          child: Container(
                            decoration: BoxDecoration(
                              color: c.bgSidebar,
                              border: Border(
                                right: BorderSide(color: c.borderSubtle),
                              ),
                            ),
                            child: allowRemoteCMModification()
                                ? buildSidePage()
                                : buildRemoteBlock(
                                    child: buildSidePage(),
                                    block: _sidePageBlock,
                                    mask: true,
                                  ),
                          ),
                        ),
                      ),
                    SizedBox(
                      width: realClosedWidth,
                      child: SizedBox(
                        width: realClosedWidth,
                        child: allowRemoteCMModification()
                            ? pageView
                            : buildRemoteBlock(
                                child: _buildKeyEventBlock(pageView),
                                block: _controlPageBlock,
                                mask: false,
                              ),
                      ),
                    ),
                  ]);
                  return Container(
                    color: c.bgWindow,
                    child: row,
                  );
                },
              ),
            ),
          );
  }

  Widget buildSidePage() {
    final selected = gFFI.serverModel.tabController.state.value.selected;
    if (selected < 0 || selected >= gFFI.serverModel.clients.length) {
      return const Offstage();
    }
    final clientType = gFFI.serverModel.clients[selected].type_();
    if (clientType == ClientType.file) {
      return _FileTransferLogPage();
    } else {
      return ChatPage(type: ChatPageType.desktopCM);
    }
  }

  Widget _buildKeyEventBlock(Widget child) {
    return ExcludeFocus(child: child, excluding: true);
  }

  Widget buildTitleBar() {
    final c = context.solunar;
    return Container(
      height: kDesktopRemoteTabBarHeight,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: c.bgSidebar,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const _AppIcon(),
          const SizedBox(width: 8),
          Text(
            'SolunarDesk',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          ),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) {
                windowManager.startDragging();
              },
              child: const SizedBox.expand(),
            ),
          ),
          const SizedBox(width: 4.0),
          const _CloseButton(),
        ],
      ),
    );
  }

  Widget buildScrollJumper() {
    final offstage = gFFI.serverModel.clients.length < 2;
    final sc = gFFI.serverModel.tabController.state.value.scrollController;
    return Offstage(
      offstage: offstage,
      child: Row(
        children: [
          ActionIcon(icon: Icons.arrow_left, iconSize: 22, onTap: sc.backward),
          ActionIcon(icon: Icons.arrow_right, iconSize: 22, onTap: sc.forward),
        ],
      ),
    );
  }

  Future<bool> handleWindowCloseButton() async {
    var tabController = gFFI.serverModel.tabController;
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

Widget buildConnectionCard(Client client) {
  return Consumer<ServerModel>(
    builder: (context, value, child) => Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        key: ValueKey(client.id),
        children: [
          _CmHeader(client: client),
          if (!(client.type_() == ClientType.file ||
              client.type_() == ClientType.portForward ||
              client.type_() == ClientType.terminal ||
              client.disconnected)) ...[
            const SizedBox(height: 10),
            _PrivilegeBoard(client: client),
          ],
          const Spacer(),
          _CmControlPanel(client: client),
        ],
      ),
    ),
  );
}

class _AppIcon extends StatelessWidget {
  const _AppIcon({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return const SolunarBrandMark();
  }
}

class _CloseButton extends StatelessWidget {
  const _CloseButton({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SolunarIconButton(
      icon: Icons.close_rounded,
      size: 26,
      iconSize: 15,
      tooltip: '关闭',
      onPressed: () {
        windowManager.close();
      },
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
    // Call onSelected in post frame callback, since we cannot guarantee that the callback will not call setState.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      gFFI.serverModel.tabController.onSelected?.call(client.id.toString());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String? _sessionTypeBadge() {
    switch (client.type_()) {
      case ClientType.terminal:
        return st('远程终端');
      case ClientType.file:
        return st('文件传输');
      case ClientType.camera:
        return st('查看摄像头');
      default:
        if (client.portForward.isNotEmpty) {
          return 'TCP: ${client.portForward}';
        }
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.solunar;
    final typeBadge = _sessionTypeBadge();
    final isConnected = client.authorized && !client.disconnected;
    final isWaitingApproval = !client.authorized;
    final statusColor = isConnected
        ? c.statusOnline
        : (isWaitingApproval ? c.accentSolar : c.statusOffline);
    final statusText = isConnected
        ? st('已连接')
        : (client.disconnected ? st('已断开') : st('请求控制你的设备...'));

    final showSideBtn = client.authorized &&
        (client.type_() == ClientType.remote ||
            client.type_() == ClientType.file ||
            client.type_() == ClientType.camera);

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.borderDefault),
        gradient: RadialGradient(
          center: const Alignment(0.95, -0.9),
          radius: 1.5,
          colors: [
            c.accentPrimary.withOpacity(c.isDark ? 0.16 : 0.08),
            c.bgSurface,
          ],
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildClientAvatar(c),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  client.name.isNotEmpty ? client.name : client.peerId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                    height: 1.2,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  client.peerId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 12,
                    color: c.textSecondary,
                    letterSpacing: 0.4,
                  ),
                ),
                if (typeBadge != null) ...[
                  const SizedBox(height: 5),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: c.accentPrimarySoft,
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      typeBadge,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: c.accentPrimary,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: statusColor,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: statusColor,
                        ),
                      ),
                    ),
                    if (client.authorized) ...[
                      const SizedBox(width: 8),
                      Obx(
                        () => Text(
                          formatDurationToTime(
                            Duration(seconds: _time.value),
                          ),
                          style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 11.5,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (showSideBtn) ...[
            const SizedBox(width: 4),
            SolunarIconButton(
              icon: client.type_() == ClientType.file
                  ? Icons.folder_outlined
                  : Icons.chat_bubble_outline_rounded,
              size: 30,
              iconSize: 15,
              tooltip: client.type_() == ClientType.file ? '文件传输' : '会话聊天',
              onPressed: () => checkClickTime(client.id, () {
                if (client.type_() == ClientType.file) {
                  gFFI.chatModel.toggleCMFilePage();
                } else {
                  gFFI.chatModel
                      .toggleCMChatPage(MessageKey(client.peerId, client.id));
                }
              }),
            ),
          ],
        ],
      ),
    );
  }

  @override
  bool get wantKeepAlive => true;

  Widget _buildClientAvatar(SolunarColors c) {
    return buildAvatarWidget(
          avatar: client.avatar,
          size: 48,
          borderRadius: 12,
          fallback: _buildInitialAvatar(c),
        ) ??
        _buildInitialAvatar(c);
  }

  Widget _buildInitialAvatar(SolunarColors c) {
    final initial =
        client.name.isNotEmpty ? client.name[0].toUpperCase() : '?';
    return Container(
      width: 48,
      height: 48,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        gradient: c.primaryBtnGradient,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: c.accentPrimary.withOpacity(0.28),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Text(
        initial,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          color: Colors.white,
          fontSize: 22,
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
    required String labelKey,
    required bool canModify,
  }) {
    final tooltip =
        '${st(labelKey)}: ${enabled ? st('已开启') : st('已关闭')}';
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 250),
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
              decoration: BoxDecoration(
                color: enabled ? c.bgSurfaceElevated : c.bgInput,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: enabled ? c.borderAccent : c.borderSubtle,
                  width: 1,
                ),
              ),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Icon(
                    iconData,
                    size: 19,
                    color: enabled ? c.accentPrimary : c.textTertiary,
                  ),
                  Positioned(
                    top: 6,
                    right: 6,
                    child: Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: enabled ? c.accentPrimary : Colors.transparent,
                      ),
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
    const crossAxisCount = 4;
    const spacing = 8.0;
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
              labelKey: '允许音频',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.recording,
              iconData: Icons.videocam_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "recording", enabled: enabled);
                setState(() => client.recording = enabled);
              },
              labelKey: '允许录制会话',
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
              labelKey: '允许键盘与鼠标',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.clipboard,
              iconData: Icons.assignment_outlined,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "clipboard", enabled: enabled);
                setState(() => client.clipboard = enabled);
              },
              labelKey: '允许剪贴板',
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
              labelKey: '允许音频',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.file,
              iconData: Icons.upload_file_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "file", enabled: enabled);
                setState(() => client.file = enabled);
              },
              labelKey: '允许文件传输',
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
              labelKey: '允许远程重启',
              canModify: canModifyPermission,
            ),
            _buildPermissionTile(
              c,
              enabled: client.recording,
              iconData: Icons.videocam_rounded,
              onTap: (enabled) {
                bind.cmSwitchPermission(
                    connId: client.id, name: "recording", enabled: enabled);
                setState(() => client.recording = enabled);
              },
              labelKey: '允许录制会话',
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
                labelKey: '允许锁定用户输入',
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
                labelKey: '允许隐私模式',
                canModify: canModifyPermission,
              ),
          ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 12),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(14),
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
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: c.textTertiary,
                  letterSpacing: 0.4,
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
          const SizedBox(height: 10),
          GridView.count(
            crossAxisCount: crossAxisCount,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: spacing,
            crossAxisSpacing: spacing,
            childAspectRatio: 1.25,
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
              const Icon(Icons.call_rounded, size: 14, color: Colors.white),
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
    final bool canElevate = bind.cmCanElevate();
    final model = Provider.of<ServerModel>(context);
    final showElevation = canElevate &&
        model.showElevation &&
        client.type_() == ClientType.remote;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (client.inVoiceCall) ...[
          Row(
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
          const SizedBox(height: 8),
        ],
        if (client.incomingVoiceCall) ...[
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
        if (showElevation) ...[
          _actionBtn(
            label: '提升权限',
            icon: Icons.security_rounded,
            variant: SolunarButtonVariant.primary,
            onPressed: () {
              handleElevate(context);
              windowManager.minimize();
            },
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
            label: '允许并提权',
            icon: Icons.security_rounded,
            variant: SolunarButtonVariant.primary,
            tooltip: translate('accept_and_elevate_btn_tooltip'),
            onPressed: () {
              handleAccept(context);
              handleElevate(context);
              windowManager.minimize();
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
                    windowManager.minimize();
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
        color: c.bgSurface,
        borderRadius: const BorderRadius.all(Radius.circular(12)),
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
              style: TextStyle(fontSize: 11, color: c.textSecondary),
            ),
          ],
        );
      case CmFileAction.remove:
        return Column(
          children: [
            Icon(Icons.delete_outline_rounded, color: c.statusDanger),
            Text(
              translate('Delete'),
              style: TextStyle(fontSize: 11, color: c.textSecondary),
            ),
          ],
        );
      case CmFileAction.createDir:
        return Column(
          children: [
            Icon(Icons.create_new_folder_outlined, color: c.accentPrimary),
            Text(
              translate('Create Folder'),
              style: TextStyle(fontSize: 11, color: c.textSecondary),
            ),
          ],
        );
      case CmFileAction.rename:
        return Column(
          children: [
            Icon(Icons.drive_file_move_outlined, color: c.textSecondary),
            Text(
              translate('Rename'),
              style: TextStyle(fontSize: 11, color: c.textSecondary),
            ),
          ],
        );
    }
  }

  Widget statusList() {
    final c = context.solunar;
    return PreferredSize(
      preferredSize: const Size(200, double.infinity),
      child: Container(
        padding: const EdgeInsets.all(12.0),
        child: Obx(() {
          final jobTable = gFFI.cmFileModel.currentJobTable;
          statusListView(List<CmFileLog> jobs) => ListView.builder(
                controller: ScrollController(),
                itemCount: jobs.length,
                itemBuilder: (BuildContext context, int index) {
                  final item = jobs[index];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: generateCard(
                      c,
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              SizedBox(
                                width: 52,
                                child: iconLabel(c, item),
                              ).paddingOnly(left: 12),
                              const SizedBox(width: 12.0),
                              Expanded(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.fileName,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ).paddingSymmetric(vertical: 8),
                                    if (item.totalSize > 0)
                                      Text(
                                        '${translate("Total")} ${readableFileSize(item.totalSize.toDouble())}',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    if (item.totalSize > 0)
                                      Offstage(
                                        offstage:
                                            item.state != JobState.inProgress,
                                        child: Text(
                                          '${translate("Speed")} ${readableFileSize(item.speed)}/s',
                                          style: TextStyle(
                                            fontSize: 11.5,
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
                                          fontSize: 11.5,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    ),
                                    if (item.totalSize > 0)
                                      Offstage(
                                        offstage:
                                            item.state != JobState.inProgress,
                                        child: LinearPercentIndicator(
                                          padding:
                                              const EdgeInsets.only(right: 15),
                                          animateFromLastPercent: true,
                                          center: Text(
                                            '${(item.finishedSize / item.totalSize * 100).toStringAsFixed(0)}%',
                                            style: const TextStyle(
                                              fontSize: 10.5,
                                              color: Colors.white,
                                            ),
                                          ),
                                          barRadius: const Radius.circular(99),
                                          percent:
                                              item.finishedSize / item.totalSize,
                                          progressColor: c.accentPrimary,
                                          backgroundColor: c.bgInput,
                                          lineHeight:
                                              kDesktopFileTransferRowHeight,
                                        ).paddingSymmetric(vertical: 12),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ],
                      ).paddingSymmetric(vertical: 8),
                    ),
                  );
                },
              );

          return jobTable.isEmpty
              ? generateCard(
                  c,
                  Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SvgPicture.asset(
                          "assets/transfer.svg",
                          colorFilter: svgColor(c.textTertiary),
                          height: 36,
                        ).paddingOnly(bottom: 10),
                        Text(
                          translate("No transfers in progress"),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            color: c.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : statusListView(jobTable);
        }),
      ),
    );
  }
}
