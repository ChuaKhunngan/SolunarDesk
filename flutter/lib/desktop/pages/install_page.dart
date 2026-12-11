import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/widgets/install_directory_confirmation.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/theme/solunar_theme.dart';
import 'package:flutter_hbb/solunar/widgets/common_widgets.dart';
import 'package:get/get.dart';
import 'package:path/path.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:window_manager/window_manager.dart';

const String _kSolunarRepoUrl = 'https://github.com/ChuaKhunngan/SolunarDesk';

class InstallPage extends StatefulWidget {
  const InstallPage({Key? key}) : super(key: key);

  @override
  State<InstallPage> createState() => _InstallPageState();
}

class _InstallPageState extends State<InstallPage> {
  @override
  Widget build(BuildContext context) {
    final platformDark =
        MediaQuery.platformBrightnessOf(context) == Brightness.dark;
    final pref = MyTheme.getThemeModePreference();
    final isDark = pref == ThemeMode.dark ||
        (pref == ThemeMode.system && platformDark) ||
        MyTheme.currentThemeMode() == ThemeMode.dark;
    return Theme(
      data: SolunarTheme.build(isDark),
      child: DragToResizeArea(
        resizeEdgeSize: stateGlobal.resizeEdgeSize.value,
        enableResizeEdges: windowManagerEnableResizeEdges,
        child: const _InstallPageBody(),
      ),
    );
  }
}

class _InstallPageBody extends StatefulWidget {
  const _InstallPageBody({Key? key}) : super(key: key);

  @override
  State<_InstallPageBody> createState() => _InstallPageBodyState();
}

