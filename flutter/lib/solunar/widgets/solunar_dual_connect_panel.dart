import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../services/solunar_ssh_service.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import 'common_widgets.dart';

/// Connection transport mode inside the Terminal and File Transfer tabs.
enum SolunarToolTransport { solunar, ssh }

/// Shared dual-mode connection panel rendered when a Terminal or File Transfer
/// tab is opened directly from the sidebar before a session is connected.
class SolunarDualConnectPanel extends StatefulWidget {
  const SolunarDualConnectPanel({
    super.key,
    required this.state,
    required this.transport,
    required this.onTransportChanged,
    required this.title,
    required this.subtitle,
    required this.solunarMode,
    required this.sshConnecting,
    this.sshError,
    required this.onConnectSsh,
    this.initialHost = '',
    this.initialPort = 22,
    this.initialUser = '',
    this.initialKeyPath = '',
  });

  final SolunarAppState state;
  final SolunarToolTransport transport;
  final ValueChanged<SolunarToolTransport> onTransportChanged;
  final String title;
  final String subtitle;

  /// `'terminal'` or `'file'`
  final String solunarMode;
  final bool sshConnecting;
  final String? sshError;
  final Future<void> Function(SshConnectionProfile profile) onConnectSsh;
  final String initialHost;
  final int initialPort;
  final String initialUser;
  final String initialKeyPath;

  @override
  State<SolunarDualConnectPanel> createState() =>
      _SolunarDualConnectPanelState();
}

class _SolunarDualConnectPanelState extends State<SolunarDualConnectPanel> {
  // Solunar fields
  final _peerIdCtrl = TextEditingController();
  final _peerPwCtrl = TextEditingController();
  bool _obscurePeerPw = true;

  // Target SSH fields
  final _aliasCtrl = TextEditingController();
  late final TextEditingController _hostCtrl =
      TextEditingController(text: widget.initialHost);
  late final TextEditingController _portCtrl =
      TextEditingController(text: widget.initialPort.toString());
  late final TextEditingController _userCtrl =
      TextEditingController(text: widget.initialUser);
  final _sshPwCtrl = TextEditingController();
  late final TextEditingController _keyPathCtrl =
      TextEditingController(text: widget.initialKeyPath);
  final _passphraseCtrl = TextEditingController();
  bool _useKeyAuth = false;
  bool _obscureSshPw = true;
  bool _rememberPassword = false;
  List<String> _detectedKeys = const [];

  // Optional ProxyJump / Bastion fields
  bool _useJumpHost = false;
  final _jumpHostCtrl = TextEditingController();
  final _jumpPortCtrl = TextEditingController(text: '22');
  final _jumpUserCtrl = TextEditingController();
  final _jumpPwCtrl = TextEditingController();
  final _jumpKeyPathCtrl = TextEditingController();
  final _jumpPassphraseCtrl = TextEditingController();
  bool _jumpUseKeyAuth = false;

  // Optional SOCKS5 / HTTP Proxy fields
  bool _useProxy = false;
  SshProxyType _proxyType = SshProxyType.socks5;
  final _proxyHostCtrl = TextEditingController(text: '127.0.0.1');
  final _proxyPortCtrl = TextEditingController(text: '7890');
  final _proxyUserCtrl = TextEditingController();
  final _proxyPwCtrl = TextEditingController();

  final _hostListScrollCtrl = ScrollController();
  final _sshFormScrollCtrl = ScrollController();

  List<SshConfigHostEntry> _sshConfigHosts = const [];
  List<SshConnectionProfile> _savedHosts = const [];

  @override
  void initState() {
    super.initState();
    _useKeyAuth = widget.initialKeyPath.isNotEmpty;
    _reloadHostLibrary();
  }

  Future<void> _reloadHostLibrary() async {
    final configHosts = await loadSshConfigHosts();
    final savedHosts = await SolunarSshHostStore.loadSavedHosts();
    final detectedKeys = await SolunarSshHostStore.detectDefaultPrivateKeys();
    if (!mounted) return;
    setState(() {
      _sshConfigHosts = configHosts;
      _savedHosts = savedHosts;
      _detectedKeys = detectedKeys;
    });
  }

