import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

/// Connection profile for standard SSH / SFTP sessions (with optional ProxyJump).
class SshConnectionProfile {
  const SshConnectionProfile({
    required this.host,
    this.port = 22,
    required this.username,
    this.password = '',
    this.privateKeyPath = '',
    this.passphrase = '',
    this.alias = '',
    this.jumpHost,
  });

  final String alias;
  final String host;
  final int port;
  final String username;
  final String password;
  final String privateKeyPath;
  final String passphrase;

  /// Optional bastion / jump host for SSH `ProxyJump`.
  final SshConnectionProfile? jumpHost;

  String get displayLabel {
    final userPrefix = username.trim().isNotEmpty ? '${username.trim()}@' : '';
    final portSuffix = port == 22 ? '' : ':$port';
    return '$userPrefix${host.trim()}$portSuffix';
  }

  String? get jumpLabel => jumpHost?.displayLabel;

  /// Serializes host metadata, optionally including password when user opts in.
  Map<String, dynamic> toMetadataJson({bool includePassword = false}) => {
        'alias': alias.trim().isNotEmpty ? alias.trim() : host.trim(),
        'host': host.trim(),
        'port': port,
        'username': username.trim(),
        'privateKeyPath': privateKeyPath.trim(),
        if (includePassword && password.isNotEmpty) 'password': password,
        if (includePassword && passphrase.isNotEmpty) 'passphrase': passphrase,
        if (jumpHost != null)
          'jumpHost':
              jumpHost!.toMetadataJson(includePassword: includePassword),
      };

  static SshConnectionProfile fromMetadataJson(Map<String, dynamic> m) {
    final rawJump = m['jumpHost'];
    return SshConnectionProfile(
      alias: (m['alias'] ?? '').toString(),
      host: (m['host'] ?? '').toString(),
      port: (m['port'] as num?)?.toInt() ?? 22,
      username: (m['username'] ?? '').toString(),
      password: (m['password'] ?? '').toString(),
      privateKeyPath: (m['privateKeyPath'] ?? '').toString(),
      passphrase: (m['passphrase'] ?? '').toString(),
      jumpHost: rawJump is Map<String, dynamic>
          ? SshConnectionProfile.fromMetadataJson(rawJump)
          : null,
    );
  }
}

/// Active SSH connection handle with reference counting so SSH Terminal and
/// SFTP tabs can safely share one underlying transport without premature close.
class SolunarSshConnection {
  SolunarSshConnection({
    required this.client,
    required this.profile,
    this.jumpClient,
  });

  final SSHClient client;
  final SshConnectionProfile profile;
  final SSHClient? jumpClient;

  int _refCount = 1;

  bool get isClosed => client.isClosed;

  /// Increments active owner count when another tab reuses this connection.
  void retain() {
    _refCount++;
  }

  /// Releases one owner reference; disconnects only when the last owner closes.
  Future<void> release() async {
    _refCount--;
    if (_refCount <= 0) {
      await disconnect();
    }
  }

  Future<void> disconnect() async {
    _refCount = 0;
    try {
      await client.disconnect();
    } catch (_) {
      client.close();
    }
    if (jumpClient != null) {
      try {
        await jumpClient!.disconnect();
      } catch (_) {
        jumpClient!.close();
      }
    }
  }
}

/// Payload describing an SSH host key prompt (first connect or mismatch).
class SshHostKeyPrompt {
  const SshHostKeyPrompt({
    required this.hostKey,
    required this.keyType,
    required this.fingerprint,
    required this.isChanged,
    this.previousFingerprint,
  });

  final String hostKey;
  final String keyType;
  final String fingerprint;
  final bool isChanged;
  final String? previousFingerprint;
}

typedef SshHostKeyVerifyCallback = Future<bool> Function(
  SshHostKeyPrompt prompt,
);

/// Lightweight entry parsed from `~/.ssh/config` for one-click host fill.
/// Reads ONLY the config file; never reads private key contents.
class SshConfigHostEntry {
  const SshConfigHostEntry({
    required this.alias,
    required this.hostName,
    this.port = 22,
    this.user = '',
    this.identityFile = '',
    this.proxyJump = '',
  });

