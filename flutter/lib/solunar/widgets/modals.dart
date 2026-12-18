import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import 'common_widgets.dart';
import 'solunar_markdown_view.dart';

Future<void> showConnectModal(
  BuildContext context,
  SolunarAppState state, {
  String initialMode = 'control',
}) {
  return showDialog(
    context: context,
    barrierColor: Colors.black.withOpacity(0.58),
    builder: (ctx) => _ConnectModal(state: state, initialMode: initialMode),
  );
}

Future<void> showAuthModal(
  BuildContext context,
  SolunarAppState state,
  String targetId, {
  String mode = 'control',
}) {
  return showDialog(
    context: context,
    barrierColor: Colors.black.withOpacity(0.58),
    builder: (ctx) => _AuthModal(state: state, targetId: targetId, mode: mode),
  );
}

Future<void> showIncomingModal(BuildContext context, SolunarAppState state) {
  return showDialog(
    context: context,
    barrierColor: Colors.black.withOpacity(0.58),
    builder: (ctx) => _IncomingModal(state: state),
  );
}

Future<void> showSetPasswordModal(BuildContext context, SolunarAppState state) {
  return showDialog(
    context: context,
    barrierColor: Colors.black.withOpacity(0.58),
    builder: (ctx) => _SetPasswordModal(state: state),
  );
}

Future<void> showUpdateModal(BuildContext context, SolunarAppState state) {
  return showDialog(
    context: context,
    barrierColor: Colors.black.withOpacity(0.58),
    builder: (ctx) => _UpdateModal(state: state),
  );
}

class _ModalShell extends StatelessWidget {
  const _ModalShell({
    required this.title,
    required this.subtitle,
    required this.children,
    this.leading,
    this.maxWidth = 452,
  });

  final String title;
  final String subtitle;
  final List<Widget> children;
  final Widget? leading;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Dialog(
      backgroundColor: c.bgSurfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: c.borderDefault),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (leading != null) ...[
                    leading!,
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          st(title),
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          st(subtitle),
                          style: TextStyle(fontSize: 12, color: c.textTertiary),
                        ),
                      ],
                    ),
                  ),
                  SolunarIconButton(
                    icon: Icons.close,
                    size: 26,
                    iconSize: 15,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              ...children,
            ],
          ),
        ),
      ),
    );
  }
}

class _ConnectModal extends StatefulWidget {
  const _ConnectModal({required this.state, this.initialMode = 'control'});
  final SolunarAppState state;
  final String initialMode;

  @override
  State<_ConnectModal> createState() => _ConnectModalState();
}

class _ConnectModalState extends State<_ConnectModal> {
  final _ctrl = TextEditingController();
  late String _mode;

  @override
  void initState() {
    super.initState();
    _mode = widget.initialMode;
  }

