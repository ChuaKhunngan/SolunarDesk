import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/theme/solunar_theme.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';

/// status of location bar
enum LocationStatus {
  /// normal breadcrumb bar
  bread,

  /// show path text field
  pathLocation,

  /// show file search bar text field
  fileSearchBar,
}

/// The status of currently focused scope of the mouse
enum MouseFocusScope {
  /// Mouse is in local field.
  local,

  /// Mouse is in remote field.
  remote,

  /// Mouse is in neither field.
  none,
}

class FileManagerPage extends StatefulWidget {
  FileManagerPage({
    Key? key,
    required this.id,
    required this.password,
    this.loginMethod = '',
    required this.isSharedPassword,
    this.tabController,
    this.connToken,
    this.forceRelay,
  }) : super(key: key);

  final String id;
  final String? password;
  final String loginMethod;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final String? connToken;
  final DesktopTabController? tabController;
  final SimpleWrapper<State<FileManagerPage>?> _lastState = SimpleWrapper(null);

  FFI get ffi => (_lastState.value! as _FileManagerPageState)._ffi;

  @override
  State<StatefulWidget> createState() {
    final state = _FileManagerPageState();
    _lastState.value = state;
    return state;
  }
}

class _FileManagerPageState extends State<FileManagerPage>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  final _overlayKeyState = OverlayKeyState();
  final _uniqueKey = UniqueKey();
  final _dropHoverRemote = false.obs;
  String? _userSpeedModeOverride;

  late FFI _ffi;

  FileModel get model => _ffi.fileModel;
  JobController get jobController => model.jobController;

  @override
  void initState() {
    super.initState();
    ConnectionTypeState.init(widget.id);
    _ffi = FFI(null);
    _ffi.ffiModel.addListener(_onFfiModelChanged);
    _ffi.start(
      widget.id,
      isFileTransfer: true,
      password: widget.password,
      loginMethod: widget.loginMethod,
      isSharedPassword: widget.isSharedPassword,
      connToken: widget.connToken,
      forceRelay: widget.forceRelay,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ffi.dialogManager
          .showLoading(translate('Connecting...'), onCancel: closeConnection);
    });
    Get.put<FFI>(_ffi, tag: 'ft_${widget.id}');
    WakelockManager.enable(_uniqueKey);
    if (isWeb) {
      _ffi.ffiModel.updateEventListener(_ffi.sessionId, widget.id);
    }
    debugPrint("File manager page init success with id ${widget.id}");
    _ffi.dialogManager.setOverlayState(_overlayKeyState);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.tabController?.onSelected?.call(widget.id);
    });
    WidgetsBinding.instance.addObserver(this);
  }

  void _onFfiModelChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _ffi.ffiModel.removeListener(_onFfiModelChanged);
    model
        .close()
        .timeout(const Duration(milliseconds: 250), onTimeout: () {})
        .catchError((_) {})
        .whenComplete(() {
      _ffi.close();
      _ffi.dialogManager.dismissAll();
      WakelockManager.disable(_uniqueKey);
      Get.delete<FFI>(tag: 'ft_${widget.id}');
    });
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      jobController.jobTable.refresh();
    }
  }

  Widget _willPopScope(Widget child) {
    if (isWeb) {
      return WillPopScope(
        onWillPop: () async {
          clientClose(_ffi.sessionId, _ffi);
          return false;
        },
        child: child,
      );
    }
    return child;
  }

  String _localOsLabel() {
    if (isWeb) return 'Web';
    if (Platform.isMacOS) return 'macOS';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isLinux) return 'Linux';
    return Platform.operatingSystem;
  }

  String _remoteLabel() {
    final hostname = _ffi.ffiModel.pi.hostname;
    if (hostname.isNotEmpty) return hostname;
    return widget.id;
  }

  void _pushSelectedToRemote() {
    final selected = model.localController.selectedItems;
    if (!SelectedItems.valid(selected.items)) return;
    model.localController.sendFiles(
      selected,
      model.remoteController.directoryData(),
    );
  }

  void _pullSelectedToLocal() {
    final selected = model.remoteController.selectedItems;
    if (!SelectedItems.valid(selected.items)) return;
    model.remoteController.sendFiles(
      selected,
      model.localController.directoryData(),
    );
  }

  void _handleDropToRemote(DropDoneDetails details) {
    _dropHoverRemote.value = false;
    if (details.files.isEmpty) return;
    final items = SelectedItems(isLocal: true);
    for (final file in details.files) {
      final isDir = FileSystemEntity.isDirectorySync(file.path);
      int size = 0;
      if (!isDir) {
        try {
          size = File(file.path).lengthSync();
        } catch (_) {}
      }
      items.add(Entry()
        ..path = file.path
        ..name = file.name
        ..entryType = isDir ? 1 : 4
        ..size = size);
    }
    if (items.items.isNotEmpty) {
      model.localController.sendFiles(
        items,
        model.remoteController.directoryData(),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.solunar;
    return Overlay(
      key: _overlayKeyState.key,
      initialEntries: [
        OverlayEntry(
          builder: (_) => _willPopScope(
            Scaffold(
              backgroundColor: c.bgWindow,
              body: Padding(
                padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildNetworkStatusBar(c),
                    const SizedBox(height: 10),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!isWeb)
                            Expanded(
                              child: _SolunarFilePane(
                                ffi: _ffi,
                                controller: model.localController,
                                otherController: model.remoteController,
                                title: '${st('本机')} · ${_localOsLabel()}',
                                isLocal: true,
                                onTransfer: _pushSelectedToRemote,
                              ),
                            ),
                          if (!isWeb) _buildCenterTransferColumn(c),
                          Expanded(
                            child: Obx(() {
                              final hovering = _dropHoverRemote.value;
                              return DropTarget(
                                onDragEntered: (_) =>
                                    _dropHoverRemote.value = true,
                                onDragExited: (_) =>
                                    _dropHoverRemote.value = false,
                                onDragDone: _handleDropToRemote,
                                child: Stack(
                                  children: [
                                    _SolunarFilePane(
                                      ffi: _ffi,
                                      controller: model.remoteController,
                                      otherController: model.localController,
                                      title: '${st('远程')} · ${_remoteLabel()}',
                                      isLocal: false,
                                      onTransfer: _pullSelectedToLocal,
                                    ),
                                    if (hovering)
                                      Positioned.fill(
                                        child: IgnorePointer(
                                          child: Container(
                                            decoration: BoxDecoration(
                                              color: c.accentPrimary
                                                  .withOpacity(0.10),
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              border: Border.all(
                                                color: c.accentPrimary,
                                                width: 1.5,
                                              ),
                                            ),
                                            child: Center(
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 16,
                                                  vertical: 10,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: c.bgSurfaceElevated,
                                                  borderRadius:
                                                      BorderRadius.circular(10),
                                                  border: Border.all(
                                                    color: c.borderAccent,
                                                  ),
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    Icon(
                                                      Icons
                                                          .cloud_upload_outlined,
                                                      size: 18,
                                                      color: c.accentPrimary,
                                                    ),
                                                    const SizedBox(width: 8),
                                                    Text(
                                                      st('释放以上传到远程当前目录'),
                                                      style: TextStyle(
                                                        fontSize: 13,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color: c.textPrimary,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              );
                            }),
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
          ),
        ),
      ],
    );
  }

  String _defaultSpeedMode(bool? direct, String netScope) {
    if (netScope == 'relay' || direct == false) return 'eco';
    if (netScope == 'lan') return 'full';
    return 'smooth';
  }

  void _selectSpeedMode(String mode) {
    if (_userSpeedModeOverride == mode) return;
    setState(() => _userSpeedModeOverride = mode);
    bind.sessionPeerOption(
      sessionId: _ffi.sessionId,
      name: 'solunar-file-transfer-speed-mode',
      value: mode,
    );
  }

  Widget _buildSpeedModeSelector(
    SolunarColors c,
    String activeMode,
    String defaultMode,
  ) {
    Widget seg({
      required String mode,
      required String label,
      required String tooltip,
      required Color accent,
      required Color accentSoft,
    }) {
      final selected = activeMode == mode;
      final isDefault = defaultMode == mode;
      final tip = isDefault ? '$tooltip · ${st('当前协议默认')}' : tooltip;
      return Tooltip(
        message: tip,
        waitDuration: const Duration(milliseconds: 350),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => _selectSpeedMode(mode),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
              decoration: BoxDecoration(
                color: selected ? accentSoft : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color:
                      selected ? accent.withOpacity(0.50) : Colors.transparent,
                ),
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? accent : c.textSecondary,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          seg(
            mode: 'eco',
            label: st('限速'),
            tooltip: st('低速平稳传输，适合中继转发'),
            accent: c.accentSolar,
            accentSoft: c.accentSolarSoft,
          ),
          const SizedBox(width: 2),
          seg(
            mode: 'smooth',
            label: st('普通'),
            tooltip: st('均衡平滑传输，减少跨网限流风险'),
            accent: c.accentPrimary,
            accentSoft: c.accentPrimarySoft,
          ),
          const SizedBox(width: 2),
          seg(
            mode: 'full',
            label: st('满速'),
            tooltip: st('不限速全速传输，跑满当前链路带宽'),
            accent: c.statusOnline,
            accentSoft: c.statusOnlineSoft,
          ),
        ],
      ),
    );
  }

  Widget _buildNetworkStatusBar(SolunarColors c) {
    final ffiModel = _ffi.ffiModel;
    final direct = ffiModel.direct;
    final streamType = ffiModel.streamType;
    final netScope = ffiModel.netScope;

    Color pillBg;
    Color pillFg;
    Color pillBorder;
    IconData pillIcon;
    String pillText;

    if (direct == null) {
      pillBg = c.bgSurface;
      pillFg = c.textSecondary;
      pillBorder = c.borderSubtle;
      pillIcon = Icons.sync_rounded;
      pillText = st('正在建立传输通道...');
    } else if (netScope == 'relay' || !direct) {
      pillBg = c.accentSolarSoft;
      pillFg = c.accentSolar;
      pillBorder = c.accentSolar.withOpacity(0.45);
      pillIcon = Icons.warning_amber_rounded;
      final proto = streamType.isNotEmpty ? streamType : 'Relay';
      pillText = st('Relay 中继 · {proto}', {'proto': proto});
    } else if (netScope == 'lan') {
      pillBg = c.statusOnlineSoft;
      pillFg = c.statusOnline;
      pillBorder = c.statusOnline.withOpacity(0.35);
      pillIcon = Icons.lan_rounded;
      final proto = streamType.isNotEmpty ? streamType : 'SLNP';
      pillText = st('LAN 直连 · {proto}', {'proto': proto});
    } else {
      pillBg = c.accentPrimarySoft;
      pillFg = c.accentPrimary;
      pillBorder = c.accentPrimary.withOpacity(0.35);
      pillIcon = Icons.public_rounded;
      final proto = streamType.isNotEmpty ? streamType : 'P2P';
      pillText = st('跨网直连 · {proto}', {'proto': proto});
    }

    final defaultMode = _defaultSpeedMode(direct, netScope);
    final activeMode = _userSpeedModeOverride ?? defaultMode;

    return Obx(() {
      double totalSpeed = 0;
      int activeCount = 0;
      for (final job in jobController.jobTable) {
        if (job.state == JobState.inProgress) {
          activeCount++;
          if (job.speed > 0) {
            totalSpeed += job.speed;
          }
        }
      }

      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: c.bgSurface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: (direct != null && (netScope == 'relay' || !direct))
                ? c.accentSolar.withOpacity(0.35)
                : c.borderSubtle,
          ),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: pillBg,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: pillBorder),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(pillIcon, size: 13, color: pillFg),
                  const SizedBox(width: 5),
                  Text(
                    pillText,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: pillFg,
                    ),
                  ),
                ],
              ),
            ),
            if (direct != null) ...[
              const SizedBox(width: 10),
              _buildSpeedModeSelector(c, activeMode, defaultMode),
            ],
            const Spacer(),
            if (activeCount > 0 && totalSpeed > 0)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: c.statusOnlineSoft,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '${readableFileSize(totalSpeed)}/s',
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
    });
  }

  Widget _buildCenterTransferColumn(SolunarColors c) {
    return SizedBox(
      width: 48,
      child: Obx(() {
        final localCount = model.localController.selectedItems.items
            .where((e) => !e.isDrive)
            .length;
        final remoteCount = model.remoteController.selectedItems.items
            .where((e) => !e.isDrive)
            .length;
        final canPush = localCount > 0;
        final canPull = remoteCount > 0;

        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _TransferArrowButton(
              icon: Icons.arrow_forward_rounded,
              tooltip: canPush
                  ? st('上传选中项到远程 ({n} 项)', {'n': '$localCount'})
                  : st('在左侧选中文件后上传到远程'),
              enabled: canPush,
              onPressed: _pushSelectedToRemote,
            ),
            const SizedBox(height: 10),
            _TransferArrowButton(
              icon: Icons.arrow_back_rounded,
              tooltip: canPull
                  ? st('下载选中项到本机 ({n} 项)', {'n': '$remoteCount'})
                  : st('在右侧选中文件后下载到本机'),
              enabled: canPull,
              onPressed: _pullSelectedToLocal,
            ),
          ],
        );
      }),
    );
  }

  Widget _buildTransferQueue(SolunarColors c) {
    return Obx(() {
      final jobs = jobController.jobTable;
      final activeJobs =
          jobs.where((j) => j.state == JobState.inProgress).toList();
      final hasCompleted = jobs
          .any((j) => j.state == JobState.done || j.state == JobState.error);
      double totalSpeed = 0;
      for (final j in activeJobs) {
        if (j.speed > 0) totalSpeed += j.speed;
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
                  activeJobs.isNotEmpty
                      ? st('传输队列（{n} 项进行中）', {'n': '${activeJobs.length}'})
                      : st('传输队列（共 {n} 项）', {'n': '${jobs.length}'}),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const Spacer(),
                if (totalSpeed > 0) ...[
                  Text(
                    '${readableFileSize(totalSpeed)}/s',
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
                _GhostTextButton(
                  label: st('清空已完成'),
                  enabled: hasCompleted,
                  onPressed: () {
                    jobController.jobTable.removeWhere((j) =>
                        j.state == JobState.done || j.state == JobState.error);
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (jobs.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.swap_horiz_rounded,
                        size: 15, color: c.textTertiary),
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
                  itemCount: jobs.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (context, index) {
                    // Show newest jobs first
                    final job = jobs[jobs.length - 1 - index];
                    return _buildQueueRow(c, job);
                  },
                ),
              ),
          ],
        ),
      );
    });
  }

  Widget _buildQueueRow(SolunarColors c, JobProgress job) {
    final dirLabel = job.type == JobType.transfer
        ? (job.isRemoteToLocal ? st('下载 ← 远程') : st('上传 → 远程'))
        : st('删除');
    final percent = job.state == JobState.done
        ? 1.0
        : job.percent.clamp(0.0, 1.0);

    Color barColor;
    if (job.state == JobState.error) {
      barColor = c.statusDanger;
    } else if (job.state == JobState.done) {
      barColor = c.statusOnline;
    } else if (job.state == JobState.paused) {
      barColor = c.accentSolar;
    } else {
      barColor = c.accentPrimary;
    }

    String metaText;
    if (job.state == JobState.error) {
      metaText = job.err.isNotEmpty ? job.err : st('传输失败');
    } else if (job.state == JobState.done) {
      if (job.err == 'cancel') {
        metaText = st('已取消');
      } else if (job.err == 'skipped') {
        metaText = st('已跳过');
      } else if (job.totalSize > 0) {
        metaText = st('{size} · 已完成', {'size': readableFileSize(job.totalSize.toDouble())});
      } else {
        metaText = st('已完成');
      }
    } else if (job.totalSize > 0) {
      final speedPart =
          job.speed > 0 ? ' · ${readableFileSize(job.speed)}/s' : '';
      metaText =
          '${readableFileSize(job.finishedSize.toDouble())} / ${readableFileSize(job.totalSize.toDouble())}$speedPart';
    } else {
      metaText = job.display();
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
                    job.jobName.isNotEmpty ? job.jobName : job.fileName,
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
                  widthFactor: percent,
                  child: Container(
                    decoration: BoxDecoration(
                      color: job.state == JobState.inProgress ? null : barColor,
                      gradient: job.state == JobState.inProgress
                          ? c.primaryBtnGradient
                          : null,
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
                color: job.state == JobState.error
                    ? c.statusDanger
                    : c.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (job.state == JobState.paused)
            _GhostTextButton(
              label: st('继续'),
              onPressed: () => jobController.resumeJob(job.id),
            ),
          if (job.state == JobState.inProgress || job.state == JobState.paused)
            _GhostTextButton(
              label: st('取消'),
              danger: true,
              onPressed: () => jobController.cancelJob(job.id),
            )
          else
            _GhostTextButton(
              label: st('移除'),
              onPressed: () {
                jobController.jobTable.removeWhere((j) => j.id == job.id);
              },
            ),
        ],
      ),
    );
  }
}

class _SolunarFilePane extends StatefulWidget {
  const _SolunarFilePane({
    required this.ffi,
    required this.controller,
    required this.otherController,
    required this.title,
    required this.isLocal,
    required this.onTransfer,
  });

  final FFI ffi;
  final FileController controller;
  final FileController otherController;
  final String title;
  final bool isLocal;
  final VoidCallback onTransfer;

  @override
  State<_SolunarFilePane> createState() => _SolunarFilePaneState();
}

class _SolunarFilePaneState extends State<_SolunarFilePane> {
  final _locationStatus = LocationStatus.bread.obs;
  final _pathController = TextEditingController();
  final _searchController = TextEditingController();
  final _searchQuery = ''.obs;
  final _hoveredIndex = (-1).obs;
  final _focusNode = FocusNode();
  final _scrollController = ScrollController();

  int? _lastClickedIndex;

  FileController get controller => widget.controller;
  SelectedItems get selectedItems => controller.selectedItems;

  @override
  void dispose() {
    _pathController.dispose();
    _searchController.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  List<Entry> _visibleEntries() {
    final entries = controller.directory.value.entries;
    final query = _searchQuery.value.trim().toLowerCase();
    if (query.isEmpty) return entries;
    return entries
        .where((e) => e.name.toLowerCase().contains(query))
        .toList(growable: false);
  }

  void _openCreateFolderDialog() {
    final nameCtrl = TextEditingController();
    String? errorText;
    widget.ffi.dialogManager.show((setState, close, ctx) {
      nameCtrl.addListener(() {
        if (errorText != null) {
          setState(() => errorText = null);
        }
      });

      void submit() {
        final text = nameCtrl.text.trim();
        if (text.isEmpty) return;
        if (!PathUtil.validName(text, controller.options.value.isWindows)) {
          setState(() => errorText = translate('Invalid folder name'));
          return;
        }
        controller.createDir(PathUtil.join(
          controller.directory.value.path,
          text,
          controller.options.value.isWindows,
        ));
        close();
      }

      return CustomAlertDialog(
        title: Text(translate('Create Folder')),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: st('输入新文件夹名称'),
                  errorText: errorText,
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                onSubmitted: (_) => submit(),
              ),
            ],
          ),
        ),
        actions: [
          dialogButton('Cancel', onPressed: () => close(false), isOutline: true),
          dialogButton('OK', onPressed: submit),
        ],
      );
    });
  }

  Future<void> _deleteSelected() async {
    if (!SelectedItems.valid(selectedItems.items)) return;
    await controller.removeAction(selectedItems);
    selectedItems.clear();
  }

  void _toggleSort(SortBy target) {
    final ascending = controller.sortBy.value == target
        ? !controller.sortAscending
        : true;
    controller.changeSortStyle(
      target,
      isLocal: widget.isLocal,
      ascending: ascending,
    );
  }

  void _openDrivesOrRoot() {
    final isWin = controller.options.value.isWindows;
    controller.openDirectory(isWin ? '' : '/');
  }

  Future<void> _revealLocalPath(String targetPath, {bool isDir = false}) async {
    if (!widget.isLocal || isWeb || targetPath.isEmpty) return;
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
        final dir = isDir
            ? targetPath
            : PathUtil.dirname(targetPath, false);
        await Process.run('xdg-open', [dir]);
      }
    } catch (e) {
      debugPrint('Failed to reveal local path: $e');
    }
  }

  void _handleRowTap(int index, Entry entry, List<Entry> visible) {
    _focusNode.requestFocus();
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isCmdOrCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    if (entry.isDrive) {
      selectedItems.clear();
      return;
    }

    if (isShift && _lastClickedIndex != null) {
      final start =
          _lastClickedIndex! < index ? _lastClickedIndex! : index;
      final end =
          _lastClickedIndex! > index ? _lastClickedIndex! : index;
      if (!isCmdOrCtrl) {
        selectedItems.clear();
      }
      for (int i = start; i <= end && i < visible.length; i++) {
        if (!visible[i].isDrive) {
          selectedItems.add(visible[i]);
        }
      }
    } else if (isCmdOrCtrl) {
      if (selectedItems.items.contains(entry)) {
        selectedItems.remove(entry);
      } else {
        selectedItems.add(entry);
      }
      _lastClickedIndex = index;
    } else {
      selectedItems.clear();
      selectedItems.add(entry);
      _lastClickedIndex = index;
    }
  }

  void _handleRowDoubleTap(Entry entry) {
    if (entry.isDirectory || entry.isDrive) {
      selectedItems.clear();
      _searchController.clear();
      _searchQuery.value = '';
      if (_locationStatus.value == LocationStatus.fileSearchBar) {
        _locationStatus.value = LocationStatus.bread;
      }
      controller.openDirectory(entry.path);
    }
  }

  Future<void> _showItemContextMenu(
    BuildContext context,
    Offset globalPosition,
    Entry entry,
  ) async {
    if (!entry.isDrive && !selectedItems.items.contains(entry)) {
      selectedItems.clear();
      selectedItems.add(entry);
    }
    final c = context.solunar;
    final validCount =
        selectedItems.items.where((e) => !e.isDrive).length;
    final isSingle = validCount <= 1;
    final showHidden = controller.options.value.showHidden;

    final items = <PopupMenuEntry<String>>[];

    if ((entry.isDirectory || entry.isDrive) && isSingle) {
      items.add(_menuItem(
        c,
        value: 'open',
        icon: Icons.folder_open_rounded,
        label: entry.isDrive ? st('打开磁盘') : st('打开文件夹'),
      ));
    }

    if (!entry.isDrive && validCount > 0) {
      items.add(_menuItem(
        c,
        value: 'transfer',
        icon: widget.isLocal
            ? Icons.upload_rounded
            : Icons.download_rounded,
        label: widget.isLocal
            ? (validCount > 1 ? st('上传 {n} 项到远程', {'n': '$validCount'}) : st('上传到远程'))
            : (validCount > 1 ? st('下载 {n} 项到本机', {'n': '$validCount'}) : st('下载到本机')),
        color: c.accentPrimary,
      ));
    }

    if (!entry.isDrive) {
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
        label: validCount > 1 ? st('删除选中的 {n} 项', {'n': '$validCount'}) : st('删除'),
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
      if (widget.isLocal && !isWeb) {
        items.add(_menuItem(
          c,
          value: 'reveal_local',
          icon: Icons.open_in_new_rounded,
          label: Platform.isMacOS
              ? st('在访达中显示')
              : (Platform.isWindows ? st('在资源管理器中显示') : st('在文件管理器中显示')),
        ));
      }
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
      icon: showHidden
          ? Icons.visibility_rounded
          : Icons.visibility_off_outlined,
      label: showHidden ? st('隐藏隐藏文件') : st('显示隐藏文件'),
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

    if (action == null) return;
    switch (action) {
      case 'open':
        _handleRowDoubleTap(entry);
        break;
      case 'transfer':
        widget.onTransfer();
        break;
      case 'rename':
        await controller.renameAction(entry, widget.isLocal);
        break;
      case 'delete':
        await _deleteSelected();
        break;
      case 'copy_name':
        await Clipboard.setData(ClipboardData(text: entry.name));
        break;
      case 'copy_path':
        await Clipboard.setData(ClipboardData(text: entry.path));
        break;
      case 'reveal_local':
        await _revealLocalPath(entry.path, isDir: false);
        break;
      case 'new_folder':
        _openCreateFolderDialog();
        break;
      case 'select_all':
        selectedItems.selectAll(
          _visibleEntries().where((e) => !e.isDrive).toList(),
        );
        break;
      case 'refresh':
        controller.refresh();
        break;
      case 'toggle_hidden':
        controller.toggleShowHidden();
        break;
    }
  }

  Future<void> _showEmptySpaceContextMenu(
    BuildContext context,
    Offset globalPosition,
  ) async {
    final c = context.solunar;
    final showHidden = controller.options.value.showHidden;
    final hasSelection = selectedItems.items.isNotEmpty;
    final curPath = controller.directory.value.path;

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
      if (hasSelection)
        _menuItem(
          c,
          value: 'clear_selection',
          icon: Icons.deselect_rounded,
          label: st('取消选择'),
        ),
      _menuItem(
        c,
        value: 'toggle_hidden',
        icon: showHidden
            ? Icons.visibility_rounded
            : Icons.visibility_off_outlined,
        label: showHidden ? st('隐藏隐藏文件') : st('显示隐藏文件'),
      ),
      if (curPath.isNotEmpty) ...[
        const PopupMenuDivider(height: 8),
        _menuItem(
          c,
          value: 'copy_dir_path',
          icon: Icons.link_rounded,
          label: st('复制当前路径'),
        ),
        if (widget.isLocal && !isWeb)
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
      ],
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

    if (action == null) return;
    switch (action) {
      case 'new_folder':
        _openCreateFolderDialog();
        break;
      case 'refresh':
        controller.refresh();
        break;
      case 'select_all':
        selectedItems.selectAll(
          _visibleEntries().where((e) => !e.isDrive).toList(),
        );
        break;
      case 'clear_selection':
        selectedItems.clear();
        break;
      case 'toggle_hidden':
        controller.toggleShowHidden();
        break;
      case 'copy_dir_path':
        await Clipboard.setData(ClipboardData(text: curPath));
        break;
      case 'open_dir_local':
        await _revealLocalPath(curPath, isDir: true);
        break;
    }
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

  static const double _kFileRowHeight = 33.0;

  int _pageDelta(bool down) {
    final entries = _visibleEntries();
    final items = selectedItems.items;
    final index = items.isEmpty ? -1 : entries.indexOf(items.last);
    if (!_scrollController.hasClients) {
      return down ? 10 : -10;
    }
    final position = _scrollController.position;
    final first = (position.pixels / _kFileRowHeight).ceil();
    final last = ((position.pixels + position.viewportDimension) /
                _kFileRowHeight)
            .floor() -
        1;
    return pageDelta(
        index >= 0 ? index : (down ? -1 : entries.length), first, last, down);
  }

  void _moveSelectionByKey(int delta, bool extend) {
    final visible = _visibleEntries();
    final selection =
        navigateSelection(visible, selectedItems.items, delta, extend);
    if (selection.isEmpty) return;
    selectedItems.items.assignAll(selection.where((e) => !e.isDrive));
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final idx = visible.indexOf(selection.last);
    if (idx < 0) return;
    final top = idx * _kFileRowHeight;
    final bottom = top + _kFileRowHeight;
    if (top < position.pixels) {
      _scrollController.jumpTo(top);
    } else if (bottom > position.pixels + position.viewportDimension) {
      _scrollController.jumpTo(bottom - position.viewportDimension);
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isCmdOrCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    if (key == LogicalKeyboardKey.arrowUp) {
      _moveSelectionByKey(-1, isShift);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveSelectionByKey(1, isShift);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageUp) {
      _moveSelectionByKey(_pageDelta(false), isShift);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageDown) {
      _moveSelectionByKey(_pageDelta(true), isShift);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _moveSelectionByKey(-_visibleEntries().length, isShift);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _moveSelectionByKey(_visibleEntries().length, isShift);
      return KeyEventResult.handled;
    }

    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    if ((key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        selectedItems.items.length == 1) {
      final item = selectedItems.items.first;
      if (item.isDirectory || item.isDrive) {
        _handleRowDoubleTap(item);
        return KeyEventResult.handled;
      }
    }
    if (isCmdOrCtrl && key == LogicalKeyboardKey.keyA) {
      selectedItems.selectAll(
        _visibleEntries().where((e) => !e.isDrive).toList(),
      );
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f5) {
      controller.refresh();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f2 && selectedItems.items.length == 1) {
      final item = selectedItems.items.first;
      if (!item.isDrive) {
        controller.renameAction(item, widget.isLocal);
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.delete &&
        SelectedItems.valid(selectedItems.items)) {
      _deleteSelected();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Focus(
      focusNode: _focusNode,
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
              _buildPaneHeader(c),
              _buildPaneToolbar(c),
              _buildColumnHeader(c),
              Expanded(child: _buildFileList(c)),
              _buildPaneFooter(c),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPaneHeader(SolunarColors c) {
    return Obx(() {
      final showHidden = controller.options.value.showHidden;
      final canDelete = SelectedItems.valid(selectedItems.items);
      return Container(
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
            _GhostTextButton(
              label: st('新建文件夹'),
              onPressed: _openCreateFolderDialog,
            ),
            const SizedBox(width: 2),
            _GhostTextButton(
              label: st('隐藏文件'),
              active: showHidden,
              onPressed: () => controller.toggleShowHidden(),
            ),
            const SizedBox(width: 2),
            _GhostTextButton(
              label: st('删除'),
              danger: true,
              enabled: canDelete,
              onPressed: _deleteSelected,
            ),
          ],
        ),
      );
    });
  }

  Widget _buildPaneToolbar(SolunarColors c) {
    return Obx(() {
      final status = _locationStatus.value;
      final curPath = controller.directory.value.path;
      final canGoBack = controller.history.isNotEmpty;

      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: c.bgInput,
          border: Border(bottom: BorderSide(color: c.borderSubtle)),
        ),
        child: Row(
          children: [
            _MiniIconButton(
              icon: Icons.arrow_back_rounded,
              tooltip: st('后退'),
              enabled: canGoBack,
              onPressed: () => controller.goBack(),
            ),
            const SizedBox(width: 3),
            _MiniIconButton(
              icon: Icons.arrow_upward_rounded,
              tooltip: st('上一级'),
              onPressed: () => controller.goToParentDirectory(),
            ),
            const SizedBox(width: 3),
            _MiniIconButton(
              icon: Icons.home_outlined,
              tooltip: st('主目录'),
              onPressed: () => controller.goToHomeDirectory(),
            ),
            const SizedBox(width: 3),
            _MiniIconButton(
              icon: Icons.storage_rounded,
              tooltip: controller.options.value.isWindows ? st('磁盘列表') : st('根目录'),
              onPressed: _openDrivesOrRoot,
            ),
            const SizedBox(width: 3),
            _MiniIconButton(
              icon: Icons.refresh_rounded,
              tooltip: st('刷新'),
              onPressed: () => controller.refresh(),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: status == LocationStatus.pathLocation
                  ? _buildPathInput(c)
                  : status == LocationStatus.fileSearchBar
                      ? _buildSearchInput(c)
                      : _buildPathDisplay(c, curPath),
            ),
            const SizedBox(width: 6),
            _MiniIconButton(
              icon: status == LocationStatus.fileSearchBar
                  ? Icons.close_rounded
                  : Icons.search_rounded,
              tooltip: status == LocationStatus.fileSearchBar
                  ? st('关闭筛选')
                  : st('筛选当前目录'),
              active: status == LocationStatus.fileSearchBar,
              onPressed: () {
                if (status == LocationStatus.fileSearchBar) {
                  _searchController.clear();
                  _searchQuery.value = '';
                  _locationStatus.value = LocationStatus.bread;
                } else {
                  _locationStatus.value = LocationStatus.fileSearchBar;
                }
              },
            ),
          ],
        ),
      );
    });
  }

  Widget _buildPathDisplay(SolunarColors c, String curPath) {
    final display = curPath.isEmpty
        ? (controller.options.value.isWindows ? st('此电脑 / 磁盘列表') : '/')
        : curPath;
    return Tooltip(
      message: st('点击编辑路径：{path}', {'path': display}),
      waitDuration: const Duration(milliseconds: 600),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: () {
          _pathController.text = curPath;
          _locationStatus.value = LocationStatus.pathLocation;
        },
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: c.bgSurface.withOpacity(0.55),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: c.borderSubtle),
          ),
          child: Text(
            display,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontFamily: SolunarTheme.monoFont,
              fontFamilyFallback: SolunarTheme.monoFontFallback,
              color: c.textSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPathInput(SolunarColors c) {
    return SizedBox(
      height: 26,
      child: TextField(
        controller: _pathController,
        autofocus: true,
        style: TextStyle(
          fontSize: 11.5,
          fontFamily: SolunarTheme.monoFont,
          fontFamilyFallback: SolunarTheme.monoFontFallback,
          color: c.textPrimary,
        ),
        decoration: InputDecoration(
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          filled: true,
          fillColor: c.bgSurface,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(6),
            borderSide: BorderSide(color: c.borderAccent),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(6),
            borderSide: BorderSide(color: c.accentPrimary),
          ),
          suffixIcon: IconButton(
            padding: EdgeInsets.zero,
            iconSize: 14,
            icon: Icon(Icons.close_rounded, color: c.textTertiary),
            onPressed: () => _locationStatus.value = LocationStatus.bread,
          ),
        ),
        onSubmitted: (value) {
          final trimmed = value.trim();
          _locationStatus.value = LocationStatus.bread;
          if (trimmed.isNotEmpty) {
            controller.openDirectory(trimmed);
          }
        },
      ),
    );
  }

  Widget _buildSearchInput(SolunarColors c) {
    return SizedBox(
      height: 26,
      child: TextField(
        controller: _searchController,
        autofocus: true,
        style: TextStyle(fontSize: 12, color: c.textPrimary),
        decoration: InputDecoration(
          hintText: st('筛选文件名...'),
          hintStyle: TextStyle(fontSize: 11.5, color: c.textTertiary),
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          filled: true,
          fillColor: c.bgSurface,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(6),
            borderSide: BorderSide(color: c.borderAccent),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(6),
            borderSide: BorderSide(color: c.accentPrimary),
          ),
        ),
        onChanged: (v) => _searchQuery.value = v,
      ),
    );
  }

  Widget _buildColumnHeader(SolunarColors c) {
    return Obx(() {
      final sortBy = controller.sortBy.value;
      final asc = controller.sortAscending;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: c.borderSubtle)),
        ),
        child: Row(
          children: [
            Expanded(
              child: _SortHeaderCell(
                label: st('名称'),
                active: sortBy == SortBy.name,
                ascending: asc,
                alignRight: false,
                onTap: () => _toggleSort(SortBy.name),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 76,
              child: _SortHeaderCell(
                label: st('大小'),
                active: sortBy == SortBy.size,
                ascending: asc,
                alignRight: true,
                onTap: () => _toggleSort(SortBy.size),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 108,
              child: _SortHeaderCell(
                label: st('修改时间'),
                active: sortBy == SortBy.modified,
                ascending: asc,
                alignRight: true,
                onTap: () => _toggleSort(SortBy.modified),
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _buildFileList(SolunarColors c) {
    return Obx(() {
      final entries = _visibleEntries();
      // Access reactive selectedItems so row selection highlights update.
      final selectedList = selectedItems.items.toList(growable: false);

      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () {
          _focusNode.requestFocus();
          selectedItems.clear();
        },
        onSecondaryTapUp: (details) {
          _focusNode.requestFocus();
          _showEmptySpaceContextMenu(context, details.globalPosition);
        },
        child: entries.isEmpty
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.folder_open_rounded,
                        size: 28, color: c.textTertiary),
                    const SizedBox(height: 6),
                    Text(
                      _searchQuery.value.isNotEmpty ? st('没有匹配的文件') : st('当前目录为空'),
                      style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                    ),
                  ],
                ),
              )
            : Scrollbar(
                controller: _scrollController,
                child: ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.all(6),
                  itemCount: entries.length,
                  itemExtent: _kFileRowHeight,
                  itemBuilder: (context, index) {
                    final entry = entries[index];
                    final isSelected = selectedList.contains(entry);
                    return _buildFileRow(c, index, entry, isSelected, entries);
                  },
                ),
              ),
      );
    });
  }

  Widget _buildFileRow(
    SolunarColors c,
    int index,
    Entry entry,
    bool isSelected,
    List<Entry> visible,
  ) {
    final sizeText =
        entry.isFile ? readableFileSize(entry.size.toDouble()) : '—';
    final timeText = entry.modifiedTime > 0
        ? _formatCompactDate(entry.lastModified())
        : '—';

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => _hoveredIndex.value = index,
      onExit: (_) {
        if (_hoveredIndex.value == index) _hoveredIndex.value = -1;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _handleRowTap(index, entry, visible),
        onDoubleTap: () => _handleRowDoubleTap(entry),
        onSecondaryTapUp: (details) {
          _focusNode.requestFocus();
          _showItemContextMenu(context, details.globalPosition, entry);
        },
        child: Obx(() {
          final isHover = _hoveredIndex.value == index;
          final bg = isSelected
              ? c.accentPrimarySoft
              : (isHover ? c.bgSurfaceHover : Colors.transparent);
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              children: [
                Icon(
                  _iconForEntry(entry),
                  size: 15,
                  color: entry.isDirectory
                      ? c.accentSolar
                      : (entry.isDrive ? c.accentPrimary : c.textTertiary),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight:
                          isSelected ? FontWeight.w500 : FontWeight.w400,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 76,
                  child: Text(
                    sizeText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: SolunarTheme.monoFont,
                      fontFamilyFallback: SolunarTheme.monoFontFallback,
                      color: c.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 108,
                  child: Text(
                    timeText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: SolunarTheme.monoFont,
                      fontFamilyFallback: SolunarTheme.monoFontFallback,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          );
        }),
      ),
    );
  }

  Widget _buildPaneFooter(SolunarColors c) {
    return Obx(() {
      final totalCount = controller.directory.value.entries.length;
      final sel =
          selectedItems.items.where((e) => !e.isDrive).toList(growable: false);
      int selBytes = 0;
      for (final e in sel) {
        if (e.isFile) selBytes += e.size;
      }
      final sizeSuffix =
          selBytes > 0 ? ' (${readableFileSize(selBytes.toDouble())})' : '';
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: c.bgInput.withOpacity(0.5),
          border: Border(top: BorderSide(color: c.borderSubtle)),
        ),
        child: Row(
          children: [
            Text(
              st('已选 {sel} 项{size} · 共 {total} 项', {'sel': '${sel.length}', 'size': sizeSuffix, 'total': '$totalCount'}),
              style: TextStyle(fontSize: 11, color: c.textTertiary),
            ),
            const Spacer(),
            if (controller.options.value.showHidden)
              Text(
                st('含隐藏文件'),
                style: TextStyle(fontSize: 11, color: c.accentPrimary),
              ),
          ],
        ),
      );
    });
  }

  IconData _iconForEntry(Entry entry) {
    if (entry.isDirectory) return Icons.folder_rounded;
    if (entry.isDrive) return Icons.storage_rounded;
    final lower = entry.name.toLowerCase();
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
        lower.endsWith('.css')) {
      return Icons.code_rounded;
    }
    return Icons.insert_drive_file_outlined;
  }

  String _formatCompactDate(DateTime dt) {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    if (dt.year == now.year) {
      return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
    }
    return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
  }
}

class _TransferArrowButton extends StatefulWidget {
  const _TransferArrowButton({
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
  State<_TransferArrowButton> createState() => _TransferArrowButtonState();
}

class _TransferArrowButtonState extends State<_TransferArrowButton> {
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
                        color: c.accentPrimary.withOpacity(0.35),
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

class _MiniIconButton extends StatefulWidget {
  const _MiniIconButton({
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
  State<_MiniIconButton> createState() => _MiniIconButtonState();
}

class _MiniIconButtonState extends State<_MiniIconButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final bg = widget.active
        ? c.accentPrimarySoft
        : (_hovering && widget.enabled ? c.bgSurfaceHover : Colors.transparent);
    final fg = !widget.enabled
        ? c.textTertiary.withOpacity(0.45)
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

class _GhostTextButton extends StatefulWidget {
  const _GhostTextButton({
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
  State<_GhostTextButton> createState() => _GhostTextButtonState();
}

class _GhostTextButtonState extends State<_GhostTextButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    Color fg;
    if (!widget.enabled) {
      fg = c.textTertiary.withOpacity(0.5);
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

class _SortHeaderCell extends StatelessWidget {
  const _SortHeaderCell({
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

/// Selection after a navigation key moves it by [delta] rows. A shift range is
/// returned ordered from its anchor to the moved end, so the first and last
/// items of [selected] stand for those two ends on the next press without
/// separate state.
@visibleForTesting
List<Entry> navigateSelection(
    List<Entry> entries, List<Entry> selected, int delta, bool extend) {
  if (entries.isEmpty) return [];
  final current = selected.isEmpty ? -1 : entries.indexOf(selected.last);
  // With nothing selected, moving down starts above the first row and moving
  // up below the last one, as the Sciter grid did.
  final lead = current >= 0 ? current : (delta > 0 ? -1 : entries.length);
  final next = (lead + delta).clamp(0, entries.length - 1);
  if (!extend || current < 0) return [entries[next]];
  final first = entries.indexOf(selected.first);
  final anchor = first < 0 ? current : first;
  final step = next < anchor ? -1 : 1;
  return [for (var i = anchor; i != next + step; i += step) entries[i]];
}

/// Rows a PageUp/PageDown press moves from [lead] while rows [first]..[last]
/// are fully visible: to that edge first, then a page further, as list views
/// do.
@visibleForTesting
int pageDelta(int lead, int first, int last, bool down) {
  final page = max(1, last - first);
  if (down) return lead < last ? last - lead : page;
  return lead > first ? first - lead : -page;
}