  final String alias;
  final String hostName;
  final int port;
  final String user;
  final String identityFile;
  final String proxyJump;
}

String _expandTilde(String path) {
  final trimmed = path.trim();
  if (!trimmed.startsWith('~')) return trimmed;
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  if (home.isEmpty) return trimmed;
  if (trimmed == '~') return home;
  if (trimmed.startsWith('~/') || trimmed.startsWith('~\\')) {
    return '$home${trimmed.substring(1)}';
  }
  return trimmed;
}

String _solunarConfigPath(String filename) {
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  if (home.isEmpty) return filename;
  return '$home${Platform.pathSeparator}.config${Platform.pathSeparator}solunardesk${Platform.pathSeparator}$filename';
}

String _savedHostsPath() => _solunarConfigPath('ssh_hosts.json');

String _knownHostsPath() => _solunarConfigPath('known_hosts.json');

/// Cross-platform TOFU host key store (`~/.config/solunardesk/known_hosts.json`).
class SolunarKnownHostsStore {
  static String hostKeyId(String host, int port) {
    final h = host.trim().toLowerCase();
    return port == 22 ? h : '[$h]:$port';
  }

  static String formatFingerprint(Uint8List bytes) {
    return bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
  }

  static Future<Map<String, String>> loadAll() async {
    try {
      final f = File(_knownHostsPath());
      if (!await f.exists()) return {};
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return {};
      return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveEntry(String hostKey, String value) async {
    try {
      final map = await loadAll();
      map[hostKey] = value;
      final f = File(_knownHostsPath());
      await f.parent.create(recursive: true);
      await f.writeAsString(const JsonEncoder.withIndent('  ').convert(map));
      if (!Platform.isWindows) {
        try {
          await Process.run('chmod', ['600', f.path]);
        } catch (_) {}
      }
    } catch (_) {}
  }

  static Future<bool> verify({
    required String host,
    required int port,
    required String keyType,
    required Uint8List fingerprint,
    SshHostKeyVerifyCallback? onPrompt,
  }) async {
    final id = hostKeyId(host, port);
    final fp = formatFingerprint(fingerprint);
    final entry = '$keyType $fp';
    final known = await loadAll();
    final existing = known[id];
    if (existing == entry) return true;

    final isChanged = existing != null && existing.isNotEmpty;
    if (onPrompt == null) {
      if (isChanged) return false;
      await saveEntry(id, entry);
      return true;
    }

    final accepted = await onPrompt(
      SshHostKeyPrompt(
        hostKey: id,
        keyType: keyType,
        fingerprint: fp,
        isChanged: isChanged,
        previousFingerprint: isChanged ? existing : null,
      ),
    );
    if (accepted) {
      await saveEntry(id, entry);
    }
    return accepted;
  }
}

/// Local store for SSH host bookmarks (metadata only — NO passwords saved).
class SolunarSshHostStore {
  static Future<List<SshConnectionProfile>> loadSavedHosts() async {
    try {
      final f = File(_savedHostsPath());
      if (!await f.exists()) return const [];
      final raw = jsonDecode(await f.readAsString());
      if (raw is! List) return const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(SshConnectionProfile.fromMetadataJson)
          .where((p) => p.host.trim().isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> saveHost(
    SshConnectionProfile profile, {
    bool rememberPassword = false,
  }) async {
    final list = List<SshConnectionProfile>.from(await loadSavedHosts());
    final key = '${profile.username.trim()}@${profile.host.trim()}:${profile.port}';
    list.removeWhere(
      (p) => '${p.username.trim()}@${p.host.trim()}:${p.port}' == key,
    );
    list.insert(0, profile);
    final f = File(_savedHostsPath());
    await f.parent.create(recursive: true);
    await f.writeAsString(
      const JsonEncoder.withIndent('  ').convert([
        for (int i = 0; i < list.length; i++)
          list[i].toMetadataJson(
            includePassword: i == 0 ? rememberPassword : true,
          ),
      ]),
    );
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', f.path]);
      } catch (_) {}
    }
  }

  /// Detects common default private key files (`~/.ssh/id_ed25519`, etc.)
  /// without reading their contents.
  static Future<List<String>> detectDefaultPrivateKeys() async {
    const candidates = [
      '~/.ssh/id_ed25519',
      '~/.ssh/id_ecdsa',
      '~/.ssh/id_rsa',
    ];
    final found = <String>[];
    for (final c in candidates) {
      final path = _expandTilde(c);
      if (await File(path).exists()) {
        found.add(path);
      }
    }
    return found;
  }

  static Future<void> removeHost(SshConnectionProfile target) async {
    final list = List<SshConnectionProfile>.from(await loadSavedHosts());
    final key = '${target.username.trim()}@${target.host.trim()}:${target.port}';
    list.removeWhere(
      (p) => '${p.username.trim()}@${p.host.trim()}:${p.port}' == key,
    );
    final f = File(_savedHostsPath());
    if (!await f.exists()) return;
    await f.writeAsString(
      const JsonEncoder.withIndent('  ').convert(
        list.map((p) => p.toMetadataJson()).toList(),
      ),
    );
  }
}

/// Parses concrete `Host` blocks from `~/.ssh/config` (including `ProxyJump`).
Future<List<SshConfigHostEntry>> loadSshConfigHosts() async {
  try {
    final configPath = _expandTilde('~/.ssh/config');
    final file = File(configPath);
    if (!await file.exists()) return const [];
    final lines = await file.readAsLines();

    final results = <SshConfigHostEntry>[];
    String? curAlias;
    String? curHostName;
    int curPort = 22;
    String curUser = '';
    String curIdentity = '';
    String curProxyJump = '';

    void flush() {
      final alias = curAlias;
      if (alias == null || alias.isEmpty) return;
      if (alias.contains('*') || alias.contains('?')) return;
      results.add(
        SshConfigHostEntry(
          alias: alias,
          hostName: (curHostName != null && curHostName.isNotEmpty)
              ? curHostName
              : alias,
          port: curPort,
          user: curUser,
          identityFile: curIdentity,
          proxyJump: curProxyJump,
        ),
      );
    }

    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length < 2) continue;
      final key = parts[0].toLowerCase();
      final val = line.substring(parts[0].length).trim().replaceAll('"', '');

      if (key == 'host') {
        flush();
        final aliases = val.split(RegExp(r'\s+'));
        curAlias = aliases.firstWhere(
          (a) => a.isNotEmpty && !a.contains('*') && !a.contains('?'),
          orElse: () => '',
        );
        curHostName = null;
        curPort = 22;
        curUser = '';
        curIdentity = '';
        curProxyJump = '';
      } else if (curAlias != null && curAlias.isNotEmpty) {
        if (key == 'hostname') {
          curHostName = val;
        } else if (key == 'port') {
          curPort = int.tryParse(val) ?? 22;
        } else if (key == 'user') {
          curUser = val;
        } else if (key == 'identityfile' && curIdentity.isEmpty) {
          curIdentity = _expandTilde(val);
        } else if (key == 'proxyjump') {
          curProxyJump = val;
        }
      }
    }
    flush();
    return results;
  } catch (_) {
    return const [];
  }
}

/// Connects an authenticated [SSHClient] directly or via a `ProxyJump` bastion.
class SolunarSshClientFactory {
  static Future<SolunarSshConnection> connect(
    SshConnectionProfile profile, {
    Duration timeout = const Duration(seconds: 12),
    SshHostKeyVerifyCallback? onVerifyHostKey,
  }) async {
    final host = profile.host.trim();
    if (host.isEmpty) {
      throw const FormatException('SSH 主机地址不能为空');
    }
    final user = profile.username.trim();
    if (user.isEmpty) {
      throw const FormatException('SSH 用户名不能为空');
    }

    SSHClient? jumpClient;
    SSHSocket socket;

    if (profile.jumpHost != null && profile.jumpHost!.host.trim().isNotEmpty) {
      final jumpConn = await connect(
        profile.jumpHost!,
        timeout: timeout,
        onVerifyHostKey: onVerifyHostKey,
      );
      jumpClient = jumpConn.client;
      try {
        socket = await jumpClient.forwardLocal(host, profile.port);
      } catch (e) {
        await jumpConn.disconnect();
        rethrow;
      }
    } else {
      socket = await SSHSocket.connect(
        host,
        profile.port,
        timeout: timeout,
      );
    }

    try {
      final client = await _authenticateSocket(
        socket,
        profile,
        timeout: timeout,
        onVerifyHostKey: onVerifyHostKey,
      );
      return SolunarSshConnection(
        client: client,
        profile: profile,
        jumpClient: jumpClient,
      );
    } catch (e) {
      await socket.close();
      if (jumpClient != null) {
        try {
          await jumpClient.disconnect();
        } catch (_) {
          jumpClient.close();
        }
      }
      rethrow;
    }
  }

