import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../i18n/solunar_i18n.dart';

/// Supported proxy protocols for tunneling SSH / SFTP connections.
enum SshProxyType {
  socks5,
  http;

  String get id => name;

  String get label => this == SshProxyType.socks5 ? 'SOCKS5' : 'HTTP';

  static SshProxyType fromId(String? raw) {
    final s = (raw ?? '').trim().toLowerCase();
    if (s == 'http' || s == 'https' || s == 'connect') {
      return SshProxyType.http;
    }
    return SshProxyType.socks5;
  }
}

/// Optional SOCKS5 or HTTP CONNECT proxy configuration for SSH / SFTP sessions.
class SshProxyConfig {
  const SshProxyConfig({
    this.type = SshProxyType.socks5,
    required this.host,
    required this.port,
    this.username = '',
    this.password = '',
  });

  final SshProxyType type;
  final String host;
  final int port;
  final String username;
  final String password;

  bool get isValid => host.trim().isNotEmpty && port > 0 && port <= 65535;

  String get shortLabel => '${type.id}://${host.trim()}:$port';

  String get badgeLabel => '${type.label} :$port';

  Map<String, dynamic> toJson({bool includePassword = false}) => {
        'type': type.id,
        'host': host.trim(),
        'port': port,
        if (username.trim().isNotEmpty) 'username': username.trim(),
        if (includePassword && password.isNotEmpty) 'password': password,
      };

  static SshProxyConfig? fromJson(dynamic raw) {
    if (raw is! Map<String, dynamic>) return null;
    final host = (raw['host'] ?? '').toString().trim();
    final port = (raw['port'] as num?)?.toInt() ?? 0;
    if (host.isEmpty || port <= 0 || port > 65535) return null;
    return SshProxyConfig(
      type: SshProxyType.fromId(raw['type']?.toString()),
      host: host,
      port: port,
      username: (raw['username'] ?? '').toString(),
      password: (raw['password'] ?? '').toString(),
    );
  }
}

/// Connection profile for standard SSH / SFTP sessions (with optional
/// ProxyJump and/or SOCKS5/HTTP proxy).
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
    this.proxy,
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

  /// Optional SOCKS5 or HTTP CONNECT proxy.
  final SshProxyConfig? proxy;

  String get displayLabel {
    final userPrefix = username.trim().isNotEmpty ? '${username.trim()}@' : '';
    final portSuffix = port == 22 ? '' : ':$port';
    return '$userPrefix${host.trim()}$portSuffix';
  }

  String? get jumpLabel => jumpHost?.displayLabel;

  String? get proxyLabel => proxy?.shortLabel;

  SshConnectionProfile copyWith({
    String? alias,
    String? host,
    int? port,
    String? username,
    String? password,
    String? privateKeyPath,
    String? passphrase,
    SshConnectionProfile? jumpHost,
    SshProxyConfig? proxy,
  }) {
    return SshConnectionProfile(
      alias: alias ?? this.alias,
      host: host ?? this.host,
      port: port ?? this.port,
      username: username ?? this.username,
      password: password ?? this.password,
      privateKeyPath: privateKeyPath ?? this.privateKeyPath,
      passphrase: passphrase ?? this.passphrase,
      jumpHost: jumpHost ?? this.jumpHost,
      proxy: proxy ?? this.proxy,
    );
  }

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
        if (proxy != null && proxy!.isValid)
          'proxy': proxy!.toJson(includePassword: includePassword),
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
      proxy: SshProxyConfig.fromJson(m['proxy']),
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
    this.proxyCommand = '',
    this.parsedProxy,
  });

  final String alias;
  final String hostName;
  final int port;
  final String user;
  final String identityFile;
  final String proxyJump;
  final String proxyCommand;
  final SshProxyConfig? parsedProxy;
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

(String, int)? _parseHostPort(String raw) {
  final s = raw.trim().replaceAll('"', '').replaceAll("'", '');
  if (s.isEmpty) return null;
  if (s.startsWith('[')) {
    final closeIdx = s.indexOf(']');
    if (closeIdx <= 1) return null;
    final host = s.substring(1, closeIdx).trim();
    if (closeIdx + 1 >= s.length || s[closeIdx + 1] != ':') return null;
    final port = int.tryParse(s.substring(closeIdx + 2).trim());
    if (host.isEmpty || port == null || port <= 0 || port > 65535) return null;
    return (host, port);
  }
  final colonIdx = s.lastIndexOf(':');
  if (colonIdx <= 0) return null;
  final host = s.substring(0, colonIdx).trim();
  final port = int.tryParse(s.substring(colonIdx + 1).trim());
  if (host.isEmpty || port == null || port <= 0 || port > 65535) return null;
  return (host, port);
}