  static const _modes = [
    ('control', '控制桌面', Icons.desktop_mac_outlined),
    ('file', '文件传输', Icons.folder_outlined),
    ('terminal', '远程终端', Icons.terminal_rounded),
    ('camera', '查看摄像头', Icons.videocam_outlined),
  ];

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _ctrl.text.trim();
    if (raw.isEmpty) {
      widget.state.showToast(st('请输入远程设备 ID 或局域网 IP'));
      return;
    }
    Navigator.of(context).pop();
    if (widget.state.isLiveBackend) {
      showAuthModal(context, widget.state, raw, mode: _mode);
      return;
    }
    if (_mode == 'file') {
      widget.state.setView(AppView.files);
      widget.state.showToast(st('已打开 {id} 文件传输', {'id': raw}));
    } else if (_mode == 'terminal') {
      widget.state.setView(AppView.terminal);
      widget.state.showToast(st('已连接 {id} 远程终端', {'id': raw}));
    } else if (_mode == 'camera') {
      widget.state.showToast(
          st('正在以 {mode} 模式连接 {id}...', {'mode': _mode, 'id': raw}));
    } else {
      showAuthModal(context, widget.state, raw, mode: _mode);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return _ModalShell(
      title: st('连接到远程设备'),
      subtitle: st('输入 9 位 Solunar ID 或局域网 IP 地址，或点击下方常用设备'),
      children: [
        TextField(
          controller: _ctrl,
          autofocus: true,
          onSubmitted: (_) => _submit(),
          style: TextStyle(
            fontFamily: SolunarTheme.monoFont,
            fontSize: 16,
            color: c.textPrimary,
          ),
          decoration: InputDecoration(
            hintText: st('例如：719 304 821 或 192.168.1.24'),
            hintStyle: TextStyle(fontSize: 13.5, color: c.textTertiary),
            filled: true,
            fillColor: c.bgInput,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide(color: c.borderDefault),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide(color: c.accentPrimary, width: 1.5),
            ),
          ),
        ),
        if (widget.state.devices.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(st('快速填入'),
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
              for (final peer in widget.state.devices.take(3))
                ActionChip(
                  label: Text(peer.name,
                      style:
                          TextStyle(fontSize: 11.5, color: c.textSecondary)),
                  backgroundColor: c.bgInput,
                  side: BorderSide(color: c.borderSubtle),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(99)),
                  onPressed: () => setState(() => _ctrl.text = peer.id),
                ),
            ],
          ),
        ],
        const SizedBox(height: 14),
        Text(st('连接方式'), style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(height: 8),
        GridView.count(
          shrinkWrap: true,
          crossAxisCount: 2,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
          childAspectRatio: 2.6,
          children: _modes.map((m) {
            final active = _mode == m.$1;
            const unimpl = false;
            return MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => setState(() => _mode = m.$1),
                child: Opacity(
                  opacity: unimpl ? 0.55 : 1.0,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 130),
                    decoration: BoxDecoration(
                      color: active ? c.accentPrimarySoft : c.bgInput,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: active ? c.borderAccent : c.borderSubtle,
                      ),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(m.$3,
                            size: 16,
                            color:
                                active ? c.accentPrimary : c.textSecondary),
                        const SizedBox(height: 4),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              st(m.$2),
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: active
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: active
                                    ? c.accentPrimary
                                    : c.textSecondary,
                              ),
                            ),
                            if (unimpl) ...[
                              const SizedBox(width: 4),
                              const SolunarUnimplementedTag(),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 18),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            SolunarButton(
              label: st('取消'),
              small: true,
              variant: SolunarButtonVariant.ghost,
              onPressed: () => Navigator.of(context).pop(),
            ),
            const SizedBox(width: 8),
            SolunarButton(
              label: st('发起连接'),
              small: true,
              variant: SolunarButtonVariant.primary,
              onPressed: _submit,
            ),
          ],
        ),
      ],
    );
  }
}

class _AuthModal extends StatefulWidget {
  const _AuthModal({
    required this.state,
    required this.targetId,
    this.mode = 'control',
  });
  final SolunarAppState state;
  final String targetId;
  final String mode;

  @override
  State<_AuthModal> createState() => _AuthModalState();
}

class _AuthModalState extends State<_AuthModal> {
  final _pwCtrl = TextEditingController();
  bool _obscure = true;
  bool _remember = true;
  bool _hasSavedPw = false;

  @override
  void initState() {
    super.initState();
    widget.state.hasSavedPassword(widget.targetId).then((has) {
      if (mounted && has != _hasSavedPw) {
        setState(() => _hasSavedPw = has);
      }
    });
  }

  @override
  void dispose() {
    _pwCtrl.dispose();
    super.dispose();
  }

