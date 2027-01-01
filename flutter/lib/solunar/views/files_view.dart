import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../i18n/solunar_i18n.dart';
import '../services/solunar_ssh_service.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';
import '../widgets/solunar_dual_connect_panel.dart';
import '../widgets/solunar_ssh_host_key_dialog.dart';

enum _SftpSortBy { name, size, modified }

enum _SftpLocationMode { bread, pathInput, search }

enum _SftpConflictChoice { overwrite, skip, overwriteAll, skipAll, cancel }

class _ConflictBatchState {
  bool overwriteAll = false;
  bool skipAll = false;
  bool cancelled = false;
}

class FilesView extends StatefulWidget {
  const FilesView({
    super.key,
    required this.state,
    this.initialConnection,
    this.onRequestClose,
  });

  final SolunarAppState state;

  /// When non-null, mounts directly as a persistent SFTP session tab.
  final SolunarSshConnection? initialConnection;
  final VoidCallback? onRequestClose;

  @override
  State<FilesView> createState() => _FilesViewState();
}

class _SftpTransferItem {
  _SftpTransferItem({
    required this.name,
    required this.isUpload,
    required this.totalBytes,
  });

  final String name;
  final bool isUpload;
  final int totalBytes;
  int transferredBytes = 0;
  bool done = false;
  bool cancelled = false;
  String? error;
  DateTime startedAt = DateTime.now();

  double get progress {
    if (done) return 1.0;
    if (totalBytes <= 0) return 0.0;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  double get speedBytesPerSec {
    if (done || cancelled || error != null || transferredBytes <= 0) return 0;
    final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
    if (elapsedMs <= 0) return 0;
    return transferredBytes / (elapsedMs / 1000.0);
  }
}

class _FilesViewState extends State<FilesView> {
  SolunarToolTransport _transport = SolunarToolTransport.solunar;
  SolunarSshConnection? _sshConn;
  SftpClient? _sftpClient;
  SshConnectionProfile? _activeProfile;
  bool _sshConnecting = false;
  String? _sshError;
  bool _draggingOverRemote = false;

  String _localPath = '';
  String _remotePath = '/';
  String _localHome = '';
  String _remoteHome = '/';
  final List<String> _localHistory = [];
  final List<String> _remoteHistory = [];
  bool _localShowHidden = false;
  bool _remoteShowHidden = false;
  _SftpSortBy _localSortBy = _SftpSortBy.name;
  bool _localSortAsc = true;
  _SftpSortBy _remoteSortBy = _SftpSortBy.name;
  bool _remoteSortAsc = true;

  List<SshFileItem> _localItems = [];
  List<SshFileItem> _remoteItems = [];
  bool _loadingLocal = false;
  bool _loadingRemote = false;
  final List<_SftpTransferItem> _transfers = [];