/// Best-effort parser for common `ProxyCommand` forms in `~/.ssh/config`, e.g.:
/// - `nc -X 5 -x 127.0.0.1:7890 %h %p`
/// - `nc -X connect -x 127.0.0.1:7890 %h %p`
/// - `ncat --proxy-type socks5 --proxy 127.0.0.1:7890 %h %p`
/// - `connect -S 127.0.0.1:7890 %h %p` / `connect -H 127.0.0.1:7890 %h %p`
/// - `socat - SOCKS5:127.0.0.1:%h:%p,socksport=7890`
SshProxyConfig? parseSshProxyCommand(String rawCommand) {
  final cmd = rawCommand.trim();
  if (cmd.isEmpty) return null;

  // 1. OpenBSD/macOS `nc` or `ncat`: `-x host:port` / `--proxy host:port`
  final ncHostMatch = RegExp(
    r'(?:^|\s)(?:-x|--proxy)(?:\s+|=)(\[[^\]]+\]:\d+|\S+:\d+)',
    caseSensitive: false,
  ).firstMatch(cmd);
  if (ncHostMatch != null) {
    final hp = _parseHostPort(ncHostMatch.group(1)!);
    if (hp != null) {
      final typeMatch = RegExp(
        r'(?:^|\s)(?:-X|--proxy-type)(?:\s+|=)(\S+)',
        caseSensitive: false,
      ).firstMatch(cmd);
      final rawType = (typeMatch?.group(1) ?? '').toLowerCase();
      final type =
          (rawType == 'connect' || rawType == 'http' || rawType == 'https')
              ? SshProxyType.http
              : SshProxyType.socks5;
      return SshProxyConfig(type: type, host: hp.$1, port: hp.$2);
    }
  }

  // 2. `connect` (Git for Windows / MinGW): `-S host:port` (SOCKS5) or `-H host:port` (HTTP)
  final connectMatch = RegExp(
    r'(?:^|\s)(-S|-H)\s+(\[[^\]]+\]:\d+|\S+:\d+)',
  ).firstMatch(cmd);
  if (connectMatch != null) {
    final hp = _parseHostPort(connectMatch.group(2)!);
    if (hp != null) {
      final type = connectMatch.group(1) == '-H'
          ? SshProxyType.http
          : SshProxyType.socks5;
      return SshProxyConfig(type: type, host: hp.$1, port: hp.$2);
    }
  }

  // 3. `socat`: `PROXY:<host>:%h:%p,proxyport=<port>` or `SOCKS5:<host>:%h:%p,socksport=<port>`
  final socatMatch = RegExp(
    r'\b(PROXY|SOCKS5):([^:,]+):[^,\s]+,(?:proxyport|socksport)=(\d+)',
    caseSensitive: false,
  ).firstMatch(cmd);
  if (socatMatch != null) {
    final host = socatMatch.group(2)!.trim();
    final port = int.tryParse(socatMatch.group(3)!);
    if (host.isNotEmpty && port != null && port > 0 && port <= 65535) {
      final type = socatMatch.group(1)!.toUpperCase() == 'PROXY'
          ? SshProxyType.http
          : SshProxyType.socks5;
      return SshProxyConfig(type: type, host: host, port: port);
    }
  }

  return null;
}

/// Parses concrete `Host` blocks from `~/.ssh/config` (including `ProxyJump`
/// and `ProxyCommand` SOCKS5/HTTP proxies).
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
    String curProxyCommand = '';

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
          proxyCommand: curProxyCommand,
          parsedProxy: curProxyCommand.isNotEmpty
              ? parseSshProxyCommand(curProxyCommand)
              : null,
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
        curProxyCommand = '';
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
        } else if (key == 'proxycommand' && curProxyCommand.isEmpty) {
          curProxyCommand = val;
        }
      }
    }
    flush();
    return results;
  } catch (_) {
    return const [];
  }
}

/// Single-subscription buffered reader over a raw TCP [Socket] that preserves
/// any post-handshake bytes (e.g. an immediate SSH server banner) when handing
/// the stream off to `dartssh2`.
class _BufferedSocketReader {
  _BufferedSocketReader(this.socket) {
    _sub = socket.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
    );
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> _sub;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  StreamController<Uint8List>? _forwarded;

  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;

