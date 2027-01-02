import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../state/settings_registry.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';
import '../widgets/modals.dart';

class SettingsView extends StatefulWidget {
  const SettingsView({
    super.key,
    required this.state,
    required this.onOpenSetPassword,
  });

  final SolunarAppState state;
  final VoidCallback onOpenSetPassword;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  final RxBool _remoteBlock = false.obs;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final state = widget.state;
    final content = Align(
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
                    state: state, onOpenSetPassword: widget.onOpenSetPassword),
                SettingsTab.network => _NetworkPane(state: state),
                SettingsTab.display => _StreamPane(state: state),
                SettingsTab.about => _AboutPane(state: state),
              },
            ],
          ),
        ),
      ),
    );
    return buildRemoteBlock(
      child: content,
      block: _remoteBlock,
      mask: true,
      use: canBeBlocked,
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
    (SettingsTab.display, '串流'),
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
  const _SectionTitle(this.text, {this.icon});
  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: c.textTertiary),
            const SizedBox(width: 6),
          ],
          Text(
            st(text).toUpperCase(),
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.6,
              color: c.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

class _AutoTag extends StatelessWidget {
  const _AutoTag();

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: c.accentSolarSoft,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: c.accentSolar.withOpacity(0.32)),
      ),
      child: Text(
        st('Auto 托管'),
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: c.accentSolar,
        ),
      ),
    );
  }
}

class _AutoModeBanner extends StatelessWidget {
  const _AutoModeBanner({
    required this.state,
    required this.onSubtitle,
    required this.offSubtitle,
  });

  final SolunarAppState state;
  final String onSubtitle;
  final String offSubtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final autoOn = state.autoNetworkMode;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      decoration: BoxDecoration(
        color: autoOn ? c.accentSolarSoft : c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: autoOn ? c.accentSolar.withOpacity(0.35) : c.borderSubtle,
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
                Text(
                  st('自动模式'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  autoOn ? onSubtitle : offSubtitle,
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SolunarSwitch(
            value: autoOn,
            activeColor: c.accentSolar,
            onChanged: (v) => state.setAutoNetworkMode(v),
          ),
        ],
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

/// Reusable Scheme-A collapsible drawer for low-frequency settings inside a
/// `_SettingCard`. Supports both uncontrolled (`initiallyExpanded`) and
/// controlled (`expanded` + `onToggle`) usage.
class _CollapsibleDrawer extends StatefulWidget {
  const _CollapsibleDrawer({
    required this.title,
    required this.summary,
    required this.child,
    this.initiallyExpanded = false,
    this.showTopDivider = true,
    this.expanded,
    this.onToggle,
  });

  final String title;
  final String summary;
  final Widget child;
  final bool initiallyExpanded;
  final bool showTopDivider;
  final bool? expanded;
  final VoidCallback? onToggle;

  @override
  State<_CollapsibleDrawer> createState() => _CollapsibleDrawerState();
}

class _CollapsibleDrawerState extends State<_CollapsibleDrawer> {
  late bool _localExpanded;

  @override
  void initState() {
    super.initState();
    _localExpanded = widget.initiallyExpanded;
  }

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  void _handleToggle() {
    if (widget.onToggle != null) {
      widget.onToggle!();
    } else {
      setState(() => _localExpanded = !_localExpanded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final open = _isExpanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.showTopDivider) Divider(color: c.borderSubtle, height: 1),
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _handleToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  Icon(
                    open
                        ? Icons.keyboard_arrow_down_rounded
                        : Icons.keyboard_arrow_right_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    st(widget.title),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textTertiary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: BoxDecoration(
                      color: open ? c.accentPrimarySoft : c.bgInput,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: open ? c.borderAccent : c.borderSubtle,
                      ),
                    ),
                    child: Text(
                      st(open ? '收起' : '展开'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: open ? c.accentPrimary : c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (open) ...[
          Divider(color: c.borderSubtle, height: 1),
          widget.child,
        ],
      ],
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
    this.autoManaged = false,
  });

  final String title;
  final String? hint;
  final Widget trailing;
  final bool showDivider;
  final bool unimplemented;
  final bool autoManaged;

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
                    if (autoManaged) ...[
                      const SizedBox(width: 8),
                      const _AutoTag(),
                    ],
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

/// Standardized reserved slot banner for upcoming dedicated channel switches
/// (Audio channel / Input channel) so future controls drop in cleanly.
class _ReservedChannelNotice extends StatelessWidget {
  const _ReservedChannelNotice({
    required this.icon,
    required this.title,
    required this.hint,
  });

  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      margin: const EdgeInsets.only(top: 4, bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: c.textTertiary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  st(title),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  st(hint),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    height: 1.35,
                  ),
                ),
              ],
            ),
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
    this.autoManagedLabels = const {},
  });

