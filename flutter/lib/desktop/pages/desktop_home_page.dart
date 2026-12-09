import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/custom_password.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/connection_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/widgets/solunar_widgets.dart';
import 'package:flutter_hbb/desktop/widgets/update_progress.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/theme/solunar_theme.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;

const String kSolunarOptionAutoMode = 'solunar-auto-mode';
const String kSolunarOptionNetKernelInfo = 'solunar-net-kernel-info';
const String kSolunarOptionNetPluginPath = 'solunar-net-plugin-path';

class DesktopHomePage extends StatefulWidget {
  const DesktopHomePage({Key? key}) : super(key: key);

  @override
  State<DesktopHomePage> createState() => _DesktopHomePageState();
}

const borderColor = Color(0xFF2F65BA);

class _DesktopHomePageState extends State<DesktopHomePage>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  final _leftPaneScrollController = ScrollController();

  @override
  bool get wantKeepAlive => true;
  var systemError = '';
  StreamSubscription? _uniLinksSubscription;
  var svcStopped = false.obs;
  var watchIsCanScreenRecording = false;
  var watchIsProcessTrust = false;
  var watchIsInputMonitoring = false;
  var watchIsCanRecordAudio = false;
  Timer? _updateTimer;
  bool isCardClosed = false;

  bool _pwdVisible = false;
  bool _autoMode = true;
  String _kernelMode = 'builtin';
  String _kernelVersion = '0.1.0';
  String _kernelError = '';

  final RxBool _settingsHover = false.obs;
  final RxBool _block = false.obs;

  final GlobalKey _childKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = SolunarColors.of(context);
    final isIncomingOnly = bind.isIncomingOnly();

    return _buildBlock(
      child: Container(
        color: c.bg,
        child: Column(
          children: [
            _buildTopBar(context),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: isIncomingOnly
                    ? _buildLeftColumn(context, isIncomingOnly: true)
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            flex: 5,
                            child: _buildLeftColumn(context,
                                isIncomingOnly: false),
                          ),
                          const SizedBox(width: 20),
                          const Expanded(
                            flex: 7,
                            child: ConnectionPage(),
                          ),
                        ],
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBlock({required Widget child}) {
    return buildRemoteBlock(
        block: _block, mask: true, use: canBeBlocked, child: child);
  }

  Widget _buildTopBar(BuildContext context) {
    final c = SolunarColors.of(context);
    final isPlugin = _kernelMode == 'plugin';
    final kernelLabel = isPlugin
        ? '外部内核 v$_kernelVersion'
        : '内置内核 v$_kernelVersion';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          bottom: BorderSide(color: c.border, width: 1),
        ),
      ),
      child: Row(
        children: [
          const SolunarBrandMark(size: 24, showTitle: true),
          const Spacer(),
          if (!bind.isOutgoingOnly()) ...[
            Obx(() => _buildTopStatusPill()),
            const SizedBox(width: 10),
          ],
          if (!bind.isDisableSettings()) ...[
            SolunarProBadge(
              label: _kernelError.isNotEmpty ? '$kernelLabel (回退)' : kernelLabel,
              tooltip: '点击查看网络内核设置',
              onTap: DesktopTabPage.onAddSetting,
            ),
            const SizedBox(width: 8),
            Tooltip(
              message: '高级配置',
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                onEnter: (_) => _settingsHover.value = true,
                onExit: (_) => _settingsHover.value = false,
                child: GestureDetector(
                  onTap: DesktopTabPage.onAddSetting,
                  child: Obx(
                    () => AnimatedContainer(
                      duration: const Duration(milliseconds: 120),
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: _settingsHover.value
                            ? c.surface2
                            : Colors.transparent,
                        borderRadius:
                            BorderRadius.circular(SolunarTheme.radiusSm),
                      ),
                      child: Icon(
                        Icons.settings_outlined,
                        size: 18,
                        color: _settingsHover.value ? c.text : c.muted,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTopStatusPill() {
    final stopped = svcStopped.value;
    final status = stateGlobal.svcStatus.value;

    if (stopped) {
      return const SolunarStatusPill(
        label: '仅呼出模式 · 已暂停被控',
        tone: SolunarStatusTone.warn,
        pulsing: false,
      );
    }
    if (status == SvcStatus.ready) {
      return const SolunarStatusPill(
        label: '已就绪 · P2P 直连可用',
        tone: SolunarStatusTone.ok,
        pulsing: true,
      );
    }
    if (status == SvcStatus.connecting) {
      return SolunarStatusPill(
        label: translate('connecting_status'),
        tone: SolunarStatusTone.warn,
        pulsing: false,
      );
    }
    return SolunarStatusPill(
      label: translate('not_ready_status'),
      tone: SolunarStatusTone.err,
      pulsing: false,
    );
  }

  Widget _buildLeftColumn(BuildContext context,
      {required bool isIncomingOnly}) {
    final isOutgoingOnly = bind.isOutgoingOnly();
    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: SingleChildScrollView(
        controller: _leftPaneScrollController,
        child: Column(
          key: _childKey,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!isOutgoingOnly) ...[
              _buildDeviceCodeCard(context),
              const SizedBox(height: 14),
              _buildPasswordRow(context),
              const SizedBox(height: 14),
            ],
            _buildCoreSwitchesCard(context, isOutgoingOnly: isOutgoingOnly),
            FutureBuilder<Widget>(
              future: Future.value(
                  Obx(() => buildHelpCards(stateGlobal.updateUrl.value))),
              builder: (_, data) {
                if (data.hasData) {
                  if (isIncomingOnly && isInHomePage()) {
                    Future.delayed(const Duration(milliseconds: 300), () {
                      _updateWindowSize();
                    });
                  }
                  return data.data!;
                }
                return const SizedBox.shrink();
              },
            ),
            if (isIncomingOnly) ...[
              const SizedBox(height: 12),
              OnlineStatusWidget(
                onSvcStatusChanged: () {
                  if (isInHomePage()) {
                    Future.delayed(const Duration(milliseconds: 300), () {
                      _updateWindowSize();
                    });
                  }
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDeviceCodeCard(BuildContext context) {
    return Consumer<ServerModel>(
      builder: (context, model, _) {
        return ValueListenableBuilder<TextEditingValue>(
          valueListenable: model.serverId,
          builder: (context, value, __) {
            return SolunarCodeCard(
              deviceId: value.text,
              title: '本机设备码',
              subtitle: '可发给对方连接',
              copyLabel: '复制本机 ID',
              copiedLabel: '已复制 ✓',
            );
          },
        );
      },
    );
  }

  Widget _buildPasswordRow(BuildContext context) {
    final c = SolunarColors.of(context);
    return Consumer<ServerModel>(
      builder: (context, model, _) {
        final showOneTime = model.approveMode != 'click' &&
            model.verificationMethod != kUsePermanentPassword;
        return ValueListenableBuilder<TextEditingValue>(
          valueListenable: model.serverPasswd,
          builder: (context, pwdVal, __) {
            final rawPwd = pwdVal.text;
            final displayPwd = !showOneTime
                ? (rawPwd.isEmpty ? '已启用固定密码' : rawPwd)
                : (_pwdVisible ? rawPwd : '••••••••');
            return SolunarCard(
              compact: true,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '临时访问密码',
                          style: TextStyle(fontSize: 12, color: c.muted),
                        ),
                        const SizedBox(height: 2),
                        GestureDetector(
                          onDoubleTap: () {
                            if (showOneTime && rawPwd.isNotEmpty) {
                              Clipboard.setData(ClipboardData(text: rawPwd));
                              showToast(translate('Copied'));
                            }
                          },
                          child: Text(
                            displayPwd,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                              letterSpacing: 2.0,
                              color: c.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (showOneTime) ...[
                    SolunarButton(
                      label: _pwdVisible ? '隐藏' : '显示',
                      variant: SolunarButtonVariant.secondary,
                      height: 28,
                      fontSize: 12,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      onPressed: () {
                        setState(() {
                          _pwdVisible = !_pwdVisible;
                        });
                      },
                    ),
                    const SizedBox(width: 6),
                    SolunarButton(
                      label: '↻',
                      variant: SolunarButtonVariant.secondary,
                      height: 28,
                      fontSize: 13,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      tooltip: '刷新密码',
                      onPressed: () => bind.mainUpdateTemporaryPassword(),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildCoreSwitchesCard(BuildContext context,
      {required bool isOutgoingOnly}) {
    final c = SolunarColors.of(context);
    return SolunarCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Switch 1: Auto Mode
          Row(
            children: [
              Text(
                '自动模式',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: c.text,
                ),
              ),
              const SizedBox(width: 8),
              SolunarProBadge(label: _autoMode ? '推荐' : '自定义'),
              const Spacer(),
              SolunarSwitch(
                value: _autoMode,
                onChanged: _onToggleAutoMode,
              ),
            ],
          ),
          const SizedBox(height: 10),
          SolunarInfoBanner(
            text: _autoMode
                ? '已一键启用最佳配置：激进 P2P 打洞 · 键鼠独立通道 · 硬件加速 · 自适应画质。'
                : '已切换为自定义模式：可在右上角「高级配置」中单独调整网络内核与传输策略。',
            tone: SolunarStatusTone.info,
          ),
          if (!isOutgoingOnly) ...[
            const SolunarDashedDivider(verticalPadding: 14),
            // Switch 2: Allow Remote Control
            Obx(() {
              final allowRemote = !svcStopped.value;
              return Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '允许被远程控制',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: c.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '关闭后本机仅可发起连接，不接受呼入',
                          style: TextStyle(fontSize: 12, color: c.muted),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SolunarSwitch(
                    value: allowRemote,
                    onChanged: (allow) async {
                      await start_service(allow);
                      if (mounted) {
                        svcStopped.value = !allow;
                      }
                    },
                  ),
                ],
              );
            }),
          ],
        ],
      ),
    );
  }

  Future<void> _onToggleAutoMode(bool enabled) async {
    setState(() {
      _autoMode = enabled;
    });
    await bind.mainSetOption(
      key: kSolunarOptionAutoMode,
      value: enabled ? 'Y' : '',
    );
  }

  Future<void> _refreshSolunarState() async {
    try {
      final autoVal = await bind.mainGetOption(key: kSolunarOptionAutoMode);
      final nextAuto = autoVal != '' && autoVal != 'N';
      final kernelJsonStr =
          await bind.mainGetOption(key: kSolunarOptionNetKernelInfo);
      String nextMode = _kernelMode;
      String nextVer = _kernelVersion;
      String nextErr = _kernelError;
      if (kernelJsonStr.isNotEmpty) {
        final decoded = jsonDecode(kernelJsonStr);
        if (decoded is Map<String, dynamic>) {
          nextMode = (decoded['mode'] ?? 'builtin').toString();
          nextVer = (decoded['version'] ?? '0.1.0').toString();
          nextErr = (decoded['error'] ?? '').toString();
        }
      }
      if (mounted &&
          (nextAuto != _autoMode ||
              nextMode != _kernelMode ||
              nextVer != _kernelVersion ||
              nextErr != _kernelError)) {
        setState(() {
          _autoMode = nextAuto;
          _kernelMode = nextMode;
          _kernelVersion = nextVer;
          _kernelError = nextErr;
        });
      }
    } catch (_) {}
  }

  Future<void> _refreshConnectStatus() async {
    try {
      final status =
          jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
      final statusNum = status['status_num'] as int;
      if (statusNum == 0) {
        stateGlobal.svcStatus.value = SvcStatus.connecting;
      } else if (statusNum == -1) {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      } else if (statusNum == 1) {
        stateGlobal.svcStatus.value = SvcStatus.ready;
      } else {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      }
      try {
        stateGlobal.videoConnCount.value = status['video_conn_count'] as int;
      } catch (_) {}
    } catch (_) {}
  }

  Widget buildHelpCards(String updateUrl) {
    if (isWindows &&
        !bind.isDisableInstallation() &&
        bind.mainIsInstalled() &&
        !bind.isOutgoingOnly() &&
        !mainGetBoolOptionSync(kOptionStopService) &&
        !bind.mainIsInstalledDaemon(prompt: false)) {
      return buildInstallCard('', 'install_daemon_tip', 'Install', () async {
        await rustDeskWinManager.closeAllSubWindows();
        await start_service(true);
      });
    }
    if (!bind.isCustomClient() &&
        updateUrl.isNotEmpty &&
        !isCardClosed &&
        bind.mainUriPrefixSync().contains('rustdesk')) {
      final isToUpdate = (isWindows || isMacOS) && bind.mainIsInstalled();
      String btnText = isToUpdate ? 'Update' : 'Download';
      GestureTapCallback onPressed = () async {
        final Uri url = Uri.parse('https://rustdesk.com/download');
        await launchUrl(url);
      };
      if (isToUpdate) {
        onPressed = () {
          handleUpdate(updateUrl);
        };
      }
      return buildInstallCard(
          'Status',
          '${translate("new-version-of-{${bind.mainGetAppNameSync()}}-tip")} (${bind.mainGetNewVersion()}).',
          btnText,
          onPressed,
          closeButton: true,
          help: isToUpdate ? 'Changelog' : null,
          link: isToUpdate
              ? 'https://github.com/rustdesk/rustdesk/releases/tag/${bind.mainGetNewVersion()}'
              : null);
    }
    if (systemError.isNotEmpty) {
      return buildInstallCard('', systemError, '', () {});
    }

    if (isWindows && !bind.isDisableInstallation()) {
      if (!bind.mainIsInstalled()) {
        return buildInstallCard(
            '', bind.isOutgoingOnly() ? '' : 'install_tip', 'Install',
            () async {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainGotoInstall();
        });
      } else if (bind.mainIsInstalledLowerVersion()) {
        return buildInstallCard(
            'Status', 'Your installation is lower version.', 'Click to upgrade',
            () async {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainUpdateMe();
        });
      }
    } else if (isMacOS) {
      final isOutgoingOnly = bind.isOutgoingOnly();
      if (!(isOutgoingOnly || bind.mainIsCanScreenRecording(prompt: false))) {
        return buildInstallCard('Permissions', 'config_screen', 'Configure',
            () async {
          bind.mainIsCanScreenRecording(prompt: true);
          launchUrl(Uri.parse(
              'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'));
          watchIsCanScreenRecording = true;
        }, help: 'Help', link: translate('doc_mac_permission'));
      } else if (!isOutgoingOnly && !bind.mainIsProcessTrusted(prompt: false)) {
        return buildInstallCard('Permissions', 'config_acc', 'Configure',
            () async {
          bind.mainIsProcessTrusted(prompt: true);
          watchIsProcessTrust = true;
        }, help: 'Help', link: translate('doc_mac_permission'));
      } else if (!bind.mainIsCanInputMonitoring(prompt: false)) {
        return buildInstallCard('Permissions', 'config_input', 'Configure',
            () async {
          bind.mainIsCanInputMonitoring(prompt: true);
          watchIsInputMonitoring = true;
        }, help: 'Help', link: translate('doc_mac_permission'));
      } else if (!isOutgoingOnly &&
          !svcStopped.value &&
          bind.mainIsInstalled() &&
          !bind.mainIsInstalledDaemon(prompt: false)) {
        return buildInstallCard('', 'install_daemon_tip', 'Install', () async {
          bind.mainIsInstalledDaemon(prompt: true);
        });
      }
    } else if (isLinux) {
      if (bind.isOutgoingOnly()) {
        return const SizedBox.shrink();
      }
      final linuxCards = <Widget>[];
      final drmSupported = bind.mainIsInstalled() &&
          bind.mainGetCommonSync(key: 'is-drm-capture-supported') == 'true';
      if (drmSupported && mainGetBoolOptionSync(kOptionAllowDrmCapture)) {
        // DRM capture reaches the session and the login screen: no warning.
      } else if (drmSupported &&
          !isOptionFixed(kOptionAllowDrmCapture) &&
          !bind.isDisableSettings()) {
        final currentIsWayland = bind.mainCurrentIsWayland();
        if (currentIsWayland || bind.mainIsLoginWayland()) {
          linuxCards.add(buildInstallCard(
              'Warning',
              currentIsWayland ? 'wayland-drm-tip' : 'login-wayland-drm-tip',
              'Enable', () async {
            await mainSetBoolOption(kOptionAllowDrmCapture, true);
            setState(() {});
          },
              marginTop: linuxCards.isEmpty ? 14.0 : 8.0,
              help: 'Help',
              link: currentIsWayland
                  ? 'https://rustdesk.com/docs/en/client/linux/#x11-required'
                  : 'https://rustdesk.com/docs/en/client/linux/#login-screen'));
        }
      } else if (bind.mainCurrentIsWayland()) {
        linuxCards.add(buildInstallCard(
            'Warning', 'wayland_experiment_tip', '', () async {},
            marginTop: linuxCards.isEmpty ? 14.0 : 8.0,
            help: 'Help',
            link: 'https://rustdesk.com/docs/en/client/linux/#x11-required'));
      } else if (bind.mainIsLoginWayland()) {
        linuxCards.add(buildInstallCard('Warning',
            'Login screen using Wayland is not supported', '', () async {},
            marginTop: linuxCards.isEmpty ? 14.0 : 8.0,
            help: 'Help',
            link: 'https://rustdesk.com/docs/en/client/linux/#login-screen'));
      }
      if (linuxCards.isNotEmpty) {
        return Column(children: linuxCards);
      }
    }
    if (bind.isIncomingOnly()) {
      final quitButtonText =
          bind.mainGetBuildinOption(key: kOptionQuitButtonText).trim();
      return Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Align(
          alignment: Alignment.centerRight,
          child: SolunarButton(
            label: quitButtonText.isEmpty ? translate('Quit') : quitButtonText,
            variant: SolunarButtonVariant.secondary,
            onPressed: () {
              SystemNavigator.pop();
              if (isWindows) {
                exit(0);
              }
            },
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget buildInstallCard(String title, String content, String btnText,
      GestureTapCallback onPressed,
      {double marginTop = 14.0,
      String? help,
      String? link,
      bool? closeButton,
      String? closeOption}) {
    if (bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y' &&
        content != 'install_daemon_tip') {
      return const SizedBox.shrink();
    }
    final c = SolunarColors.of(context);
    void closeCard() async {
      if (closeOption != null) {
        await bind.mainSetLocalOption(key: closeOption, value: 'N');
        if (bind.mainGetLocalOption(key: closeOption) == 'N') {
          setState(() {
            isCardClosed = true;
          });
        }
      } else {
        setState(() {
          isCardClosed = true;
        });
      }
    }

    return Padding(
      padding: EdgeInsets.only(top: marginTop),
      child: Stack(
        children: [
          SolunarCard(
            compact: true,
            color: c.warnBg,
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (title.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      translate(title),
                      style: TextStyle(
                        color: c.warnFg,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                if (content.isNotEmpty)
                  Text(
                    translate(content),
                    style: TextStyle(
                      height: 1.45,
                      color: c.warnFg,
                      fontSize: 12,
                    ),
                  ),
                if (btnText.isNotEmpty || help != null) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      if (btnText.isNotEmpty)
                        SolunarButton(
                          label: translate(btnText),
                          variant: SolunarButtonVariant.primary,
                          height: 30,
                          fontSize: 12,
                          onPressed: onPressed,
                        ),
                      if (help != null && link != null) ...[
                        const SizedBox(width: 10),
                        InkWell(
                          onTap: () async => await launchUrl(Uri.parse(link)),
                          child: Text(
                            translate(help),
                            style: TextStyle(
                              decoration: TextDecoration.underline,
                              color: c.warnFg,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ],
            ),
          ),
          if (closeButton == true)
            Positioned(
              top: 4,
              right: 4,
              child: IconButton(
                icon: Icon(Icons.close, color: c.warnFg, size: 16),
                onPressed: closeCard,
              ),
            ),
        ],
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _updateTimer = periodic_immediate(const Duration(seconds: 1), () async {
      await gFFI.serverModel.fetchID();
      await _refreshConnectStatus();
      await _refreshSolunarState();
      final error = await bind.mainGetError();
      if (systemError != error) {
        systemError = error;
        if (mounted) setState(() {});
      }
      final v = await mainGetBoolOption(kOptionStopService);
      if (v != svcStopped.value) {
        svcStopped.value = v;
        if (mounted) setState(() {});
      }
      if (watchIsCanScreenRecording) {
        if (bind.mainIsCanScreenRecording(prompt: false)) {
          watchIsCanScreenRecording = false;
          if (mounted) setState(() {});
        }
      }
      if (watchIsProcessTrust) {
        if (bind.mainIsProcessTrusted(prompt: false)) {
          watchIsProcessTrust = false;
          if (mounted) setState(() {});
        }
      }
      if (watchIsInputMonitoring) {
        if (bind.mainIsCanInputMonitoring(prompt: false)) {
          watchIsInputMonitoring = false;
          if (mounted) setState(() {});
        }
      }
      if (watchIsCanRecordAudio) {
        if (isMacOS) {
          Future.microtask(() async {
            if ((await osxCanRecordAudio() ==
                PermissionAuthorizeType.authorized)) {
              watchIsCanRecordAudio = false;
              if (mounted) setState(() {});
            }
          });
        } else {
          watchIsCanRecordAudio = false;
          if (mounted) setState(() {});
        }
      }
    });
    Get.put<RxBool>(svcStopped, tag: 'stop-service');
    rustDeskWinManager.registerActiveWindowListener(onActiveWindowChanged);

    screenToMap(window_size.Screen screen) => {
          'frame': {
            'l': screen.frame.left,
            't': screen.frame.top,
            'r': screen.frame.right,
            'b': screen.frame.bottom,
          },
          'visibleFrame': {
            'l': screen.visibleFrame.left,
            't': screen.visibleFrame.top,
            'r': screen.visibleFrame.right,
            'b': screen.visibleFrame.bottom,
          },
          'scaleFactor': screen.scaleFactor,
        };

    bool isChattyMethod(String methodName) {
      switch (methodName) {
        case kWindowBumpMouse:
          return true;
      }

      return false;
    }

    rustDeskWinManager.setMethodHandler((call, fromWindowId) async {
      if (!isChattyMethod(call.method)) {
        debugPrint(
            '[Main] call ${call.method} with args ${call.arguments} from window $fromWindowId');
      }
      if (call.method == kWindowMainWindowOnTop) {
        windowOnTop(null);
      } else if (call.method == kWindowRefreshCurrentUser) {
        gFFI.userModel.refreshCurrentUser();
      } else if (call.method == kWindowGetScreenList) {
        return jsonEncode(
            (await window_size.getScreenList()).map(screenToMap).toList());
      } else if (call.method == kWindowActionRebuild) {
        reloadCurrentWindow();
      } else if (call.method == kWindowEventShow) {
        await rustDeskWinManager.registerActiveWindow(call.arguments['id']);
      } else if (call.method == kWindowEventHide) {
        await rustDeskWinManager.unregisterActiveWindow(call.arguments['id']);
      } else if (call.method == kWindowConnect) {
        await connectMainDesktop(
          call.arguments['id'],
          isFileTransfer: call.arguments['isFileTransfer'],
          isViewCamera: call.arguments['isViewCamera'],
          isTerminal: call.arguments['isTerminal'],
          isTcpTunneling: call.arguments['isTcpTunneling'],
          isRDP: call.arguments['isRDP'],
          password: call.arguments['password'],
          forceRelay: call.arguments['forceRelay'],
          connToken: call.arguments['connToken'],
          loginMethod: call.arguments['loginMethod'] ?? '',
        );
      } else if (call.method == kWindowBumpMouse) {
        return RdPlatformChannel.instance
            .bumpMouse(dx: call.arguments['dx'], dy: call.arguments['dy']);
      } else if (call.method == kWindowEventMoveTabToNewWindow) {
        final args = call.arguments.split(',');
        int? windowId;
        try {
          windowId = int.parse(args[0]);
        } catch (e) {
          debugPrint("Failed to parse window id '${call.arguments}': $e");
        }
        WindowType? windowType;
        try {
          windowType = WindowType.values.byName(args[3]);
        } catch (e) {
          debugPrint("Failed to parse window type '${call.arguments}': $e");
        }
        if (windowId != null && windowType != null) {
          await rustDeskWinManager.moveTabToNewWindow(
              windowId, args[1], args[2], windowType);
        }
      } else if (call.method == kWindowEventOpenMonitorSession) {
        final args = jsonDecode(call.arguments);
        final windowId = args['window_id'] as int;
        final peerId = args['peer_id'] as String;
        final display = args['display'] as int;
        final displayCount = args['display_count'] as int;
        final windowType = args['window_type'] as int;
        final screenRect = parseParamScreenRect(args);
        await rustDeskWinManager.openMonitorSession(
            windowId, peerId, display, displayCount, screenRect, windowType);
      } else if (call.method == kWindowEventRemoteWindowCoords) {
        final windowId = int.tryParse(call.arguments);
        if (windowId != null) {
          return jsonEncode(
              await rustDeskWinManager.getOtherRemoteWindowCoords(windowId));
        }
      }
    });
    _uniLinksSubscription = listenUniLinks();

    if (bind.isIncomingOnly()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _updateWindowSize();
      });
    }
    WidgetsBinding.instance.addObserver(this);
  }

  _updateWindowSize() {
    RenderObject? renderObject = _childKey.currentContext?.findRenderObject();
    if (renderObject == null) {
      return;
    }
    if (renderObject is RenderBox) {
      final size = renderObject.size;
      if (size != imcomingOnlyHomeSize) {
        imcomingOnlyHomeSize = size;
        windowManager.setSize(getIncomingOnlyHomeSize());
      }
    }
  }

  @override
  void dispose() {
    _leftPaneScrollController.dispose();
    _uniLinksSubscription?.cancel();
    Get.delete<RxBool>(tag: 'stop-service');
    _updateTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }
}

void setPasswordDialog({VoidCallback? notEmptyCallback}) async {
  final p0 = TextEditingController(text: "");
  final p1 = TextEditingController(text: "");
  var errMsg0 = "";
  var errMsg1 = "";
  final localPasswordSet =
      (await bind.mainGetCommon(key: "local-permanent-password-set")) == "true";
  final permanentPasswordSet =
      (await bind.mainGetCommon(key: "permanent-password-set")) == "true";
  final presetPassword = permanentPasswordSet && !localPasswordSet;
  var canSubmit = false;
  final RxString rxPass = "".obs;
  final rules = [
    DigitValidationRule(),
    UppercaseValidationRule(),
    LowercaseValidationRule(),
    // SpecialCharacterValidationRule(),
    MinCharactersValidationRule(8),
  ];
  final maxLength = bind.mainMaxEncryptLen();
  final statusTip = localPasswordSet
      ? translate('password-hidden-tip')
      : (presetPassword ? translate('preset-password-in-use-tip') : '');
  final showStatusTipOnMobile =
      statusTip.isNotEmpty && !isDesktop && !isWebDesktop;

  gFFI.dialogManager.show((setState, close, context) {
    updateCanSubmit() {
      canSubmit = p0.text.trim().isNotEmpty || p1.text.trim().isNotEmpty;
    }

    submit() async {
      if (!canSubmit) {
        return;
      }
      setState(() {
        errMsg0 = "";
        errMsg1 = "";
      });
      final pass = p0.text.trim();
      if (pass.isNotEmpty) {
        final Iterable violations = rules.where((r) => !r.validate(pass));
        if (violations.isNotEmpty) {
          setState(() {
            errMsg0 =
                '${translate('Prompt')}: ${violations.map((r) => r.name).join(', ')}';
          });
          return;
        }
      }
      if (p1.text.trim() != pass) {
        setState(() {
          errMsg1 =
              '${translate('Prompt')}: ${translate("The confirmation is not identical.")}';
        });
        return;
      }
      final ok = await bind.mainSetPermanentPasswordWithResult(password: pass);
      if (!ok) {
        setState(() {
          errMsg0 = '${translate('Prompt')}: ${translate("Failed")}';
        });
        return;
      }
      if (pass.isNotEmpty) {
        notEmptyCallback?.call();
      }
      close();
    }

    return CustomAlertDialog(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.key, color: MyTheme.accent),
          Text(translate("Set Password")).paddingOnly(left: 10),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 500),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 6.0,
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    obscureText: true,
                    decoration: InputDecoration(
                        labelText: translate('Password'),
                        errorText: errMsg0.isNotEmpty ? errMsg0 : null),
                    controller: p0,
                    autofocus: true,
                    onChanged: (value) {
                      rxPass.value = value.trim();
                      setState(() {
                        errMsg0 = '';
                        updateCanSubmit();
                      });
                    },
                    maxLength: maxLength,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(child: PasswordStrengthIndicator(password: rxPass)),
              ],
            ).marginOnly(top: 2, bottom: showStatusTipOnMobile ? 2 : 8),
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 8.0,
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    obscureText: true,
                    decoration: InputDecoration(
                        labelText: translate('Confirmation'),
                        errorText: errMsg1.isNotEmpty ? errMsg1 : null),
                    controller: p1,
                    onChanged: (value) {
                      setState(() {
                        errMsg1 = '';
                        updateCanSubmit();
                      });
                    },
                    maxLength: maxLength,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ),
            if (statusTip.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.info, color: Colors.amber, size: 18)
                      .marginOnly(right: 6),
                  Expanded(
                      child: Text(
                    statusTip,
                    style: const TextStyle(fontSize: 13, height: 1.1),
                  ))
                ],
              ).marginOnly(top: 6, bottom: 2),
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 8.0,
            ),
            Obx(() => Wrap(
                  runSpacing: showStatusTipOnMobile ? 2.0 : 8.0,
                  spacing: 4,
                  children: rules.map((e) {
                    var checked = e.validate(rxPass.value.trim());
                    return Chip(
                        label: Text(
                          e.name,
                          style: TextStyle(
                              color: checked
                                  ? const Color(0xFF0A9471)
                                  : Color.fromARGB(255, 198, 86, 157)),
                        ),
                        backgroundColor: checked
                            ? const Color(0xFFD0F7ED)
                            : Color.fromARGB(255, 247, 205, 232));
                  }).toList(),
                ))
          ],
        ),
      ),
      actions: (() {
        final cancelButton = dialogButton(
          "Cancel",
          icon: Icon(Icons.close_rounded),
          onPressed: close,
          isOutline: true,
        );
        final removeButton = dialogButton(
          "Remove",
          icon: Icon(Icons.delete_outline_rounded),
          onPressed: () async {
            setState(() {
              errMsg0 = "";
              errMsg1 = "";
            });
            final ok =
                await bind.mainSetPermanentPasswordWithResult(password: "");
            if (!ok) {
              setState(() {
                errMsg0 = '${translate('Prompt')}: ${translate("Failed")}';
              });
              return;
            }
            close();
          },
          buttonStyle: ButtonStyle(
              backgroundColor: MaterialStatePropertyAll(Colors.red)),
        );
        final okButton = dialogButton(
          "OK",
          icon: Icon(Icons.done_rounded),
          onPressed: canSubmit ? submit : null,
        );
        if (!isDesktop && !isWebDesktop && localPasswordSet) {
          return [
            Align(
              alignment: Alignment.centerRight,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    cancelButton,
                    const SizedBox(width: 4),
                    removeButton,
                    const SizedBox(width: 4),
                    okButton,
                  ],
                ),
              ),
            ),
          ];
        }
        return [
          cancelButton,
          if (localPasswordSet) removeButton,
          okButton,
        ];
      })(),
      onSubmit: canSubmit ? submit : null,
      onCancel: close,
    );
  });
}