  void _onData(Uint8List chunk) {
    if (_forwarded != null) {
      if (!_forwarded!.isClosed) {
        _forwarded!.add(chunk);
      }
      return;
    }
    if (chunk.isNotEmpty) {
      _buffer.add(chunk);
    }
    _notify();
  }

  void _onError(Object error, StackTrace stackTrace) {
    if (_forwarded != null) {
      if (!_forwarded!.isClosed) {
        _forwarded!.addError(error, stackTrace);
      }
      return;
    }
    _error = error;
    _notify();
  }

  void _onDone() {
    if (_forwarded != null) {
      if (!_forwarded!.isClosed) {
        _forwarded!.close();
      }
      return;
    }
    _done = true;
    _notify();
  }

  void _notify() {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete();
    }
  }

  Future<void> _waitForMore(DateTime deadline) async {
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw TimeoutException(st('代理握手超时'));
    }
    final w = Completer<void>();
    _waiter = w;
    await w.future.timeout(remaining, onTimeout: () {
      if (identical(_waiter, w)) _waiter = null;
      throw TimeoutException(st('代理握手超时'));
    });
  }

  Future<Uint8List> readExact(int count, DateTime deadline) async {
    while (_buffer.length < count) {
      if (_error != null) throw _error!;
      if (_done) {
        throw SocketException(st('代理连接在握手完成前已关闭'));
      }
      await _waitForMore(deadline);
    }
    final all = _buffer.takeBytes();
    if (all.length == count) return all;
    final out = Uint8List.sublistView(all, 0, count);
    _buffer.add(Uint8List.sublistView(all, count));
    return Uint8List.fromList(out);
  }

  Future<Uint8List> readUntil(
    List<int> delimiter,
    DateTime deadline, {
    int maxBytes = 16384,
  }) async {
    while (true) {
      final current = _buffer.toBytes();
      final idx = _indexOfBytes(current, delimiter);
      if (idx >= 0) {
        final end = idx + delimiter.length;
        final all = _buffer.takeBytes();
        if (end < all.length) {
          _buffer.add(Uint8List.sublistView(all, end));
        }
        return Uint8List.fromList(Uint8List.sublistView(all, 0, end));
      }
      if (current.length > maxBytes) {
        throw SocketException(st('HTTP 代理响应头过长'));
      }
      if (_error != null) throw _error!;
      if (_done) {
        throw SocketException(st('HTTP 代理在返回完整响应前关闭了连接'));
      }
      await _waitForMore(deadline);
    }
  }

  static int _indexOfBytes(Uint8List haystack, List<int> needle) {
    if (needle.isEmpty || haystack.length < needle.length) return -1;
    final limit = haystack.length - needle.length;
    for (int i = 0; i <= limit; i++) {
      bool matched = true;
      for (int j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          matched = false;
          break;
        }
      }
      if (matched) return i;
    }
    return -1;
  }

  /// Transitions the socket from handshake mode to streaming [SSHSocket] mode.
  StreamController<Uint8List> detachToStreamController() {
    final controller = StreamController<Uint8List>(
      onPause: () => _sub.pause(),
      onResume: () => _sub.resume(),
      onCancel: () => _sub.cancel(),
    );
    _forwarded = controller;
    if (_buffer.isNotEmpty) {
      controller.add(_buffer.takeBytes());
    }
    if (_error != null) {
      controller.addError(_error!);
    }
    if (_done) {
      controller.close();
    }
    return controller;
  }

  Future<void> abort() async {
    try {
      await _sub.cancel();
    } catch (_) {}
    try {
      socket.destroy();
    } catch (_) {}
  }
}

/// Pure-Dart [SSHSocket] backed by a TCP socket tunneled through a SOCKS5 or
/// HTTP CONNECT proxy.
class _ProxiedSshSocket implements SSHSocket {
  _ProxiedSshSocket(this._socket, this._controller);

  final Socket _socket;
  final StreamController<Uint8List> _controller;

  @override
  Stream<Uint8List> get stream => _controller.stream;

  @override
  StreamSink<List<int>> get sink => _socket;

  @override
  Future<void> get done => _socket.done;

  @override
  Future<void> close() async {
    await _socket.close();
  }

  @override
  void destroy() {
    _socket.destroy();
    if (!_controller.isClosed) {
      _controller.close();
    }
  }

  @override
  Future<void> flush() async {
    await _socket.flush();
  }
}