  final Map<String, bool> items;
  final void Function(String key, bool val) onToggle;
  final Set<String> autoManagedLabels;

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
    final showAuto = autoManagedLabels.contains(label);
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
            child: Row(
              children: [
                Flexible(
                  child: Text(st(label),
                      style: TextStyle(fontSize: 12.5, color: c.textPrimary)),
                ),
                if (showAuto) ...[
                  const SizedBox(width: 6),
                  const _AutoTag(),
                ],
              ],
            ),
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

/// Visual 3-card Theme selector for Scheme A (Lunar Dark / Solar Light / System).
class _ThemePreviewSelector extends StatelessWidget {
  const _ThemePreviewSelector({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 14),
      child: Row(
        children: [
          _themeCard(
            c,
            mode: ThemeMode.dark,
            title: 'Lunar 深色',
            subtitle: '深邃低眩光暗色，适合夜间与长时远控',
            preview: _miniWindowPreview(
              bg: const Color(0xFF0D1017),
              sidebar: const Color(0xFF0A0C13),
              bar: const Color(0xFF7C8CFF),
              card: const Color(0xFF192030),
              border: const Color(0x1FFFFFFF),
            ),
          ),
          const SizedBox(width: 10),
          _themeCard(
            c,
            mode: ThemeMode.light,
            title: 'Solar 浅色',
            subtitle: '通透明亮浅色，适合日间办公环境',
            preview: _miniWindowPreview(
              bg: const Color(0xFFF7F8FB),
              sidebar: const Color(0xFFEEF1F7),
              bar: const Color(0xFF5465F0),
              card: const Color(0xFFE5EAF3),
              border: const Color(0x1A111827),
            ),
          ),
          const SizedBox(width: 10),
          _themeCard(
            c,
            mode: ThemeMode.system,
            title: '跟随系统',
            subtitle: '自动同步 macOS / Windows 系统外观',
            preview: _splitSystemPreview(),
          ),
        ],
      ),
    );
  }

