import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';
import '../widgets/modals.dart';

class SettingsView extends StatelessWidget {
  const SettingsView({
    super.key,
    required this.state,
    required this.onOpenSetPassword,
  });

  final SolunarAppState state;
  final VoidCallback onOpenSetPassword;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(28, 22, 28, 44),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(st('偏好设置'),
                  style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary)),
              const SizedBox(height: 14),
              _SettingsTabs(state: state),
              const SizedBox(height: 16),
              switch (state.settingsTab) {
                SettingsTab.general => _GeneralPane(state: state),
                SettingsTab.security => _SecurityPane(
                    state: state, onOpenSetPassword: onOpenSetPassword),
                SettingsTab.network => _NetworkPane(state: state),
                SettingsTab.display => _DisplayPane(state: state),
                SettingsTab.about => _AboutPane(state: state),
              },
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsTabs extends StatelessWidget {
  const _SettingsTabs({required this.state});
  final SolunarAppState state;

  static const _tabs = [
    (SettingsTab.general, '常规'),
    (SettingsTab.security, '安全'),
    (SettingsTab.network, '网络'),
    (SettingsTab.display, '显示'),
    (SettingsTab.about, '关于'),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        children: _tabs.map((t) {
          final active = state.settingsTab == t.$1;
          return Padding(
            padding: const EdgeInsets.only(right: 22),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => state.setSettingsTab(t.$1),
                child: Container(
                  padding: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: active ? c.accentPrimary : Colors.transparent,
                        width: 2,
                      ),
                    ),
                  ),
                  child: Text(
                    st(t.$2),
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      color: active ? c.textPrimary : c.textTertiary,
                    ),
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 8),
      child: Text(
        st(text).toUpperCase(),
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.6,
          color: c.textTertiary,
        ),
      ),
    );
  }
}

class _SettingCard extends StatelessWidget {
  const _SettingCard({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(children: children),
    );
  }
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.title,
    this.hint,
    required this.trailing,
    this.showDivider = true,
    this.unimplemented = false,
  });

  final String title;
  final String? hint;
  final Widget trailing;
  final bool showDivider;
  final bool unimplemented;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      constraints: const BoxConstraints(minHeight: 54),
      padding: const EdgeInsets.symmetric(vertical: 11),
      decoration: BoxDecoration(
        border: showDivider
            ? Border(bottom: BorderSide(color: c.borderSubtle))
            : null,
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
                      child: Text(st(title),
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary)),
                    ),
                    if (unimplemented) ...[
                      const SizedBox(width: 8),
                      const SolunarUnimplementedTag(),
                    ],
                  ],
                ),
                if (hint != null) ...[
                  const SizedBox(height: 2),
                  Text(st(hint!),
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                ],
              ],
            ),
          ),
          const SizedBox(width: 20),
          Opacity(
            opacity: unimplemented ? 0.65 : 1.0,
            child: trailing,
          ),
        ],
      ),
    );
  }
}

/// Unified 280px × 34px dropdown for settings rows
class _SettingDropdown extends StatelessWidget {
  const _SettingDropdown({
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String value;
  final List<String> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      width: 280,
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 11),
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderDefault),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: value,
          isExpanded: true,
          dropdownColor: c.bgSurfaceElevated,
          icon: Icon(Icons.keyboard_arrow_down_rounded,
              size: 18, color: c.textSecondary),
          style: TextStyle(fontSize: 12.5, color: c.textPrimary),
          items: options
              .map((o) => DropdownMenuItem(value: o, child: Text(st(o))))
              .toList(),
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }
}

/// Uniform 2-column switch grid (full-span last item when odd count)
class _ToggleGrid extends StatelessWidget {
  const _ToggleGrid({
    required this.items,
    required this.onToggle,
  });

  final Map<String, bool> items;
  final void Function(String key, bool val) onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final entries = items.entries.toList();
    final rows = <Widget>[];

