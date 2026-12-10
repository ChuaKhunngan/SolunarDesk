// main window right pane

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/solunar_widgets.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/theme/solunar_theme.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import '../../common.dart';
import '../../common/formatter/id_formatter.dart';
import '../../common/widgets/autocomplete.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../models/platform_model.dart';

class OnlineStatusWidget extends StatefulWidget {
  const OnlineStatusWidget({Key? key, this.onSvcStatusChanged})
      : super(key: key);

  final VoidCallback? onSvcStatusChanged;

  @override
  State<OnlineStatusWidget> createState() => _OnlineStatusWidgetState();
}

/// Status pill widget that also keeps [stateGlobal.svcStatus] synchronized.
class _OnlineStatusWidgetState extends State<OnlineStatusWidget> {
  final _svcStopped = Get.find<RxBool>(tag: 'stop-service');
  Timer? _updateTimer;

  @override
  void initState() {
    super.initState();
    _updateTimer = periodic_immediate(const Duration(seconds: 1), () async {
      await updateStatus();
    });
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    return Obx(() {
      widget.onSvcStatusChanged?.call();
      final stopped = _svcStopped.value;
      final status = stateGlobal.svcStatus.value;

      String label;
      SolunarStatusTone tone;
      bool pulsing = false;

      if (stopped) {
        label = '仅呼出模式 · 已暂停被控';
        tone = SolunarStatusTone.warn;
      } else if (status == SvcStatus.ready) {
        label = '已就绪 · P2P 直连可用';
        tone = SolunarStatusTone.ok;
        pulsing = true;
      } else if (status == SvcStatus.connecting) {
        label = translate('connecting_status');
        tone = SolunarStatusTone.warn;
      } else {
        label = translate('not_ready_status');
        tone = SolunarStatusTone.err;
      }

      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SolunarStatusPill(
            label: label,
            tone: tone,
            pulsing: pulsing,
          ),
          if (stopped && bind.isIncomingOnly()) ...[
            const SizedBox(width: 8),
            InkWell(
              onTap: () async {
                await start_service(true);
              },
              child: Text(
                translate('Start service'),
                style: TextStyle(
                  color: c.link,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  decoration: TextDecoration.underline,
                ),
              ),
            ),
          ],
        ],
      );
    });
  }

  Future<void> updateStatus() async {
    try {
      final status =
          jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
      final statusNum = status['status_num'] as int;
      if (statusNum == 0) {
        stateGlobal.svcStatus.value = SvcStatus.connecting;
      } else if (statusNum == -1) {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      } else if (statusNum == 1) {
        stateGlobal.svcStatus.value = SvcStatus.ready;
      } else {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      }
      try {
        stateGlobal.videoConnCount.value = status['video_conn_count'] as int;
      } catch (_) {}
    } catch (_) {}
  }
}