  Widget _themeCard(
    SolunarColors c, {
    required ThemeMode mode,
    required String title,
    required String subtitle,
    required Widget preview,
  }) {
    final active = state.themeMode == mode;
    return Expanded(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => state.setThemeMode(mode),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: active ? c.accentPrimarySoft : c.bgInput,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: active ? c.borderAccent : c.borderSubtle,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                preview,
                const SizedBox(height: 10),
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        st(title),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (active)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: c.accentPrimary,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          st('使用中'),
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  st(subtitle),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _miniWindowPreview({
    required Color bg,
    required Color sidebar,
    required Color bar,
    required Color card,
    required Color border,
  }) {
    return Container(
      height: 42,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Container(
            width: 38,
            color: sidebar,
            padding: const EdgeInsets.all(6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  height: 5,
                  width: 22,
                  decoration: BoxDecoration(
                    color: card,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 5),
                Container(
                  height: 4,
                  width: 16,
                  decoration: BoxDecoration(
                    color: card.withOpacity(0.7),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 7, 10, 7),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    height: 6,
                    width: 68,
                    decoration: BoxDecoration(
                      color: bar.withOpacity(0.85),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    height: 5,
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: card,
                      borderRadius: BorderRadius.circular(2.5),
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

  Widget _splitSystemPreview() {
    return Container(
      height: 42,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0x267C8CFF)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Expanded(
            child: Container(
              color: const Color(0xFF0D1017),
              padding: const EdgeInsets.fromLTRB(8, 8, 6, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    height: 5,
                    width: 34,
                    decoration: BoxDecoration(
                      color: const Color(0xFF7C8CFF),
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Container(
                    height: 4,
                    width: 44,
                    decoration: BoxDecoration(
                      color: const Color(0xFF1C2335),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: Container(
              color: const Color(0xFFF7F8FB),
              padding: const EdgeInsets.fromLTRB(8, 8, 6, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    height: 5,
                    width: 34,
                    decoration: BoxDecoration(
                      color: const Color(0xFF5465F0),
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Container(
                    height: 4,
                    width: 44,
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCE2EE),
                      borderRadius: BorderRadius.circular(2),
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

// =============================================================================
// 1. 常规 (General)
// =============================================================================
class _GeneralPane extends StatelessWidget {
  const _GeneralPane({required this.state});
  final SolunarAppState state;

  static const _sessionHelperGeneralKeys = [
    '允许远程工具栏停靠到任意窗口边缘',
    '折叠工具栏时自动贴边隐藏',
    '连接结束时询问备注',
    '在会话之间同步剪贴板',
  ];

  static const _sessionHelperDisplayKeys = [
    '折叠工具栏',
    '允许文件复制粘贴',
    '禁用剪贴板',
    '断开连接时保留终端会话',
    '允许终端应用复制到剪贴板',
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final sessionHelperItems = <String, bool>{
      for (final k in _sessionHelperGeneralKeys)
        k: state.generalOtherOptions[k] ?? false,
      for (final k in _sessionHelperDisplayKeys)
        k: state.displayOtherOptions[k] ?? false,
    };
    final enabledHelpers =
        sessionHelperItems.values.where((v) => v).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('外观与语言', icon: Icons.palette_outlined),
        _SettingCard(
          children: [
            _ThemePreviewSelector(state: state),
            Divider(color: c.borderSubtle, height: 1),
            _SettingRow(
              title: '界面语言',
              showDivider: !state.isMsixPackaged,
              trailing: _SettingDropdown(
                value: state.appLanguage,
                options: SolunarI18n.supportedLanguages,
                onChanged: state.setAppLanguage,
              ),
            ),
            if (!state.isMsixPackaged)
              _SettingRow(
                title: '启动时检查软件更新',
                showDivider: false,
                trailing: SolunarSwitch(
                  value: state.generalOtherOptions['启动时检查软件更新'] ?? true,
                  onChanged: (v) =>
                      state.toggleGeneralOption('启动时检查软件更新', v),
                ),
              ),
          ],
        ),
        const _SectionTitle('系统与服务', icon: Icons.dns_outlined),
        _SettingCard(
          children: [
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
              title: '主控会话期间保持屏幕常亮',
              trailing: SolunarSwitch(
                value:
                    state.generalOtherOptions['主控会话期间保持屏幕常亮'] ?? true,
                onChanged: (v) =>
                    state.toggleGeneralOption('主控会话期间保持屏幕常亮', v),
              ),
            ),
            _SettingRow(
              title: '接入会话期间保持屏幕常亮',
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.securityExtra['接入会话期间保持屏幕常亮'] ?? true,
                onChanged: (v) =>
                    state.toggleSecurityExtra('接入会话期间保持屏幕常亮', v),
              ),
            ),
          ],
        ),
        const _SectionTitle('会话与辅助', icon: Icons.tune_rounded),
        _SettingCard(
          children: [
            _CollapsibleDrawer(
              showTopDivider: false,
              title: '工具栏、剪贴板与终端细节',
              summary: st('已开启 {enabled} / {total} 项', {
                'enabled': '$enabledHelpers',
                'total': '${sessionHelperItems.length}',
              }),
              child: _ToggleGrid(
                items: sessionHelperItems,
                onToggle: (k, v) {
                  if (_sessionHelperGeneralKeys.contains(k)) {
                    state.toggleGeneralOption(k, v);
                  } else {
                    state.toggleDisplayOption(k, v);
                  }
                },
              ),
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
class _SecurityPane extends StatefulWidget {
  const _SecurityPane({
    required this.state,
    required this.onOpenSetPassword,
  });

  final SolunarAppState state;
  final VoidCallback onOpenSetPassword;

  @override
  State<_SecurityPane> createState() => _SecurityPaneState();
}

class _SecurityPaneState extends State<_SecurityPane> {
  static const _defaultSessionSafetyKeys = [
    '仅查看模式',
    '隐私模式',
    '会话结束后锁定屏幕',
  ];

  late bool _permsExpanded;

  @override
  void initState() {
    super.initState();
    _permsExpanded = widget.state.permPreset == 'custom';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final state = widget.state;
    final defaultSafetyItems = <String, bool>{
      for (final k in _defaultSessionSafetyKeys)
        k: state.displayOtherOptions[k] ?? false,
    };
    final enabledPerms =
        state.securityPerms.values.where((v) => v).length;
    final enabledSafety =
        defaultSafetyItems.values.where((v) => v).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _AutoModeBanner(
          state: state,
          onSubtitle: st('托管项：局域网发现与直接 IP 访问，确保局域网与直连通道可用'),
          offSubtitle: st('当前为手动配置 · 开启后将恢复局域网发现与直接 IP 访问默认策略'),
        ),
        const _SectionTitle('权限 (Permissions)', icon: Icons.shield_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '权限预设',
              hint: '自定义或快速切换被控端允许的操作权限',
              showDivider: false,
              trailing: SolunarSegment(
                options: const ['自定义', '完全控制', '仅查看'],
                selected: state.permPreset == 'full'
                    ? '完全控制'
                    : state.permPreset == 'view'
                        ? '仅查看'
                        : '自定义',
                onSelected: (v) {
                  final next = v == '完全控制'
                      ? 'full'
                      : v == '仅查看'
                          ? 'view'
                          : 'custom';
                  state.setPermPreset(next);
                  if (next == 'custom' && !_permsExpanded) {
                    setState(() => _permsExpanded = true);
                  }
                },
              ),
            ),
            _CollapsibleDrawer(
              title: '详细权限开关',
              summary: st('已开启 {enabled} / {total} 项', {
                'enabled': '$enabledPerms',
                'total': '${state.securityPerms.length}',
              }),
              expanded: _permsExpanded,
              onToggle: () => setState(() => _permsExpanded = !_permsExpanded),
              child: _ToggleGrid(
                items: state.securityPerms,
                onToggle: (k, v) => state.toggleSecurityPerm(k, v),
              ),
            ),
          ],
        ),

        const _SectionTitle('密码 (Password)', icon: Icons.vpn_key_outlined),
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
                    onPressed: widget.onOpenSetPassword,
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

        const _SectionTitle('认证与设备 ID', icon: Icons.fingerprint_rounded),
        _SettingCard(
          children: [
            _SettingRow(
              title: '启用双因素验证',
              hint: '连接本机时需额外输入验证器 (TOTP) 动态码',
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

        const _SectionTitle('访问控制与防窥', icon: Icons.visibility_off_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '禁止局域网发现',
              autoManaged: state.autoNetworkMode,
              trailing: SolunarSwitch(
                value: state.securityExtra['禁止局域网发现'] ?? false,
                onChanged: (v) => state.toggleSecurityExtra('禁止局域网发现', v),
              ),
            ),
            _SettingRow(
              title: '允许直接 IP 访问',
              autoManaged: state.autoNetworkMode,
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.securityExtra['允许直接 IP 访问'] ?? true,
                onChanged: (v) => state.toggleSecurityExtra('允许直接 IP 访问', v),
              ),
            ),
            _CollapsibleDrawer(
              title: '防窥屏、超时断开与新会话默认安全',
              summary: st('含防窥壁纸、无操作断开与 {enabled} / {total} 项默认安全开关', {
                'enabled': '$enabledSafety',
                'total': '${defaultSafetyItems.length}',
              }),
              child: Column(
                children: [
                  _SettingRow(
                    title: '用户无操作时自动关闭接入会话',
                    trailing: SolunarSwitch(
                      value: state.securityExtra['用户无操作时自动关闭接入会话'] ?? false,
                      onChanged: (v) =>
                          state.toggleSecurityExtra('用户无操作时自动关闭接入会话', v),
                    ),
                  ),
                  _SettingRow(
                    title: '防窥屏自定义壁纸 (Privacy screen wallpaper)',
                    hint: state.privacyWallpaperPath.isEmpty
                        ? st('留空使用默认深色防窥屏（Windows 深曜黑 / macOS 纯黑），选择图片可自定义被控端遮罩')
                        : state.privacyWallpaperPath,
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
                  _ToggleGrid(
                    items: defaultSafetyItems,
                    onToggle: state.toggleDisplayOption,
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
    final selected = widget.state.pwMode == mode;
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
              onTap: () => widget.state.setPwMode(mode, title),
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
  static const _rustDeskCompatKeys = [
    '启用 WebRTC P2P 连接',
    '启用 TCP 打洞',
    '启用 UDP 打洞',
    '启用 IPv6 P2P 连接',
    '端口转发复用同一连接',
  ];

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

      _idCtrl.text =
          pick(['signal_server', 'id_server', 'custom-rendezvous-server', 'host']);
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
    final isRustDeskNative = state.activeNetModule == 'rustdesk-native';
    final protoEnabled = (state.netUseWebSocket ? 1 : 0) +
        (state.netInsecureTls ? 1 : 0) +
        (state.netDisableUdp ? 1 : 0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _AutoModeBanner(
          state: state,
          onSubtitle: st('托管项：Solunar P2P 内核与 P2P 绕过代理 TUN；修改托管项将切为手动模式'),
          offSubtitle: st('当前为手动配置 · 开启后将恢复 Solunar P2P 推荐内核与直连策略'),
        ),

        const _SectionTitle('网络传输模块（可热拔插 · Hot-Swappable）',
            icon: Icons.hub_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '当前活跃网络模块',
              autoManaged: autoOn,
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

        const _SectionTitle('网络配置 (Network)',
            icon: Icons.settings_ethernet_rounded),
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
                      hint: '留空使用官方信令 · 自建填域名或 IP (可不填端口)'),
                  const SizedBox(height: 10),
                  _netFieldRow(c, 'Signal 密钥 (Key)', _keyCtrl,
                      hint: '可选 · 自建信令密钥 / 原版内核公钥', obscure: true),
                  const SizedBox(height: 10),
                  _netFieldRow(c, 'Relay 中继服务器', _relayCtrl,
                      hint: '可选 · 留空仅直连，自建填域名或 IP (可不填端口)'),
                  const SizedBox(height: 10),
                  _netFieldRow(c, 'Relay 密钥 (Key)', _relayKeyCtrl,
                      hint: '私有中继防白嫖密钥 · 留空沿用 Signal 密钥', obscure: true),
                ],
              ),
            ),
            Divider(color: c.borderSubtle, height: 1),
            _SettingRow(
              title: 'P2P 绕过代理 TUN',
              hint: '开启代理 TUN 时直连物理网卡防打洞降级；若需通过 Tailscale / WireGuard 虚拟内网互连请关闭',
              autoManaged: autoOn,
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.netBypassTun,
                onChanged: state.setBypassTun,
              ),
            ),
          ],
        ),

        // Kernel-conditional compatibility card: ONLY visible when RustDesk Native
        // is selected, preventing accidental WebRTC->TCP fallback or unused
        // legacy proxy/WS/TLS/UDP toggles on Solunar Pulse.
        if (isRustDeskNative) ...[
          const _SectionTitle('RustDesk 原生内核兼容选项',
              icon: Icons.extension_outlined),
          _SettingCard(
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Row(
                  children: [
                    Icon(Icons.info_outline_rounded,
                        size: 14, color: c.textTertiary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        st('以下选项仅在「RustDesk 原生」兼容模式下生效；使用 Solunar P2P 内核时由传输层自动管理'),
                        style:
                            TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ),
                  ],
                ),
              ),
              _ToggleGrid(
                items: {
                  for (final k in _rustDeskCompatKeys)
                    k: state.generalOtherOptions[k] ?? false,
                },
                onToggle: state.toggleGeneralOption,
              ),
              _CollapsibleDrawer(
                title: '代理与协议底层选项',
                summary: st('代理：{proxy} · WebSocket / TLS / UDP 已开启 {enabled} / 3 项', {
                  'proxy': state.proxyAddr.trim().isEmpty ? st('直连') : st('已配置'),
                  'enabled': '$protoEnabled',
                }),
                child: Column(
                  children: [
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
                      showDivider: false,
                      trailing: SolunarSwitch(
                        value: state.netDisableUdp,
                        onChanged: (v) => state.setNetOption(noUdp: v),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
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
// 4. 串流 (Streaming — Scene-First + Video/Multi-Display + Audio + Input)
// =============================================================================
class _StreamPane extends StatefulWidget {
  const _StreamPane({required this.state});
  final SolunarAppState state;

  @override
  State<_StreamPane> createState() => _StreamPaneState();
}

class _StreamPaneState extends State<_StreamPane> {
  static const _videoMultiDisplayKeys = [
    '显示远程光标',
    '跟随远程光标',
    '跟随远程窗口焦点',
    '缩放光标',
    '显示画质监控',
    '以独立窗口显示各显示器',
    '使用所有显示器进行远程会话',
    '连接时自动进入全屏',
  ];

  static const _inputToggleKeys = [
    '反转鼠标滚轮',
    '交换鼠标左右键',
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final state = widget.state;
    final autoOn = state.autoNetworkMode;
    final activeScene = state.activeSceneSpec;
    final isCustom = state.isCurrentStreamCustom;

    final videoGridItems = <String, bool>{
      for (final k in _videoMultiDisplayKeys)
        k: state.displayOtherOptions[k] ?? false,
      '在主工具栏显示显示器切换按钮':
          state.generalOtherOptions['在主工具栏显示显示器切换按钮'] ?? false,
    };
    final enabledVideoDetails =
        videoGridItems.values.where((v) => v).length;

    final inputGridItems = <String, bool>{
      for (final k in _inputToggleKeys)
        k: state.displayOtherOptions[k] ?? false,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _AutoModeBanner(
          state: state,
          onSubtitle: st(
            '当前场景：{scene} · 托管帧率、码率、硬件加速、稳帧与跨平台键鼠自适应',
            {'scene': st(activeScene.title)},
          ),
          offSubtitle: st(
            '当前为手动配置 · 开启后将按当前场景（{scene}）恢复推荐画质、渲染与跨平台键鼠预设',
            {'scene': st(activeScene.title)},
          ),
        ),
        // 1. Default Streaming Scene + Collapsible Advanced Drawer
        const _SectionTitle('默认串流场景', icon: Icons.auto_awesome_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '新会话默认场景',
              hint: autoOn
                  ? st('自动模式已开启 · 切换场景将自动应用该场景的帧率、码率与稳帧预设')
                  : st('为新连接选择默认场景预设，会话中仍可在悬浮窗随时单独覆写'),
              showDivider: false,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: isCustom
                          ? c.accentSolarSoft
                          : c.accentPrimarySoft,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(
                        color: isCustom
                            ? c.accentSolar.withOpacity(0.35)
                            : c.borderAccent,
                      ),
                    ),
                    child: Text(
                      isCustom
                          ? st('已微调')
                          : st('当前：{scene}', {'scene': st(activeScene.title)}),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: isCustom ? c.accentSolar : c.accentPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: '应用到所有已保存设备',
                    small: true,
                    onPressed: state.applyCurrentStreamDefaultsToAllPeers,
                  ),
                ],
              ),
            ),

            // 2x2 Scene Preset Cards
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Column(
                children: [
                  Row(
                    children: [
                      _sceneCard(c, StreamSceneRegistry.office, activeScene.id),
                      const SizedBox(width: 10),
                      _sceneCard(
                          c, StreamSceneRegistry.editing, activeScene.id),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _sceneCard(
                          c, StreamSceneRegistry.cinema, activeScene.id),
                      const SizedBox(width: 10),
                      _sceneCard(c, StreamSceneRegistry.gaming, activeScene.id),
                    ],
                  ),
                ],
              ),
            ),

            // Collapsible Advanced Streaming & Rendering Tuning Drawer
            _CollapsibleDrawer(
              title: '高级串流与渲染微调',
              summary: st('修改以下参数将覆盖当前场景默认值，并自动切换为手动模式'),
              child: Column(
                children: [
                  _SettingRow(
                    title: '默认画质 (Default image quality)',
                    hint: '控制新会话默认编码码率倍率与弱网降帧策略，可在悬浮窗场景预设中随时覆写',
                    autoManaged: autoOn,
                    trailing: SolunarSegment(
                      options: const ['画质优先', '均衡', '响应优先'],
                      selected: state.defaultQuality,
                      onSelected: state.setDefaultQuality,
                    ),
                  ),
                  _SettingRow(
                    title: '默认帧率模式 (Frame rate mode)',
                    hint: '新会话默认使用 VFR（省流按需帧）或 CFR（恒定高帧），可在悬浮窗随时覆写',
                    autoManaged: autoOn,
                    trailing: SolunarSegment(
                      options: const ['随场景自动', '可变帧率 (VFR)', '固定帧率 (CFR)'],
                      selected: state.defaultFpsModeSetting,
                      onSelected: state.setDefaultFpsMode,
                    ),
                  ),
                  _SettingRow(
                    title: '默认帧率上限 (Default FPS cap)',
                    hint: '新会话默认帧率上限（需被控端与显示器刷新率支持）',
                    autoManaged: autoOn,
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
                          options: const [
                            '144 fps',
                            '240 fps',
                            '360 fps',
                            '480 fps'
                          ],
                          selected: state.defaultFpsCap,
                          onSelected: state.setDefaultFpsCap,
                        ),
                      ],
                    ),
                  ),
                  _SettingRow(
                    title: '默认码率上限 (Default max bitrate)',
                    hint: '设为「自动」由拥塞控制自适应，或手动锁定 Mbps 上限',
                    autoManaged: autoOn,
                    trailing: SizedBox(
                      width: 280,
                      child: Row(
                        children: [
                          Expanded(
                            child: Slider(
                              min: 0,
                              max: (SolunarAppState.bitrateStopsMbps.length - 1)
                                  .toDouble(),
                              divisions:
                                  SolunarAppState.bitrateStopsMbps.length - 1,
                              value: SolunarAppState.bitrateStopIndex(
                                      state.defaultMaxBitrateMbps)
                                  .toDouble(),
                              activeColor: c.accentPrimary,
                              onChanged: (v) {
                                final idx = v.round().clamp(
                                    0,
                                    SolunarAppState.bitrateStopsMbps.length - 1);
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
                    autoManaged: autoOn,
                    trailing: SolunarSegment(
                      options: const ['Auto', 'AV1', 'H265', 'VP9', 'H264'],
                      selected: state.defaultCodec,
                      onSelected: state.setDefaultCodec,
                    ),
                  ),
                  _SettingRow(
                    title: '真彩色 (4:4:4)',
                    hint: '无损色度采样，适合剪辑、调色与小字文档（略增编解码开销）',
                    autoManaged: autoOn,
                    trailing: SolunarSwitch(
                      value: state.displayOtherOptions['真彩色 (4:4:4)'] ?? false,
                      onChanged: (v) =>
                          state.toggleDisplayOption('真彩色 (4:4:4)', v),
                    ),
                  ),
                  _SettingRow(
                    title: 'HDR10 高动态范围',
                    hint: '新会话默认启用 10-bit HDR10 传输（需两端硬件支持）',
                    autoManaged: autoOn,
                    trailing: SolunarSwitch(
                      value: state.defaultHdr10,
                      onChanged: state.setDefaultHdr10,
                    ),
                  ),
                  _SettingRow(
                    title: '10-bit 色深 (SDR)',
                    hint: '默认开启 10-bit 色彩输出；关闭后强制使用 8-bit (NV12)，可降低核显/集显编码负载（HDR10 激活时不受影响）',
                    autoManaged: autoOn,
                    trailing: SolunarSwitch(
                      value: state.prefer10bitSdr,
                      onChanged: state.setPrefer10bitSdr,
                    ),
                  ),
                  _SettingRow(
                    title: '自适应码率',
                    hint: '弱网波动时动态调节码率以优先保持画面流畅',
                    autoManaged: autoOn,
                    trailing: SolunarSwitch(
                      value: state.generalOtherOptions['自适应码率'] ?? true,
                      onChanged: (v) => state.toggleGeneralOption('自适应码率', v),
                    ),
                  ),
                  _SettingRow(
                    title: '自适应远程分辨率',
                    hint: '连接时自动匹配本机窗口比例与分辨率',
                    autoManaged: autoOn,
                    trailing: SolunarSwitch(
                      value: state.defaultAdaptiveResolution,
                      onChanged: state.setDefaultAdaptiveResolution,
                    ),
                  ),
                  _SettingRow(
                    title: 'Solunar-Phase 智能闭环引擎',
                    hint: '开启：双端凸优化闭环接管码率、VBV、QP 与稳帧缓冲；关闭：零缓冲直通 + 手动固定码率/帧率',
                    autoManaged: autoOn,
                    showDivider: false,
                    trailing: SolunarSwitch(
                      value: state.framePacingEnabled,
                      onChanged: state.setFramePacing,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),

        // 2. Video & Multi-Display
        const _SectionTitle('视频与多屏', icon: Icons.monitor_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '默认视图样式 (Default view style)',
              hint: '控制远程画面在窗口中的默认缩放方式',
              autoManaged: autoOn,
              trailing: SolunarSegment(
                options: const ['原始比例', '自适应比例'],
                selected: state.defaultViewStyle,
                onSelected: state.setDefaultViewStyle,
              ),
            ),
            _SettingRow(
              title: '默认滚动样式 (Default scroll style)',
              hint: '画面超出窗口时的滚动交互方式',
              showDivider: false,
              trailing: SolunarSegment(
                options: const ['ScrollAuto', 'Scrollbar', 'ScrollEdge'],
                selected: state.defaultScrollStyle,
                onSelected: state.setDefaultScrollStyle,
              ),
            ),
            _CollapsibleDrawer(
              title: '光标与多显示器细节',
              summary: st('已开启 {enabled} / {total} 项', {
                'enabled': '$enabledVideoDetails',
                'total': '${videoGridItems.length}',
              }),
              child: _ToggleGrid(
                items: videoGridItems,
                onToggle: (k, v) {
                  if (k == '在主工具栏显示显示器切换按钮') {
                    state.toggleGeneralOption(k, v);
                  } else {
                    state.toggleDisplayOption(k, v);
                  }
                },
              ),
            ),
          ],
        ),

        // 3. Audio Channel (HD & 5.1 / 7.1 Surround via LANE_AUDIO)
        const _SectionTitle('音频通道', icon: Icons.graphic_eq_rounded),
        _SettingCard(
          children: [
            _SettingRow(
              title: '音频质量与声道 (Audio mode)',
              hint: '通过独立 LANE_AUDIO 通道传输；双声道终端自动无损下混 5.1/7.1 环绕声',
              trailing: SolunarSegment(
                options: const ['标准立体声', '高清 192k', '5.1 环绕', '7.1 环绕'],
                selected: switch (state.audioQualityMode) {
                  'stereo-hd' => '高清 192k',
                  'surround-5.1' => '5.1 环绕',
                  'surround-7.1' => '7.1 环绕',
                  _ => '标准立体声',
                },
                onSelected: (v) {
                  final key = switch (v) {
                    '高清 192k' => 'stereo-hd',
                    '5.1 环绕' => 'surround-5.1',
                    '7.1 环绕' => 'surround-7.1',
                    _ => 'stereo',
                  };
                  state.setAudioQualityMode(key);
                },
              ),
            ),
            _SettingRow(
              title: '静音',
              hint: '新会话连接时默认静音远程音频，可在会话工具栏随时开启',
              showDivider: false,
              trailing: SolunarSwitch(
                value: state.displayOtherOptions['静音'] ?? false,
                onChanged: (v) => state.toggleDisplayOption('静音', v),
              ),
            ),
          ],
        ),

        // 4. Screen Recording (shared by Auto-Record & Toolbar Manual Record)
        const _SectionTitle('录屏', icon: Icons.videocam_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '会话自动录屏',
              hint: '发起远程控制会话时自动开始录屏，关闭后仍可在悬浮窗手动录屏',
              trailing: SolunarSwitch(
                value: state.autoRecordSession,
                onChanged: state.setAutoRecord,
              ),
            ),
            _SettingRow(
              title: '录屏保存目录',
              hint: state.videoSaveDirectory.isEmpty
                  ? (Platform.isWindows
                      ? r'默认：%USERPROFILE%\Videos\SolunarDesk（同时用于自动录屏与悬浮窗手动录屏）'
                      : '默认：~/Movies/SolunarDesk（同时用于自动录屏与悬浮窗手动录屏）')
                  : state.videoSaveDirectory,
              showDivider: false,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (state.videoSaveDirectory.isNotEmpty) ...[
                    SolunarButton(
                      label: '恢复默认',
                      small: true,
                      variant: SolunarButtonVariant.ghost,
                      onPressed: () => state.setVideoSaveDirectory(''),
                    ),
                    const SizedBox(width: 8),
                  ],
                  SolunarButton(
                    label: '选择目录',
                    small: true,
                    onPressed: () async {
                      final dir = await FilePicker.platform.getDirectoryPath(
                        dialogTitle: st('选择录屏保存目录'),
                      );
                      if (dir != null && dir.trim().isNotEmpty) {
                        state.setVideoSaveDirectory(dir.trim());
                      }
                    },
                  ),
                ],
              ),
            ),
          ],
        ),

        // 5. Keyboard & Mouse Input Channel (with reserved extensibility slot)
        const _SectionTitle('键鼠与输入通道', icon: Icons.keyboard_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: '触控板滚动速度 (Trackpad scroll speed)',
              hint: '调整远程会话中触控板双指滚动倍率（100% 为原生 1:1）',
              trailing: SizedBox(
                width: 280,
                child: Row(
                  children: [
                    Expanded(
                      child: Slider(
                        min: 10,
                        max: 500,
                        divisions: 98,
                        value: state.trackpadSpeed,
                        activeColor: c.accentPrimary,
                        onChanged: state.previewTrackpadSpeed,
                        onChangeEnd: state.setTrackpadSpeed,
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
            _SettingRow(
              title: '本地键盘布局类型 (Keyboard layout type)',
              hint: 'Windows / Linux 与 macOS 互连时用于区分 ISO 与非 ISO 键盘映射（自动模式下 Ctrl↔Command 与滚轮方向自动适配）',
              trailing: SolunarSegment(
                options: const ['自动询问', 'ISO', 'Not ISO'],
                selected: state.localKbLayoutType == 'ISO'
                    ? 'ISO'
                    : state.localKbLayoutType == 'Not ISO'
                        ? 'Not ISO'
                        : '自动询问',
                onSelected: (v) => state.setLocalKbLayoutType(
                  v == 'ISO' || v == 'Not ISO' ? v : '',
                ),
              ),
            ),
            _SettingRow(
              title: '全屏原生键鼠直通 (Raw Input)',
              hint: '全屏模式下绕过 UI 引擎由 macOS NSEvent / Windows WM_INPUT 直推 Rust 底层输入通道（自动避让顶部悬浮工具栏）',
              trailing: SolunarSwitch(
                value: state.displayOtherOptions['全屏原生键鼠直通 (Raw Input)'] ?? true,
                onChanged: (v) =>
                    state.toggleDisplayOption('全屏原生键鼠直通 (Raw Input)', v),
              ),
            ),
            _ToggleGrid(
              items: inputGridItems,
              onToggle: state.toggleDisplayOption,
              autoManagedLabels: autoOn ? const {'反转鼠标滚轮'} : const {},
            ),
          ],
        ),
      ],
    );
  }

  Widget _sceneCard(
      SolunarColors c, StreamSceneSpec spec, String activeSceneId) {
    final active = activeSceneId == spec.id;
    return Expanded(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => widget.state.selectDefaultScene(spec.id),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: const EdgeInsets.all(13),
            constraints: const BoxConstraints(minHeight: 82),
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
                  children: [
                    Flexible(
                      child: Text(
                        st(spec.title),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: active
                            ? c.accentPrimary.withOpacity(0.18)
                            : c.bgSurface,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        spec.summaryBadge,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: active ? c.accentPrimary : c.textSecondary,
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (active)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: c.accentPrimary,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          st('使用中'),
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  st(spec.subtitle),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    height: 1.35,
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

// =============================================================================
// 5. 关于 (About + Diagnostics & Debug Mode)
// =============================================================================
class _AboutPane extends StatelessWidget {
  const _AboutPane({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('版本与更新', icon: Icons.info_outline_rounded),
        _SettingCard(
          children: [
            _SettingRow(
              title: 'SolunarDesk v${SolunarAppState.appVersion} (Flutter Native)',
              hint: '面向 Win10/11 (x64) & macOS 14+ (Apple Silicon) 现代架构',
              showDivider: false,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!state.isMsixPackaged) ...[
                    if (state.availableUpdate != null)
                      SolunarButton(
                        label: st('更新 {tag}',
                            {'tag': state.availableUpdate!.tagName}),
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
        ),
        const _SectionTitle('本机硬件能力', icon: Icons.memory_rounded),
        const _LocalHardwareProfileCard(),
        const _SectionTitle('诊断与调试', icon: Icons.bug_report_outlined),
        _SettingCard(
          children: [
            _SettingRow(
              title: 'Debug 模式',
              hint: '开启后输出详细诊断日志用于排查问题；日常使用建议关闭以保持轻量',
              trailing: SolunarSwitch(
                value: state.debugModeEnabled,
                onChanged: state.setDebugMode,
              ),
            ),
            _SettingRow(
              title: '本地日志目录',
              hint: '打开本机日志文件夹，方便查看或导出连接与渲染诊断日志',
              showDivider: false,
              trailing: SolunarButton(
                label: '打开日志',
                small: true,
                onPressed: state.openLocalLogDirectory,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _LocalHardwareProfileCard extends StatefulWidget {
  const _LocalHardwareProfileCard();

  @override
  State<_LocalHardwareProfileCard> createState() =>
      _LocalHardwareProfileCardState();
}

class _LocalHardwareProfileCardState extends State<_LocalHardwareProfileCard> {
  bool _loading = true;
  Map<String, dynamic>? _profile;

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  Future<void> _loadProfile({bool forceRedetect = false}) async {
    if (mounted && !_loading) {
      setState(() => _loading = true);
    }
    try {
      if (forceRedetect) {
        await bind.mainSetOption(
          key: 'solunar-local-hw-profile',
          value: 'redetect',
        );
      }
      final raw = await bind.mainGetOption(key: 'solunar-local-hw-profile');
      if (!mounted) return;
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          setState(() {
            _profile = decoded;
            _loading = false;
          });
          return;
        }
      }
    } catch (_) {}
    if (mounted) {
      setState(() {
        _profile = null;
        _loading = false;
      });
    }
  }

  static const Color _kTierPureAsic = Color(0xFFF5B963);
  static const Color _kTierHeavyHw = Color(0xFF818CF8);
  static const Color _kTierSoftware = Color(0xFF525C72);

  int _tierOf(
    Map<String, dynamic> tiers,
    Map<String, dynamic> bools,
    String key,
  ) {
    final raw = tiers[key];
    if (raw is num) {
      return raw.toInt().clamp(0, 2);
    }
    return bools[key] == true ? 1 : 0;
  }

  Widget _capChip(SolunarColors c, String label, int tier) {
    final Color fg;
    final Color bg;
    final Color border;
    if (tier >= 2) {
      fg = _kTierPureAsic;
      bg = _kTierPureAsic.withOpacity(0.14);
      border = _kTierPureAsic.withOpacity(0.45);
    } else if (tier == 1) {
      fg = _kTierHeavyHw;
      bg = _kTierHeavyHw.withOpacity(0.14);
      border = _kTierHeavyHw.withOpacity(0.42);
    } else {
      fg = c.textTertiary;
      bg = c.bgInput;
      border = c.borderSubtle;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5.5,
            height: 5.5,
            decoration: BoxDecoration(
              color: tier >= 2
                  ? _kTierPureAsic
                  : (tier == 1 ? _kTierHeavyHw : _kTierSoftware),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontFamily: SolunarTheme.monoFont,
              fontSize: 11,
              fontWeight: tier > 0 ? FontWeight.w600 : FontWeight.w400,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }

  Widget _tierLegendDot(SolunarColors c, Color dotColor, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6.5,
          height: 6.5,
          decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        Text(
          st(label),
          style: TextStyle(fontSize: 11, color: c.textTertiary),
        ),
      ],
    );
  }

  Widget _capRow(
    SolunarColors c,
    String title,
    Map<String, dynamic> caps,
    Map<String, dynamic> tiers,
  ) {
    final sdr10Tier = _tierOf(tiers, caps, 'sdr10');
    final hdr10Tier = _tierOf(tiers, caps, 'hdr10');
    final tenBitTier = sdr10Tier > hdr10Tier ? sdr10Tier : hdr10Tier;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 76,
          child: Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              st(title),
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
        ),
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _capChip(c, 'H.264', _tierOf(tiers, caps, 'h264')),
              _capChip(c, 'H.265', _tierOf(tiers, caps, 'h265')),
              _capChip(c, 'AV1', _tierOf(tiers, caps, 'av1')),
              _capChip(c, '10-bit', tenBitTier),
              _capChip(c, 'HDR10', hdr10Tier),
              _capChip(c, '4:4:4 8-bit', _tierOf(tiers, caps, 'i444_8bit')),
              _capChip(c, '4:4:4 10-bit', _tierOf(tiers, caps, 'i444_10bit')),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    if (_loading) {
      return _SettingCard(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Row(
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Text(
                  st('读取中...'),
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final profile = _profile;
    if (profile == null) {
      return _SettingCard(
        children: [
          _SettingRow(
            title: '本机硬件能力',
            hint: '暂未获取到硬件能力信息',
            showDivider: false,
            trailing: SolunarButton(
              label: '重新检测',
              small: true,
              onPressed: () => _loadProfile(forceRedetect: true),
            ),
          ),
        ],
      );
    }

    final renderBackend = (profile['render_backend'] as String?) ?? '—';
    final engine = (profile['engine'] as String?) ?? '—';
    final gpus = (profile['gpus'] as List?)?.whereType<Map>().toList() ?? const [];
    final encodeCaps =
        (profile['encode'] as Map?)?.cast<String, dynamic>() ?? const {};
    final decodeCaps =
        (profile['decode'] as Map?)?.cast<String, dynamic>() ?? const {};
    final encodeTiers =
        (profile['encode_tiers'] as Map?)?.cast<String, dynamic>() ?? const {};
    final decodeTiers =
        (profile['decode_tiers'] as Map?)?.cast<String, dynamic>() ?? const {};

    String formatGpu(Map gpu) {
      final name = (gpu['name'] as String?)?.trim() ?? 'Unknown GPU';
      final vramMb = (gpu['vram_mb'] as num?)?.toInt() ?? 0;
      final isUma = gpu['is_uma'];
      final tags = <String>[];
      if (isUma == true) {
        tags.add(st('核显 / 统一内存'));
      } else if (isUma == false) {
        tags.add(st('独显'));
      }
      if (vramMb > 0) {
        final gb = (vramMb / 1024.0).toStringAsFixed(vramMb >= 1024 ? 1 : 2);
        tags.add('$gb GB');
      }
      return tags.isEmpty ? name : '$name (${tags.join(' · ')})';
    }

    return _SettingCard(
      children: [
        _SettingRow(
          title: '渲染管线',
          hint: renderBackend,
          trailing: SolunarButton(
            label: '重新检测',
            small: true,
            onPressed: () => _loadProfile(forceRedetect: true),
          ),
        ),
        _SettingRow(
          title: '编解码引擎',
          hint: engine,
          trailing: const SizedBox.shrink(),
        ),
        if (gpus.isNotEmpty)
          _SettingRow(
            title: '显卡设备',
            hint: gpus.map(formatGpu).join('\n'),
            trailing: const SizedBox.shrink(),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _capRow(c, '硬件编码', encodeCaps, encodeTiers),
              const SizedBox(height: 8),
              _capRow(c, '硬件解码', decodeCaps, decodeTiers),
              const SizedBox(height: 10),
              Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [
                  _tierLegendDot(c, _kTierPureAsic, 'GPU 零拷贝'),
                  _tierLegendDot(c, _kTierHeavyHw, 'GPU'),
                  _tierLegendDot(c, _kTierSoftware, 'CPU / 不可用'),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