    for (int i = 0; i < entries.length; i += 2) {
      final left = entries[i];
      final hasRight = i + 1 < entries.length;
      if (hasRight) {
        final right = entries[i + 1];
        rows.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                Expanded(child: _cell(c, left.key, left.value)),
                const SizedBox(width: 10),
                Expanded(child: _cell(c, right.key, right.value)),
              ],
            ),
          ),
        );
      } else {
        rows.add(_cell(c, left.key, left.value));
      }
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Column(children: rows),
    );
  }

  Widget _cell(SolunarColors c, String label, bool val) {
    return Container(
      constraints: const BoxConstraints(minHeight: 44),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(st(label),
                style: TextStyle(fontSize: 12.5, color: c.textPrimary)),
          ),
          const SizedBox(width: 10),
          SolunarSwitch(
            value: val,
            onChanged: (v) => onToggle(label, v),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// 1. 常规 (General)
// =============================================================================
class _GeneralPane extends StatelessWidget {
  const _GeneralPane({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('基础与服务'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '外观主题',
              hint: 'Lunar 深色 / Solar 浅色 / 跟随系统',
              trailing: SolunarSegment(
                options: const ['Lunar 深色', 'Solar 浅色', '跟随系统'],
                selected: switch (state.themeMode) {
                  ThemeMode.dark => 'Lunar 深色',
                  ThemeMode.light => 'Solar 浅色',
                  ThemeMode.system => '跟随系统',
                },
                onSelected: (v) {
                  if (v == 'Lunar 深色') {
                    state.setThemeMode(ThemeMode.dark);
                  } else if (v == 'Solar 浅色') {
                    state.setThemeMode(ThemeMode.light);
                  } else {
                    state.setThemeMode(ThemeMode.system);
                  }
                },
              ),
            ),
            _SettingRow(
              title: '界面语言',
              trailing: _SettingDropdown(
                value: state.appLanguage,
                options: SolunarI18n.supportedLanguages,
                onChanged: state.setAppLanguage,
              ),
            ),
            _SettingRow(
              title: '开机自启（无人值守）',
              hint: state.autoStartDaemonInstalled
                  ? '守护服务已安装 · 开机自动启动，支持锁屏与 UAC 被控'
                  : '未安装系统守护服务 · 开启后支持开机自启与无人值守',
              trailing: SolunarSwitch(
                value: state.autoStartDaemonInstalled,
                onChanged: state.toggleAutoStartDaemon,
              ),
            ),
            _SettingRow(
              title: '后台服务控制',
              hint: '运行中 · 可通过左栏「允许被控」开关启停服务',
              trailing: SolunarButton(
                label: '重启服务',
                small: true,
                onPressed: state.restartBackendService,
              ),
            ),
            _SettingRow(
              title: '启用硬件编解码',
              hint: 'VideoToolbox / NVENC / VAAPI',
              trailing: SolunarSwitch(
                value: state.hwCodecEnabled,
                onChanged: state.setHwCodec,
              ),
            ),
            _SettingRow(
              title: 'GPU 锐化 (FidelityFX CAS)',
              hint: '1-Pass 硬件锐化，显著提升缩放文字与画面清晰度',
              trailing: SolunarSwitch(
                value: state.gpuSharpeningEnabled,
                onChanged: state.setGpuSharpening,
              ),
            ),
            _SettingRow(
              title: '自适应帧步调稳帧 (Frame Pacer)',
              hint: 'VSync 锁相平滑帧间隔抖动，消除 120Hz+ 波动顿挫（默认开启，竞技低延迟可关）',
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.framePacingEnabled,
                onChanged: state.setFramePacing,
              ),
            ),
          ],
        ),
        const _SectionTitle('音频与录制'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '会话自动录屏',
              hint: Platform.isWindows
                  ? r'保存目录：%USERPROFILE%\Videos\SolunarDesk'
                  : '保存目录：~/Movies/SolunarDesk',
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.autoRecordSession,
                onChanged: state.setAutoRecord,
              ),
            ),
          ],
        ),
        const _SectionTitle('其他 (Other)'),
        _SettingCard(
          children: [
            _ToggleGrid(
              items: state.isMsixPackaged
                  ? Map.fromEntries(
                      state.generalOtherOptions.entries
                          .where((e) => e.key != '启动时检查软件更新'),
                    )
                  : state.generalOtherOptions,
              onToggle: state.toggleGeneralOption,
            ),
          ],
        ),
      ],
    );
  }
}

// =============================================================================
// 2. 安全 (Security)
// =============================================================================
class _SecurityPane extends StatelessWidget {
  const _SecurityPane({
    required this.state,
    required this.onOpenSetPassword,
  });

