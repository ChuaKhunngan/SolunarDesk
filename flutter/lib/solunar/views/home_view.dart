import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';

class HomeView extends StatelessWidget {
  const HomeView({
    super.key,
    required this.state,
    required this.onOpenConnect,
    required this.onOpenAuth,
  });

  final SolunarAppState state;
  final VoidCallback onOpenConnect;
  final ValueChanged<String> onOpenAuth;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final devices = state.visibleDevices;
    final onlineCount = devices.where((d) => d.online).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Pinned Header: Dual Tabs (最近 / 收藏) + Layout toggle + Single Connect CTA
        Padding(
          padding: const EdgeInsets.fromLTRB(26, 22, 26, 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _HomeDualTabs(state: state),
                  const SizedBox(height: 8),
                  Text(
                    st('{count} 台设备在线 · 双击卡片快速连接，点击 ⋮ 查看全部操作',
                        {'count': '$onlineCount'}),
                    style: TextStyle(fontSize: 12, color: c.textTertiary),
                  ),
                ],
              ),
              Row(
                children: [
                  SolunarIconButton(
                    icon: state.isListView
                        ? Icons.grid_view_rounded
                        : Icons.view_list_rounded,
                    tooltip: st('切换卡片 / 列表视图'),
                    size: 36,
                    iconSize: 18,
                    onPressed: state.toggleListView,
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: st('发起连接'),
                    icon: Icons.add_rounded,
                    variant: SolunarButtonVariant.primary,
                    onPressed: onOpenConnect,
                  ),
                ],
              ),
            ],
          ),
        ),

        // Scrollable Device Grid or List (or clean empty state)
        Expanded(
          child: devices.isEmpty
              ? Center(
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 380),
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: c.bgSurface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.desktop_windows_outlined,
                            size: 36, color: c.textTertiary),
                        const SizedBox(height: 12),
                        Text(
                          state.homeTab == HomeTab.favorites
                              ? st('暂无收藏设备')
                              : st('暂无最近连接记录'),
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          st('点击下方按钮或按 ⌘K / Ctrl+K 输入远端设备码即可建立连接；若使用自建信令服务器，可在「偏好设置 → 网络」配置。'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textSecondary,
                            height: 1.5,
                          ),
                        ),
                        const SizedBox(height: 16),
                        SolunarButton(
                          label: st('发起连接'),
                          icon: Icons.add_rounded,
                          variant: SolunarButtonVariant.primary,
                          onPressed: onOpenConnect,
                        ),
                      ],
                    ),
                  ),
                )
              : SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(26, 4, 26, 32),
                  child: state.isListView
                      ? Column(
                          children: devices
                              .map((d) => Padding(
                                    padding: const EdgeInsets.only(bottom: 8),
                                    child: _DeviceListRow(
                                      device: d,
                                      state: state,
                                      onConnect: () {
                                        if (d.hasSavedPassword) {
                                          state.connectToPeer(d.id);
                                        } else {
                                          onOpenAuth(d.id);
                                        }
                                      },
                                      onOpenAuth: () => onOpenAuth(d.id),
                                    ),
                                  ))
                              .toList(),
                        )
                      : LayoutBuilder(
                          builder: (context, constraints) {
                            final cols = (constraints.maxWidth / 270)
                                .floor()
                                .clamp(1, 4);
                            return GridView.builder(
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              itemCount: devices.length,
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: cols,
                                crossAxisSpacing: 15,
                                mainAxisSpacing: 15,
                                mainAxisExtent: 182,
                              ),
                              itemBuilder: (_, idx) {
                                final d = devices[idx];
                                return _DeviceCard(
                                  device: d,
                                  state: state,
                                  onConnect: () {
                                    if (d.hasSavedPassword) {
                                      state.connectToPeer(d.id);
                                    } else {
                                      onOpenAuth(d.id);
                                    }
                                  },
                                  onOpenAuth: () => onOpenAuth(d.id),
                                );
                              },
                            );
                          },
                        ),
                ),
        ),
      ],
    );
  }
}