class _InstallPageBodyState extends State<_InstallPageBody>
    with WindowListener {
  static const _printerStatusTimeout = Duration(seconds: 5);

  late final TextEditingController controller;
  final RxBool startmenu = true.obs;
  final RxBool desktopicon = true.obs;
  final RxBool printer = false.obs;
  final RxBool showProgress = false.obs;
  final RxBool btnEnabled = true.obs;
  final RxBool cancelEnabled = true.obs;

  _InstallPageBodyState() {
    controller = TextEditingController(text: bind.installInstallPath());
    final installOptions = jsonDecode(bind.installInstallOptions());
    startmenu.value = installOptions['STARTMENUSHORTCUTS'] != '0';
    desktopicon.value = installOptions['DESKTOPSHORTCUTS'] != '0';
    printer.value = installOptions['PRINTER'] == '1';
  }

  Future<void> _loadPrinterStatus() async {
    btnEnabled.value = false;
    showProgress.value = true;
    try {
      final status = await bind
          .mainGetCommon(key: 'is-printer-installed')
          .timeout(_printerStatusTimeout);
      printer.value = status == 'true';
      if (status != 'true' && status != 'false') {
        debugPrint('Failed to check printer installation status: $status');
      }
    } catch (e) {
      printer.value = false;
      debugPrint('Failed to check printer installation status: $e');
    } finally {
      showProgress.value = false;
      btnEnabled.value = true;
    }
  }

  @override
  void initState() {
    windowManager.addListener(this);
    super.initState();
    if (printer.value) {
      _loadPrinterStatus();
    }
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    controller.dispose();
    super.dispose();
  }

  @override
  void onWindowClose() {
    gFFI.close();
    super.onWindowClose();
    windowManager.setPreventClose(false);
    windowManager.close();
  }

  Widget _buildOptionRow(SolunarColors c, RxBool option, String labelKey) {
    return Obx(
      () => InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: btnEnabled.value ? () => option.value = !option.value : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 20,
                height: 20,
                child: Checkbox(
                  value: option.value,
                  activeColor: c.accentPrimary,
                  checkColor: Colors.white,
                  side: BorderSide(color: c.borderStrong, width: 1.4),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4)),
                  onChanged: btnEnabled.value
                      ? (_) => option.value = !option.value
                      : null,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  st(labelKey),
                  style: TextStyle(
                    fontSize: 13,
                    color: c.textPrimary,
                  ),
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
    final c = context.solunar;
    return Scaffold(
      backgroundColor: c.bgWindow,
      body: Column(
        children: [
          // SolunarDesk custom draggable titlebar
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onPanStart: (_) => windowManager.startDragging(),
            child: Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              decoration: BoxDecoration(
                color: c.bgSidebar,
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  const SolunarBrandMark(),
                  const SizedBox(width: 9),
                  Text.rich(
                    TextSpan(
                      text: 'Solunar',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                        color: c.textPrimary,
                      ),
                      children: [
                        TextSpan(
                          text: 'Desk',
                          style: TextStyle(
                            fontWeight: FontWeight.w400,
                            color: c.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  Obx(
                    () => Opacity(
                      opacity: cancelEnabled.value ? 1.0 : 0.4,
                      child: SolunarIconButton(
                        icon: Icons.close_rounded,
                        tooltip: st('关闭'),
                        onPressed: () {
                          if (cancelEnabled.value) {
                            windowManager.close();
                          }
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Main installer content
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(32, 24, 32, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Hero header
                  Row(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          gradient: c.brandGradient,
                          borderRadius: BorderRadius.circular(12),
                          boxShadow: [
                            BoxShadow(
                              color: c.accentPrimary.withOpacity(0.32),
                              blurRadius: 16,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: const Center(
                          child: Icon(Icons.nightlight_round,
                              size: 24, color: Colors.white),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              st('安装 SolunarDesk'),
                              style: TextStyle(
                                fontSize: 19,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                                letterSpacing: -0.3,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              st('将 SolunarDesk 安装到本机系统目录，并注册后台服务以支持无人值守远程访问。'),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  // Installation path card
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: c.bgSurface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.borderDefault),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          st('安装路径'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: controller,
                                readOnly: true,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontFamily: SolunarTheme.monoFont,
                                  color: c.textPrimary,
                                ),
                                decoration: InputDecoration(
                                  isDense: true,
                                  filled: true,
                                  fillColor: c.bgInput,
                                  contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 10),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8),
                                    borderSide:
                                        BorderSide(color: c.borderDefault),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8),
                                    borderSide:
                                        BorderSide(color: c.borderDefault),
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8),
                                    borderSide:
                                        BorderSide(color: c.accentPrimary),
                                  ),
                                ),
                              ).workaroundFreezeLinuxMint(),
                            ),
                            const SizedBox(width: 10),
                            Obx(
                              () => Opacity(
                                opacity: btnEnabled.value ? 1.0 : 0.45,
                                child: SolunarButton(
                                  label: st('更改路径'),
                                  icon: Icons.folder_outlined,
                                  onPressed: () {
                                    if (btnEnabled.value) {
                                      selectInstallPath();
                                    }
                                  },
                                ),
                              ),
                            ),
                          ],
                        ),
                        ValueListenableBuilder<TextEditingValue>(
                          valueListenable: controller,
                          builder: (context, value, child) =>
                              InstallDirectoryWarning(
                                  directoryPath: value.text),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 14),

                  // Install options card
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: c.bgSurface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.borderDefault),
                    ),
                    child: Column(
                      children: [
                        _buildOptionRow(c, startmenu, '创建开始菜单快捷方式'),
                        _buildOptionRow(c, desktopicon, '创建桌面图标'),
                        _buildOptionRow(c, printer, '安装虚拟打印机驱动'),
                      ],
                    ),
                  ),

                  const SizedBox(height: 14),

                  // Open-source license info card (SolunarDesk GitHub, zero rustdesk.com links)
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: c.accentPrimarySoft,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.borderAccent),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline_rounded,
                            size: 18, color: c.accentPrimary),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                st('SolunarDesk 基于 AGPL-3.0 协议开源，点击安装即表示您同意按开源许可条款使用本软件。'),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textPrimary,
                                  height: 1.45,
                                ),
                              ),
                              const SizedBox(height: 6),
                              InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => launchUrlString(_kSolunarRepoUrl),
                                child: Tooltip(
                                  message: _kSolunarRepoUrl,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.open_in_new_rounded,
                                          size: 13, color: c.accentPrimary),
                                      const SizedBox(width: 5),
                                      Text(
                                        st('查看项目主页与开源协议 (GitHub)'),
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: c.accentPrimary,
                                          decoration: TextDecoration.underline,
                                          decorationColor: c.accentPrimary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Bottom action bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
            decoration: BoxDecoration(
              color: c.bgSidebar,
              border: Border(top: BorderSide(color: c.borderSubtle)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Obx(
                    () => showProgress.value
                        ? Row(
                            children: [
                              SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: c.accentPrimary,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: Text(
                                  st('正在安装 SolunarDesk...'),
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: c.textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
                const SizedBox(width: 12),
                Obx(
                  () => Opacity(
                    opacity: cancelEnabled.value ? 1.0 : 0.45,
                    child: SolunarButton(
                      label: st('取消'),
                      variant: SolunarButtonVariant.ghost,
                      onPressed: () {
                        if (cancelEnabled.value) {
                          windowManager.close();
                        }
                      },
                    ),
                  ),
                ),
                if (!bind.installShowRunWithoutInstall()) ...[
                  const SizedBox(width: 8),
                  Obx(
                    () => Opacity(
                      opacity: btnEnabled.value ? 1.0 : 0.45,
                      child: SolunarButton(
                        label: st('无需安装直接运行'),
                        onPressed: () {
                          if (btnEnabled.value) {
                            bind.installRunWithoutInstall();
                          }
                        },
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                Obx(
                  () => Opacity(
                    opacity: btnEnabled.value ? 1.0 : 0.45,
                    child: SolunarButton(
                      label: st('同意并安装'),
                      icon: Icons.check_rounded,
                      variant: SolunarButtonVariant.primary,
                      onPressed: () {
                        if (btnEnabled.value) {
                          install();
                        }
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> install() async {
    if (!btnEnabled.value) return;
    final installPath = controller.text;
    doInstall() {
      btnEnabled.value = false;
      cancelEnabled.value = false;
      showProgress.value = true;
      String args = '';
      if (startmenu.value) args += ' startmenu';
      if (desktopicon.value) args += ' desktopicon';
      if (printer.value) args += ' printer';
      bind.installInstallMe(options: args, path: installPath);
    }

    btnEnabled.value = false;
    try {
      final confirmed =
          await confirmInstallDirectory(this.context, targetPath: installPath);
      if (!mounted || !confirmed) return;
      doInstall();
    } finally {
      if (mounted && !showProgress.value) btnEnabled.value = true;
    }
  }

  void selectInstallPath() async {
    String? installPath = await FilePicker.platform
        .getDirectoryPath(initialDirectory: controller.text);
    if (installPath != null) {
      controller.text = join(installPath, await bind.mainGetAppName());
    }
  }
}