  final SolunarAppState state;
  final VoidCallback onOpenSetPassword;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('权限 (Permissions)'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '权限预设',
              hint: '自定义或快速切换被控端允许的操作权限',
              trailing: SolunarSegment(
                options: const ['自定义', '完全控制', '仅查看'],
                selected: state.permPreset == 'full'
                    ? '完全控制'
                    : state.permPreset == 'view'
                        ? '仅查看'
                        : '自定义',
                onSelected: (v) => state.setPermPreset(
                  v == '完全控制'
                      ? 'full'
                      : v == '仅查看'
                          ? 'view'
                          : 'custom',
                ),
              ),
            ),
            _ToggleGrid(
              items: state.securityPerms,
              onToggle: (k, v) => state.toggleSecurityPerm(k, v),
            ),
          ],
        ),

        const _SectionTitle('密码 (Password)'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '会话接受方式',
              hint: '控制远程连接通过密码验证还是手动点击确认',
              trailing: _SettingDropdown(
                value: state.acceptSessionMode,
                options: const [
                  '通过密码或点击接受会话',
                  '仅通过密码接受会话',
                  '仅通过点击接受会话',
                ],
                onChanged: state.setAcceptSessionMode,
              ),
            ),
            // 3-way Password Mode Radio Group
            _pwRadioBlock(
              c,
              mode: 'otp',
              title: '使用一次性密码',
              subPanel: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(st('一次性密码长度'),
                          style:
                              TextStyle(fontSize: 12.5, color: c.textSecondary)),
                      SolunarSegment(
                        compact: true,
                        options: const ['6', '8', '10'],
                        selected: '${state.otpLength}',
                        onSelected: (v) => state.setOtpLength(int.parse(v)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(st('纯数字一次性密码'),
                          style:
                              TextStyle(fontSize: 12.5, color: c.textSecondary)),
                      SolunarSwitch(
                        value: state.otpNumericOnly,
                        onChanged: state.setOtpNumericOnly,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            _pwRadioBlock(
              c,
              mode: 'permanent',
              title: '使用固定密码',
              subPanel: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(st('用于无人值守或常用设备免确认直连'),
                      style: TextStyle(fontSize: 12, color: c.textTertiary)),
                  SolunarButton(
                    label: st('设置固定密码'),
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: onOpenSetPassword,
                  ),
                ],
              ),
            ),
            _pwRadioBlock(
              c,
              mode: 'both',
              title: '同时使用两种密码',
              showDivider: false,
            ),
          ],
        ),

        const _SectionTitle('双因素验证 (2FA)'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '启用双因素验证',
              hint: '连接本机时需额外输入验证器 (TOTP) 动态码',
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.enable2fa,
                onChanged: (_) {
                  if (!state.isLiveBackend) {
                    state.setEnable2fa(!state.enable2fa);
                    return;
                  }
                  change2fa(callback: () async {
                    final raw = await bind.mainGetOption(key: '2fa');
                    state.setEnable2fa(raw.isNotEmpty);
                  });
                },
              ),
            ),
          ],
        ),

        const _SectionTitle('设备 ID (ID)'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '修改 ID',
              hint: st('当前本机 ID：{id}', {'id': state.localId}),
              showDivider: false,
              trailing: SolunarButton(
                label: '修改 ID',
                small: true,
                onPressed: () => state.regenerateDeviceId(),
              ),
            ),
          ],
        ),

        const _SectionTitle('安全 (Security)'),
        _SettingCard(
          children: [
            for (int i = 0; i < state.securityExtra.length; i++)
              _SettingRow(
                title: state.securityExtra.keys.elementAt(i),
                showDivider: true,
                trailing: SolunarSwitch(
                  value: state.securityExtra.values.elementAt(i),
                  onChanged: (v) {
                    final k = state.securityExtra.keys.elementAt(i);
                    state.toggleSecurityExtra(k, v);
                  },
                ),
              ),
            _SettingRow(
              title: '防窥屏自定义壁纸 (Privacy screen wallpaper)',
              hint: state.privacyWallpaperPath.isEmpty
                  ? st('留空使用默认深色防窥屏（Windows 深曜黑 / macOS 纯黑），选择图片可自定义被控端遮罩')
                  : state.privacyWallpaperPath,
              showDivider: false,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (state.privacyWallpaperPath.isNotEmpty) ...[
                    SolunarButton(
                      label: '恢复默认',
                      small: true,
                      variant: SolunarButtonVariant.ghost,
                      onPressed: () => state.setPrivacyWallpaper(''),
                    ),
                    const SizedBox(width: 8),
                  ],
                  SolunarButton(
                    label: '选择图片',
                    small: true,
                    onPressed: () async {
                      final picked = await FilePicker.platform.pickFiles(
                        type: FileType.image,
                        allowMultiple: false,
                      );
                      final p = picked?.files.single.path;
                      if (p != null && p.isNotEmpty) {
                        state.setPrivacyWallpaper(p);
                      }
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _pwRadioBlock(
    SolunarColors c, {
    required String mode,
    required String title,
    Widget? subPanel,
    bool showDivider = true,
  }) {
    final selected = state.pwMode == mode;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        border: showDivider
            ? Border(bottom: BorderSide(color: c.borderSubtle))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => state.setPwMode(mode, title),
              child: Row(
                children: [
                  Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: selected ? c.accentPrimary : c.borderStrong,
                        width: 1.5,
                      ),
                    ),
                    child: selected
                        ? Center(
                            child: Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: c.accentPrimary,
                              ),
                            ),
                          )
                        : null,
                  ),
                  const SizedBox(width: 10),
                  Text(
                    st(title),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: c.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (subPanel != null) ...[
            const SizedBox(height: 10),
            Container(
              margin: const EdgeInsets.only(left: 26),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: c.bgInput,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.borderSubtle),
              ),
              child: subPanel,
            ),
          ],
        ],
      ),
    );
  }
}