  void _connectNow({bool emptyPassword = false}) {
    final pw = emptyPassword ? '' : _pwCtrl.text;
    final remember = _remember;
    Navigator.of(context).pop();
    widget.state.connectToPeer(
      widget.targetId,
      password: pw,
      rememberPassword: remember,
      mode: widget.mode,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return _ModalShell(
      title: st('身份验证'),
      subtitle: st('目标设备：{id} · E2E 加密通道', {'id': widget.targetId}),
      children: [
        TextField(
          controller: _pwCtrl,
          autofocus: true,
          obscureText: _obscure,
          onSubmitted: (_) => _connectNow(),
          style: TextStyle(fontFamily: SolunarTheme.monoFont, fontSize: 14, color: c.textPrimary),
          decoration: InputDecoration(
            hintText: st('输入一次性密码或固定密码'),
            filled: true,
            fillColor: c.bgInput,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            suffixIcon: IconButton(
              icon: Icon(
                _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                size: 16,
                color: c.textSecondary,
              ),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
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
        if (_hasSavedPw) ...[
          const SizedBox(height: 8),
          Text(
            st('此设备已记住密码，留空点击「立即连接」将使用已保存密码，或输入新密码覆盖'),
            style: TextStyle(fontSize: 11.5, color: c.accentPrimary),
          ),
        ],
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Checkbox(
                  value: _remember,
                  activeColor: c.accentPrimary,
                  onChanged: (v) => setState(() => _remember = v ?? true),
                ),
                Text(st('记住此设备密码'), style: TextStyle(fontSize: 12, color: c.textSecondary)),
              ],
            ),
            TextButton(
              onPressed: () => _connectNow(emptyPassword: true),
              child: Text(st('免密直接连接'),
                  style: TextStyle(fontSize: 12, color: c.accentPrimary)),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            SolunarButton(
              label: st('取消'),
              small: true,
              variant: SolunarButtonVariant.ghost,
              onPressed: () => Navigator.of(context).pop(),
            ),
            const SizedBox(width: 8),
            SolunarButton(
              label: st('立即连接'),
              small: true,
              variant: SolunarButtonVariant.primary,
              onPressed: () => _connectNow(),
            ),
          ],
        ),
      ],
    );
  }
}

class _IncomingModal extends StatefulWidget {
  const _IncomingModal({required this.state});
  final SolunarAppState state;

  @override
  State<_IncomingModal> createState() => _IncomingModalState();
}

class _IncomingModalState extends State<_IncomingModal> {
  final Map<String, bool> _perms = {
    '键盘与鼠标': true,
    '剪贴板同步': true,
    '远程音频': true,
    '文件传输': false,
    '远程终端': false,
    '远程重启': false,
  };

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return _ModalShell(
      title: '收到远程连接请求',
      subtitle: '请求控制你的桌面 · 请核对来访设备与权限',
      leading: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: c.statusOnlineSoft,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(Icons.sensors_rounded, size: 18, color: c.statusOnline),
      ),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          decoration: BoxDecoration(
            color: c.bgInput,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: c.borderSubtle),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text("Kyle's MacBook Pro 16",
                      style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary)),
                  const SizedBox(height: 2),
                  Text(st('ID 604 118 920 · 192.168.1.18 (局域网直连)'),
                      style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 11.5,
                          color: c.textTertiary)),
                ],
              ),
              const PillTag(label: 'macOS'),
            ],
          ),
        ),
        const SizedBox(height: 12),
        GridView.count(
          shrinkWrap: true,
          crossAxisCount: 2,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
          childAspectRatio: 4.5,
          children: _perms.entries.map((e) {
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 11),
              decoration: BoxDecoration(
                color: c.bgInput,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(st(e.key), style: TextStyle(fontSize: 12, color: c.textPrimary)),
                  SolunarSwitch(
                    value: e.value,
                    onChanged: (v) => setState(() => _perms[e.key] = v),
                  ),
                ],
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 16),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            SolunarButton(
              label: '拒绝',
              small: true,
              variant: SolunarButtonVariant.danger,
              onPressed: () => Navigator.of(context).pop(),
            ),
            const SizedBox(width: 8),
            SolunarButton(
              label: '允许',
              small: true,
              onPressed: () {
                Navigator.of(context).pop();
                widget.state.showToast(st('已允许普通权限连接'));
              },
            ),
            const SizedBox(width: 8),
            SolunarButton(
              label: '允许并提权',
              small: true,
              variant: SolunarButtonVariant.primary,
              onPressed: () {
                Navigator.of(context).pop();
                widget.state.showToast(st('已允许连接并授予管理员权限'));
              },
            ),
          ],
        ),
      ],
    );
  }
}

class _SetPasswordModal extends StatefulWidget {
  const _SetPasswordModal({required this.state});
  final SolunarAppState state;

  @override
  State<_SetPasswordModal> createState() => _SetPasswordModalState();
}

class _SetPasswordModalState extends State<_SetPasswordModal> {
  final _pwCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  String? _errorText;
  bool _saving = false;