  @override
  void dispose() {
    _peerIdCtrl.dispose();
    _peerPwCtrl.dispose();
    _aliasCtrl.dispose();
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _sshPwCtrl.dispose();
    _keyPathCtrl.dispose();
    _passphraseCtrl.dispose();
    _jumpHostCtrl.dispose();
    _jumpPortCtrl.dispose();
    _jumpUserCtrl.dispose();
    _jumpPwCtrl.dispose();
    _jumpKeyPathCtrl.dispose();
    _jumpPassphraseCtrl.dispose();
    _proxyHostCtrl.dispose();
    _proxyPortCtrl.dispose();
    _proxyUserCtrl.dispose();
    _proxyPwCtrl.dispose();
    _hostListScrollCtrl.dispose();
    _sshFormScrollCtrl.dispose();
    super.dispose();
  }

  void _connectSolunar() {
    final id = _peerIdCtrl.text.trim();
    if (id.isEmpty) {
      widget.state.showToast(st('请输入远程设备 ID 或局域网 IP'));
      return;
    }
    widget.state.connectToPeer(
      id,
      password: _peerPwCtrl.text,
      mode: widget.solunarMode,
    );
  }

  SshConnectionProfile? _buildProfile({
    bool requireJump = true,
    bool requireProxy = true,
  }) {
    final host = _hostCtrl.text.trim();
    final user = _userCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim()) ?? 22;
    if (host.isEmpty) {
      widget.state.showToast(st('请输入 SSH 主机地址'));
      return null;
    }
    if (user.isEmpty) {
      widget.state.showToast(st('请输入 SSH 用户名'));
      return null;
    }

    SshConnectionProfile? jump;
    if (_useJumpHost) {
      final jHost = _jumpHostCtrl.text.trim();
      final jUser = _jumpUserCtrl.text.trim();
      final jPort = int.tryParse(_jumpPortCtrl.text.trim()) ?? 22;
      if (requireJump && (jHost.isEmpty || jUser.isEmpty)) {
        widget.state.showToast(st('请完整填写跳板机地址与用户名'));
        return null;
      }
      if (jHost.isNotEmpty) {
        jump = SshConnectionProfile(
          host: jHost,
          port: jPort,
          username: jUser,
          password: _jumpUseKeyAuth ? '' : _jumpPwCtrl.text,
          privateKeyPath: _jumpUseKeyAuth ? _jumpKeyPathCtrl.text.trim() : '',
          passphrase: _jumpUseKeyAuth ? _jumpPassphraseCtrl.text : '',
        );
      }
    }

    SshProxyConfig? proxy;
    if (_useProxy) {
      final pHost = _proxyHostCtrl.text.trim();
      final pPort = int.tryParse(_proxyPortCtrl.text.trim()) ?? 0;
      if (requireProxy && (pHost.isEmpty || pPort <= 0 || pPort > 65535)) {
        widget.state.showToast(st('请完整填写有效的代理地址与端口'));
        return null;
      }
      if (pHost.isNotEmpty && pPort > 0 && pPort <= 65535) {
        proxy = SshProxyConfig(
          type: _proxyType,
          host: pHost,
          port: pPort,
          username: _proxyUserCtrl.text.trim(),
          password: _proxyPwCtrl.text,
        );
      }
    }

