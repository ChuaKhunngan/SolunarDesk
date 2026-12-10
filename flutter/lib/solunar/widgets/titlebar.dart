import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import 'common_widgets.dart';

class SolunarTitlebar extends StatelessWidget {
  const SolunarTitlebar({
    super.key,
    required this.state,
    required this.onShowIncomingDemo,
  });

  final SolunarAppState state;
  final VoidCallback onShowIncomingDemo;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final isMac = Platform.isMacOS;

    return Container(
      height: 46,
      padding: EdgeInsets.only(left: isMac ? 78 : 14, right: 12),
      decoration: BoxDecoration(
        color: c.bgSidebar,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        children: [
          // Brand Lockup aligned with sidebar width
          SizedBox(
            width: isMac ? 178 : 242,
            child: Row(
              children: [
                const SolunarBrandMark(),
                const SizedBox(width: 8),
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
              ],
            ),
          ),

          // Multi-Session Tabs
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _WinTab(
                    label: '控制台',
                    active: state.currentView == AppView.home ||
                        state.currentView == AppView.settings,
                    onTap: () => state.setView(AppView.home),
                  ),
                  if (state.remoteTabOpen)
                    _WinTab(
                      label: state.activePeerName,
                      active: state.currentView == AppView.remote,
                      onlineDot: true,
                      onTap: () => state.setView(AppView.remote),
                      onClose: () => state.closeSessionTab(AppView.remote),
                    ),
                  if (state.terminalTabOpen)
                    _WinTab(
                      label: '终端 · Ubuntu 网关',
                      active: state.currentView == AppView.terminal,
                      onTap: () => state.setView(AppView.terminal),
                      onClose: () => state.closeSessionTab(AppView.terminal),
                    ),
                  if (state.filesTabOpen)
                    _WinTab(
                      label: '文件 · Win11 节点',
                      active: state.currentView == AppView.files,
                      onTap: () => state.setView(AppView.files),
                      onClose: () => state.closeSessionTab(AppView.files),
                    ),
                ],
              ),
            ),
          ),

          const SizedBox(width: 8),

          // Network Status Pill -> Opens quick diagnostic dialog/menu
          _NetworkStatusButton(state: state),
          const SizedBox(width: 6),

          // Demo Incoming Request trigger (handy while reviewing UI)
          SolunarIconButton(
            icon: Icons.ring_volume_outlined,
            tooltip: '模拟来电授权弹窗',
            onPressed: onShowIncomingDemo,
          ),
          const SizedBox(width: 2),

          // Theme Toggle (Lunar / Solar)
          SolunarIconButton(
            icon: state.isDark
                ? Icons.dark_mode_outlined
                : Icons.light_mode_outlined,
            tooltip: state.isDark ? '切换至 Solar 浅色主题' : '切换至 Lunar 深色主题',
            onPressed: state.toggleTheme,
          ),
        ],
      ),
    );
  }
}

class _WinTab extends StatefulWidget {
  const _WinTab({
    required this.label,
    required this.active,
    required this.onTap,
    this.onClose,
    this.onlineDot = false,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback? onClose;
  final bool onlineDot;

  @override
  State<_WinTab> createState() => _WinTabState();
}

class _WinTabState extends State<_WinTab> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 11),
            decoration: BoxDecoration(
              color: (widget.active || _hovered) ? c.bgSurface : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: widget.active ? c.borderDefault : Colors.transparent,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.onlineDot) ...[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: c.statusOnline,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                ],
                Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: widget.active ? FontWeight.w600 : FontWeight.w500,
                    color: (widget.active || _hovered)
                        ? c.textPrimary
                        : c.textSecondary,
                  ),
                ),
                if (widget.onClose != null) ...[
                  const SizedBox(width: 6),
                  GestureDetector(
                    onTap: widget.onClose,
                    child: Icon(
                      Icons.close,
                      size: 13,
                      color: (widget.active || _hovered)
                          ? c.textSecondary
                          : c.textTertiary,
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
}

class _NetworkStatusButton extends StatelessWidget {
  const _NetworkStatusButton({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return PopupMenuButton<String>(
      tooltip: '查看服务器与传输状态',
      offset: const Offset(0, 36),
      color: c.bgSurfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: c.borderDefault),
      ),
      onSelected: (v) {
        if (v == 'network') {
          state.setView(AppView.settings, targetSettings: SettingsTab.network);
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          enabled: false,
          child: SizedBox(
            width: 248,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('服务器与传输状态',
                        style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary)),
                    Text('● 就绪',
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.statusOnline)),
                  ],
                ),
                const SizedBox(height: 10),
                _netRow(c, 'ID 服务器 (hbbs)', 'id.solunar.internal'),
                _netRow(c, '中继服务器 (hbbr)', 'relay.solunar.internal'),
                _netRow(
                    c,
                    '当前网络模块',
                    state.activeNetModule == 'quic'
                        ? 'Solunar QUIC'
                        : state.activeNetModule == 'plugin'
                            ? '自定义插件'
                            : 'RustDesk 原生'),
                _netRow(c, '自动模式', state.autoNetworkMode ? '已开启' : '手动配置'),
              ],
            ),
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'network',
          child: Row(
            children: [
              Icon(Icons.tune, size: 14, color: c.accentPrimary),
              const SizedBox(width: 8),
              Text('配置网络与模块 →',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.accentPrimary)),
            ],
          ),
        ),
      ],
      child: Container(
        height: 26,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: c.statusOnlineSoft,
          borderRadius: BorderRadius.circular(99),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: c.statusOnline,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '直连就绪 · 14ms',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: c.statusOnline,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _netRow(SolunarColors c, String label, String val) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
          Text(
            val,
            style: TextStyle(
              fontSize: 11.5,
              fontFamily: SolunarTheme.monoFont,
              color: c.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}