  @override
  void initState() {
    super.initState();
    _localHome = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    _localPath = _localHome;
    final initial = widget.initialConnection;
    if (initial != null) {
      _sshConn = initial;
      _activeProfile = initial.profile;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _initSftpFromConnection(initial);
        }
      });
    }
  }

  Future<void> _initSftpFromConnection(SolunarSshConnection conn) async {
    setState(() {
      _sshConnecting = true;
      _sshError = null;
    });
    try {
      final sftp = await conn.client.sftp();
      String initialRemote = '/';
      try {
        initialRemote = await sftp.absolute('.');
      } catch (_) {}
      if (!mounted) {
        await sftp.close();
        return;
      }
      setState(() {
        _sftpClient = sftp;
        _remoteHome = initialRemote;
        _remotePath = initialRemote;
        _remoteHistory.clear();
        _localHistory.clear();
        _sshConnecting = false;
      });
      await Future.wait([_refreshLocal(), _refreshRemote()]);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sshConnecting = false;
        _sshError = e.toString();
      });
    }
  }

  @override
  void dispose() {
    _teardownSftp(notify: false);
    super.dispose();
  }

  String _localOsLabel() {
    if (Platform.isMacOS) return 'macOS';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isLinux) return 'Linux';
    return Platform.operatingSystem;
  }

  Future<void> _connectSftp(SshConnectionProfile profile) async {
    setState(() {
      _sshConnecting = true;
      _sshError = null;
    });
    try {
      final conn = await SolunarSshClientFactory.connect(
        profile,
        onVerifyHostKey: (prompt) => showSshHostKeyDialog(context, prompt),
      );
      if (!mounted) {
        await conn.disconnect();
        return;
      }
      final via =
          profile.jumpLabel != null ? ' (via ${profile.jumpLabel})' : '';
      if (widget.state.isLiveBackend && widget.initialConnection == null) {
        setState(() {
          _sshConnecting = false;
          _sshError = null;
        });
        widget.state.openSshSessionTab(
          profile: profile,
          connection: conn,
          mode: 'sftp',
        );
        widget.state.showToast(
          st('已通过 SFTP 连接 {target}', {'target': '${profile.displayLabel}$via'}),
        );
        return;
      }
      final sftp = await conn.client.sftp();
      String initialRemote = '/';
      try {
        initialRemote = await sftp.absolute('.');
      } catch (_) {}
      if (!mounted) {
        await sftp.close();
        await conn.disconnect();
        return;
      }
      setState(() {
        _sshConn = conn;
        _sftpClient = sftp;
        _activeProfile = profile;
        _remoteHome = initialRemote;
        _remotePath = initialRemote;
        _remoteHistory.clear();
        _localHistory.clear();
        _sshConnecting = false;
      });
      await Future.wait([_refreshLocal(), _refreshRemote()]);
      widget.state.showToast(
        st('已通过 SFTP 连接 {target}', {'target': '${profile.displayLabel}$via'}),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sshConnecting = false;
        _sshError = e.toString();
      });
    }
  }

  Future<void> _teardownSftp({bool notify = true}) async {
    final oldSftp = _sftpClient;
    final oldConn = _sshConn;
    _sftpClient = null;
    _sshConn = null;
    _activeProfile = null;
    _remoteItems = [];
    _transfers.clear();
    if (notify && mounted) setState(() {});
    try {
      await oldSftp?.close();
    } catch (_) {}
    await oldConn?.release();
  }

  void _sortItems(List<SshFileItem> items, _SftpSortBy sortBy, bool asc) {
    items.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      int cmp;
      switch (sortBy) {
        case _SftpSortBy.size:
          cmp = a.sizeBytes.compareTo(b.sizeBytes);
          break;
        case _SftpSortBy.modified:
          final am = a.modified?.millisecondsSinceEpoch ?? 0;
          final bm = b.modified?.millisecondsSinceEpoch ?? 0;
          cmp = am.compareTo(bm);
          break;
        case _SftpSortBy.name:
          cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          break;
      }
      return asc ? cmp : -cmp;
    });
  }

  Future<void> _refreshLocal() async {
    setState(() => _loadingLocal = true);
    try {
      final dir = Directory(_localPath);
      final entities = await dir.list(followLinks: false).toList();
      final items = <SshFileItem>[];
      for (final e in entities) {
        try {
          final name = e.uri.pathSegments
                  .where((p) => p.isNotEmpty)
                  .lastOrNull ??
              e.path;
          if (!_localShowHidden && name.startsWith('.')) continue;
          final stat = await e.stat();
          items.add(
            SshFileItem(
              name: name,
              fullPath: e.path,
              isDir: stat.type == FileSystemEntityType.directory,
              sizeBytes: stat.type == FileSystemEntityType.directory
                  ? -1
                  : stat.size,
              modified: stat.modified,
            ),
          );
        } catch (_) {}
      }
      _sortItems(items, _localSortBy, _localSortAsc);
      if (!mounted) return;
      setState(() {
        _localItems = items;
        _loadingLocal = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingLocal = false);
      widget.state.showToast(st('读取本地目录失败：{err}', {'err': '$e'}));
    }
  }

  Future<void> _refreshRemote() async {
    final sftp = _sftpClient;
    if (sftp == null) return;
    setState(() => _loadingRemote = true);
    try {
      final entries = await sftp.listdir(_remotePath);
      final items = <SshFileItem>[];
      for (final entry in entries) {
        final name = entry.filename;
        if (name == '.' || name == '..') continue;
        if (!_remoteShowHidden && name.startsWith('.')) continue;
        final isDir = entry.attr.isDirectory;
        final sep = _remotePath.endsWith('/') ? '' : '/';
        final full = '$_remotePath$sep$name';
        final mtime = entry.attr.modifyTime != null
            ? DateTime.fromMillisecondsSinceEpoch(entry.attr.modifyTime! * 1000)
            : null;
        items.add(
          SshFileItem(
            name: name,
            fullPath: full,
            isDir: isDir,
            sizeBytes: isDir ? -1 : (entry.attr.size ?? 0),
            modified: mtime,
          ),
        );
      }
      _sortItems(items, _remoteSortBy, _remoteSortAsc);
      if (!mounted) return;
      setState(() {
        _remoteItems = items;
        _loadingRemote = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingRemote = false);
      widget.state.showToast(st('读取远程目录失败：{err}', {'err': '$e'}));
    }
  }

  void _navigateLocal(String nextPath, {bool recordHistory = true}) {
    if (nextPath.isEmpty || nextPath == _localPath) return;
    if (recordHistory) _localHistory.add(_localPath);
    _localPath = nextPath;
    _refreshLocal();
  }

  void _navigateRemote(String nextPath, {bool recordHistory = true}) {
    if (nextPath.isEmpty || nextPath == _remotePath) return;
    if (recordHistory) _remoteHistory.add(_remotePath);
    _remotePath = nextPath;
    _refreshRemote();
  }

  void _goLocalParent() {
    final parent = Directory(_localPath).parent.path;
    if (parent != _localPath) {
      _navigateLocal(parent);
    }
  }

  void _goRemoteParent() {
    if (_remotePath == '/' || _remotePath.isEmpty) return;
    final trimmed = _remotePath.endsWith('/')
        ? _remotePath.substring(0, _remotePath.length - 1)
        : _remotePath;
    final idx = trimmed.lastIndexOf('/');
    _navigateRemote(idx <= 0 ? '/' : trimmed.substring(0, idx));
  }

  void _goLocalBack() {
    if (_localHistory.isEmpty) return;
    _navigateLocal(_localHistory.removeLast(), recordHistory: false);
  }

  void _goRemoteBack() {
    if (_remoteHistory.isEmpty) return;
    _navigateRemote(_remoteHistory.removeLast(), recordHistory: false);
  }

  String _joinRemote(String base, String name) {
    final sep = base.endsWith('/') ? '' : '/';
    return '$base$sep$name';
  }

  String _joinLocal(String base, String name) {
    final sep = base.endsWith(Platform.pathSeparator)
        ? ''
        : Platform.pathSeparator;
    return '$base$sep$name';
  }

  Future<void> _ensureRemoteDir(SftpClient sftp, String remoteDir) async {
    try {
      await sftp.mkdir(remoteDir);
    } catch (_) {
      // Directory may already exist.
    }
  }

  Future<bool> _resolveConflict({
    required String fileName,
    required bool isUpload,
    required _ConflictBatchState batch,
  }) async {
    if (batch.cancelled) return false;
    if (batch.overwriteAll) return true;
    if (batch.skipAll) return false;
    if (!mounted) return false;

    final c = context.solunar;
    final choice = await showDialog<_SftpConflictChoice>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.bgSurfaceElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: c.borderDefault),
        ),
        title: Text(
          st('目标文件已存在'),
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
          ),
        ),
        content: Text(
          isUpload
              ? st('远程目录中已存在同名文件「{name}」，是否覆盖？', {'name': fileName})
              : st('本地目录中已存在同名文件「{name}」，是否覆盖？', {'name': fileName}),
          style: TextStyle(fontSize: 13, color: c.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(_SftpConflictChoice.cancel),
            child: Text(st('取消'), style: TextStyle(color: c.textTertiary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(_SftpConflictChoice.skip),
            child: Text(st('跳过'), style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(_SftpConflictChoice.skipAll),
            child: Text(st('全部跳过'), style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(ctx).pop(_SftpConflictChoice.overwrite),
            child: Text(st('覆盖'), style: TextStyle(color: c.accentPrimary)),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(ctx).pop(_SftpConflictChoice.overwriteAll),
            child: Text(
              st('全部覆盖'),
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: c.accentPrimary,
              ),
            ),
          ),
        ],
      ),
    );

    switch (choice) {
      case _SftpConflictChoice.overwrite:
        return true;
      case _SftpConflictChoice.overwriteAll:
        batch.overwriteAll = true;
        return true;
      case _SftpConflictChoice.skip:
        return false;
      case _SftpConflictChoice.skipAll:
        batch.skipAll = true;
        return false;
      case _SftpConflictChoice.cancel:
      case null:
        batch.cancelled = true;
        return false;
    }
  }

  Future<void> _uploadSingleFile(
    SftpClient sftp,
    File localFile,
    String remoteTarget,
    String displayName,
    int totalBytes,
    _ConflictBatchState conflictBatch, {
    bool checkConflict = true,
  }) async {
    if (conflictBatch.cancelled) return;
    if (checkConflict) {
      bool exists = false;
      try {
        await sftp.stat(remoteTarget);
        exists = true;
      } catch (_) {}
      if (exists) {
        final ok = await _resolveConflict(
          fileName: displayName,
          isUpload: true,
          batch: conflictBatch,
        );
        if (!ok) return;
      }
    }
    final task = _SftpTransferItem(
      name: displayName,
      isUpload: true,
      totalBytes: totalBytes,
    );
    setState(() => _transfers.add(task));
    SftpFile? remoteFile;
    try {
      remoteFile = await sftp.open(
        remoteTarget,
        mode: SftpFileOpenMode.create |
            SftpFileOpenMode.truncate |
            SftpFileOpenMode.write,
      );
      final stream = localFile.openRead().asyncMap((chunk) {
        if (task.cancelled) {
          throw StateError('__sftp_cancelled__');
        }
        return Uint8List.fromList(chunk);
      });
      await remoteFile.write(
        stream,
        onProgress: (bytes) {
          if (!mounted) return;
          setState(() => task.transferredBytes = bytes);
        },
      );
      await remoteFile.close();
      if (mounted && !task.cancelled) {
        setState(() => task.done = true);
      }
    } catch (e) {
      try {
        await remoteFile?.close();
      } catch (_) {}
      if (mounted) {
        setState(() {
          if (task.cancelled) {
            task.error = st('已取消');
          } else {
            task.error = e.toString();
          }
        });
      }
    }
  }

  Future<void> _uploadDirectory(
    SftpClient sftp,
    Directory localDir,
    String remoteDir,
    _ConflictBatchState conflictBatch,
  ) async {
    if (conflictBatch.cancelled) return;
    await _ensureRemoteDir(sftp, remoteDir);
    final entities = await localDir.list(followLinks: false).toList();
    for (final entity in entities) {
      if (conflictBatch.cancelled) return;
      final name = entity.uri.pathSegments.where((p) => p.isNotEmpty).lastOrNull ??
          entity.path;
      final target = _joinRemote(remoteDir, name);
      if (entity is Directory) {
        await _uploadDirectory(sftp, entity, target, conflictBatch);
      } else if (entity is File) {
        int size = 0;
        try {
          size = await entity.length();
        } catch (_) {}
        await _uploadSingleFile(
          sftp,
          entity,
          target,
          name,
          size,
          conflictBatch,
        );
      }
    }
  }

  Future<void> _uploadLocalPaths(List<String> paths) async {
    final sftp = _sftpClient;
    if (sftp == null || paths.isEmpty) return;
    final batch = _ConflictBatchState();
    for (final p in paths) {
      if (batch.cancelled) break;
      final type = await FileSystemEntity.type(p, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        final dir = Directory(p);
        final name = dir.uri.pathSegments.where((e) => e.isNotEmpty).lastOrNull ??
            dir.path.split(Platform.pathSeparator).last;
        await _uploadDirectory(
          sftp,
          dir,
          _joinRemote(_remotePath, name),
          batch,
        );
      } else if (type == FileSystemEntityType.file) {
        final f = File(p);
        final name = f.uri.pathSegments.where((e) => e.isNotEmpty).lastOrNull ??
            f.path.split(Platform.pathSeparator).last;
        int size = 0;
        try {
          size = await f.length();
        } catch (_) {}
        await _uploadSingleFile(
          sftp,
          f,
          _joinRemote(_remotePath, name),
          name,
          size,
          batch,
        );
      }
    }
    await _refreshRemote();
  }

  Future<void> _uploadSelected() async {
    final sftp = _sftpClient;
    if (sftp == null) return;
    final selected = _localItems.where((f) => f.selected).toList();
    if (selected.isEmpty) {
      widget.state.showToast(st('请先在左侧选中要上传的文件或文件夹'));
      return;
    }
    final batch = _ConflictBatchState();
    for (final item in selected) {
      if (batch.cancelled) break;
      final remoteTarget = _joinRemote(_remotePath, item.name);
      if (item.isDir) {
        await _uploadDirectory(
          sftp,
          Directory(item.fullPath),
          remoteTarget,
          batch,
        );
      } else {
        await _uploadSingleFile(
          sftp,
          File(item.fullPath),
          remoteTarget,
          item.name,
          item.sizeBytes,
          batch,
        );
      }
    }
    await _refreshRemote();
  }

  Future<void> _downloadSingleFile(
    SftpClient sftp,
    String remotePath,
    String localTarget,
    String displayName,
    int totalBytes,
    _ConflictBatchState conflictBatch, {
    bool checkConflict = true,
  }) async {
    if (conflictBatch.cancelled) return;
    if (checkConflict && await File(localTarget).exists()) {
      final ok = await _resolveConflict(
        fileName: displayName,
        isUpload: false,
        batch: conflictBatch,
      );
      if (!ok) return;
    }
    final task = _SftpTransferItem(
      name: displayName,
      isUpload: false,
      totalBytes: totalBytes,
    );
    setState(() => _transfers.add(task));
    SftpFile? remoteFile;
    IOSink? sink;
    try {
      remoteFile = await sftp.open(remotePath);
      sink = File(localTarget).openWrite();
      int received = 0;
      await for (final chunk in remoteFile.read()) {
        if (task.cancelled) {
          throw StateError('__sftp_cancelled__');
        }
        sink.add(chunk);
        received += chunk.length;
        if (mounted) {
          setState(() => task.transferredBytes = received);
        }
      }
      await sink.flush();
      await sink.close();
      await remoteFile.close();
      if (mounted && !task.cancelled) {
        setState(() => task.done = true);
      }
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        await remoteFile?.close();
      } catch (_) {}
      if (task.cancelled) {
        try {
          await File(localTarget).delete();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          task.error = task.cancelled ? st('已取消') : e.toString();
        });
      }
    }
  }

  Future<void> _downloadDirectory(
    SftpClient sftp,
    String remoteDir,
    String localDir,
    _ConflictBatchState conflictBatch,
  ) async {
    if (conflictBatch.cancelled) return;
    await Directory(localDir).create(recursive: true);
    final entries = await sftp.listdir(remoteDir);
    for (final entry in entries) {
      if (conflictBatch.cancelled) return;
      final name = entry.filename;
      if (name == '.' || name == '..') continue;
      final rPath = _joinRemote(remoteDir, name);
      final lPath = _joinLocal(localDir, name);
      if (entry.attr.isDirectory) {
        await _downloadDirectory(sftp, rPath, lPath, conflictBatch);
      } else {
        await _downloadSingleFile(
          sftp,
          rPath,
          lPath,
          name,
          entry.attr.size ?? 0,
          conflictBatch,
        );
      }
    }
  }

  Future<void> _downloadSelected() async {
    final sftp = _sftpClient;
    if (sftp == null) return;
    final selected = _remoteItems.where((f) => f.selected).toList();
    if (selected.isEmpty) {
      widget.state.showToast(st('请先在右侧选中要下载的文件或文件夹'));
      return;
    }
    final batch = _ConflictBatchState();
    for (final item in selected) {
      if (batch.cancelled) break;
      final localTarget = _joinLocal(_localPath, item.name);
      if (item.isDir) {
        await _downloadDirectory(sftp, item.fullPath, localTarget, batch);
      } else {
        await _downloadSingleFile(
          sftp,
          item.fullPath,
          localTarget,
          item.name,
          item.sizeBytes,
          batch,
        );
      }
    }
    await _refreshLocal();
  }

  Future<void> _openWithSystemEditor(String filePath) async {
    if (Platform.isMacOS) {
      await Process.run('open', [filePath]);
    } else if (Platform.isWindows) {
      await Process.run('cmd', ['/c', 'start', '', filePath], runInShell: true);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', [filePath]);
    }
  }

  Future<void> _editRemoteFile(SshFileItem item) async {
    final sftp = _sftpClient;
    if (sftp == null || item.isDir) return;
    const maxBytes = 5 * 1024 * 1024;
    if (item.sizeBytes > maxBytes) {
      widget.state.showToast(st('文件超过 5 MB，建议先下载到本机再编辑'));
      return;
    }
    Directory? tempDir;
    try {
      tempDir = await Directory.systemTemp.createTemp('solunar_sftp_edit_');
      final tempFilePath = _joinLocal(tempDir.path, item.name);
      final tempFile = File(tempFilePath);
      final remoteFile = await sftp.open(item.fullPath);
      final sink = tempFile.openWrite();
      await for (final chunk in remoteFile.read()) {
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      await remoteFile.close();

      await _openWithSystemEditor(tempFilePath);
      if (!mounted) return;

      final c = context.solunar;
      final action = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          backgroundColor: c.bgSurfaceElevated,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: c.borderDefault),
          ),
          title: Text(
            st('正在编辑远程文件'),
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: c.textPrimary,
            ),
          ),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: c.bgInput,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: c.borderSubtle),
                  ),
                  child: Text(
                    item.fullPath,
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontFamilyFallback: SolunarTheme.monoFontFallback,
                      fontSize: 11.5,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  st('已使用系统默认编辑器打开。保存修改后点击「上传更改」即可同步回远程服务器。'),
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.5,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('discard'),
              child: Text(st('放弃'), style: TextStyle(color: c.textTertiary)),
            ),
            TextButton(
              onPressed: () => _openWithSystemEditor(tempFilePath),
              child: Text(
                st('重新打开'),
                style: TextStyle(color: c.textSecondary),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('upload'),
              child: Text(
                st('上传更改'),
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: c.accentPrimary,
                ),
              ),
            ),
          ],
        ),
      );

      if (action == 'upload' && _sftpClient != null) {
        final size = await tempFile.length();
        await _uploadSingleFile(
          _sftpClient!,
          tempFile,
          item.fullPath,
          item.name,
          size,
          _ConflictBatchState(),
          checkConflict: false,
        );
        await _refreshRemote();
        widget.state.showToast(
          st('已将修改同步到远程：{name}', {'name': item.name}),
        );
      }
    } catch (e) {
      widget.state.showToast(st('编辑远程文件失败：{err}', {'err': '$e'}));
    } finally {
      try {
        await tempDir?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _createFolder({required bool remote}) async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(remote ? st('新建远程文件夹') : st('新建本地文件夹')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            hintText: st('输入新文件夹名称'),
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(st('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: Text(st('创建')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty) return;

    try {
      if (remote) {
        final sftp = _sftpClient;
        if (sftp == null) return;
        final sep = _remotePath.endsWith('/') ? '' : '/';
        await sftp.mkdir('$_remotePath$sep$name');
        await _refreshRemote();
      } else {
        final sep = _localPath.endsWith(Platform.pathSeparator)
            ? ''
            : Platform.pathSeparator;
        await Directory('$_localPath$sep$name').create();
        await _refreshLocal();
      }
    } catch (e) {
      widget.state.showToast(st('创建文件夹失败：{err}', {'err': '$e'}));
    }
  }

  Future<void> _deleteSelected({required bool remote}) async {
    final list = remote ? _remoteItems : _localItems;
    final selected = list.where((f) => f.selected).toList();
    if (selected.isEmpty) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          selected.length > 1
              ? st('删除选中的 {n} 项', {'n': '${selected.length}'})
              : st('删除'),
        ),
        content: Text(
          selected.length == 1
              ? selected.first.name
              : st('{n} 项', {'n': '${selected.length}'}),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(st('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(st('删除')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      if (remote) {
        final sftp = _sftpClient;
        if (sftp == null) return;
        for (final item in selected) {
          await _deleteRemoteEntry(sftp, item.fullPath, isDir: item.isDir);
        }
        await _refreshRemote();
      } else {
        for (final item in selected) {
          if (item.isDir) {
            await Directory(item.fullPath).delete(recursive: true);
          } else {
            await File(item.fullPath).delete();
          }
        }
        await _refreshLocal();
      }
    } catch (e) {
      widget.state.showToast('$e');
    }
  }

  /// Recursively removes a remote SFTP file or directory. Standard SFTP
  /// `rmdir` rejects non-empty directories, so children must be deleted first.
  /// Symlinks are unlinked directly without recursing into their targets.
  Future<void> _deleteRemoteEntry(
    SftpClient sftp,
    String fullPath, {
    required bool isDir,
  }) async {
    if (!isDir) {
      await sftp.remove(fullPath);
      return;
    }
    final entries = await sftp.listdir(fullPath);
    for (final entry in entries) {
      final name = entry.filename;
      if (name == '.' || name == '..') continue;
      final childPath = fullPath == '/' || fullPath.endsWith('/')
          ? '$fullPath$name'
          : '$fullPath/$name';
      final isLink = entry.attr.isSymbolicLink;
      if (entry.attr.isDirectory && !isLink) {
        await _deleteRemoteEntry(sftp, childPath, isDir: true);
      } else {
        await sftp.remove(childPath);
      }
    }
    await sftp.rmdir(fullPath);
  }

  Future<void> _renameItem(SshFileItem item, {required bool remote}) async {
    final ctrl = TextEditingController(text: item.name);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(st('重命名')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(st('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: Text(st('应用')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (newName == null || newName.isEmpty || newName == item.name) return;

    try {
      if (remote) {
        final sftp = _sftpClient;
        if (sftp == null) return;
        final sep = _remotePath.endsWith('/') ? '' : '/';
        await sftp.rename(item.fullPath, '$_remotePath$sep$newName');
        await _refreshRemote();
      } else {
        final sep = _localPath.endsWith(Platform.pathSeparator)
            ? ''
            : Platform.pathSeparator;
        final target = '$_localPath$sep$newName';
        if (item.isDir) {
          await Directory(item.fullPath).rename(target);
        } else {
          await File(item.fullPath).rename(target);
        }
        await _refreshLocal();
      }
    } catch (e) {
      widget.state.showToast('$e');
    }
  }

  Future<void> _revealLocalPath(String targetPath, {bool isDir = false}) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('open', isDir ? [targetPath] : ['-R', targetPath]);
      } else if (Platform.isWindows) {
        if (isDir) {
          await Process.run('explorer', [targetPath]);
        } else {
          await Process.run('explorer', ['/select,', targetPath]);
        }
      } else if (Platform.isLinux) {
        final dir = isDir ? targetPath : File(targetPath).parent.path;
        await Process.run('xdg-open', [dir]);
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final s = widget.state;

    if (_sftpClient == null) {
      return SolunarDualConnectPanel(
        state: s,
        transport: _transport,
        onTransportChanged: (t) => setState(() {
          _transport = t;
          _sshError = null;
        }),
        title: st('文件传输'),
        subtitle: st('可选择 Solunar 加密通道，或直接通过 SFTP (SSH) 管理远程文件'),
        solunarMode: 'file',
        sshConnecting: _sshConnecting,
        sshError: _sshError,
        onConnectSsh: _connectSftp,
      );
    }

    final targetLabel = _activeProfile?.displayLabel ?? 'SFTP';
    final localSelCount = _localItems.where((f) => f.selected).length;
    final remoteSelCount = _remoteItems.where((f) => f.selected).length;

    return Container(
      color: c.bgWindow,
      child: Column(
        children: [
          // Header bar matching _SolunarEmbeddedChromeWrapper
          Container(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
            decoration: BoxDecoration(
              color: c.bgWindow,
              border: Border(bottom: BorderSide(color: c.borderSubtle)),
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
                            child: Text(
                              '${st('文件传输')} · $targetLabel',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.2,
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: c.statusOnline.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(99),
                              border: Border.all(
                                color: c.statusOnline.withValues(alpha: 0.28),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 5,
                                  height: 5,
                                  decoration: BoxDecoration(
                                    color: c.statusOnline,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  st('已连接'),
                                  style: TextStyle(
                                    fontFamily: SolunarTheme.monoFont,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.statusOnline,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (_activeProfile?.jumpLabel != null) ...[
                            const SizedBox(width: 6),
                            PillTag(label: 'via ${_activeProfile!.jumpLabel}'),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${_activeProfile?.username ?? ''}@${_activeProfile?.host ?? ''}:${_activeProfile?.port ?? 22}',
                        style: TextStyle(
                          fontFamily: SolunarTheme.monoFont,
                          fontSize: 11.5,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                SolunarButton(
                  label: st('远程终端'),
                  icon: Icons.terminal_rounded,
                  small: true,
                  variant: SolunarButtonVariant.secondary,
                  onPressed: () {
                    final conn = _sshConn;
                    final prof = _activeProfile;
                    if (conn != null &&
                        !conn.isClosed &&
                        prof != null &&
                        s.isLiveBackend) {
                      s.openSshSessionTab(
                        profile: prof,
                        connection: conn,
                        mode: 'ssh_terminal',
                      );
                    } else {
                      s.setView(AppView.terminal);
                    }
                  },
                ),
                const SizedBox(width: 8),
                SolunarButton(
                  label: st('断开'),
                  small: true,
                  variant: SolunarButtonVariant.danger,
                  onPressed: () {
                    if (widget.onRequestClose != null) {
                      widget.onRequestClose!();
                    } else {
                      _teardownSftp();
                    }
                  },
                ),
              ],
            ),
          ),
          // Body matching file_manager_page.dart exact padding & layout
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildStatusBar(c),
                  const SizedBox(height: 10),
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: _SftpFilePane(
                            title: '${st('本机')} · ${_localOsLabel()}',
                            isLocal: true,
                            path: _localPath,
                            items: _localItems,
                            loading: _loadingLocal,
                            canGoBack: _localHistory.isNotEmpty,
                            showHidden: _localShowHidden,
                            sortBy: _localSortBy,
                            sortAsc: _localSortAsc,
                            onBack: _goLocalBack,
                            onParent: _goLocalParent,
                            onHome: () => _navigateLocal(_localHome),
                            onRoot: () => _navigateLocal(
                              Platform.isWindows ? 'C:\\' : '/',
                            ),
                            onRefresh: _refreshLocal,
                            onNavigate: _navigateLocal,
                            onToggleHidden: () {
                              setState(() => _localShowHidden = !_localShowHidden);
                              _refreshLocal();
                            },
                            onToggleSort: (target) {
                              setState(() {
                                if (_localSortBy == target) {
                                  _localSortAsc = !_localSortAsc;
                                } else {
                                  _localSortBy = target;
                                  _localSortAsc = true;
                                }
                                _sortItems(_localItems, _localSortBy, _localSortAsc);
                              });
                            },
                            onNewFolder: () => _createFolder(remote: false),
                            onDeleteSelected: () => _deleteSelected(remote: false),
                            onRename: (item) => _renameItem(item, remote: false),
                            onTransfer: _uploadSelected,
                            onRevealLocal: (p, {isDir = false}) =>
                                _revealLocalPath(p, isDir: isDir),
                            onSelectionChanged: () => setState(() {}),
                          ),
                        ),
                        SizedBox(
                          width: 48,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              _SftpTransferArrowButton(
                                icon: Icons.arrow_forward_rounded,
                                tooltip: localSelCount > 0
                                    ? st('上传选中项到远程 ({n} 项)',
                                        {'n': '$localSelCount'})
                                    : st('在左侧选中文件后上传到远程'),
                                enabled: localSelCount > 0,
                                onPressed: _uploadSelected,
                              ),
                              const SizedBox(height: 10),
                              _SftpTransferArrowButton(
                                icon: Icons.arrow_back_rounded,
                                tooltip: remoteSelCount > 0
                                    ? st('下载选中项到本机 ({n} 项)',
                                        {'n': '$remoteSelCount'})
                                    : st('在右侧选中文件后下载到本机'),
                                enabled: remoteSelCount > 0,
                                onPressed: _downloadSelected,
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: DropTarget(
                            onDragEntered: (_) =>
                                setState(() => _draggingOverRemote = true),
                            onDragExited: (_) =>
                                setState(() => _draggingOverRemote = false),
                            onDragDone: (details) async {
                              setState(() => _draggingOverRemote = false);
                              final paths = details.files
                                  .map((f) => f.path)
                                  .where((p) => p.isNotEmpty)
                                  .toList();
                              await _uploadLocalPaths(paths);
                            },
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                _SftpFilePane(
                                  title: '${st('远程')} · $targetLabel',
                                  isLocal: false,
                                  path: _remotePath,
                                  items: _remoteItems,
                                  loading: _loadingRemote,
                                  canGoBack: _remoteHistory.isNotEmpty,
                                  showHidden: _remoteShowHidden,
                                  sortBy: _remoteSortBy,
                                  sortAsc: _remoteSortAsc,
                                  onBack: _goRemoteBack,
                                  onParent: _goRemoteParent,
                                  onHome: () => _navigateRemote(_remoteHome),
                                  onRoot: () => _navigateRemote('/'),
                                  onRefresh: _refreshRemote,
                                  onNavigate: _navigateRemote,
                                  onToggleHidden: () {
                                    setState(() => _remoteShowHidden =
                                        !_remoteShowHidden);
                                    _refreshRemote();
                                  },
                                  onToggleSort: (target) {
                                    setState(() {
                                      if (_remoteSortBy == target) {
                                        _remoteSortAsc = !_remoteSortAsc;
                                      } else {
                                        _remoteSortBy = target;
                                        _remoteSortAsc = true;
                                      }
                                      _sortItems(_remoteItems, _remoteSortBy,
                                          _remoteSortAsc);
                                    });
                                  },
                                  onNewFolder: () =>
                                      _createFolder(remote: true),
                                  onDeleteSelected: () =>
                                      _deleteSelected(remote: true),
                                  onRename: (item) =>
                                      _renameItem(item, remote: true),
                                  onTransfer: _downloadSelected,
                                  onEditRemote: _editRemoteFile,
                                  onSelectionChanged: () => setState(() {}),
                                ),
                                if (_draggingOverRemote)
                                  IgnorePointer(
                                    child: Container(
                                      decoration: BoxDecoration(
                                        color: c.accentPrimary
                                            .withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: c.accentPrimary,
                                          width: 2,
                                        ),
                                      ),
                                      child: Center(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              Icons.cloud_upload_outlined,
                                              size: 40,
                                              color: c.accentPrimary,
                                            ),
                                            const SizedBox(height: 8),
                                            Text(
                                              st('松开即可上传到当前远程目录'),
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w600,
                                                color: c.accentPrimary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  _buildTransferQueue(c),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBar(SolunarColors c) {
    double totalSpeed = 0;
    int activeCount = 0;
    for (final t in _transfers) {
      if (!t.done && t.error == null) {
        activeCount++;
        totalSpeed += t.speedBytesPerSec;
      }
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            decoration: BoxDecoration(
              color: c.accentPrimarySoft,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: c.accentPrimary.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.lock_rounded, size: 12.5, color: c.accentPrimary),
                const SizedBox(width: 5),
                Text(
                  st('● SFTP 已连接'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: c.accentPrimary,
                  ),
                ),
              ],
            ),
          ),
          if (_activeProfile?.jumpLabel != null) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
              decoration: BoxDecoration(
                color: c.accentSolarSoft,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: c.accentSolar.withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                'via ${_activeProfile!.jumpLabel}',
                style: TextStyle(
                  fontFamily: SolunarTheme.monoFont,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: c.accentSolar,
                ),
              ),
            ),
          ],
          const Spacer(),
          if (activeCount > 0 && totalSpeed > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: c.statusOnlineSoft,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '${formatByteSize(totalSpeed.round())}/s',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFamily: SolunarTheme.monoFont,
                  fontFamilyFallback: SolunarTheme.monoFontFallback,
                  color: c.statusOnline,
                ),
              ),
            )
          else
            Text(
              st('选中文件后点击中间箭头传输，支持右键菜单与拖拽'),
              style: TextStyle(
                fontSize: 11.5,
                color: c.textTertiary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTransferQueue(SolunarColors c) {
    final activeCount = _transfers.where((t) => !t.done && t.error == null).length;
    final hasCompleted = _transfers.any((t) => t.done || t.error != null);
    double totalSpeed = 0;
    for (final t in _transfers) {
      if (!t.done && t.error == null) totalSpeed += t.speedBytesPerSec;
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                activeCount > 0
                    ? st('传输队列（{n} 项进行中）', {'n': '$activeCount'})
                    : st('传输队列（共 {n} 项）', {'n': '${_transfers.length}'}),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const Spacer(),
              if (totalSpeed > 0) ...[
                Text(
                  '${formatByteSize(totalSpeed.round())}/s',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    fontFamily: SolunarTheme.monoFont,
                    fontFamilyFallback: SolunarTheme.monoFontFallback,
                    color: c.statusOnline,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              _SftpGhostTextButton(
                label: st('清空已完成'),
                enabled: hasCompleted,
                onPressed: () => setState(
                  () => _transfers.removeWhere((t) => t.done || t.error != null),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_transfers.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.swap_horiz_rounded,
                    size: 15,
                    color: c.textTertiary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    st('暂无传输任务'),
                    style: TextStyle(
                      fontSize: 12,
                      color: c.textTertiary,
                    ),
                  ),
                ],
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 104),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _transfers.length,
                separatorBuilder: (_, __) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  // Show newest jobs first, matching file_manager_page.dart
                  final task = _transfers[_transfers.length - 1 - index];
                  return _buildQueueRow(c, task);
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildQueueRow(SolunarColors c, _SftpTransferItem task) {
    final dirLabel =
        task.isUpload ? st('上传 → 远程') : st('下载 ← 远程');
    final isInProgress = !task.done && task.error == null;
    final barColor = task.error != null
        ? c.statusDanger
        : (task.done ? c.statusOnline : c.accentPrimary);

    String metaText;
    if (task.error != null) {
      metaText = task.error!.isNotEmpty ? task.error! : st('传输失败');
    } else if (task.done) {
      metaText = task.totalBytes > 0
          ? st('{size} · 已完成', {'size': formatByteSize(task.totalBytes)})
          : st('已完成');
    } else {
      final spd = task.speedBytesPerSec;
      final speedPart = spd > 0 ? ' · ${formatByteSize(spd.round())}/s' : '';
      metaText =
          '${formatByteSize(task.transferredBytes)} / ${formatByteSize(task.totalBytes)}$speedPart';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 13,
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    task.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  dirLabel,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 11,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: Container(
                height: 5,
                color: c.borderDefault,
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: task.progress,
                  child: Container(
                    decoration: BoxDecoration(
                      color: isInProgress ? null : barColor,
                      gradient: isInProgress ? c.primaryBtnGradient : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 168,
            child: Text(
              metaText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 11.5,
                fontFamily: SolunarTheme.monoFont,
                fontFamilyFallback: SolunarTheme.monoFontFallback,
                color: task.error != null ? c.statusDanger : c.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (isInProgress)
            _SftpGhostTextButton(
              label: st('取消'),
              danger: true,
              onPressed: () => setState(() {
                task.cancelled = true;
                task.error = st('已取消');
              }),
            )
          else
            _SftpGhostTextButton(
              label: st('移除'),
              onPressed: () => setState(() => _transfers.remove(task)),
            ),
        ],
      ),
    );
  }
}

class _SftpFilePane extends StatefulWidget {
  const _SftpFilePane({
    required this.title,
    required this.isLocal,
    required this.path,
    required this.items,
    required this.loading,
    required this.canGoBack,
    required this.showHidden,
    required this.sortBy,
    required this.sortAsc,
    required this.onBack,
    required this.onParent,
    required this.onHome,
    required this.onRoot,
    required this.onRefresh,
    required this.onNavigate,
    required this.onToggleHidden,
    required this.onToggleSort,
    required this.onNewFolder,
    required this.onDeleteSelected,
    required this.onRename,
    required this.onTransfer,
    required this.onSelectionChanged,
    this.onRevealLocal,
    this.onEditRemote,
  });

  final String title;
  final bool isLocal;
  final String path;
  final List<SshFileItem> items;
  final bool loading;
  final bool canGoBack;
  final bool showHidden;
  final _SftpSortBy sortBy;
  final bool sortAsc;
  final VoidCallback onBack;
  final VoidCallback onParent;
  final VoidCallback onHome;
  final VoidCallback onRoot;
  final VoidCallback onRefresh;
  final ValueChanged<String> onNavigate;
  final VoidCallback onToggleHidden;
  final ValueChanged<_SftpSortBy> onToggleSort;
  final VoidCallback onNewFolder;
  final VoidCallback onDeleteSelected;
  final ValueChanged<SshFileItem> onRename;
  final VoidCallback onTransfer;
  final VoidCallback onSelectionChanged;
  final void Function(String path, {bool isDir})? onRevealLocal;
  final ValueChanged<SshFileItem>? onEditRemote;

  @override
  State<_SftpFilePane> createState() => _SftpFilePaneState();
}

class _SftpFilePaneState extends State<_SftpFilePane> {
  static const double _kFileRowHeight = 33.0;

  _SftpLocationMode _locationMode = _SftpLocationMode.bread;
  final _pathCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  String _searchQuery = '';
  int _hoveredIndex = -1;
  int? _lastClickedIndex;
  final _scrollCtrl = ScrollController();
  final _paneFocusNode = FocusNode();

  @override
  void dispose() {
    _pathCtrl.dispose();
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    _paneFocusNode.dispose();
    super.dispose();
  }

  List<SshFileItem> _visibleItems() {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) return widget.items;
    return widget.items
        .where((e) => e.name.toLowerCase().contains(q))
        .toList(growable: false);
  }

  void _ensureRowVisible(int index) {
    if (!_scrollCtrl.hasClients) return;
    final targetTop = index * _kFileRowHeight;
    final targetBottom = targetTop + _kFileRowHeight;
    final offset = _scrollCtrl.offset;
    final viewport = _scrollCtrl.position.viewportDimension;
    if (targetTop < offset) {
      _scrollCtrl.jumpTo(targetTop.clamp(0.0, _scrollCtrl.position.maxScrollExtent));
    } else if (targetBottom > offset + viewport) {
      _scrollCtrl.jumpTo(
        (targetBottom - viewport).clamp(0.0, _scrollCtrl.position.maxScrollExtent),
      );
    }
  }

  void _moveSelectionBy(int delta) {
    final visible = _visibleItems();
    if (visible.isEmpty) return;
    int current = _lastClickedIndex ?? -1;
    if (current < 0 || current >= visible.length) {
      current = visible.indexWhere((e) => e.selected);
    }
    int next;
    if (current < 0) {
      next = delta > 0 ? 0 : visible.length - 1;
    } else {
      next = (current + delta).clamp(0, visible.length - 1);
    }
    for (final f in widget.items) {
      f.selected = false;
    }
    visible[next].selected = true;
    _lastClickedIndex = next;
    _ensureRowVisible(next);
    widget.onSelectionChanged();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_locationMode != _SftpLocationMode.bread) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final isCmdOrCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    if (isCmdOrCtrl && key == LogicalKeyboardKey.keyA) {
      for (final f in _visibleItems()) {
        f.selected = true;
      }
      widget.onSelectionChanged();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveSelectionBy(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveSelectionBy(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageDown) {
      _moveSelectionBy(10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageUp) {
      _moveSelectionBy(-10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      final visible = _visibleItems();
      if (visible.isNotEmpty) {
        for (final f in widget.items) {
          f.selected = false;
        }
        visible.first.selected = true;
        _lastClickedIndex = 0;
        _ensureRowVisible(0);
        widget.onSelectionChanged();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      final visible = _visibleItems();
      if (visible.isNotEmpty) {
        for (final f in widget.items) {
          f.selected = false;
        }
        final last = visible.length - 1;
        visible[last].selected = true;
        _lastClickedIndex = last;
        _ensureRowVisible(last);
        widget.onSelectionChanged();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      final sel = widget.items.where((f) => f.selected).toList();
      if (sel.length == 1 && sel.first.isDir) {
        _handleRowDoubleTap(sel.first);
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.f5) {
      widget.onRefresh();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f2) {
      final sel = widget.items.where((f) => f.selected).toList();
      if (sel.length == 1) {
        widget.onRename(sel.first);
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.delete ||
        key == LogicalKeyboardKey.backspace) {
      if (widget.items.any((f) => f.selected)) {
        widget.onDeleteSelected();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _handleRowTap(int index, SshFileItem item, List<SshFileItem> visible) {
    _paneFocusNode.requestFocus();
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isCmdOrCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    if (isShift && _lastClickedIndex != null) {
      final start = _lastClickedIndex! < index ? _lastClickedIndex! : index;
      final end = _lastClickedIndex! > index ? _lastClickedIndex! : index;
      if (!isCmdOrCtrl) {
        for (final f in widget.items) {
          f.selected = false;
        }
      }
      for (int i = start; i <= end && i < visible.length; i++) {
        visible[i].selected = true;
      }
    } else if (isCmdOrCtrl) {
      item.selected = !item.selected;
      _lastClickedIndex = index;
    } else {
      for (final f in widget.items) {
        f.selected = false;
      }
      item.selected = true;
      _lastClickedIndex = index;
    }
    widget.onSelectionChanged();
  }

  void _handleRowDoubleTap(SshFileItem item) {
    if (!item.isDir) return;
    for (final f in widget.items) {
      f.selected = false;
    }
    _searchCtrl.clear();
    _searchQuery = '';
    if (_locationMode == _SftpLocationMode.search) {
      _locationMode = _SftpLocationMode.bread;
    }
    widget.onNavigate(item.fullPath);
  }

  PopupMenuItem<String> _menuItem(
    SolunarColors c, {
    required String value,
    required IconData icon,
    required String label,
    Color? color,
    String? shortcut,
  }) {
    final fg = color ?? c.textPrimary;
    return PopupMenuItem<String>(
      value: value,
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color ?? c.textSecondary),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 12.5, color: fg),
            ),
          ),
          if (shortcut != null) ...[
            const SizedBox(width: 14),
            Text(
              shortcut,
              style: TextStyle(
                fontSize: 11,
                fontFamily: SolunarTheme.monoFont,
                fontFamilyFallback: SolunarTheme.monoFontFallback,
                color: c.textTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showItemContextMenu(
    BuildContext context,
    Offset globalPosition,
    SshFileItem item,
  ) async {
    if (!item.selected) {
      for (final f in widget.items) {
        f.selected = false;
      }
      item.selected = true;
      widget.onSelectionChanged();
    }
    final c = context.solunar;
    final selCount = widget.items.where((e) => e.selected).length;
    final isSingle = selCount <= 1;

    final items = <PopupMenuEntry<String>>[];
    if (item.isDir && isSingle) {
      items.add(_menuItem(
        c,
        value: 'open',
        icon: Icons.folder_open_rounded,
        label: st('打开文件夹'),
      ));
    }
    if (!widget.isLocal && !item.isDir && isSingle && widget.onEditRemote != null) {
      items.add(_menuItem(
        c,
        value: 'edit_remote',
        icon: Icons.edit_outlined,
        label: st('编辑文件'),
      ));
    }
    if (selCount > 0) {
      items.add(_menuItem(
        c,
        value: 'transfer',
        icon: widget.isLocal ? Icons.upload_rounded : Icons.download_rounded,
        label: widget.isLocal
            ? (selCount > 1
                ? st('上传 {n} 项到远程', {'n': '$selCount'})
                : st('上传到远程'))
            : (selCount > 1
                ? st('下载 {n} 项到本机', {'n': '$selCount'})
                : st('下载到本机')),
        color: c.accentPrimary,
      ));
    }
    items.add(const PopupMenuDivider(height: 8));
    if (isSingle) {
      items.add(_menuItem(
        c,
        value: 'rename',
        icon: Icons.drive_file_rename_outline_rounded,
        label: st('重命名'),
        shortcut: 'F2',
      ));
    }
    items.add(_menuItem(
      c,
      value: 'delete',
      icon: Icons.delete_outline_rounded,
      label: selCount > 1
          ? st('删除选中的 {n} 项', {'n': '$selCount'})
          : st('删除'),
      color: c.statusDanger,
      shortcut: 'Del',
    ));
    items.add(const PopupMenuDivider(height: 8));
    items.add(_menuItem(
      c,
      value: 'copy_name',
      icon: Icons.content_copy_rounded,
      label: st('复制文件名'),
    ));
    items.add(_menuItem(
      c,
      value: 'copy_path',
      icon: Icons.link_rounded,
      label: st('复制完整路径'),
    ));
    if (widget.isLocal && widget.onRevealLocal != null) {
      items.add(_menuItem(
        c,
        value: 'reveal_local',
        icon: Icons.open_in_new_rounded,
        label: Platform.isMacOS
            ? st('在访达中显示')
            : (Platform.isWindows
                ? st('在资源管理器中显示')
                : st('在文件管理器中显示')),
      ));
    }
    items.add(const PopupMenuDivider(height: 8));
    items.add(_menuItem(
      c,
      value: 'new_folder',
      icon: Icons.create_new_folder_outlined,
      label: st('新建文件夹'),
    ));
    items.add(_menuItem(
      c,
      value: 'select_all',
      icon: Icons.select_all_rounded,
      label: st('全选'),
      shortcut: Platform.isMacOS ? '⌘A' : 'Ctrl+A',
    ));
    items.add(_menuItem(
      c,
      value: 'refresh',
      icon: Icons.refresh_rounded,
      label: st('刷新'),
      shortcut: 'F5',
    ));
    items.add(_menuItem(
      c,
      value: 'toggle_hidden',
      icon: widget.showHidden
          ? Icons.visibility_rounded
          : Icons.visibility_off_outlined,
      label: widget.showHidden ? st('隐藏隐藏文件') : st('显示隐藏文件'),
    ));

    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    final action = await showMenu<String>(
      context: context,
      color: c.bgSurfaceElevated,
      elevation: 10,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: c.borderDefault),
      ),
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1),
        Offset.zero & overlay.size,
      ),
      items: items,
    );

    switch (action) {
      case 'open':
        _handleRowDoubleTap(item);
        break;
      case 'edit_remote':
        widget.onEditRemote?.call(item);
        break;
      case 'transfer':
        widget.onTransfer();
        break;
      case 'rename':
        widget.onRename(item);
        break;
      case 'delete':
        widget.onDeleteSelected();
        break;
      case 'copy_name':
        await Clipboard.setData(ClipboardData(text: item.name));
        break;
      case 'copy_path':
        await Clipboard.setData(ClipboardData(text: item.fullPath));
        break;
      case 'reveal_local':
        widget.onRevealLocal?.call(item.fullPath, isDir: false);
        break;
      case 'new_folder':
        widget.onNewFolder();
        break;
      case 'select_all':
        for (final f in _visibleItems()) {
          f.selected = true;
        }
        widget.onSelectionChanged();
        break;
      case 'refresh':
        widget.onRefresh();
        break;
      case 'toggle_hidden':
        widget.onToggleHidden();
        break;
    }
  }

  Future<void> _showEmptyContextMenu(
    BuildContext context,
    Offset globalPosition,
  ) async {
    final c = context.solunar;
    final hasSel = widget.items.any((e) => e.selected);
    final items = <PopupMenuEntry<String>>[
      _menuItem(
        c,
        value: 'new_folder',
        icon: Icons.create_new_folder_outlined,
        label: st('新建文件夹'),
      ),
      _menuItem(
        c,
        value: 'refresh',
        icon: Icons.refresh_rounded,
        label: st('刷新目录'),
        shortcut: 'F5',
      ),
      const PopupMenuDivider(height: 8),
      _menuItem(
        c,
        value: 'select_all',
        icon: Icons.select_all_rounded,
        label: st('全选'),
        shortcut: Platform.isMacOS ? '⌘A' : 'Ctrl+A',
      ),
      if (hasSel)
        _menuItem(
          c,
          value: 'clear_selection',
          icon: Icons.deselect_rounded,
          label: st('取消选择'),
        ),
      _menuItem(
        c,
        value: 'toggle_hidden',
        icon: widget.showHidden
            ? Icons.visibility_rounded
            : Icons.visibility_off_outlined,
        label: widget.showHidden ? st('隐藏隐藏文件') : st('显示隐藏文件'),
      ),
      const PopupMenuDivider(height: 8),
      _menuItem(
        c,
        value: 'copy_dir_path',
        icon: Icons.link_rounded,
        label: st('复制当前路径'),
      ),
      if (widget.isLocal && widget.onRevealLocal != null)
        _menuItem(
          c,
          value: 'open_dir_local',
          icon: Icons.open_in_new_rounded,
          label: Platform.isMacOS
              ? st('在访达中打开当前目录')
              : (Platform.isWindows
                  ? st('在资源管理器中打开当前目录')
                  : st('在文件管理器中打开当前目录')),
        ),
    ];

    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    final action = await showMenu<String>(
      context: context,
      color: c.bgSurfaceElevated,
      elevation: 10,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: c.borderDefault),
      ),
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1),
        Offset.zero & overlay.size,
      ),
      items: items,
    );

    switch (action) {
      case 'new_folder':
        widget.onNewFolder();
        break;
      case 'refresh':
        widget.onRefresh();
        break;
      case 'select_all':
        for (final f in _visibleItems()) {
          f.selected = true;
        }
        widget.onSelectionChanged();
        break;
      case 'clear_selection':
        for (final f in widget.items) {
          f.selected = false;
        }
        widget.onSelectionChanged();
        break;
      case 'toggle_hidden':
        widget.onToggleHidden();
        break;
      case 'copy_dir_path':
        await Clipboard.setData(ClipboardData(text: widget.path));
        break;
      case 'open_dir_local':
        widget.onRevealLocal?.call(widget.path, isDir: true);
        break;
    }
  }

  IconData _iconForItem(SshFileItem item) {
    if (item.isDir) return Icons.folder_rounded;
    final lower = item.name.toLowerCase();
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.svg')) {
      return Icons.image_outlined;
    }
    if (lower.endsWith('.mp4') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.avi') ||
        lower.endsWith('.webm')) {
      return Icons.movie_outlined;
    }
    if (lower.endsWith('.mp3') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.m4a')) {
      return Icons.audiotrack_rounded;
    }
    if (lower.endsWith('.zip') ||
        lower.endsWith('.7z') ||
        lower.endsWith('.rar') ||
        lower.endsWith('.tar') ||
        lower.endsWith('.gz') ||
        lower.endsWith('.dmg') ||
        lower.endsWith('.iso')) {
      return Icons.folder_zip_outlined;
    }
    if (lower.endsWith('.pdf')) {
      return Icons.picture_as_pdf_outlined;
    }
    if (lower.endsWith('.rs') ||
        lower.endsWith('.dart') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.js') ||
        lower.endsWith('.py') ||
        lower.endsWith('.json') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.toml') ||
        lower.endsWith('.html') ||
        lower.endsWith('.css') ||
        lower.endsWith('.sh')) {
      return Icons.code_rounded;
    }
    return Icons.insert_drive_file_outlined;
  }

  String _formatCompactDate(DateTime? dt) {
    if (dt == null) return '—';
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    if (dt.year == now.year) {
      return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
    }
    return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final visible = _visibleItems();
    final selected = widget.items.where((f) => f.selected).toList();
    int selBytes = 0;
    for (final f in selected) {
      if (!f.isDir && f.sizeBytes > 0) selBytes += f.sizeBytes;
    }
    final sizeSuffix = selBytes > 0 ? ' (${formatByteSize(selBytes)})' : '';

    return Focus(
      focusNode: _paneFocusNode,
      onKeyEvent: _handleKeyEvent,
      child: Container(
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Pane header
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  Icon(
                    widget.isLocal
                        ? Icons.laptop_mac_rounded
                        : Icons.dns_outlined,
                    size: 14,
                    color: widget.isLocal ? c.textSecondary : c.accentPrimary,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: widget.isLocal ? c.textPrimary : c.accentPrimary,
                      ),
                    ),
                  ),
                  _SftpGhostTextButton(
                    label: st('新建文件夹'),
                    onPressed: widget.onNewFolder,
                  ),
                  const SizedBox(width: 2),
                  _SftpGhostTextButton(
                    label: st('隐藏文件'),
                    active: widget.showHidden,
                    onPressed: widget.onToggleHidden,
                  ),
                  const SizedBox(width: 2),
                  _SftpGhostTextButton(
                    label: st('删除'),
                    danger: true,
                    enabled: selected.isNotEmpty,
                    onPressed: widget.onDeleteSelected,
                  ),
                ],
              ),
            ),
            // Toolbar
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: c.bgInput,
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  _SftpMiniIconButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: st('后退'),
                    enabled: widget.canGoBack,
                    onPressed: widget.onBack,
                  ),
                  const SizedBox(width: 3),
                  _SftpMiniIconButton(
                    icon: Icons.arrow_upward_rounded,
                    tooltip: st('上一级'),
                    onPressed: widget.onParent,
                  ),
                  const SizedBox(width: 3),
                  _SftpMiniIconButton(
                    icon: Icons.home_outlined,
                    tooltip: st('主目录'),
                    onPressed: widget.onHome,
                  ),
                  const SizedBox(width: 3),
                  _SftpMiniIconButton(
                    icon: Icons.storage_rounded,
                    tooltip: st('根目录'),
                    onPressed: widget.onRoot,
                  ),
                  const SizedBox(width: 3),
                  _SftpMiniIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: st('刷新'),
                    onPressed: widget.onRefresh,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _locationMode == _SftpLocationMode.pathInput
                        ? SizedBox(
                            height: 26,
                            child: TextField(
                              controller: _pathCtrl,
                              autofocus: true,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontFamily: SolunarTheme.monoFont,
                                fontFamilyFallback:
                                    SolunarTheme.monoFontFallback,
                                color: c.textPrimary,
                              ),
                              decoration: InputDecoration(
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 6),
                                filled: true,
                                fillColor: c.bgSurface,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: c.borderAccent),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide:
                                      BorderSide(color: c.accentPrimary),
                                ),
                                suffixIcon: IconButton(
                                  padding: EdgeInsets.zero,
                                  iconSize: 14,
                                  icon: Icon(Icons.close_rounded,
                                      color: c.textTertiary),
                                  onPressed: () => setState(() =>
                                      _locationMode = _SftpLocationMode.bread),
                                ),
                              ),
                              onSubmitted: (value) {
                                final trimmed = value.trim();
                                setState(() =>
                                    _locationMode = _SftpLocationMode.bread);
                                if (trimmed.isNotEmpty) {
                                  widget.onNavigate(trimmed);
                                }
                              },
                            ),
                          )
                        : _locationMode == _SftpLocationMode.search
                            ? SizedBox(
                                height: 26,
                                child: TextField(
                                  controller: _searchCtrl,
                                  autofocus: true,
                                  style: TextStyle(
                                      fontSize: 12, color: c.textPrimary),
                                  decoration: InputDecoration(
                                    hintText: st('筛选文件名...'),
                                    hintStyle: TextStyle(
                                        fontSize: 11.5, color: c.textTertiary),
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 6),
                                    filled: true,
                                    fillColor: c.bgSurface,
                                    border: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(6),
                                      borderSide:
                                          BorderSide(color: c.borderAccent),
                                    ),
                                    focusedBorder: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(6),
                                      borderSide:
                                          BorderSide(color: c.accentPrimary),
                                    ),
                                  ),
                                  onChanged: (v) =>
                                      setState(() => _searchQuery = v),
                                ),
                              )
                            : Tooltip(
                                message: st(
                                    '点击编辑路径：{path}', {'path': widget.path}),
                                waitDuration: const Duration(milliseconds: 600),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(6),
                                  onTap: () {
                                    _pathCtrl.text = widget.path;
                                    setState(() => _locationMode =
                                        _SftpLocationMode.pathInput);
                                  },
                                  child: Container(
                                    height: 26,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8),
                                    alignment: Alignment.centerLeft,
                                    decoration: BoxDecoration(
                                      color:
                                          c.bgSurface.withValues(alpha: 0.55),
                                      borderRadius: BorderRadius.circular(6),
                                      border:
                                          Border.all(color: c.borderSubtle),
                                    ),
                                    child: Text(
                                      widget.path,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontFamily: SolunarTheme.monoFont,
                                        fontFamilyFallback:
                                            SolunarTheme.monoFontFallback,
                                        color: c.textSecondary,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                  ),
                  const SizedBox(width: 6),
                  _SftpMiniIconButton(
                    icon: _locationMode == _SftpLocationMode.search
                        ? Icons.close_rounded
                        : Icons.search_rounded,
                    tooltip: _locationMode == _SftpLocationMode.search
                        ? st('关闭筛选')
                        : st('筛选当前目录'),
                    active: _locationMode == _SftpLocationMode.search,
                    onPressed: () {
                      setState(() {
                        if (_locationMode == _SftpLocationMode.search) {
                          _searchCtrl.clear();
                          _searchQuery = '';
                          _locationMode = _SftpLocationMode.bread;
                        } else {
                          _locationMode = _SftpLocationMode.search;
                        }
                      });
                    },
                  ),
                ],
              ),
            ),
            // Column headers
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: _SftpSortHeaderCell(
                      label: st('名称'),
                      active: widget.sortBy == _SftpSortBy.name,
                      ascending: widget.sortAsc,
                      alignRight: false,
                      onTap: () => widget.onToggleSort(_SftpSortBy.name),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 76,
                    child: _SftpSortHeaderCell(
                      label: st('大小'),
                      active: widget.sortBy == _SftpSortBy.size,
                      ascending: widget.sortAsc,
                      alignRight: true,
                      onTap: () => widget.onToggleSort(_SftpSortBy.size),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 108,
                    child: _SftpSortHeaderCell(
                      label: st('修改时间'),
                      active: widget.sortBy == _SftpSortBy.modified,
                      ascending: widget.sortAsc,
                      alignRight: true,
                      onTap: () => widget.onToggleSort(_SftpSortBy.modified),
                    ),
                  ),
                ],
              ),
            ),
            // File list
            Expanded(
              child: widget.loading
                  ? const Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: () {
                        for (final f in widget.items) {
                          f.selected = false;
                        }
                        widget.onSelectionChanged();
                      },
                      onSecondaryTapUp: (d) =>
                          _showEmptyContextMenu(context, d.globalPosition),
                      child: visible.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.folder_open_rounded,
                                    size: 28,
                                    color: c.textTertiary,
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    _searchQuery.isNotEmpty
                                        ? st('没有匹配的文件')
                                        : st('当前目录为空'),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : Scrollbar(
                              controller: _scrollCtrl,
                              child: ListView.builder(
                                controller: _scrollCtrl,
                                padding: const EdgeInsets.all(6),
                                itemCount: visible.length,
                                itemExtent: _kFileRowHeight,
                                itemBuilder: (_, idx) {
                                  final item = visible[idx];
                                  final isHover = _hoveredIndex == idx;
                                  final bg = item.selected
                                      ? c.accentPrimarySoft
                                      : (isHover
                                          ? c.bgSurfaceHover
                                          : Colors.transparent);
                                  return MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    onEnter: (_) =>
                                        setState(() => _hoveredIndex = idx),
                                    onExit: (_) {
                                      if (_hoveredIndex == idx) {
                                        setState(() => _hoveredIndex = -1);
                                      }
                                    },
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () =>
                                          _handleRowTap(idx, item, visible),
                                      onDoubleTap: () =>
                                          _handleRowDoubleTap(item),
                                      onSecondaryTapUp: (d) =>
                                          _showItemContextMenu(
                                              context, d.globalPosition, item),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10),
                                        decoration: BoxDecoration(
                                          color: bg,
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              _iconForItem(item),
                                              size: 15,
                                              color: item.isDir
                                                  ? c.accentSolar
                                                  : c.textTertiary,
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Text(
                                                item.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: item.selected
                                                      ? FontWeight.w500
                                                      : FontWeight.w400,
                                                  color: c.textPrimary,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            SizedBox(
                                              width: 76,
                                              child: Text(
                                                item.isDir
                                                    ? '—'
                                                    : formatByteSize(
                                                        item.sizeBytes),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                textAlign: TextAlign.right,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontFamily:
                                                      SolunarTheme.monoFont,
                                                  fontFamilyFallback: SolunarTheme
                                                      .monoFontFallback,
                                                  color: c.textSecondary,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            SizedBox(
                                              width: 108,
                                              child: Text(
                                                _formatCompactDate(
                                                    item.modified),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                textAlign: TextAlign.right,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontFamily:
                                                      SolunarTheme.monoFont,
                                                  fontFamilyFallback: SolunarTheme
                                                      .monoFontFallback,
                                                  color: c.textTertiary,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                    ),
            ),
            // Footer
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: c.bgInput.withValues(alpha: 0.5),
                border: Border(top: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  Text(
                    st('已选 {sel} 项{size} · 共 {total} 项', {
                      'sel': '${selected.length}',
                      'size': sizeSuffix,
                      'total': '${widget.items.length}',
                    }),
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                  const Spacer(),
                  if (widget.showHidden)
                    Text(
                      st('含隐藏文件'),
                      style: TextStyle(fontSize: 11, color: c.accentPrimary),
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
}

class _SftpTransferArrowButton extends StatefulWidget {
  const _SftpTransferArrowButton({
    required this.icon,
    required this.tooltip,
    required this.enabled,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  State<_SftpTransferArrowButton> createState() =>
      _SftpTransferArrowButtonState();
}

class _SftpTransferArrowButtonState extends State<_SftpTransferArrowButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final activeBg = widget.enabled
        ? (_hovering ? c.accentPrimary : c.accentPrimarySoft)
        : c.bgSurface;
    final activeBorder = widget.enabled
        ? (_hovering ? c.accentPrimary : c.borderAccent)
        : c.borderSubtle;
    final activeIcon = widget.enabled
        ? (_hovering ? Colors.white : c.accentPrimary)
        : c.textTertiary;

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: widget.enabled
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          onTap: widget.enabled ? widget.onPressed : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: activeBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: activeBorder),
              boxShadow: widget.enabled && _hovering
                  ? [
                      BoxShadow(
                        color: c.accentPrimary.withValues(alpha: 0.35),
                        blurRadius: 12,
                      ),
                    ]
                  : null,
            ),
            child: Icon(widget.icon, size: 16, color: activeIcon),
          ),
        ),
      ),
    );
  }
}

class _SftpMiniIconButton extends StatefulWidget {
  const _SftpMiniIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.enabled = true,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool enabled;
  final bool active;

  @override
  State<_SftpMiniIconButton> createState() => _SftpMiniIconButtonState();
}

class _SftpMiniIconButtonState extends State<_SftpMiniIconButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final bg = widget.active
        ? c.accentPrimarySoft
        : (_hovering && widget.enabled ? c.bgSurfaceHover : Colors.transparent);
    final fg = !widget.enabled
        ? c.textTertiary.withValues(alpha: 0.45)
        : (widget.active
            ? c.accentPrimary
            : (_hovering ? c.textPrimary : c.textSecondary));

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: widget.enabled
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          onTap: widget.enabled ? widget.onPressed : null,
          child: Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(widget.icon, size: 14, color: fg),
          ),
        ),
      ),
    );
  }
}

class _SftpGhostTextButton extends StatefulWidget {
  const _SftpGhostTextButton({
    required this.label,
    required this.onPressed,
    this.enabled = true,
    this.danger = false,
    this.active = false,
  });

  final String label;
  final VoidCallback onPressed;
  final bool enabled;
  final bool danger;
  final bool active;

  @override
  State<_SftpGhostTextButton> createState() => _SftpGhostTextButtonState();
}

class _SftpGhostTextButtonState extends State<_SftpGhostTextButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    Color fg;
    if (!widget.enabled) {
      fg = c.textTertiary.withValues(alpha: 0.5);
    } else if (widget.danger) {
      fg = c.statusDanger;
    } else if (widget.active) {
      fg = c.accentPrimary;
    } else {
      fg = _hovering ? c.textPrimary : c.textSecondary;
    }

    final bg = widget.active
        ? c.accentPrimarySoft
        : (_hovering && widget.enabled
            ? (widget.danger ? c.statusDangerSoft : c.bgSurfaceHover)
            : Colors.transparent);

    return MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        onTap: widget.enabled ? widget.onPressed : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: fg,
            ),
          ),
        ),
      ),
    );
  }
}

class _SftpSortHeaderCell extends StatelessWidget {
  const _SftpSortHeaderCell({
    required this.label,
    required this.active,
    required this.ascending,
    required this.alignRight,
    required this.onTap,
  });

  final String label;
  final bool active;
  final bool ascending;
  final bool alignRight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final fg = active ? c.textPrimary : c.textTertiary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Row(
          mainAxisAlignment:
              alignRight ? MainAxisAlignment.end : MainAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
            if (active) ...[
              const SizedBox(width: 2),
              Icon(
                ascending
                    ? Icons.arrow_drop_up_rounded
                    : Icons.arrow_drop_down_rounded,
                size: 15,
                color: c.accentPrimary,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