  static Future<SSHClient> _authenticateSocket(
    SSHSocket socket,
    SshConnectionProfile profile, {
    required Duration timeout,
    SshHostKeyVerifyCallback? onVerifyHostKey,
  }) async {
    List<SSHKeyPair>? identities;
    final keyPath = _expandTilde(profile.privateKeyPath);
    if (keyPath.isNotEmpty) {
      final keyFile = File(keyPath);
      if (!await keyFile.exists()) {
        throw FileSystemException('找不到私钥文件', keyPath);
      }
      final pem = await keyFile.readAsString();
      final passphrase =
          profile.passphrase.isNotEmpty ? profile.passphrase : null;
      identities = await compute(_parseKeyPairsIsolate, (pem, passphrase));
    }

    final client = SSHClient(
      socket,
      username: profile.username.trim(),
      identities: identities,
      onPasswordRequest:
          profile.password.isNotEmpty ? () => profile.password : null,
      onUserInfoRequest: (request) {
        if (profile.password.isEmpty) return null;
        return [
          for (final _ in request.prompts) profile.password,
        ];
      },
      onVerifyHostKey: (type, fingerprint) => SolunarKnownHostsStore.verify(
        host: profile.host,
        port: profile.port,
        keyType: type,
        fingerprint: fingerprint,
        onPrompt: onVerifyHostKey,
      ),
      handshakeTimeout: timeout,
      authTimeout: timeout,
    );
    await client.authenticated;
    return client;
  }
}

List<SSHKeyPair> _parseKeyPairsIsolate((String pem, String? passphrase) args) {
  return SSHKeyPair.fromPem(args.$1, args.$2);
}

/// Manages one interactive SSH shell wired to an `xterm` [Terminal].
class SolunarSshShellTab {
  SolunarSshShellTab({
    required this.id,
    required this.client,
    required this.label,
    this.onStateChanged,
  }) : terminal = Terminal(maxLines: 10000);