class _HomeDualTabs extends StatelessWidget {
  const _HomeDualTabs({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final recentCnt = state.devices.where((d) => d.isRecent).length;
    final favCnt = state.devices.where((d) => d.isFavorite).length;

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _tabItem(
            c,
            label: st('最近'),
            count: recentCnt,
            active: state.homeTab == HomeTab.recent,
            onTap: () => state.setHomeTab(HomeTab.recent),
          ),
          const SizedBox(width: 4),
          _tabItem(
            c,
            label: st('收藏'),
            count: favCnt,
            active: state.homeTab == HomeTab.favorites,
            onTap: () => state.setHomeTab(HomeTab.favorites),
          ),
        ],
      ),
    );
  }

  Widget _tabItem(
    SolunarColors c, {
    required String label,
    required int count,
    required bool active,
    required VoidCallback onTap,
  }) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 15),
          decoration: BoxDecoration(
            color: active ? c.bgSurfaceElevated : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            boxShadow: active
                ? [
                    BoxShadow(
                      color: Colors.black.withOpacity(c.isDark ? 0.22 : 0.08),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    )
                  ]
                : null,
          ),
          child: Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: active ? c.textPrimary : c.textSecondary,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: active ? c.accentPrimarySoft : c.bgInput,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: active ? c.accentPrimary : c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceCard extends StatefulWidget {
  const _DeviceCard({
    required this.device,
    required this.state,
    required this.onConnect,
    required this.onOpenAuth,
  });

  final PeerDevice device;
  final SolunarAppState state;
  final VoidCallback onConnect;
  final VoidCallback onOpenAuth;

  @override
  State<_DeviceCard> createState() => _DeviceCardState();
}