String _socks5ReplyMessage(int code) {
  return switch (code) {
    0x01 => st('一般性代理服务器故障'),
    0x02 => st('代理规则禁止连接目标地址'),
    0x03 => st('目标网络不可达'),
    0x04 => st('目标主机不可达'),
    0x05 => st('目标主机拒绝连接'),
    0x06 => st('TTL 已过期'),
    0x07 => st('代理不支持 CONNECT 命令'),
    0x08 => st('代理不支持该地址类型'),
    _ => st('错误码 0x{code}', {'code': code.toRadixString(16).padLeft(2, '0')}),
  };
}

/// Opens a TCP tunnel to [targetHost]:[targetPort] through a SOCKS5 (RFC 1928 /
/// RFC 1929) or HTTP CONNECT proxy and returns a ready [SSHSocket].
Future<SSHSocket> connectViaSshProxy(
  SshProxyConfig proxy,
  String targetHost,
  int targetPort, {
  Duration timeout = const Duration(seconds: 12),
}) async {
  if (!proxy.isValid) {
    throw FormatException(st('代理服务器地址或端口无效'));
  }
  final deadline = DateTime.now().add(timeout);
  final socket = await Socket.connect(
    proxy.host.trim(),
    proxy.port,
    timeout: timeout,
  );
  socket.setOption(SocketOption.tcpNoDelay, true);
  final reader = _BufferedSocketReader(socket);

  try {
    if (proxy.type == SshProxyType.socks5) {
      await _handshakeSocks5(
        socket,
        reader,
        proxy,
        targetHost,
        targetPort,
        deadline,
      );
    } else {
      await _handshakeHttpConnect(
        socket,
        reader,
        proxy,
        targetHost,
        targetPort,
        deadline,
      );
    }
    final controller = reader.detachToStreamController();
    return _ProxiedSshSocket(socket, controller);
  } catch (_) {
    await reader.abort();
    rethrow;
  }
}

Future<void> _handshakeSocks5(
  Socket socket,
  _BufferedSocketReader reader,
  SshProxyConfig proxy,
  String targetHost,
  int targetPort,
  DateTime deadline,
) async {
  final hasAuth = proxy.username.isNotEmpty || proxy.password.isNotEmpty;
  socket.add(
    hasAuth ? const [0x05, 0x02, 0x00, 0x02] : const [0x05, 0x01, 0x00],
  );
  await socket.flush();

  final greetingResp = await reader.readExact(2, deadline);
  if (greetingResp[0] != 0x05) {
    throw SocketException(
      st('SOCKS5 代理协议版本不匹配 (0x{ver})', {'ver': greetingResp[0].toRadixString(16)}),
    );
  }
  final method = greetingResp[1];
  if (method == 0xFF) {
    throw SocketException(st('SOCKS5 代理拒绝了认证方式（可能需要用户名与密码）'));
  }
  if (method == 0x02) {
    final userBytes = utf8.encode(proxy.username);
    final passBytes = utf8.encode(proxy.password);
    if (userBytes.length > 255 || passBytes.length > 255) {
      throw FormatException(st('SOCKS5 用户名或密码超过 255 字节'));
    }
    final authReq = BytesBuilder(copy: false)
      ..addByte(0x01)
      ..addByte(userBytes.length)
      ..add(userBytes)
      ..addByte(passBytes.length)
      ..add(passBytes);
    socket.add(authReq.takeBytes());
    await socket.flush();

    final authResp = await reader.readExact(2, deadline);
    if (authResp[1] != 0x00) {
      throw SocketException(st('SOCKS5 代理用户名或密码认证失败'));
    }
  } else if (method != 0x00) {
    throw SocketException(
      st('SOCKS5 代理返回了不支持的认证方式 (0x{method})', {'method': method.toRadixString(16)}),
    );
  }

  final req = BytesBuilder(copy: false)
    ..addByte(0x05)
    ..addByte(0x01) // CONNECT
    ..addByte(0x00); // RSV

  final parsedIp = InternetAddress.tryParse(targetHost);
  if (parsedIp != null && parsedIp.type == InternetAddressType.IPv4) {
    req.addByte(0x01);
    req.add(parsedIp.rawAddress);
  } else if (parsedIp != null && parsedIp.type == InternetAddressType.IPv6) {
    req.addByte(0x04);
    req.add(parsedIp.rawAddress);
  } else {
    final hostBytes = utf8.encode(targetHost);
    if (hostBytes.isEmpty || hostBytes.length > 255) {
      throw FormatException(st('目标主机名长度无效'));
    }
    req.addByte(0x03); // DOMAINNAME (remote DNS resolution)
    req.addByte(hostBytes.length);
    req.add(hostBytes);
  }
  req.addByte((targetPort >> 8) & 0xFF);
  req.addByte(targetPort & 0xFF);

  socket.add(req.takeBytes());
  await socket.flush();

  final header = await reader.readExact(4, deadline);
  if (header[0] != 0x05) {
    throw SocketException(st('SOCKS5 代理响应格式无效'));
  }
  if (header[1] != 0x00) {
    throw SocketException(
      st('SOCKS5 代理连接失败：{reason}', {'reason': _socks5ReplyMessage(header[1])}),
    );
  }

  final atyp = header[3];
  if (atyp == 0x01) {
    await reader.readExact(6, deadline); // 4B IPv4 + 2B port
  } else if (atyp == 0x04) {
    await reader.readExact(18, deadline); // 16B IPv6 + 2B port
  } else if (atyp == 0x03) {
    final lenByte = await reader.readExact(1, deadline);
    await reader.readExact(lenByte[0] + 2, deadline);
  } else {
    throw SocketException(
      st('SOCKS5 代理返回了未知地址类型 (0x{atyp})', {'atyp': atyp.toRadixString(16)}),
    );
  }
}