// =============================================================================
// 3. 网络 (Network)
// =============================================================================
class _NetworkPane extends StatefulWidget {
  const _NetworkPane({required this.state});
  final SolunarAppState state;

  @override
  State<_NetworkPane> createState() => _NetworkPaneState();
}

class _NetworkPaneState extends State<_NetworkPane> {
  late final TextEditingController _idCtrl;
  late final TextEditingController _relayCtrl;
  late final TextEditingController _keyCtrl;
  late final TextEditingController _relayKeyCtrl;
  late final TextEditingController _proxyCtrl;
  bool _hasUnsavedServerEdits = false;
  late String _lastSyncedId;
  late String _lastSyncedRelay;
  late String _lastSyncedKey;
  late String _lastSyncedRelayKey;

  @override
  void initState() {
    super.initState();
    _lastSyncedId = widget.state.idServerAddr;
    _lastSyncedRelay = widget.state.relayServerAddr;
    _lastSyncedKey = widget.state.serverPublicKey;
    _lastSyncedRelayKey = widget.state.relayPublicKey;
    _idCtrl = TextEditingController(text: _lastSyncedId);
    _relayCtrl = TextEditingController(text: _lastSyncedRelay);
    _keyCtrl = TextEditingController(text: _lastSyncedKey);
    _relayKeyCtrl = TextEditingController(text: _lastSyncedRelayKey);
    _proxyCtrl = TextEditingController(text: widget.state.proxyAddr);
  }

  @override
  void didUpdateWidget(covariant _NetworkPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Only sync from backend state when the user has no unsaved local edits
    // AND the underlying backend value actually changed. Never snap back fields
    // the user intentionally cleared.
    if (!_hasUnsavedServerEdits) {
      if (widget.state.idServerAddr != _lastSyncedId) {
        _lastSyncedId = widget.state.idServerAddr;
        _idCtrl.text = _lastSyncedId;
      }
      if (widget.state.relayServerAddr != _lastSyncedRelay) {
        _lastSyncedRelay = widget.state.relayServerAddr;
        _relayCtrl.text = _lastSyncedRelay;
      }
      if (widget.state.serverPublicKey != _lastSyncedKey) {
        _lastSyncedKey = widget.state.serverPublicKey;
        _keyCtrl.text = _lastSyncedKey;
      }
      if (widget.state.relayPublicKey != _lastSyncedRelayKey) {
        _lastSyncedRelayKey = widget.state.relayPublicKey;
        _relayKeyCtrl.text = _lastSyncedRelayKey;
      }
    }
  }

  @override
  void dispose() {
    _idCtrl.dispose();
    _relayCtrl.dispose();
    _keyCtrl.dispose();
    _relayKeyCtrl.dispose();
    _proxyCtrl.dispose();
    super.dispose();
  }

  void _onManualInputEdit() {
    _hasUnsavedServerEdits = true;
    if (widget.state.autoNetworkMode) {
      widget.state.setAutoNetworkMode(false, notify: false);
      widget.state.showToast(st('已修改自定义网络地址（自动模式已关闭）'));
    }
  }

