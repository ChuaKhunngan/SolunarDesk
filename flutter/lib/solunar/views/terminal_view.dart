import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';

class TerminalView extends StatefulWidget {
  const TerminalView({super.key, required this.state});
  final SolunarAppState state;

  @override
  State<TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<TerminalView> {
  final _cmdCtrl = TextEditingController();

  void _submit(String cmd) {
    widget.state.runTerminalCommand(cmd);
    _cmdCtrl.clear();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final s = widget.state;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(st('远程终端 · Ubuntu 生产网关'),
                          style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary)),
                      const SizedBox(width: 10),
                      const PillTag(label: '● 已连接 · 26ms', online: true),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(st('目标 ID：891 440 219 · 无需开启 SSH，直接通过端到端加密通道交互 Shell'),
                      style: TextStyle(fontSize: 12, color: c.textTertiary)),
                ],
              ),
              Row(
                children: [
                  SolunarButton(
                    label: '文件传输',
                    small: true,
                    onPressed: () => s.setView(AppView.files),
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: '切回远程桌面',
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: () => s.setView(AppView.remote),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF090C12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.borderDefault),
              ),
              child: Column(
                children: [
                  // Multi-tab bar
                  Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: const BoxDecoration(
                      color: Color(0xFF10141F),
                      borderRadius:
                          BorderRadius.vertical(top: Radius.circular(11)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: s.terminalTabs.length + 1,
                            separatorBuilder: (_, __) =>
                                const SizedBox(width: 4),
                            itemBuilder: (_, idx) {
                              if (idx == s.terminalTabs.length) {
                                return Center(
                                  child: IconButton(
                                    icon: const Icon(Icons.add,
                                        size: 16, color: Color(0xFF8C96AC)),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                        minWidth: 26, minHeight: 26),
                                    onPressed: s.addTerminalTab,
                                  ),
                                );
                              }
                              final active = idx == s.activeTerminalTab;
                              return Center(
                                child: GestureDetector(
                                  onTap: () {
                                    s.activeTerminalTab = idx;
                                    s.showToast(st('已切换终端标签：{tab}',
                                        {'tab': s.terminalTabs[idx]}));
                                  },
                                  child: Container(
                                    height: 26,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: active
                                          ? const Color(0xFF1A2133)
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Center(
                                      child: Text(
                                        s.terminalTabs[idx],
                                        style: TextStyle(
                                          fontFamily: SolunarTheme.monoFont,
                                          fontSize: 11.5,
                                          color: active
                                              ? const Color(0xFFEEF1F8)
                                              : const Color(0xFF8C96AC),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                        TextButton(
                          onPressed: () => s.runTerminalCommand('clear'),
                          child: Text(st('清屏'),
                              style: const TextStyle(
                                  fontSize: 11.5, color: Color(0xFF8C96AC))),
                        ),
                      ],
                    ),
                  ),
                  // Quick commands
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    color: const Color(0xFF0C1019),
                    child: Row(
                      children: [
                        Text(st('快捷指令'),
                            style: const TextStyle(
                                fontSize: 11, color: Color(0xFF616B82))),
                        const SizedBox(width: 8),
                        for (final cmd in [
                          'uptime',
                          'df -h',
                          'free -h',
                          'systemctl status rustdesk-hbbs',
                          'ls',
                          'clear',
                        ])
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                onTap: () => _submit(cmd),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 9, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: const Color(0x1A7C8CFF),
                                    borderRadius: BorderRadius.circular(99),
                                    border: Border.all(
                                        color: const Color(0x337C8CFF)),
                                  ),
                                  child: Text(
                                    cmd == 'systemctl status rustdesk-hbbs'
                                        ? st('hbbs 状态')
                                        : cmd,
                                    style: TextStyle(
                                      fontFamily: SolunarTheme.monoFont,
                                      fontSize: 11,
                                      color: Color(0xFFAEB8FF),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  // Output lines
                  Expanded(
                    child: ListView.builder(
                      padding: const EdgeInsets.all(16),
                      itemCount: s.terminalLines.length,
                      itemBuilder: (_, idx) => Text(
                        s.terminalLines[idx],
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12.5,
                          height: 1.7,
                          color: Color(0xFFD5DDF0),
                        ),
                      ),
                    ),
                  ),
                  // Input line
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0C1018),
                      border: Border(
                          top: BorderSide(
                              color: Colors.white.withOpacity(0.06))),
                      borderRadius:
                          const BorderRadius.vertical(bottom: Radius.circular(11)),
                    ),
                    child: Row(
                      children: [
                        Text(
                          'kyle@ubuntu-gateway:~\$ ',
                          style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 12.5,
                            color: const Color(0xFF34D399),
                          ),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _cmdCtrl,
                            onSubmitted: _submit,
                            style: TextStyle(
                              fontFamily: SolunarTheme.monoFont,
                              fontSize: 12.5,
                              color: Color(0xFFEEF1F8),
                            ),
                            decoration: InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              hintText: st('输入命令并回车（uptime / df -h / free -h / ls / clear）...'),
                              hintStyle: const TextStyle(
                                  fontSize: 12, color: Color(0xFF525C72)),
                            ),
                          ),
                        ),
                      ],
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