/// Connection page for connecting to a remote peer (right column of Home).
class ConnectionPage extends StatefulWidget {
  const ConnectionPage({Key? key}) : super(key: key);

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

/// State for the connection page.
class _ConnectionPageState extends State<ConnectionPage>
    with SingleTickerProviderStateMixin, WindowListener {
  final _idController = IDTextEditingController();
  final RxBool _idInputFocused = false.obs;
  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  bool isWindowMinimized = false;
  bool _showAllPeerTabs = false;

  final AllPeersLoader _allPeersLoader = AllPeersLoader();

  // https://github.com/flutter/flutter/issues/157244
  Iterable<Peer> _autocompleteOpts = [];

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(onFocusChanged);
    gFFI.recentPeersModel.addListener(_onPeersChanged);
    gFFI.favoritePeersModel.addListener(_onPeersChanged);
    if (_idController.text.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final lastRemoteId = await bind.mainGetLastRemoteId();
        if (mounted && lastRemoteId != _idController.id) {
          setState(() {
            _idController.id = lastRemoteId;
          });
        }
        bind.mainLoadRecentPeers();
        bind.mainLoadFavPeers();
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        bind.mainLoadRecentPeers();
        bind.mainLoadFavPeers();
      });
    }
    Get.put<TextEditingController>(_idEditingController);
    Get.put<IDTextEditingController>(_idController);
    windowManager.addListener(this);
  }

  void _onPeersChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    gFFI.recentPeersModel.removeListener(_onPeersChanged);
    gFFI.favoritePeersModel.removeListener(_onPeersChanged);
    _idController.dispose();
    windowManager.removeListener(this);
    _allPeersLoader.clear();
    _idFocusNode.removeListener(onFocusChanged);
    _idFocusNode.dispose();
    _idEditingController.dispose();
    if (Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    super.dispose();
  }

  @override
  void onWindowEvent(String eventName) {
    super.onWindowEvent(eventName);
    if (eventName == 'minimize') {
      isWindowMinimized = true;
    } else if (eventName == 'maximize' || eventName == 'restore') {
      if (isWindowMinimized && isWindows) {
        // windows can't update when minimized.
        Get.forceAppUpdate();
      }
      isWindowMinimized = false;
    }
  }

  @override
  void onWindowEnterFullScreen() {
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  void onFocusChanged() {
    _idInputFocused.value = _idFocusNode.hasFocus;
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }
      final textLength = _idEditingController.value.text.length;
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  void onConnect({
    bool isFileTransfer = false,
    bool isViewCamera = false,
    bool isTerminal = false,
    bool isTcpTunneling = false,
  }) {
    final id = _idController.id;
    connect(
      context,
      id,
      isFileTransfer: isFileTransfer,
      isViewCamera: isViewCamera,
      isTerminal: isTerminal,
      isTcpTunneling: isTcpTunneling,
    );
  }

  List<Peer> _mergedQuickPeers() {
    final seen = <String>{};
    final result = <Peer>[];
    for (final peer in gFFI.favoritePeersModel.peers) {
      if (peer.id.isNotEmpty && seen.add(peer.id)) {
        result.add(peer);
      }
    }
    for (final peer in gFFI.recentPeersModel.peers) {
      if (peer.id.isNotEmpty && seen.add(peer.id)) {
        result.add(peer);
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildRemoteConnectCard(context),
        const SizedBox(height: 16),
        Expanded(child: _buildRecentDevicesCard(context)),
      ],
    );
  }

  Widget _buildRemoteConnectCard(BuildContext context) {
    final c = SolunarColors.of(context);
    return SolunarCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '控制远程设备',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: c.text,
                ),
              ),
              const Spacer(),
              Text(
                '输入对方 9 位设备码或局域网 IP',
                style: TextStyle(
                  fontSize: 12,
                  color: c.muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _buildAutocompleteInput(context)),
              const SizedBox(width: 10),
              SolunarButton(
                label: '连接',
                trailingIcon: Icons.arrow_forward_rounded,
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 22),
                fontSize: 14,
                onPressed: () => onConnect(),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAutocompleteInput(BuildContext context) {
    final c = SolunarColors.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        return RawAutocomplete<Peer>(
          optionsBuilder: (TextEditingValue textEditingValue) {
            if (textEditingValue.text == '') {
              _autocompleteOpts = const Iterable<Peer>.empty();
            } else if (_allPeersLoader.peers.isEmpty &&
                !_allPeersLoader.isPeersLoaded) {
              final emptyPeer = Peer(
                id: '',
                username: '',
                hostname: '',
                alias: '',
                platform: '',
                tags: [],
                hash: '',
                password: '',
                forceAlwaysRelay: false,
                rdpPort: '',
                rdpUsername: '',
                loginName: '',
                device_group_name: '',
                note: '',
              );
              _autocompleteOpts = [emptyPeer];
            } else {
              final textWithoutSpaces =
                  textEditingValue.text.replaceAll(' ', '');
              if (int.tryParse(textWithoutSpaces) != null) {
                textEditingValue = TextEditingValue(
                  text: textWithoutSpaces,
                  selection: textEditingValue.selection,
                );
              }
              final textToFind = textEditingValue.text.toLowerCase();
              _autocompleteOpts = _allPeersLoader.peers
                  .where((peer) =>
                      peer.id.toLowerCase().contains(textToFind) ||
                      peer.username.toLowerCase().contains(textToFind) ||
                      peer.hostname.toLowerCase().contains(textToFind) ||
                      peer.alias.toLowerCase().contains(textToFind))
                  .toList();
              _allPeersLoader.queryOnlines(_autocompleteOpts);
            }
            return _autocompleteOpts;
          },
          focusNode: _idFocusNode,
          textEditingController: _idEditingController,
          fieldViewBuilder: (
            BuildContext context,
            TextEditingController fieldTextEditingController,
            FocusNode fieldFocusNode,
            VoidCallback onFieldSubmitted,
          ) {
            updateTextAndPreserveSelection(
                fieldTextEditingController, _idController.text);
            return Obx(() => SolunarTextField(
                  controller: fieldTextEditingController,
                  selectAllOnFocus: isDesktop ? false : null,
                  focusNode: fieldFocusNode,
                  monospace: true,
                  height: 40,
                  fontSize: 14,
                  keyboardType: TextInputType.visiblePassword,
                  hintText: _idInputFocused.value
                      ? null
                      : '输入远端设备码，例如 619 304 821',
                  inputFormatters: [IDTextInputFormatter()],
                  onChanged: (v) {
                    _idController.id = v;
                  },
                  onSubmitted: (_) => onConnect(),
                ).workaroundFreezeLinuxMint());
          },
          onSelected: (option) {
            setState(() {
              _idController.id = option.id;
              FocusScope.of(context).unfocus();
            });
          },
          optionsViewBuilder: (
            BuildContext context,
            AutocompleteOnSelected<Peer> onSelected,
            Iterable<Peer> options,
          ) {
            options = _autocompleteOpts;
            double maxHeight = options.length * 50;
            if (options.length == 1) {
              maxHeight = 52;
            } else if (options.length == 3) {
              maxHeight = 146;
            } else if (options.length == 4) {
              maxHeight = 193;
            }
            maxHeight = maxHeight.clamp(0, 200);

            return Align(
              alignment: Alignment.topLeft,
              child: Container(
                margin: const EdgeInsets.only(top: 6),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(SolunarTheme.radiusMd),
                  border: Border.all(color: c.border, width: 1),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.16),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(SolunarTheme.radiusMd),
                  child: Material(
                    color: c.surface,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: maxHeight,
                        maxWidth: constraints.maxWidth,
                      ),
                      child: _allPeersLoader.peers.isEmpty &&
                              !_allPeersLoader.isPeersLoaded
                          ? const SizedBox(
                              height: 72,
                              child: Center(
                                child: SizedBox(
                                  width: 20,
                                  height: 20,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2),
                                ),
                              ),
                            )
                          : ListView(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              children: options
                                  .map((peer) => AutocompletePeerTile(
                                      onSelect: () => onSelected(peer),
                                      peer: peer))
                                  .toList(),
                            ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildRecentDevicesCard(BuildContext context) {
    final c = SolunarColors.of(context);
    final peers = _mergedQuickPeers();

    return SolunarCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '常用与最近设备',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: c.text,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${peers.length} 台设备',
                style: TextStyle(
                  fontSize: 12,
                  color: c.muted,
                ),
              ),
              const Spacer(),
              _buildViewToggle(context),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: _showAllPeerTabs
                ? const PeerTabPage()
                : _buildCompactPeerList(context, peers),
          ),
        ],
      ),
    );
  }

  Widget _buildViewToggle(BuildContext context) {
    final c = SolunarColors.of(context);
    Widget tabBtn(String label, bool active, VoidCallback onTap) {
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: active ? c.primarySoft : Colors.transparent,
              borderRadius: BorderRadius.circular(SolunarTheme.radiusPill),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: active ? c.onPrimarySoft : c.muted,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          tabBtn('极简列表', !_showAllPeerTabs, () {
            if (_showAllPeerTabs) setState(() => _showAllPeerTabs = false);
          }),
          tabBtn('全部视图', _showAllPeerTabs, () {
            if (!_showAllPeerTabs) setState(() => _showAllPeerTabs = true);
          }),
        ],
      ),
    );
  }

  Widget _buildCompactPeerList(BuildContext context, List<Peer> peers) {
    final c = SolunarColors.of(context);
    if (peers.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: c.surface2,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.devices_rounded,
                size: 22,
                color: c.muted,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '暂无最近或常用设备',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '在上方输入对方设备码即可一键建立 P2P 连接',
              style: TextStyle(fontSize: 12, color: c.muted),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      itemCount: peers.length,
      separatorBuilder: (_, __) => const SolunarDashedDivider(),
      itemBuilder: (context, index) => _buildPeerRow(context, peers[index]),
    );
  }

  Widget _buildPeerRow(BuildContext context, Peer peer) {
    final c = SolunarColors.of(context);
    final displayName = peer.alias.isNotEmpty
        ? peer.alias
        : (peer.hostname.isNotEmpty
            ? peer.hostname
            : (peer.username.isNotEmpty ? peer.username : peer.id));
    final initial = displayName.isNotEmpty
        ? displayName.characters.first.toUpperCase()
        : '?';
    final formattedId = formatID(peer.id);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: peer.online ? c.primarySoft : c.surface2,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Text(
              initial,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: peer.online ? c.onPrimarySoft : c.muted,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: c.text,
                  ),
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Text(
                      formattedId,
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        color: c.muted,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      peer.online ? '● 在线' : '○ 离线',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: peer.online ? c.ok : c.muted,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          SolunarButton(
            label: '连接',
            variant: peer.online
                ? SolunarButtonVariant.tonal
                : SolunarButtonVariant.secondary,
            height: 32,
            fontSize: 12,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            onPressed: () {
              _idController.id = peer.id;
              connect(context, peer.id);
            },
          ),
        ],
      ),
    );
  }
}