  void _applyServerFields({String? toastMessage}) {
    _lastSyncedId = _idCtrl.text.trim();
    _lastSyncedRelay = _relayCtrl.text.trim();
    _lastSyncedKey = _keyCtrl.text.trim();
    _lastSyncedRelayKey = _relayKeyCtrl.text.trim();
    _hasUnsavedServerEdits = false;
    widget.state.applyServerConfig(
      idServer: _lastSyncedId,
      relayServer: _lastSyncedRelay,
      publicKey: _lastSyncedKey,
      relayKey: _lastSyncedRelayKey,
      proxy: _proxyCtrl.text.trim(),
      toastMessage: toastMessage,
    );
  }

  void _clearServerFields() {
    _idCtrl.clear();
    _relayCtrl.clear();
    _keyCtrl.clear();
    _relayKeyCtrl.clear();
    _applyServerFields(toastMessage: st('服务器配置已清空并重置'));
  }

  Future<void> _exportServerConfig() async {
    final payload = {
      'signal_server': _idCtrl.text.trim(),
      'signal_key': _keyCtrl.text.trim(),
      'relay_server': _relayCtrl.text.trim(),
      'relay_key': _relayKeyCtrl.text.trim(),
    };
    await Clipboard.setData(ClipboardData(text: jsonEncode(payload)));
    widget.state.showToast(st('已导出服务器配置到剪贴板'));
  }

  Future<void> _importServerConfig() async {
    try {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = clip?.text?.trim() ?? '';
      if (raw.isEmpty) {
        widget.state.showToast(st('剪贴板不是有效的服务器配置 JSON'));
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        widget.state.showToast(st('剪贴板不是有效的服务器配置 JSON'));
        return;
      }
      String pick(List<String> keys) {
        for (final k in keys) {
          final v = decoded[k];
          if (v is String && v.trim().isNotEmpty) return v.trim();
        }
        return '';
      }
      _idCtrl.text = pick(['signal_server', 'id_server', 'custom-rendezvous-server', 'host']);
      _keyCtrl.text = pick(['signal_key', 'key', 'public_key', 'publicKey']);
      _relayCtrl.text = pick(['relay_server', 'relay-server', 'relay']);
      _relayKeyCtrl.text = pick(['relay_key', 'relay-key']);
      _applyServerFields(toastMessage: st('已从剪贴板导入并应用服务器配置'));
    } catch (_) {
      widget.state.showToast(st('剪贴板不是有效的服务器配置 JSON'));
    }
  }