    return SshConnectionProfile(
      alias: _aliasCtrl.text.trim().isNotEmpty ? _aliasCtrl.text.trim() : host,
      host: host,
      port: port,
      username: user,
      password: _useKeyAuth ? '' : _sshPwCtrl.text,
      privateKeyPath: _useKeyAuth ? _keyPathCtrl.text.trim() : '',
      passphrase: _useKeyAuth ? _passphraseCtrl.text : '',
      jumpHost: jump,
      proxy: proxy,
    );
  }

  void _connectSsh() {
    final profile = _buildProfile();
    if (profile == null) return;
    widget.onConnectSsh(profile);
  }

  Future<void> _saveCurrentHost() async {
    final profile = _buildProfile(requireJump: false, requireProxy: false);
    if (profile == null) return;
    await SolunarSshHostStore.saveHost(
      profile,
      rememberPassword: _rememberPassword,
    );
    await _reloadHostLibrary();
    widget.state.showToast(
      _rememberPassword
          ? st('已保存主机（含密码，权限 600）')
          : st('已保存主机元数据（不含密码）'),
    );
  }

  Future<void> _deleteSavedHost(SshConnectionProfile profile) async {
    await SolunarSshHostStore.removeHost(profile);
    await _reloadHostLibrary();
  }

  Future<void> _pickPrivateKey({bool forJump = false}) async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: forJump ? st('选择跳板机 SSH 私钥') : st('选择 SSH 私钥文件'),
    );
    final path = result?.files.single.path;
    if (path != null && path.isNotEmpty) {
      setState(() {
        if (forJump) {
          _jumpKeyPathCtrl.text = path;
        } else {
          _keyPathCtrl.text = path;
        }
      });
    }
  }

  void _applyConfigHost(SshConfigHostEntry entry) {
    setState(() {
      _aliasCtrl.text = entry.alias;
      _hostCtrl.text = entry.hostName;
      _portCtrl.text = entry.port.toString();
      if (entry.user.isNotEmpty) _userCtrl.text = entry.user;
      if (entry.identityFile.isNotEmpty) {
        _useKeyAuth = true;
        _keyPathCtrl.text = entry.identityFile;
      }
      if (entry.proxyJump.isNotEmpty) {
        _useJumpHost = true;
        final pj = entry.proxyJump.split(',').first.trim();
        SshConfigHostEntry? matched;
        for (final h in _sshConfigHosts) {
          if (h.alias == pj) {
            matched = h;
            break;
          }
        }
        if (matched != null) {
          _jumpHostCtrl.text = matched.hostName;
          _jumpPortCtrl.text = matched.port.toString();
          _jumpUserCtrl.text = matched.user;
          if (matched.identityFile.isNotEmpty) {
            _jumpUseKeyAuth = true;
            _jumpKeyPathCtrl.text = matched.identityFile;
          }
        } else {
          // Parse user@host:port syntax
          final atIdx = pj.indexOf('@');
          if (atIdx > 0) {
            _jumpUserCtrl.text = pj.substring(0, atIdx);
            final rest = pj.substring(atIdx + 1);
            final colonIdx = rest.lastIndexOf(':');
            if (colonIdx > 0) {
              _jumpHostCtrl.text = rest.substring(0, colonIdx);
              _jumpPortCtrl.text = rest.substring(colonIdx + 1);
            } else {
              _jumpHostCtrl.text = rest;
              _jumpPortCtrl.text = '22';
            }
          } else {
            _jumpHostCtrl.text = pj;
          }
        }
      } else {
        _useJumpHost = false;
      }
      if (entry.parsedProxy != null && entry.parsedProxy!.isValid) {
        _useProxy = true;
        _proxyType = entry.parsedProxy!.type;
        _proxyHostCtrl.text = entry.parsedProxy!.host;
        _proxyPortCtrl.text = entry.parsedProxy!.port.toString();
        _proxyUserCtrl.text = entry.parsedProxy!.username;
        _proxyPwCtrl.text = entry.parsedProxy!.password;
      } else {
        _useProxy = false;
      }
    });
  }

  void _applySavedHost(SshConnectionProfile p) {
    setState(() {
      _aliasCtrl.text = p.alias;
      _hostCtrl.text = p.host;
      _portCtrl.text = p.port.toString();
      _userCtrl.text = p.username;
      _useKeyAuth = p.privateKeyPath.isNotEmpty;
      _keyPathCtrl.text = p.privateKeyPath;
      _sshPwCtrl.text = p.password;
      _passphraseCtrl.text = p.passphrase;
      _rememberPassword = p.password.isNotEmpty ||
          p.passphrase.isNotEmpty ||
          (p.jumpHost?.password.isNotEmpty ?? false) ||
          (p.jumpHost?.passphrase.isNotEmpty ?? false) ||
          (p.proxy?.password.isNotEmpty ?? false);
      if (p.jumpHost != null) {
        _useJumpHost = true;
        _jumpHostCtrl.text = p.jumpHost!.host;
        _jumpPortCtrl.text = p.jumpHost!.port.toString();
        _jumpUserCtrl.text = p.jumpHost!.username;
        _jumpUseKeyAuth = p.jumpHost!.privateKeyPath.isNotEmpty;
        _jumpKeyPathCtrl.text = p.jumpHost!.privateKeyPath;
        _jumpPwCtrl.text = p.jumpHost!.password;
        _jumpPassphraseCtrl.text = p.jumpHost!.passphrase;
      } else {
        _useJumpHost = false;
        _jumpPwCtrl.clear();
        _jumpPassphraseCtrl.clear();
      }
      if (p.proxy != null && p.proxy!.isValid) {
        _useProxy = true;
        _proxyType = p.proxy!.type;
        _proxyHostCtrl.text = p.proxy!.host;
        _proxyPortCtrl.text = p.proxy!.port.toString();
        _proxyUserCtrl.text = p.proxy!.username;
        _proxyPwCtrl.text = p.proxy!.password;
      } else {
        _useProxy = false;
        _proxyUserCtrl.clear();
        _proxyPwCtrl.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final isSsh = widget.transport == SolunarToolTransport.ssh;

    return LayoutBuilder(
      builder: (context, constraints) {
        // Unified fixed dimensions for BOTH Solunar and SSH login views so
        // switching between tabs produces zero layout jump and no outer scroll.
        final availH = (constraints.maxHeight - 32).clamp(360.0, 560.0);
        final availW = (constraints.maxWidth - 36).clamp(480.0, 820.0);
        final cardW = availW;
        final cardH = availH;

        return Center(
          child: Container(
            width: cardW,
            height: cardH,
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
            decoration: BoxDecoration(
              color: c.bgSurface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: c.borderDefault),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Header
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: c.accentPrimarySoft,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Icon(
                        widget.solunarMode == 'terminal'
                            ? Icons.terminal_rounded
                            : Icons.folder_outlined,
                        size: 17,
                        color: c.accentPrimary,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          Text(
                            widget.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // Segmented Transport Switcher
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: c.bgInput,
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: c.borderSubtle),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: _ModeSegment(
                          label: st('Solunar 远程'),
                          icon: Icons.hub_outlined,
                          active: !isSsh,
                          onTap: () => widget
                              .onTransportChanged(SolunarToolTransport.solunar),
                        ),
                      ),
                      Expanded(
                        child: _ModeSegment(
                          label: widget.solunarMode == 'terminal'
                              ? st('SSH 直连 / 跳板')
                              : st('SFTP (SSH)'),
                          icon: Icons.vpn_key_outlined,
                          active: isSsh,
                          onTap: () => widget
                              .onTransportChanged(SolunarToolTransport.ssh),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                // Unified symmetric two-column body for both tabs
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: 268,
                        child: isSsh
                            ? _buildHostLibrary(c)
                            : _buildSolunarDeviceList(c),
                      ),
                      Container(
                        width: 1,
                        margin: const EdgeInsets.symmetric(horizontal: 18),
                        color: c.borderSubtle,
                      ),
                      Expanded(
                        child: isSsh
                            ? _buildSshFormBody(c)
                            : _buildSolunarForm(c),
                      ),
                    ],
                  ),
                ),
                if (isSsh &&
                    widget.sshError != null &&
                    widget.sshError!.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: c.statusDanger.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: c.statusDanger.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Text(
                      widget.sshError!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.statusDanger,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                // Unified pinned footer action bar
                Container(
                  padding: const EdgeInsets.only(top: 10),
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(color: c.borderSubtle),
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      if (isSsh)
                        SolunarButton(
                          label: st('保存主机'),
                          icon: Icons.bookmark_border_rounded,
                          small: true,
                          variant: SolunarButtonVariant.ghost,
                          onPressed: _saveCurrentHost,
                        )
                      else
                        Text(
                          st('从左侧选择已连接过的主机可一键填入'),
                          style: TextStyle(
                            fontSize: 11.5,
                            color: c.textTertiary,
                          ),
                        ),
                      if (isSsh)
                        SolunarButton(
                          label: widget.sshConnecting
                              ? st('连接中...')
                              : (widget.solunarMode == 'terminal'
                                  ? st('连接 SSH')
                                  : st('连接 SFTP')),
                          icon: widget.sshConnecting
                              ? null
                              : Icons.login_rounded,
                          variant: SolunarButtonVariant.primary,
                          onPressed:
                              widget.sshConnecting ? () {} : _connectSsh,
                        )
                      else
                        SolunarButton(
                          label: st('发起连接'),
                          icon: Icons.arrow_forward_rounded,
                          variant: SolunarButtonVariant.primary,
                          onPressed: _connectSolunar,
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSolunarDeviceList(SolunarColors c) {
    final devices = widget.state.devices;
    if (devices.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.devices_rounded,
                size: 28,
                color: c.textTertiary.withValues(alpha: 0.6),
              ),
              const SizedBox(height: 8),
              Text(
                st('暂无历史连接设备'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                st('在右侧输入目标 ID 或 IP 发起连接后将自动记录'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: c.textTertiary,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final selectedId = _peerIdCtrl.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              _FieldLabel(text: st('已连接过的主机')),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: c.bgInput,
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(color: c.borderSubtle),
                ),
                child: Text(
                  '${devices.length}',
                  style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 10,
                    color: c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.only(right: 4),
            itemCount: devices.length,
            itemBuilder: (_, idx) {
              final peer = devices[idx];
              final isSelected = selectedId == peer.id;
              return _HostLibraryTile(
                title: peer.name,
                subtitle: peer.id,
                icon: Icons.desktop_windows_rounded,
                selected: isSelected,
                onlineDot: peer.online,
                onTap: () => setState(() => _peerIdCtrl.text = peer.id),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildHostLibrary(SolunarColors c) {
    final currentHost = _hostCtrl.text.trim();
    final currentUser = _userCtrl.text.trim();
    final items = <Widget>[];
    if (_savedHosts.isNotEmpty) {
      items.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              _FieldLabel(text: st('已保存主机')),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: c.bgInput,
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(color: c.borderSubtle),
                ),
                child: Text(
                  '${_savedHosts.length}',
                  style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 10,
                    color: c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      for (final h in _savedHosts) {
        final badge = h.jumpHost != null
            ? 'via ${h.jumpHost!.host}'
            : (h.proxy != null && h.proxy!.isValid ? h.proxy!.badgeLabel : null);
        final icon = h.jumpHost != null
            ? Icons.alt_route_rounded
            : (h.proxy != null && h.proxy!.isValid
                ? Icons.vpn_lock_rounded
                : Icons.dns_outlined);
        items.add(
          _HostLibraryTile(
            title: h.alias.isNotEmpty ? h.alias : h.host,
            subtitle: h.displayLabel,
            badge: badge,
            icon: icon,
            selected: currentHost == h.host && currentUser == h.username,
            onTap: () => _applySavedHost(h),
            onDelete: () => _deleteSavedHost(h),
          ),
        );
      }
      items.add(const SizedBox(height: 10));
    }
    if (_sshConfigHosts.isNotEmpty) {
      items.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              const _FieldLabel(text: '~/.ssh/config'),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: c.bgInput,
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(color: c.borderSubtle),
                ),
                child: Text(
                  '${_sshConfigHosts.length}',
                  style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 10,
                    color: c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      for (final h in _sshConfigHosts) {
        final badge = h.proxyJump.isNotEmpty
            ? 'via ${h.proxyJump}'
            : h.parsedProxy?.badgeLabel;
        final icon = h.proxyJump.isNotEmpty
            ? Icons.alt_route_rounded
            : (h.parsedProxy != null
                ? Icons.vpn_lock_rounded
                : Icons.terminal_rounded);
        items.add(
          _HostLibraryTile(
            title: h.alias,
            subtitle: '${h.user.isNotEmpty ? '${h.user}@' : ''}${h.hostName}',
            badge: badge,
            icon: icon,
            selected: currentHost == h.hostName &&
                (h.user.isEmpty || currentUser == h.user),
            onTap: () => _applyConfigHost(h),
          ),
        );
      }
    }

    if (items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.dns_outlined,
                size: 28,
                color: c.textTertiary.withValues(alpha: 0.6),
              ),
              const SizedBox(height: 8),
              Text(
                st('暂无已保存的 SSH 主机'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                st('填写右侧信息后点击「保存主机」即可快速复用'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: c.textTertiary,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Scrollbar(
      controller: _hostListScrollCtrl,
      thumbVisibility: true,
      child: ListView(
        controller: _hostListScrollCtrl,
        padding: const EdgeInsets.only(right: 8),
        children: items,
      ),
    );
  }

  Widget _buildSolunarForm(SolunarColors c) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _FieldLabel(text: st('目标设备 ID 或局域网 IP')),
        const SizedBox(height: 6),
        TextField(
          controller: _peerIdCtrl,
          onSubmitted: (_) => _connectSolunar(),
          style: TextStyle(
            fontFamily: SolunarTheme.monoFont,
            fontSize: 14,
            color: c.textPrimary,
          ),
          decoration: _inputDecoration(
            c,
            hint: st('例如：719 304 821 或 192.168.1.24'),
          ),
        ),
        const SizedBox(height: 16),
        _FieldLabel(text: st('访问密码（已记住密码可留空）')),
        const SizedBox(height: 6),
        TextField(
          controller: _peerPwCtrl,
          obscureText: _obscurePeerPw,
          onSubmitted: (_) => _connectSolunar(),
          style: TextStyle(
            fontFamily: SolunarTheme.monoFont,
            fontSize: 13.5,
            color: c.textPrimary,
          ),
          decoration: _inputDecoration(
            c,
            hint: st('一次性密码或固定密码'),
            suffix: IconButton(
              icon: Icon(
                _obscurePeerPw
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 16,
                color: c.textSecondary,
              ),
              onPressed: () =>
                  setState(() => _obscurePeerPw = !_obscurePeerPw),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: c.bgInput,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: c.borderSubtle),
          ),
          child: Row(
            children: [
              Icon(
                Icons.verified_user_outlined,
                size: 15,
                color: c.accentPrimary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  st('使用端到端加密通道连接，连接成功后会话将固定在顶部标签栏'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSshFormBody(SolunarColors c) {
    return Scrollbar(
      controller: _sshFormScrollCtrl,
      thumbVisibility: false,
      child: SingleChildScrollView(
        controller: _sshFormScrollCtrl,
        padding: const EdgeInsets.only(right: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
        // Row 1: Host + Port
        Row(
          children: [
            Expanded(
              flex: 4,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _FieldLabel(text: st('主机地址 (Host)')),
                  const SizedBox(height: 4),
                  TextField(
                    controller: _hostCtrl,
                    onSubmitted: (_) => _connectSsh(),
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 13,
                      color: c.textPrimary,
                    ),
                    decoration: _inputDecoration(c, hint: '192.168.1.10'),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 78,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _FieldLabel(text: st('端口')),
                  const SizedBox(height: 4),
                  TextField(
                    controller: _portCtrl,
                    keyboardType: TextInputType.number,
                    onSubmitted: (_) => _connectSsh(),
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 13,
                      color: c.textPrimary,
                    ),
                    decoration: _inputDecoration(c, hint: '22'),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        // Row 2: Username + Alias
        Row(
          children: [
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _FieldLabel(text: st('用户名 (User)')),
                  const SizedBox(height: 4),
                  TextField(
                    controller: _userCtrl,
                    onSubmitted: (_) => _connectSsh(),
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 13,
                      color: c.textPrimary,
                    ),
                    decoration: _inputDecoration(c, hint: 'root / ubuntu'),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _FieldLabel(text: st('别名（可选）')),
                  const SizedBox(height: 4),
                  TextField(
                    controller: _aliasCtrl,
                    style: TextStyle(fontSize: 12.5, color: c.textPrimary),
                    decoration: _inputDecoration(c, hint: st('生产网关')),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        // Row 3: Auth switcher
        Row(
          children: [
            _FieldLabel(text: st('认证方式')),
            const SizedBox(width: 10),
            ChoiceChip(
              visualDensity: VisualDensity.compact,
              label: Text(st('密码'), style: const TextStyle(fontSize: 11)),
              selected: !_useKeyAuth,
              onSelected: (_) => setState(() => _useKeyAuth = false),
            ),
            const SizedBox(width: 6),
            ChoiceChip(
              visualDensity: VisualDensity.compact,
              label: Text(st('私钥'), style: const TextStyle(fontSize: 11)),
              selected: _useKeyAuth,
              onSelected: (_) => setState(() => _useKeyAuth = true),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (!_useKeyAuth)
          TextField(
            controller: _sshPwCtrl,
            obscureText: _obscureSshPw,
            onSubmitted: (_) => _connectSsh(),
            style: TextStyle(
              fontFamily: SolunarTheme.monoFont,
              fontSize: 13,
              color: c.textPrimary,
            ),
            decoration: _inputDecoration(
              c,
              hint: st('输入 SSH 登录密码'),
              suffix: IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                icon: Icon(
                  _obscureSshPw
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                  size: 15,
                  color: c.textSecondary,
                ),
                onPressed: () =>
                    setState(() => _obscureSshPw = !_obscureSshPw),
              ),
            ),
          )
        else ...[
          Row(
            children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _keyPathCtrl,
                  style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 12,
                    color: c.textPrimary,
                  ),
                  decoration: _inputDecoration(c, hint: '~/.ssh/id_ed25519'),
                ),
              ),
              const SizedBox(width: 6),
              SolunarButton(
                label: st('选择'),
                small: true,
                onPressed: () => _pickPrivateKey(forJump: false),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 2,
                child: TextField(
                  controller: _passphraseCtrl,
                  obscureText: true,
                  onSubmitted: (_) => _connectSsh(),
                  style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 12,
                    color: c.textPrimary,
                  ),
                  decoration:
                      _inputDecoration(c, hint: st('私钥口令（无口令可留空）')),
                ),
              ),
            ],
          ),
          if (_detectedKeys.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  st('检测到的私钥'),
                  style: TextStyle(fontSize: 10.5, color: c.textTertiary),
                ),
                for (final keyPath in _detectedKeys)
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    label: Text(
                      keyPath.split('/').last.split('\\').last,
                      style: TextStyle(
                        fontFamily: SolunarTheme.monoFont,
                        fontSize: 10.5,
                        color: c.textSecondary,
                      ),
                    ),
                    backgroundColor: c.bgInput,
                    side: BorderSide(
                      color: _keyPathCtrl.text.trim() == keyPath
                          ? c.accentPrimary
                          : c.borderSubtle,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(99),
                    ),
                    onPressed: () => setState(() => _keyPathCtrl.text = keyPath),
                  ),
              ],
            ),
          ],
        ],
        const SizedBox(height: 6),
        Row(
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: Checkbox(
                value: _rememberPassword,
                onChanged: (v) =>
                    setState(() => _rememberPassword = v ?? false),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                side: BorderSide(color: c.borderDefault),
                activeColor: c.accentPrimary,
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: GestureDetector(
                onTap: () =>
                    setState(() => _rememberPassword = !_rememberPassword),
                child: Text(
                  _useKeyAuth
                      ? st('记住私钥口令（保存至本地，权限 600）')
                      : st('记住密码（保存至本地，权限 600）'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: c.textSecondary),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        // Compact ProxyJump / Bastion box
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: c.bgInput,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: _useJumpHost ? c.borderAccent : c.borderSubtle,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.alt_route_rounded,
                    size: 14,
                    color: _useJumpHost ? c.accentPrimary : c.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      st('经由跳板机 (ProxyJump)'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  SolunarSwitch(
                    value: _useJumpHost,
                    onChanged: (v) => setState(() => _useJumpHost = v),
                  ),
                ],
              ),
              if (_useJumpHost) ...[
                const SizedBox(height: 7),
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextField(
                        controller: _jumpHostCtrl,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration:
                            _inputDecoration(c, hint: st('跳板机 Host / IP')),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 62,
                      child: TextField(
                        controller: _jumpPortCtrl,
                        keyboardType: TextInputType.number,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration: _inputDecoration(c, hint: '22'),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _jumpUserCtrl,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration: _inputDecoration(c, hint: st('跳板机用户名')),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(st('密码'),
                          style: const TextStyle(fontSize: 10.5)),
                      selected: !_jumpUseKeyAuth,
                      onSelected: (_) =>
                          setState(() => _jumpUseKeyAuth = false),
                    ),
                    const SizedBox(width: 4),
                    ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(st('私钥'),
                          style: const TextStyle(fontSize: 10.5)),
                      selected: _jumpUseKeyAuth,
                      onSelected: (_) => setState(() => _jumpUseKeyAuth = true),
                    ),
                    const SizedBox(width: 6),
                    if (!_jumpUseKeyAuth)
                      Expanded(
                        child: TextField(
                          controller: _jumpPwCtrl,
                          obscureText: true,
                          style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 12,
                            color: c.textPrimary,
                          ),
                          decoration:
                              _inputDecoration(c, hint: st('跳板机密码')),
                        ),
                      )
                    else ...[
                      Expanded(
                        flex: 3,
                        child: TextField(
                          controller: _jumpKeyPathCtrl,
                          style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 11.5,
                            color: c.textPrimary,
                          ),
                          decoration:
                              _inputDecoration(c, hint: '~/.ssh/id_ed25519'),
                        ),
                      ),
                      const SizedBox(width: 4),
                      SolunarButton(
                        label: st('选择'),
                        small: true,
                        onPressed: () => _pickPrivateKey(forJump: true),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: _jumpPassphraseCtrl,
                          obscureText: true,
                          style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 11.5,
                            color: c.textPrimary,
                          ),
                          decoration: _inputDecoration(
                            c,
                            hint: st('跳板机私钥口令（可选）'),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),
        // Compact SOCKS5 / HTTP Proxy box
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: c.bgInput,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: _useProxy ? c.borderAccent : c.borderSubtle,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.vpn_lock_rounded,
                    size: 14,
                    color: _useProxy ? c.accentPrimary : c.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      st('经由代理 (SOCKS5 / HTTP)'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  SolunarSwitch(
                    value: _useProxy,
                    onChanged: (v) => setState(() => _useProxy = v),
                  ),
                ],
              ),
              if (_useProxy) ...[
                const SizedBox(height: 7),
                Row(
                  children: [
                    ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      label: const Text('SOCKS5',
                          style: TextStyle(fontSize: 10.5)),
                      selected: _proxyType == SshProxyType.socks5,
                      onSelected: (_) =>
                          setState(() => _proxyType = SshProxyType.socks5),
                    ),
                    const SizedBox(width: 4),
                    ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      label:
                          const Text('HTTP', style: TextStyle(fontSize: 10.5)),
                      selected: _proxyType == SshProxyType.http,
                      onSelected: (_) =>
                          setState(() => _proxyType = SshProxyType.http),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        controller: _proxyHostCtrl,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration: _inputDecoration(c, hint: '127.0.0.1'),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 66,
                      child: TextField(
                        controller: _proxyPortCtrl,
                        keyboardType: TextInputType.number,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration: _inputDecoration(c, hint: '7890'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _proxyUserCtrl,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration:
                            _inputDecoration(c, hint: st('代理用户名（可选）')),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        controller: _proxyPwCtrl,
                        obscureText: true,
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 12,
                          color: c.textPrimary,
                        ),
                        decoration:
                            _inputDecoration(c, hint: st('代理密码（可选）')),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
              ],
            ],
          ),
        ),
      ],
        ),
      ),
    );
  }

  InputDecoration _inputDecoration(
    SolunarColors c, {
    required String hint,
    Widget? suffix,
  }) {
    return InputDecoration(
      isDense: true,
      hintText: hint,
      hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
      filled: true,
      fillColor: c.bgInput,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      suffixIcon: suffix,
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c.borderDefault),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c.accentPrimary, width: 1.4),
      ),
    );
  }
}

class _HostLibraryTile extends StatefulWidget {
  const _HostLibraryTile({
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.icon = Icons.dns_outlined,
    this.badge,
    this.selected = false,
    this.onlineDot,
    this.onDelete,
  });

  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final IconData icon;
  final String? badge;
  final bool selected;
  final bool? onlineDot;
  final VoidCallback? onDelete;

  @override
  State<_HostLibraryTile> createState() => _HostLibraryTileState();
}

class _HostLibraryTileState extends State<_HostLibraryTile> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final bg = widget.selected
        ? c.accentPrimarySoft
        : (_hovering ? c.bgSurfaceHover : c.bgInput);
    final borderColor = widget.selected
        ? c.borderAccent
        : (_hovering ? c.borderDefault : c.borderSubtle);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: widget.selected
                          ? c.accentPrimary.withValues(alpha: 0.18)
                          : c.bgSurface,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Icon(
                      widget.icon,
                      size: 14,
                      color: widget.selected
                          ? c.accentPrimary
                          : c.textSecondary,
                    ),
                  ),
                  if (widget.onlineDot != null)
                    Positioned(
                      right: -2,
                      bottom: -2,
                      child: Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: widget.onlineDot!
                              ? c.statusOnline
                              : c.statusOffline,
                          shape: BoxShape.circle,
                          border: Border.all(color: bg, width: 1.5),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: widget.selected
                                  ? c.accentPrimary
                                  : c.textPrimary,
                            ),
                          ),
                        ),
                        if (widget.badge != null) ...[
                          const SizedBox(width: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: c.accentSolarSoft,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              widget.badge!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: SolunarTheme.monoFont,
                                fontSize: 9,
                                color: c.accentSolar,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 1),
                    Text(
                      widget.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: SolunarTheme.monoFont,
                        fontSize: 10.5,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.onDelete != null) ...[
                const SizedBox(width: 4),
                GestureDetector(
                  onTap: widget.onDelete,
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(
                      Icons.close_rounded,
                      size: 13,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ModeSegment extends StatelessWidget {
  const _ModeSegment({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(vertical: 7),
          decoration: BoxDecoration(
            color: active ? c.accentPrimarySoft : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: active ? c.borderAccent : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 14,
                color: active ? c.accentPrimary : c.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: active ? c.accentPrimary : c.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: context.solunar.textSecondary,
      ),
    );
  }
}