  final int id;
  final SSHClient client;
  final String label;
  final VoidCallback? onStateChanged;

  final Terminal terminal;
  final TerminalController controller = TerminalController();
  SSHSession? _session;
  StreamSubscription<Uint8List>? _stdoutSub;
  StreamSubscription<Uint8List>? _stderrSub;

  bool connected = false;
  bool connecting = false;
  String? errorMessage;

  int _lastCols = 0;
  int _lastRows = 0;
  int _lastPxW = 0;
  int _lastPxH = 0;

  void _attachTerminalCallbacks() {
    terminal.onOutput = (data) {
      if (connected && _session != null) {
        _session!.write(utf8.encode(data));
      }
    };
    terminal.onResize = (width, height, pixelWidth, pixelHeight) {
      _lastCols = width;
      _lastRows = height;
      _lastPxW = pixelWidth;
      _lastPxH = pixelHeight;
      if (connected && _session != null && width > 0 && height > 0) {
        _session!.resizeTerminal(width, height, pixelWidth, pixelHeight);
      }
    };
  }

  /// Re-syncs the current rendered terminal dimensions to the remote PTY.
  /// Safe to call after font-size or layout changes.
  void syncResize() {
    if (!connected || _session == null) return;
    final cols = _lastCols > 0 ? _lastCols : terminal.viewWidth;
    final rows = _lastRows > 0 ? _lastRows : terminal.viewHeight;
    if (cols > 0 && rows > 0) {
      _session!.resizeTerminal(cols, rows, _lastPxW, _lastPxH);
    }
  }

