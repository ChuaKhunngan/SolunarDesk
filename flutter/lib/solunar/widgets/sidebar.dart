import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../backend/backend_models.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import 'common_widgets.dart';

class SolunarSidebar extends StatelessWidget {
  const SolunarSidebar({
    super.key,
    required this.state,
    required this.onOpenSetPassword,
  });

  final SolunarAppState state;
  final VoidCallback onOpenSetPassword;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final collapsed = state.currentView == AppView.remote;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      width: collapsed ? 0 : 256,
      decoration: BoxDecoration(
        color: c.bgSidebar,
        border: collapsed
            ? null
            : Border(right: BorderSide(color: c.borderSubtle)),
      ),
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: 256,
          maxWidth: 256,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 14, 12, 12),
            child: Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        _LocalHostCard(
                          state: state,
                          onOpenSetPassword: onOpenSetPassword,
                        ),
                        if (state.activeSystemNotice != null) ...[
                          const SizedBox(height: 10),
                          _SystemNoticeCard(
                            notice: state.activeSystemNotice!,
                            state: state,
                          ),
                        ],
                        const SizedBox(height: 14),
                        _ControlSwitchCard(
                          icon: state.wanMode
                              ? Icons.public_rounded
                              : Icons.lan_outlined,
                          title: state.wanMode ? st('公网模式') : st('局域网模式'),
                          description: state.wanMode
                              ? st('已开启 · 启用公网穿透与 9 位设备 ID')
                              : st('默认局域网直连 · 零云端信令，通过本机 IP 连接'),
                          value: state.wanMode,
                          onChanged: state.setWanMode,
                        ),
                        const SizedBox(height: 10),
                        _ControlSwitchCard(
                          icon: Icons.shield_outlined,
                          title: st('允许被控'),
                          description: state.allowControl
                              ? (state.wanMode
                                  ? st('已开启 · 他人可通过本机 ID 发起连接')
                                  : st('已开启 · 同局域网设备可通过本机 IP 发起连接'))
                              : st('已暂停 · 拒绝所有新的远程接入请求'),
                          value: state.allowControl,
                          onChanged: state.setAllowControl,
                        ),
                        const SizedBox(height: 10),
                        _ControlSwitchCard(
                          icon: Icons.bolt_rounded,
                          isSolarAccent: true,
                          title: st('自动模式'),
                          description: state.autoNetworkMode
                              ? st('已开启 · 自动托管直连安全、网络内核与串流参数')
                              : st('已关闭 · 使用「设置」中的手动配置'),
                          value: state.autoNetworkMode,
                          onChanged: (v) => state.setAutoNetworkMode(v),
                        ),
                      ],
                    ),
                  ),
                ),
                Divider(color: c.borderSubtle, height: 18),
                _SidebarNavItem(
                  icon: Icons.folder_outlined,
                  label: st('文件传输'),
                  active: state.activeSession?.mode == 'file' ||
                      (state.activeSession == null &&
                          state.currentView == AppView.files),
                  onTap: () => state.setView(AppView.files),
                ),
                const SizedBox(height: 2),
                _SidebarNavItem(
                  icon: Icons.terminal_rounded,
                  label: st('远程终端'),
                  active: state.activeSession?.mode == 'terminal' ||
                      (state.activeSession == null &&
                          state.currentView == AppView.terminal),
                  onTap: () => state.setView(AppView.terminal),
                ),
                const SizedBox(height: 2),
                _SidebarNavItem(
                  icon: Icons.settings_outlined,
                  label: st('偏好设置'),
                  active: state.activeSession == null &&
                      state.currentView == AppView.settings,
                  showBadgeDot: state.availableUpdate != null,
                  onTap: () => state.setView(AppView.settings),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LocalHostCard extends StatelessWidget {
  const _LocalHostCard({
    required this.state,
    required this.onOpenSetPassword,
  });

  final SolunarAppState state;
  final VoidCallback onOpenSetPassword;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final isClickOnly = state.acceptSessionMode == '仅通过点击接受会话';
    final otpEnabled =
        !isClickOnly && (state.pwMode == 'otp' || state.pwMode == 'both');
    final permEnabled = !isClickOnly &&
        (state.pwMode == 'permanent' || state.pwMode == 'both');
    final modeLabel = isClickOnly
        ? '仅点击确认'
        : state.pwMode == 'otp'
            ? '仅一次性密码'
            : state.pwMode == 'permanent'
                ? '仅固定密码'
                : '一次性 + 固定密码';

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
        gradient: RadialGradient(
          center: const Alignment(0.9, -0.9),
          radius: 1.4,
          colors: [
            c.accentPrimary.withOpacity(c.isDark ? 0.14 : 0.08),
            c.bgSurface,
          ],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(state.wanMode ? st('本机桌面 · 公网') : st('本机桌面 · 局域网'),
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: c.textTertiary)),
              Text(
                state.allowControl ? st('● 允许被控') : st('● 已暂停被控'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: state.allowControl ? c.statusOnline : c.textTertiary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    state.wanMode
                        ? state.localId
                        : (state.localLanIp.isNotEmpty
                            ? state.localLanIp
                            : st('未检测到局域网 IP')),
                    maxLines: 1,
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.8,
                      color: c.textPrimary,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SolunarIconButton(
                icon: Icons.copy_rounded,
                size: 26,
                iconSize: 14,
                tooltip: state.wanMode ? st('复制本机 ID') : st('复制本机局域网 IP'),
                onPressed: () {
                  if (state.wanMode) {
                    Clipboard.setData(ClipboardData(text: state.localId));
                    state.showToast(st('已复制本机 ID：{id}', {'id': state.localId}));
                  } else if (state.localLanIp.isNotEmpty) {
                    Clipboard.setData(ClipboardData(text: state.localLanIp));
                    state.showToast(st('已复制局域网 IP：{ip}', {'ip': state.localLanIp}));
                  } else {
                    state.refreshLocalLanIp();
                    state.showToast(st('未检测到局域网 IP'));
                  }
                },
              ),
            ],
          ),
          const SizedBox(height: 9),
          if (otpEnabled)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              decoration: BoxDecoration(
                color: c.bgInput,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    state.pwVisible ? state.oneTimePw : '••••••••',
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.0,
                      color: c.textPrimary,
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SolunarIconButton(
                        icon: state.pwVisible
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        size: 24,
                        iconSize: 13,
                        tooltip: st('显示/隐藏一次性密码'),
                        onPressed: state.togglePwVisible,
                      ),
                      SolunarIconButton(
                        icon: Icons.refresh_rounded,
                        size: 24,
                        iconSize: 13,
                        tooltip: st('刷新一次性密码'),
                        onPressed: state.refreshOtp,
                      ),
                      SolunarIconButton(
                        icon: Icons.copy_rounded,
                        size: 24,
                        iconSize: 13,
                        tooltip: st('复制一次性密码'),
                        onPressed: () {
                          Clipboard.setData(
                              ClipboardData(text: state.oneTimePw));
                          state.showToast(st('已复制密码：{pw}', {'pw': state.oneTimePw}));
                        },
                      ),
                    ],
                  ),
                ],
              ),
            )
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: c.bgInput,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Row(
                children: [
                  Icon(
                    isClickOnly
                        ? Icons.touch_app_outlined
                        : state.hasPermanentPassword
                            ? Icons.lock_outline_rounded
                            : Icons.lock_open_rounded,
                    size: 14,
                    color: isClickOnly
                        ? c.textTertiary
                        : state.hasPermanentPassword
                            ? c.statusOnline
                            : c.accentSolar,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      isClickOnly
                          ? st('仅通过点击确认接入')
                          : state.hasPermanentPassword
                              ? st('已启用固定密码')
                              : st('尚未设置固定密码'),
                      style: TextStyle(
                        fontSize: 12,
                        color: (!isClickOnly && !state.hasPermanentPassword)
                            ? c.accentSolar
                            : c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 9),
          Row(
            children: [
              Expanded(
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => state.setView(
                      AppView.settings,
                      targetSettings: SettingsTab.security,
                    ),
                    child: Text(
                      st(modeLabel),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                flex: 0,
                child: permEnabled
                    ? MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: onOpenSetPassword,
                          child: Text(
                            state.hasPermanentPassword
                                ? st('修改固定密码')
                                : st('设置固定密码'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.accentPrimary,
                            ),
                          ),
                        ),
                      )
                    : MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () => state.setView(
                            AppView.settings,
                            targetSettings: SettingsTab.security,
                          ),
                          child: Text(
                            st('密码设置'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.accentPrimary,
                            ),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ControlSwitchCard extends StatelessWidget {
  const _ControlSwitchCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.value,
    required this.onChanged,
    this.isSolarAccent = false,
  });

  final IconData icon;
  final String title;
  final String description;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool isSolarAccent;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 160),
      opacity: value ? 1.0 : 0.72,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
        decoration: BoxDecoration(
          color: c.bgSurface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: c.borderSubtle),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                        color: isSolarAccent
                            ? c.accentSolarSoft
                            : c.accentPrimarySoft,
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Icon(
                        icon,
                        size: 14,
                        color: isSolarAccent ? c.accentSolar : c.accentPrimary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ],
                ),
                SolunarSwitch(
                  value: value,
                  onChanged: onChanged,
                  activeColor: isSolarAccent ? c.accentSolar : null,
                ),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              description,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: c.textTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SystemNoticeCard extends StatelessWidget {
  const _SystemNoticeCard({
    required this.notice,
    required this.state,
  });

  final SystemNotice notice;
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final isPermission = notice.kind == SystemNoticeKind.macScreenRecording ||
        notice.kind == SystemNoticeKind.macAccessibility ||
        notice.kind == SystemNoticeKind.macInputMonitoring;

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: c.accentSolarSoft,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: c.accentSolar.withOpacity(c.isDark ? 0.38 : 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isPermission
                    ? Icons.verified_user_outlined
                    : Icons.system_update_alt_rounded,
                size: 14,
                color: c.accentSolar,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  st(notice.title),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
              ),
              if (notice.stepLabel != null)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: c.accentSolar.withOpacity(0.18),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    notice.stepLabel!,
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: c.accentSolar,
                    ),
                  ),
                ),
              if (notice.dismissible)
                GestureDetector(
                  onTap: state.dismissSystemNotice,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: c.textTertiary,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            st(notice.subtitle),
            style: TextStyle(
              fontSize: 11,
              height: 1.38,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: SolunarButton(
              label: st(notice.actionLabel),
              small: true,
              variant: SolunarButtonVariant.primary,
              onPressed: () => state.triggerSystemNoticeAction(),
            ),
          ),
        ],
      ),
    );
  }
}

class _SidebarNavItem extends StatefulWidget {
  const _SidebarNavItem({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    this.unimplemented = false,
    this.showBadgeDot = false,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final bool unimplemented;
  final bool showBadgeDot;

  @override
  State<_SidebarNavItem> createState() => _SidebarNavItemState();
}

class _SidebarNavItemState extends State<_SidebarNavItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final fg = widget.active
        ? c.accentPrimary
        : (_hovered ? c.textPrimary : c.textSecondary);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 130),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: widget.active
                ? c.accentPrimarySoft
                : (_hovered ? c.bgSurface : c.bgSurface.withOpacity(0)),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Icon(widget.icon, size: 16, color: fg),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
              if (widget.unimplemented) SolunarUnimplementedTag(),
              if (widget.showBadgeDot)
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: c.accentPrimary,
                    shape: BoxShape.circle,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