  Future<void> _pickExternalPlugin() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        dialogTitle: st('选择插件动态库'),
        type: FileType.custom,
        allowedExtensions: const ['dylib', 'so', 'dll'],
      );
      final path = result?.files.single.path;
      if (path != null && path.isNotEmpty) {
        await widget.state.loadExternalNetPlugin(path);
      }
    } catch (e) {
      widget.state.showToast('${st('选择插件动态库')}: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final state = widget.state;
    final autoOn = state.autoNetworkMode;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Auto mode bidirectional sync banner
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          decoration: BoxDecoration(
            color: autoOn ? c.accentSolarSoft : c.bgSurface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: autoOn
                  ? c.accentSolar.withOpacity(0.35)
                  : c.borderSubtle,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: c.accentSolarSoft,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Icon(Icons.bolt_rounded, size: 15, color: c.accentSolar),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(st('智能自动模式（全局推荐配置）'),
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary)),
                    const SizedBox(height: 2),
                    Text(
                      autoOn
                          ? st('与左栏开关同步 · 自动启用 Solunar Pulse、硬件编解码、纹理渲染、自适应分辨率与高刷码率；手动修改任意托管项将切为手动模式')
                          : st('当前为手动配置 · 开启后将一键恢复推荐网络内核、硬件加速与高刷画质默认参数'),
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SolunarSwitch(
                value: autoOn,
                onChanged: (v) => state.setAutoNetworkMode(v),
              ),
            ],
          ),
        ),

        const _SectionTitle('网络传输模块（可热拔插 · Hot-Swappable）'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '当前活跃网络模块',
              hint: () {
                final k = _localizedKernelLabel(state.kernelLabel);
                final base = st('当前内核：{kernel}', {'kernel': k});
                if (state.netKernelError.isNotEmpty) {
                  return '$base · ${state.netKernelError}';
                }
                if (state.activeNetModule == 'plugin' &&
                    state.netPluginPath.isNotEmpty) {
                  return '$base · ${state.netPluginPath} · ${st('仅加载可信来源的动态库（支持 SHA-256 校验）')}';
                }
                return base;
              }(),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SolunarButton(
                    label: '热重载',
                    small: true,
                    onPressed: () => state.reloadNetKernel(),
                  ),
                  const SizedBox(width: 6),
                  SolunarButton(
                    label: '加载外部模块',
                    small: true,
                    onPressed: _pickExternalPlugin,
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Row(
                children: [
                  _netModCard(
                    c,
                    id: 'solunar',
                    name: 'Solunar P2P',
                    desc: '多端口探测、UPnP/NAT-PMP 映射、KCP 独立键鼠通道',
                    tag: state.activeNetModule == 'solunar'
                        ? '推荐 · 使用中'
                        : '推荐',
                  ),
                  const SizedBox(width: 10),
                  _netModCard(
                    c,
                    id: 'rustdesk-native',
                    name: 'RustDesk 原生',
                    desc: '原版 RustDesk 内核兼容模式（标准 21116 与原生打洞）',
                    tag: state.activeNetModule == 'rustdesk-native'
                        ? '使用中'
                        : '内置',
                  ),
                  const SizedBox(width: 10),
                  _netModCard(
                    c,
                    id: 'plugin',
                    name: '自定义插件',
                    desc: '挂载外部 libsolunar_net 动态库实现自定义传输策略',
                    tag: state.activeNetModule == 'plugin' ? '使用中' : '扩展',
                  ),
                ],
              ),
            ),
          ],
        ),

        const _SectionTitle('网络配置 (Network)'),
        _SettingCard(
          children: [
            _SettingRow(
              title: 'Signal / Relay 服务器',
              hint: '信令与中继完全分离 · 仅填域名或 IP 即可自动协商端口',
              showDivider: false,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SolunarButton(
                    label: '导入',
                    small: true,
                    onPressed: _importServerConfig,
                  ),
                  const SizedBox(width: 6),
                  SolunarButton(
                    label: '导出',
                    small: true,
                    onPressed: _exportServerConfig,
                  ),
                  const SizedBox(width: 6),
                  SolunarButton(
                    label: '清空',
                    small: true,
                    onPressed: _clearServerFields,
                  ),
                  const SizedBox(width: 6),
                  SolunarButton(
                    label: '应用',
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: _applyServerFields,
                  ),
                ],
              ),
            ),
            // Embedded 4-field server config subpanel
            Container(
              margin: const EdgeInsets.only(bottom: 14),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: c.bgInput,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Column(
                children: [
                  _netFieldRow(c, 'Signal 服务器', _idCtrl,
                      hint: 'signal.example.com (可不填端口)'),
                  const SizedBox(height: 10),
                  _netFieldRow(c, 'Signal 公钥 (Key)', _keyCtrl,
                      hint: 'ed25519 public key', obscure: true),
                  const SizedBox(height: 10),
                  _netFieldRow(c, 'Relay 中继服务器', _relayCtrl,
                      hint: '可选 · 独立中继地址 (可不填端口)'),
                  const SizedBox(height: 10),
                  _netFieldRow(c, 'Relay 公钥 (Key)', _relayKeyCtrl,
                      hint: '可选 · 留空默认沿用 Signal 公钥', obscure: true),
                ],
              ),
            ),
            Divider(color: c.borderSubtle, height: 1),
            _SettingRow(
              title: 'SOCKS5 / HTTP(S) 代理',
              hint: 'Socks5/Http(s) proxy · 留空表示直连不走代理',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _monoField(c, _proxyCtrl,
                      hint: '例如 socks5://127.0.0.1:7890'),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: '应用',
                    small: true,
                    onPressed: _applyServerFields,
                  ),
                ],
              ),
            ),
            _SettingRow(
              title: '使用 WebSocket',
              hint: 'Use WebSocket · 通过 WS/WSS 隧道穿透受限网络',
              trailing: SolunarSwitch(
                value: state.netUseWebSocket,
                onChanged: (v) => state.setNetOption(ws: v),
              ),
            ),
            _SettingRow(
              title: '允许不安全的 TLS 回退',
              hint: 'Allow insecure TLS fallback · 仅在自签名或旧环境需要时开启',
              trailing: SolunarSwitch(
                value: state.netInsecureTls,
                onChanged: (v) => state.setNetOption(tls: v),
              ),
            ),
            _SettingRow(
              title: '禁用 UDP',
              hint: 'Disable UDP · 强制仅使用 TCP 进行信令与传输',
              trailing: SolunarSwitch(
                value: state.netDisableUdp,
                onChanged: (v) => state.setNetOption(noUdp: v),
              ),
            ),
            _SettingRow(
              title: 'P2P 绕过代理 TUN',
              hint: '开启代理 TUN 时直连物理网卡防打洞降级；若需通过 Tailscale / WireGuard 虚拟内网互连请关闭',
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.netBypassTun,
                onChanged: state.setBypassTun,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _netFieldRow(
    SolunarColors c,
    String label,
    TextEditingController ctrl, {
    required String hint,
    bool obscure = false,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(st(label), style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
        _monoField(c, ctrl, hint: hint, obscure: obscure),
      ],
    );
  }

  Widget _monoField(
    SolunarColors c,
    TextEditingController ctrl, {
    required String hint,
    bool obscure = false,
  }) {
    return SizedBox(
      width: 280,
      height: 34,
      child: TextField(
        controller: ctrl,
        obscureText: obscure,
        onChanged: (_) => _onManualInputEdit(),
        style: TextStyle(
          fontFamily: SolunarTheme.monoFont,
          fontSize: 12,
          color: c.textPrimary,
        ),
        decoration: InputDecoration(
          hintText: st(hint),
          hintStyle: TextStyle(fontSize: 11.5, color: c.textTertiary),
          filled: true,
          fillColor: c.bgSurface,
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: c.borderDefault),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: c.accentPrimary),
          ),
        ),
      ),
    );
  }

  Widget _netModCard(
    SolunarColors c, {
    required String id,
    required String name,
    required String desc,
    required String tag,
  }) {
    final active = widget.state.activeNetModule == id;
    return Expanded(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => widget.state.selectNetModule(id, name),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: const EdgeInsets.all(13),
            constraints: const BoxConstraints(minHeight: 86),
            decoration: BoxDecoration(
              color: active ? c.accentPrimarySoft : c.bgInput,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: active ? c.borderAccent : c.borderSubtle,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(st(name),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary)),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: active ? c.accentPrimary : c.bgSurface,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        st(tag),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: active ? Colors.white : c.textTertiary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(st(desc),
                    style: TextStyle(
                        fontSize: 11.5, color: c.textTertiary, height: 1.4)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _localizedKernelLabel(String raw) {
    if (raw.startsWith('内置内核 ')) {
      return '${st('内置内核')} ${raw.substring('内置内核 '.length)}';
    }
    if (raw.startsWith('外部插件 ')) {
      return '${st('外部插件')} ${raw.substring('外部插件 '.length)}';
    }
    return st(raw);
  }
}

// =============================================================================
// 4. 显示 (Display)
// =============================================================================
class _DisplayPane extends StatelessWidget {
  const _DisplayPane({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('视图与画面编码'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '默认视图样式 (Default view style)',
              hint: '控制远程画面在窗口中的默认缩放方式',
              trailing: SolunarSegment(
                options: const ['原始比例', '自适应比例'],
                selected: state.defaultViewStyle,
                onSelected: state.setDefaultViewStyle,
              ),
            ),
            _SettingRow(
              title: '默认滚动样式 (Default scroll style)',
              hint: '画面超出窗口时的滚动交互方式',
              trailing: SolunarSegment(
                options: const ['ScrollAuto', 'Scrollbar', 'ScrollEdge'],
                selected: state.defaultScrollStyle,
                onSelected: state.setDefaultScrollStyle,
              ),
            ),
            _SettingRow(
              title: '默认画质 (Default image quality)',
              hint: '控制新会话默认编码码率倍率与弱网降帧策略，可在悬浮窗场景预设中随时覆写',
              trailing: SolunarSegment(
                options: const ['画质优先', '均衡', '响应优先'],
                selected: state.defaultQuality,
                onSelected: state.setDefaultQuality,
              ),
            ),
            _SettingRow(
              title: '默认帧率模式 (Frame rate mode)',
              hint: '新会话默认使用 VFR（省流按需帧）或 CFR（恒定高帧），可在悬浮窗随时覆写',
              trailing: SolunarSegment(
                options: const ['随场景自动', '可变帧率 (VFR)', '固定帧率 (CFR)'],
                selected: state.defaultFpsModeSetting,
                onSelected: state.setDefaultFpsMode,
              ),
            ),
            _SettingRow(
              title: '默认帧率上限 (Default FPS cap)',
              hint: '新会话默认帧率上限（需被控端与显示器刷新率支持）',
              trailing: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  SolunarSegment(
                    options: const ['30 fps', '60 fps', '90 fps', '120 fps'],
                    selected: state.defaultFpsCap,
                    onSelected: state.setDefaultFpsCap,
                  ),
                  const SizedBox(height: 6),
                  SolunarSegment(
                    options: const ['144 fps', '240 fps', '360 fps', '480 fps'],
                    selected: state.defaultFpsCap,
                    onSelected: state.setDefaultFpsCap,
                  ),
                ],
              ),
            ),
            _SettingRow(
              title: '默认码率上限 (Default max bitrate)',
              hint: '设为「自动」由拥塞控制自适应，或手动锁定 Mbps 上限',
              trailing: SizedBox(
                width: 280,
                child: Row(
                  children: [
                    Expanded(
                      child: Slider(
                        min: 0,
                        max: (SolunarAppState.bitrateStopsMbps.length - 1)
                            .toDouble(),
                        divisions: SolunarAppState.bitrateStopsMbps.length - 1,
                        value: SolunarAppState.bitrateStopIndex(
                                state.defaultMaxBitrateMbps)
                            .toDouble(),
                        activeColor: c.accentPrimary,
                        onChanged: (v) {
                          final idx = v.round().clamp(
                              0, SolunarAppState.bitrateStopsMbps.length - 1);
                          state.setDefaultMaxBitrateMbps(
                              SolunarAppState.bitrateStopsMbps[idx]);
                        },
                      ),
                    ),
                    SizedBox(
                      width: 64,
                      child: Text(
                        state.defaultMaxBitrateMbps == 0
                            ? st('自动')
                            : '${state.defaultMaxBitrateMbps} Mbps',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12.5,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            _SettingRow(
              title: '默认编解码器 (Default codec)',
              showDivider: false,
              trailing: SolunarSegment(
                options: const ['Auto', 'AV1', 'H265', 'VP9', 'H264'],
                selected: state.defaultCodec,
                onSelected: state.setDefaultCodec,
              ),
            ),
          ],
        ),

        const _SectionTitle('输入与交互'),
        _SettingCard(
          children: [
            _SettingRow(
              title: '默认触控板速度 (Default trackpad speed)',
              hint: '调整远程会话中触控板滚动与移动灵敏度',
              trailing: SizedBox(
                width: 280,
                child: Row(
                  children: [
                    Expanded(
                      child: Slider(
                        min: 10,
                        max: 500,
                        value: state.trackpadSpeed,
                        activeColor: c.accentPrimary,
                        onChanged: state.setTrackpadSpeed,
                      ),
                    ),
                    SizedBox(
                      width: 52,
                      child: Text(
                        '${state.trackpadSpeed.round()}%',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12.5,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            _SettingRow(
              title: '键盘模式 (Keyboard mode)',
              showDivider: false,
              trailing: _SettingDropdown(
                value: state.keyboardMode,
                options: const [
                  'Map mode（键位映射）',
                  'Legacy mode（兼容模式）',
                  'Translate mode（字符翻译）',
                ],
                onChanged: state.setKeyboardMode,
              ),
            ),
          ],
        ),

        const _SectionTitle('其他默认选项 (Other default options)'),
        _SettingCard(
          children: [
            _ToggleGrid(
              items: state.displayOtherOptions,
              onToggle: state.toggleDisplayOption,
            ),
          ],
        ),
      ],
    );
  }
}

// =============================================================================
// 5. 关于 (About)
// =============================================================================
class _AboutPane extends StatelessWidget {
  const _AboutPane({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    return _SettingCard(
      children: [
        _SettingRow(
          title: 'SolunarDesk v${SolunarAppState.appVersion} (Flutter Native)',
          hint: '面向 Win10/11 (x64) & macOS 14+ (Apple Silicon) 现代架构',
          showDivider: false,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SolunarButton(
                label: '打开日志',
                small: true,
                onPressed: state.openLocalLogDirectory,
              ),
              if (!state.isMsixPackaged) ...[
                const SizedBox(width: 8),
                if (state.availableUpdate != null)
                  SolunarButton(
                    label: st('更新 {tag}', {'tag': state.availableUpdate!.tagName}),
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: () => showUpdateModal(context, state),
                  )
                else
                  SolunarButton(
                    label: state.checkingUpdates ? '检查中...' : '检查更新',
                    small: true,
                    onPressed: state.checkingUpdates
                        ? () {}
                        : () => state.checkForUpdates(manual: true),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