Future<void> _handshakeHttpConnect(
  Socket socket,
  _BufferedSocketReader reader,
  SshProxyConfig proxy,
  String targetHost,
  int targetPort,
  DateTime deadline,
) async {
  final formattedHost = (targetHost.contains(':') && !targetHost.startsWith('['))
      ? '[$targetHost]'
      : targetHost;
  final authority = '$formattedHost:$targetPort';
  final sb = StringBuffer()
    ..write('CONNECT $authority HTTP/1.1\r\n')
    ..write('Host: $authority\r\n')
    ..write('Proxy-Connection: Keep-Alive\r\n');
  if (proxy.username.isNotEmpty || proxy.password.isNotEmpty) {
    final creds =
        base64Encode(utf8.encode('${proxy.username}:${proxy.password}'));
    sb.write('Proxy-Authorization: Basic $creds\r\n');
  }
  sb.write('\r\n');

  socket.add(utf8.encode(sb.toString()));
  await socket.flush();

  final respBytes = await reader.readUntil(const [13, 10, 13, 10], deadline);
  final respText = utf8.decode(respBytes, allowMalformed: true);
  final statusLine = respText.split('\r\n').first.trim();
  final match = RegExp(r'^HTTP/\d+\.\d+\s+(\d{3})').firstMatch(statusLine);
  final code = match != null ? int.tryParse(match.group(1)!) : null;
  if (code == null || code < 200 || code >= 300) {
    throw SocketException(
      st('HTTP 代理 CONNECT 失败：{status}', {
        'status': statusLine.isNotEmpty ? statusLine : st('无效响应'),
      }),
    );
  }
}

/// Connects an authenticated [SSHClient] directly, via a SOCKS5/HTTP proxy,
/// and/or via a `ProxyJump` bastion.
class SolunarSshClientFactory {
  static Future<SolunarSshConnection> connect(
    SshConnectionProfile profile, {
    Duration timeout = const Duration(seconds: 12),
    SshHostKeyVerifyCallback? onVerifyHostKey,
  }) async {
    final host = profile.host.trim();
    if (host.isEmpty) {
      throw FormatException(st('SSH 主机地址不能为空'));
    }
    final user = profile.username.trim();
    if (user.isEmpty) {
      throw FormatException(st('SSH 用户名不能为空'));
    }

    SSHClient? jumpClient;
    SSHSocket socket;

    if (profile.jumpHost != null && profile.jumpHost!.host.trim().isNotEmpty) {
      // If a proxy is configured on the outer profile and the jump host does
      // not override it, route the bastion connection through the proxy.
      final effectiveJump = (profile.jumpHost!.proxy == null &&
              profile.proxy != null &&
              profile.proxy!.isValid)
          ? profile.jumpHost!.copyWith(proxy: profile.proxy)
          : profile.jumpHost!;
      final jumpConn = await connect(
        effectiveJump,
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
    } else if (profile.proxy != null && profile.proxy!.isValid) {
      socket = await connectViaSshProxy(
        profile.proxy!,
        host,
        profile.port,
        timeout: timeout,
      );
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
        throw FileSystemException(st('找不到私钥文件'), keyPath);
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
    terminal.write('\r\n\x1b[33m[SSH] ${st('会话已结束')}\x1b[0m\r\n');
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
