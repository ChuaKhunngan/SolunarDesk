import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import 'common_widgets.dart';

class SolunarTitlebar extends StatelessWidget {
  const SolunarTitlebar({
    super.key,
    required this.state,
    required this.onShowIncomingDemo,
    this.onOpenUpdate,
  });

  final SolunarAppState state;
  final VoidCallback onShowIncomingDemo;
  final VoidCallback? onOpenUpdate;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final isMac = Platform.isMacOS;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) {
        windowManager.startDragging();
      },
      onDoubleTap: () async {
        if (await windowManager.isMaximized()) {
          await windowManager.unmaximize();
        } else {
          await windowManager.maximize();
        }
      },
      child: Container(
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
                    label: st('控制台'),
                    active: state.isLiveBackend
                        ? state.activeSessionKey == null
                        : (state.currentView == AppView.home ||
                            state.currentView == AppView.settings),
                    onTap: () => state.isLiveBackend
                        ? state.selectConsoleHome()
                        : state.setView(AppView.home),
                  ),
                  if (state.isLiveBackend)
                    for (final tab in state.openSessions)
                      _WinTab(
                        label: switch (tab.mode) {
                          'file' => '${st('文件')} · ${tab.peerName}',
                          'terminal' => '${st('终端')} · ${tab.peerName}',
                          'camera' => '${st('摄像头')} · ${tab.peerName}',
                          'ssh_terminal' => 'SSH · ${tab.peerName}',
                          'sftp' => 'SFTP · ${tab.peerName}',
                          _ => tab.tabDisplayLabel,
                        },
                        active: state.activeSessionKey == tab.key,
                        onlineDot: tab.mode == 'control' ||
                            tab.mode == 'camera' ||
                            tab.mode == 'ssh_terminal' ||
                            tab.mode == 'sftp',
                        onTap: () => state.selectSessionTab(tab.key),
                        onClose: () => state.closeEmbeddedSession(tab.key),
                      )
                  else ...[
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
                        label: st('终端 · Ubuntu 网关'),
                        active: state.currentView == AppView.terminal,
                        onTap: () => state.setView(AppView.terminal),
                        onClose: () => state.closeSessionTab(AppView.terminal),
                      ),
                    if (state.filesTabOpen)
                      _WinTab(
                        label: st('文件 · Win11 节点'),
                        active: state.currentView == AppView.files,
                        onTap: () => state.setView(AppView.files),
                        onClose: () => state.closeSessionTab(AppView.files),
                      ),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(width: 8),

          // Network Status Pill -> Opens quick diagnostic dialog/menu
          _NetworkStatusButton(state: state),
          const SizedBox(width: 6),

          if (!state.isLiveBackend) ...[
            // Demo Incoming Request trigger (mock UI preview only)
            SolunarIconButton(
              icon: Icons.ring_volume_outlined,
              tooltip: '模拟来电授权弹窗',
              onPressed: onShowIncomingDemo,
            ),
            const SizedBox(width: 2),
          ],

          if (state.availableUpdate != null &&
              !state.updatePillDismissed &&
              onOpenUpdate != null) ...[
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: onOpenUpdate,
                child: Container(
                  height: 26,
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  decoration: BoxDecoration(
                    color: c.accentPrimarySoft,
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(color: c.borderAccent),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.arrow_upward_rounded,
                          size: 12, color: c.accentPrimary),
                      const SizedBox(width: 4),
                      Text(
                        state.availableUpdate!.tagName,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: c.accentPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],

          // Theme Toggle (Lunar / Solar / System)
          SolunarIconButton(
            icon: switch (state.themeMode) {
              ThemeMode.dark => Icons.dark_mode_outlined,
              ThemeMode.light => Icons.light_mode_outlined,
              ThemeMode.system => Icons.brightness_auto_outlined,
            },
            tooltip: switch (state.themeMode) {
              ThemeMode.dark => st('当前：Lunar 深色（点击切换至 Solar 浅色）'),
              ThemeMode.light => st('当前：Solar 浅色（点击切换至跟随系统）'),
              ThemeMode.system => st('当前：跟随系统（点击切换至 Lunar 深色）'),
            },
            onPressed: state.toggleTheme,
          ),

          if (!isMac) ...[
            const SizedBox(width: 6),
            SolunarIconButton(
              icon: Icons.remove_rounded,
              size: 28,
              iconSize: 15,
              tooltip: st('最小化'),
              onPressed: () => windowManager.minimize(),
            ),
            SolunarIconButton(
              icon: Icons.crop_square_rounded,
              size: 28,
              iconSize: 13,
              tooltip: st('最大化 / 还原'),
              onPressed: () async {
                if (await windowManager.isMaximized()) {
                  await windowManager.unmaximize();
                } else {
                  await windowManager.maximize();
                }
              },
            ),
            SolunarIconButton(
              icon: Icons.close_rounded,
              size: 28,
              iconSize: 15,
              tooltip: st('关闭'),
              onPressed: () async {
                await windowManager.setPreventClose(false);
                await windowManager.close();
              },
            ),
          ],
        ],
      ),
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
              color: (widget.active || _hovered)
                  ? c.bgSurface
                  : c.bgSurface.withOpacity(0),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: widget.active
                    ? c.borderDefault
                    : c.borderDefault.withOpacity(0),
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
      tooltip: st('查看服务器与传输状态'),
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
                    Text(st('服务器与传输状态'),
                        style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary)),
                    Text(
                      state.isLiveBackend
                          ? (state.serverConnectStatus == 1
                              ? st('● 已就绪')
                              : state.serverConnectStatus == -1
                                  ? st('● 连接中')
                                  : st('● 未连接'))
                          : st('● 就绪'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: (!state.isLiveBackend ||
                                state.serverConnectStatus == 1)
                            ? c.statusOnline
                            : c.accentSolar,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _netRow(
                  c,
                  st('信令服务器'),
                  state.idServerAddr.isEmpty ? st('默认节点') : state.idServerAddr,
                ),
                _netRow(
                  c,
                  st('中继服务器'),
                  state.relayServerAddr.isEmpty ? st('自动协商') : state.relayServerAddr,
                ),
                _netRow(
                  c,
                  st('当前网络内核'),
                  state.isLiveBackend
                      ? _formatKernelLabel(state.kernelLabel)
                      : (state.activeNetModule == 'quic'
                          ? 'Solunar QUIC'
                          : state.activeNetModule == 'plugin'
                              ? st('自定义插件')
                              : 'RustDesk Native'),
                ),
                _netRow(c, st('自动模式'),
                    state.autoNetworkMode ? st('已开启') : st('手动配置')),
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
              Text(st('配置网络与模块 →'),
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
          color: (!state.isLiveBackend || state.serverConnectStatus == 1)
              ? c.statusOnlineSoft
              : c.bgSurface,
          borderRadius: BorderRadius.circular(99),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: (!state.isLiveBackend || state.serverConnectStatus == 1)
                    ? c.statusOnline
                    : state.serverConnectStatus == -1
                        ? c.accentSolar
                        : c.textTertiary,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              state.isLiveBackend
                  ? (state.serverConnectStatus == 1
                      ? st('信令已就绪')
                      : state.serverConnectStatus == -1
                          ? st('正在连接信令...')
                          : st('未连接服务器'))
                  : st('直连就绪 · 14ms'),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: (!state.isLiveBackend || state.serverConnectStatus == 1)
                    ? c.statusOnline
                    : c.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatKernelLabel(String raw) {
    if (raw.startsWith('内置内核 ')) {
      return '${st('内置内核')} ${raw.substring('内置内核 '.length)}';
    }
    if (raw.startsWith('外部插件 ')) {
      return '${st('外部插件')} ${raw.substring('外部插件 '.length)}';
    }
    return st(raw);
  }

  Widget _netRow(SolunarColors c, String label, String val) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              val,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 11.5,
                fontFamily: SolunarTheme.monoFont,
                color: c.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