  @override
  void dispose() {
    _pwCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final pw = _pwCtrl.text;
    final confirm = _confirmCtrl.text;
    if (pw.length < 6) {
      setState(() => _errorText = st('固定密码长度至少为 6 位'));
      return;
    }
    if (pw != confirm) {
      setState(() => _errorText = st('两次输入的密码不一致'));
      return;
    }
    setState(() {
      _errorText = null;
      _saving = true;
    });
    final ok = await widget.state.savePermanentPassword(pw);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
    } else {
      setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return _ModalShell(
      title: st('设置固定访问密码'),
      subtitle: st('用于无人值守设备或常用主机免确认直连'),
      children: [
        TextField(
          controller: _pwCtrl,
          obscureText: true,
          style: TextStyle(fontSize: 13, color: c.textPrimary),
          decoration: InputDecoration(
            hintText: st('输入新固定密码（至少 6 位）'),
            hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
            filled: true,
            fillColor: c.bgInput,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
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
        const SizedBox(height: 10),
        TextField(
          controller: _confirmCtrl,
          obscureText: true,
          onSubmitted: (_) => _submit(),
          style: TextStyle(fontSize: 13, color: c.textPrimary),
          decoration: InputDecoration(
            hintText: st('再次确认密码'),
            hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
            filled: true,
            fillColor: c.bgInput,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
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
        if (_errorText != null) ...[
          const SizedBox(height: 8),
          Text(
            _errorText!,
            style: TextStyle(fontSize: 12, color: c.statusDanger),
          ),
        ],
        const SizedBox(height: 16),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            SolunarButton(
              label: st('取消'),
              small: true,
              variant: SolunarButtonVariant.ghost,
              onPressed: () => Navigator.of(context).pop(),
            ),
            const SizedBox(width: 8),
            SolunarButton(
              label: _saving ? st('保存中...') : st('保存密码'),
              small: true,
              variant: SolunarButtonVariant.primary,
              onPressed: _saving ? () {} : _submit,
            ),
          ],
        ),
      ],
    );
  }
}

class _UpdateModal extends StatelessWidget {
  const _UpdateModal({required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final info = state.availableUpdate;
        if (info == null) {
          return const SizedBox.shrink();
        }
        return _ModalShell(
          title: st('发现 SolunarDesk 新版本'),
          subtitle: 'v${SolunarAppState.appVersion}  →  ${info.tagName}',
          maxWidth: 540,
          children: [
            Container(
              constraints: const BoxConstraints(maxHeight: 300),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: c.bgInput,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: c.borderSubtle),
              ),
              child: SingleChildScrollView(
                child: SolunarMarkdownView(
                  data: info.notes,
                  onOpenUrl: (url) => state.backend.openExternalUrl(url),
                ),
              ),
            ),
            if (state.downloadingUpdate || state.updateDownloadStatus.isNotEmpty) ...[
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: state.downloadingUpdate
                      ? (state.updateDownloadProgress > 0
                          ? state.updateDownloadProgress
                          : null)
                      : 1.0,
                  minHeight: 6,
                  backgroundColor: c.bgInput,
                  valueColor: AlwaysStoppedAnimation<Color>(c.accentPrimary),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                state.updateDownloadStatus,
                style: TextStyle(
                  fontFamily: SolunarTheme.monoFont,
                  fontSize: 11.5,
                  color: c.textTertiary,
                ),
              ),
            ],
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                SolunarButton(
                  label: st('暂不提醒'),
                  small: true,
                  variant: SolunarButtonVariant.ghost,
                  onPressed: () {
                    state.dismissUpdatePill();
                    Navigator.of(context).pop();
                  },
                ),
                const SizedBox(width: 8),
                if (info.hasDirectDownload) ...[
                  SolunarButton(
                    label: st('GitHub 页面'),
                    icon: Icons.open_in_new_rounded,
                    small: true,
                    variant: SolunarButtonVariant.ghost,
                    onPressed: () {
                      state.openUpdateRelease();
                    },
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: state.downloadingUpdate ? st('下载中...') : st('一键下载更新'),
                    icon: Icons.download_rounded,
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: state.downloadingUpdate
                        ? () {}
                        : () async {
                            final ok = await state.startInAppUpdate();
                            if (ok && context.mounted) {
                              Navigator.of(context).pop();
                            }
                          },
                  ),
                ] else
                  SolunarButton(
                    label: st('前往 GitHub 下载'),
                    icon: Icons.open_in_new_rounded,
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: () {
                      state.openUpdateRelease();
                      Navigator.of(context).pop();
                    },
                  ),
              ],
            ),
          ],
        );
      },
    );
  }
}