class _DeviceCardState extends State<_DeviceCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final d = widget.device;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onDoubleTap: widget.onConnect,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          transform: Matrix4.translationValues(0, _hovered ? -2 : 0, 0),
          decoration: BoxDecoration(
            color: c.bgSurface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _hovered ? c.borderStrong : c.borderSubtle,
            ),
            boxShadow: _hovered
                ? [
                    BoxShadow(
                      color: Colors.black.withOpacity(c.isDark ? 0.32 : 0.08),
                      blurRadius: 18,
                      offset: const Offset(0, 8),
                    )
                  ]
                : null,
          ),
          child: Column(
            children: [
              // Thumbnail
              Expanded(
                child: ClipRRect(
                  borderRadius:
                      const BorderRadius.vertical(top: Radius.circular(11)),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: d.gradient,
                          ),
                        ),
                      ),
                      // Mock miniature desktop window
                      Positioned.fill(
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: Colors.black.withOpacity(0.42),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(
                                  color: Colors.white.withOpacity(0.12)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: List.generate(
                                    3,
                                    (_) => Container(
                                      width: 5,
                                      height: 5,
                                      margin: const EdgeInsets.only(right: 4),
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: Colors.white.withOpacity(0.35),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                _mockLine(0.65),
                                const SizedBox(height: 5),
                                _mockLine(0.85),
                                const SizedBox(height: 5),
                                _mockLine(0.45),
                              ],
                            ),
                          ),
                        ),
                      ),
                      // Status pill
                      Positioned(
                        top: 8,
                        left: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: Colors.black.withOpacity(0.68),
                            borderRadius: BorderRadius.circular(99),
                            border: Border.all(
                                color: Colors.white.withOpacity(0.12)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: d.online
                                      ? c.statusOnline
                                      : c.statusOffline,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                d.online ? st(d.latency) : st('离线'),
                                style: const TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFEEF1F8),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      // Hover quick actions
                      AnimatedOpacity(
                        duration: const Duration(milliseconds: 150),
                        opacity: _hovered ? 1.0 : 0.0,
                        child: Container(
                          color: Colors.black.withOpacity(0.56),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              SolunarButton(
                                label: st('连接桌面'),
                                small: true,
                                variant: SolunarButtonVariant.primary,
                                onPressed: widget.onConnect,
                              ),
                              const SizedBox(width: 8),
                              SolunarButton(
                                label: st('文件'),
                                small: true,
                                onPressed: () {
                                  if (widget.state.isLiveBackend) {
                                    widget.state
                                        .connectToPeer(d.id, mode: 'file');
                                  } else {
                                    widget.state.setView(AppView.files);
                                    widget.state.showToast(
                                        st('已打开 {name} 文件传输', {'name': d.name}));
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // Card footer info
              Padding(
                padding: const EdgeInsets.fromLTRB(13, 10, 8, 10),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            d.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.bgInput,
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            d.os,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        SolunarIconButton(
                          icon: d.isFavorite
                              ? Icons.star_rounded
                              : Icons.star_border_rounded,
                          size: 26,
                          iconSize: 15,
                          active: d.isFavorite,
                          tooltip: d.isFavorite ? st('取消收藏') : st('加入收藏'),
                          onPressed: () =>
                              widget.state.toggleFavorite(d.id, d.name),
                        ),
                        _DeviceMenuButton(
                          device: d,
                          state: widget.state,
                          onConnect: widget.onConnect,
                          onOpenAuth: widget.onOpenAuth,
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Padding(
                      padding: const EdgeInsets.only(right: 5),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            d.id,
                            style: TextStyle(
                              fontFamily: SolunarTheme.monoFont,
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                          Text(
                            d.lastSeen,
                            style:
                                TextStyle(fontSize: 11.5, color: c.textTertiary),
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
    );
  }

  Widget _mockLine(double factor) {
    return FractionallySizedBox(
      widthFactor: factor,
      child: Container(
        height: 4,
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.18),
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    );
  }
}

class _DeviceListRow extends StatelessWidget {
  const _DeviceListRow({
    required this.device,
    required this.state,
    required this.onConnect,
    required this.onOpenAuth,
  });

  final PeerDevice device;
  final SolunarAppState state;
  final VoidCallback onConnect;
  final VoidCallback onOpenAuth;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Container(
            width: 54,
            height: 36,
            decoration: BoxDecoration(
              gradient: LinearGradient(colors: device.gradient),
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(device.name,
                    style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary)),
                const SizedBox(height: 2),
                Text('${device.id} · ${device.os} · ${device.lastSeen}',
                    style: TextStyle(
                        fontFamily: SolunarTheme.monoFont,
                        fontSize: 11.5,
                        color: c.textTertiary)),
              ],
            ),
          ),
          PillTag(
            label: device.online ? st(device.latency) : st('离线'),
            online: device.online,
          ),
          const SizedBox(width: 10),
          SolunarButton(
            label: st('连接桌面'),
            small: true,
            variant: SolunarButtonVariant.primary,
            onPressed: onConnect,
          ),
          const SizedBox(width: 6),
          SolunarIconButton(
            icon: device.isFavorite
                ? Icons.star_rounded
                : Icons.star_border_rounded,
            size: 28,
            iconSize: 16,
            active: device.isFavorite,
            tooltip: device.isFavorite ? st('取消收藏') : st('加入收藏'),
            onPressed: () => state.toggleFavorite(device.id, device.name),
          ),
          _DeviceMenuButton(
              device: device,
              state: state,
              onConnect: onConnect,
              onOpenAuth: onOpenAuth),
        ],
      ),
    );
  }
}

class _DeviceMenuButton extends StatelessWidget {
  const _DeviceMenuButton({
    required this.device,
    required this.state,
    required this.onConnect,
    required this.onOpenAuth,
  });

  final PeerDevice device;
  final SolunarAppState state;
  final VoidCallback onConnect;
  final VoidCallback onOpenAuth;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return PopupMenuButton<String>(
      icon: Icon(Icons.more_vert, size: 16, color: c.textTertiary),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 180),
      color: c.bgSurfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: c.borderDefault),
      ),
      onSelected: (v) {
        if (v == 'connect') {
          onConnect();
          return;
        }
        if (v == 'auth') {
          onOpenAuth();
          return;
        }
        if (v == 'forget_pw') {
          state.forgetSavedPassword(device.id, device.name);
          return;
        }
        if (v == 'fav') {
          state.toggleFavorite(device.id, device.name);
          return;
        }
        if (v == 'remove_recent') {
          state.removeRecentDevice(device.id, device.name);
          return;
        }
        if (v == 'file') {
          if (state.isLiveBackend) {
            state.connectToPeer(device.id, mode: 'file');
          } else {
            state.setView(AppView.files);
          }
          return;
        }
        if (v == 'terminal') {
          if (state.isLiveBackend) {
            state.connectToPeer(device.id, mode: 'terminal');
          } else {
            state.setView(AppView.terminal);
          }
          return;
        }
        if (v == 'camera') {
          if (state.isLiveBackend) {
            state.connectToPeer(device.id, mode: 'camera');
          } else {
            state.showToast(st('正在以 camera 模式连接 {id}...', {'id': device.id}));
          }
          return;
        }
        if (v == 'wol') {
          state.sendWakeOnLan(device.id, device.name);
          return;
        }
        state.showToast(st('执行操作：{action} ({id})', {'action': v, 'id': device.id}));
      },
      itemBuilder: (_) {
        Widget label(String text, {bool unimplemented = false}) {
          final translated = st(text);
          if (!unimplemented) return Text(translated);
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(translated),
              const SizedBox(width: 8),
              const SolunarUnimplementedTag(),
            ],
          );
        }

        return [
          PopupMenuItem(value: 'connect', child: label('连接桌面')),
          PopupMenuItem(value: 'auth', child: label('输入密码连接')),
          if (device.hasSavedPassword)
            PopupMenuItem(value: 'forget_pw', child: label('清除已保存密码')),
          PopupMenuItem(
              value: 'fav',
              child: label(device.isFavorite ? '取消收藏' : '加入收藏')),
          if (device.isRecent)
            PopupMenuItem(
              value: 'remove_recent',
              child: Text(
                st('从最近移除'),
                style: TextStyle(color: c.statusDanger),
              ),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(value: 'file', child: label('文件传输')),
          PopupMenuItem(value: 'terminal', child: label('打开远程终端')),
          PopupMenuItem(value: 'camera', child: label('查看摄像头')),
          const PopupMenuDivider(),
          PopupMenuItem(value: 'wol', child: label('网络唤醒 (WoL)')),
        ];
      },
    );
  }
}