  Future<void> start() async {
    if (connecting) return;
    connecting = true;
    errorMessage = null;
    // Bind resize/output BEFORE awaiting client.shell() so the first-frame
    // layout resize event is never dropped (avoiding stuck 80x24 PTY).
    _attachTerminalCallbacks();
    onStateChanged?.call();

    try {
      final sentCols = _lastCols > 0
          ? _lastCols
          : (terminal.viewWidth > 0 ? terminal.viewWidth : 80);
      final sentRows = _lastRows > 0
          ? _lastRows
          : (terminal.viewHeight > 0 ? terminal.viewHeight : 24);
      final session = await client.shell(
        pty: SSHPtyConfig(
          type: 'xterm-256color',
          width: sentCols,
          height: sentRows,
        ),
      );
      _session = session;
      connected = true;
      connecting = false;

      // Immediately push the latest real dimensions if layout completed while
      // client.shell() was awaiting handshake.
      final curCols = _lastCols > 0 ? _lastCols : terminal.viewWidth;
      final curRows = _lastRows > 0 ? _lastRows : terminal.viewHeight;
      if (curCols > 0 &&
          curRows > 0 &&
          (curCols != sentCols || curRows != sentRows)) {
        session.resizeTerminal(curCols, curRows, _lastPxW, _lastPxH);
      }
      onStateChanged?.call();

      _stdoutSub = session.stdout.listen(
        (data) => terminal.write(utf8.decode(data, allowMalformed: true)),
        onDone: _handleSessionClosed,
        onError: (e) {
          errorMessage = e.toString();
          _handleSessionClosed();
        },
      );
      _stderrSub = session.stderr.listen(
        (data) => terminal.write(utf8.decode(data, allowMalformed: true)),
      );
    } catch (e) {
      connecting = false;
      connected = false;
      errorMessage = e.toString();
      terminal.write('\r\n\x1b[31m[SSH Error] $e\x1b[0m\r\n');
      onStateChanged?.call();
    }
  }

  void _handleSessionClosed() {
    if (!connected && !connecting) return;
    connected = false;
    connecting = false;
    terminal.write('\r\n\x1b[33m[SSH] 会话已结束\x1b[0m\r\n');
    onStateChanged?.call();
  }

  void clearScreen() {
    terminal.buffer.clear();
    terminal.buffer.setCursor(0, 0);
    if (connected && _session != null) {
      _session!.write(utf8.encode('\f'));
    }
  }

  Future<void> copySelection() async {
    final sel = controller.selection;
    if (sel == null) return;
    final text = terminal.buffer.getText(sel);
    if (text.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: text));
    }
  }

  Future<void> pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty && connected && _session != null) {
      _session!.write(utf8.encode(text));
    }
  }

  Future<void> dispose() async {
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _session?.close();
    _session = null;
    connected = false;
    connecting = false;
  }
}

/// Entry representing a file or directory on either local disk or remote SFTP.
class SshFileItem {
  SshFileItem({
    required this.name,
    required this.fullPath,
    required this.isDir,
    required this.sizeBytes,
    this.modified,
    this.selected = false,
  });

  final String name;
  final String fullPath;
  final bool isDir;
  final int sizeBytes;
  final DateTime? modified;
  bool selected;
}

/// Formats bytes into a concise human-readable string (`48 KB`, `1.4 MB`).
String formatByteSize(int bytes) {
  if (bytes < 0) return '—';
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024.0;
  if (kb < 1024) return '${kb.toStringAsFixed(kb < 10 ? 1 : 0)} KB';
  final mb = kb / 1024.0;
  if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
  final gb = mb / 1024.0;
  return '${gb.toStringAsFixed(2)} GB';
}

/// Formats a timestamp for file browser rows.
String formatShortDate(DateTime? dt) {
  if (dt == null) return '—';
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$m-$d $hh:$mm';
}
