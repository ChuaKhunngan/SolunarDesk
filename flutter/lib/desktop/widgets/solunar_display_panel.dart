import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:get/get.dart';

class SolunarDisplayPanel extends StatefulWidget {
  final String id;
  final FFI ffi;

  const SolunarDisplayPanel({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<SolunarDisplayPanel> createState() => _SolunarDisplayPanelState();
}

class _SolunarDisplayPanelState extends State<SolunarDisplayPanel> {
  bool _loaded = false;
  int _currentDisplay = 0;
  String _viewMode = 'adaptive'; // 'adaptive' | 'original' | 'scroll'
  bool _individualWindows = false;
  bool _followRemoteCursor = false;
  bool _showRemoteCursor = true;
  bool _muteRemoteSpeakers = false;
  bool _muteAudio = false;
  bool _disableClipboard = false;
  bool _adaptiveResolution = false;

  SessionID get _sessionId => widget.ffi.sessionId;
  PeerInfo get _pi => widget.ffi.ffiModel.pi;

  @override
  void initState() {
    super.initState();
    _loadState();
  }

  Future<void> _loadState() async {
    try {
      final viewStyleRaw =
          await bind.sessionGetViewStyle(sessionId: _sessionId);
      final scrollStyleRaw =
          await bind.sessionGetScrollStyle(sessionId: _sessionId);
      final individual =
          bind.sessionGetDisplaysAsIndividualWindows(sessionId: _sessionId) ==
              'Y';
      final followCursor = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'follow-remote-cursor');
      final showCursor = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'show-remote-cursor');
      final muteRemoteSpeakersRaw = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-mute-remote-speakers');
      final muteRemoteSpeakers = muteRemoteSpeakersRaw == 'Y';
      final muteAudio = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'disable-audio');
      final disableClipboard = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'disable-clipboard');
      final adaptiveResRaw = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-adaptive-resolution');
      final adaptiveRes = adaptiveResRaw == 'Y';

      String viewMode = 'adaptive';
      if (viewStyleRaw == kRemoteViewStyleOriginal) {
        viewMode =
            scrollStyleRaw == kRemoteScrollStyleBar ? 'scroll' : 'original';
      }

      if (!mounted) return;
      setState(() {
        _currentDisplay = _pi.currentDisplay;
        _viewMode = viewMode;
        _individualWindows = individual;
        _followRemoteCursor = followCursor;
        _showRemoteCursor = showCursor;
        _muteRemoteSpeakers = muteRemoteSpeakers;
        _muteAudio = muteAudio;
        _disableClipboard = disableClipboard;
        _adaptiveResolution = adaptiveRes;
        _loaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  Future<void> _switchDisplay(int displayIdx) async {
    if (_currentDisplay == displayIdx) return;
    setState(() => _currentDisplay = displayIdx);
    await bind.sessionSwitchDisplay(
      isDesktop: isDesktop,
      sessionId: _sessionId,
      value: Int32List.fromList([displayIdx]),
    );
    _pi.currentDisplay = displayIdx;
    try {
      CurrentDisplayState.find(widget.id).value = displayIdx;
    } catch (_) {}
  }

  Future<void> _setViewMode(String mode) async {
    if (_viewMode == mode) return;
    setState(() => _viewMode = mode);
    if (mode == 'adaptive') {
      await bind.sessionSetViewStyle(
          sessionId: _sessionId, value: kRemoteViewStyleAdaptive);
      widget.ffi.canvasModel.updateViewStyle();
    } else if (mode == 'original') {
      await bind.sessionSetViewStyle(
          sessionId: _sessionId, value: kRemoteViewStyleOriginal);
      await bind.sessionSetScrollStyle(
          sessionId: _sessionId, value: kRemoteScrollStyleAuto);
      widget.ffi.canvasModel.updateViewStyle();
      widget.ffi.canvasModel.updateScrollStyle();
    } else if (mode == 'scroll') {
      await bind.sessionSetViewStyle(
          sessionId: _sessionId, value: kRemoteViewStyleOriginal);
      await bind.sessionSetScrollStyle(
          sessionId: _sessionId, value: kRemoteScrollStyleBar);
      widget.ffi.canvasModel.updateViewStyle();
      widget.ffi.canvasModel.updateScrollStyle();
    }
  }

  Future<void> _changeResolution(int w, int h) async {
    if (_pi.currentDisplay == kAllDisplayValue) return;
    await bind.sessionChangeResolution(
      sessionId: _sessionId,
      display: _pi.currentDisplay,
      width: w,
      height: h,
    );
  }

  Future<void> _toggleIndividualWindows(bool value) async {
    setState(() => _individualWindows = value);
    await bind.sessionSetDisplaysAsIndividualWindows(
        sessionId: _sessionId, value: value ? 'Y' : 'N');
  }

  Future<void> _toggleFollowCursor(bool value) async {
    setState(() => _followRemoteCursor = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'follow-remote-cursor');
  }

  Future<void> _toggleShowRemoteCursor(bool value) async {
    setState(() => _showRemoteCursor = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'show-remote-cursor');
    try {
      ShowRemoteCursorState.find(widget.id).value = value;
    } catch (_) {}
  }

  Future<void> _toggleMuteRemoteSpeakers(bool value) async {
    setState(() => _muteRemoteSpeakers = value);
    await bind.sessionPeerOption(
      sessionId: _sessionId,
      name: 'solunar-mute-remote-speakers',
      value: value ? 'Y' : 'N',
    );
  }

  Future<void> _toggleMuteAudio(bool value) async {
    setState(() => _muteAudio = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'disable-audio');
  }

  Future<void> _toggleDisableClipboard(bool value) async {
    setState(() => _disableClipboard = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'disable-clipboard');
  }

  Future<void> _toggleAdaptiveResolution(bool value) async {
    setState(() => _adaptiveResolution = value);
    await bind.sessionSetOption(
      sessionId: _sessionId,
      name: 'solunar-adaptive-resolution',
      value: value ? 'Y' : 'N',
    );
    if (!value || !mounted) return;
    final mq = MediaQuery.of(context);
    final targetW = (mq.size.width * mq.devicePixelRatio).round();
    final targetH = (mq.size.height * mq.devicePixelRatio).round();
    if (targetW <= 0 || targetH <= 0) return;
    int bestW = targetW;
    int bestH = targetH;
    final resolutions = _pi.resolutions;
    if (resolutions.isNotEmpty) {
      int bestDist = 1 << 30;
      for (final r in resolutions) {
        final dw = (r.width - targetW).abs();
        final dh = (r.height - targetH).abs();
        final dist = dw + dh;
        if (dist < bestDist) {
          bestDist = dist;
          bestW = r.width;
          bestH = r.height;
        }
      }
    }
    await _changeResolution(bestW, bestH);
  }

  Future<void> _addVirtualDisplay() async {
    if (_pi.isAmyuniIdd) {
      if (_pi.amyuniVirtualDisplayCount.value >= 4) return;
      await bind.sessionToggleVirtualDisplay(
        sessionId: _sessionId,
        index: 0,
        on: true,
      );
    } else if (_pi.isRustDeskIdd) {
      final used = _pi.RustDeskVirtualDisplays;
      for (var i = 1; i <= kMaxVirtualDisplayCount; i++) {
        if (!used.contains(i)) {
          await bind.sessionToggleVirtualDisplay(
            sessionId: _sessionId,
            index: i,
            on: true,
          );
          break;
        }
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _removeVirtualDisplay() async {
    if (_pi.isAmyuniIdd) {
      if (_pi.amyuniVirtualDisplayCount.value <= 0) return;
      await bind.sessionToggleVirtualDisplay(
        sessionId: _sessionId,
        index: 0,
        on: false,
      );
    } else if (_pi.isRustDeskIdd) {
      await bind.sessionToggleVirtualDisplay(
        sessionId: _sessionId,
        index: kAllVirtualDisplay,
        on: false,
      );
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final accent = const Color(0xFF818CF8);
    final surfaceCard = const Color(0xFF0C101B);
    final selectedBg = const Color(0xFF1F2740);
    final mutedText = const Color(0xFF8E96B0);
    final primaryText = const Color(0xFFF1F4FD);

    final displays = _pi.displays;
    final displayCount = displays.isEmpty ? 1 : displays.length;
    final hasMultiDisplay = displays.length > 1;
    final currentDisplayObj = (displays.isNotEmpty &&
            _currentDisplay >= 0 &&
            _currentDisplay < displays.length)
        ? displays[_currentDisplay]
        : (displays.isNotEmpty ? displays[0] : null);
    final curW = currentDisplayObj?.width ?? 0;
    final curH = currentDisplayObj?.height ?? 0;
    final resolutions = _pi.resolutions;
    final viewOnly = widget.ffi.ffiModel.viewOnly;

    final gridTiles = <Widget>[];
    for (int i = 0; i < displayCount; i++) {
      final isSelected = _currentDisplay == i;
      final title = i == 0
          ? st('显示器 1 (主)')
          : '${st('显示器')} ${i + 1}';
      gridTiles.add(_displayTile(
        label: title,
        selected: isSelected,
        enabled: true,
        accent: accent,
        onTap: () => _switchDisplay(i),
      ));
    }
    gridTiles.add(_displayTile(
      label: st('全部显示器'),
      selected: _currentDisplay == kAllDisplayValue,
      enabled: hasMultiDisplay,
      accent: accent,
      onTap: hasMultiDisplay ? () => _switchDisplay(kAllDisplayValue) : null,
    ));
    final privacyModeState = PrivacyModeState.find(widget.id);
    final canVirtualDisplay = showVirtualDisplayMenu(widget.ffi) &&
        widget.ffi.connType == ConnType.defaultConn &&
        !viewOnly &&
        privacyModeState.isEmpty;
    final virtualCount = _pi.isAmyuniIdd
        ? _pi.amyuniVirtualDisplayCount.value
        : (_pi.isRustDeskIdd ? _pi.RustDeskVirtualDisplays.length : 0);

    gridTiles.add(_displayTile(
      label: st('+ 虚拟显示器'),
      selected: virtualCount > 0,
      enabled: canVirtualDisplay && virtualCount < 4,
      badge: virtualCount > 0 ? '+$virtualCount' : null,
      accent: accent,
      onTap: canVirtualDisplay && virtualCount < 4 ? _addVirtualDisplay : null,
    ));
    if (canVirtualDisplay && virtualCount > 0) {
      gridTiles.add(_displayTile(
        label: st('移除虚拟屏'),
        selected: false,
        enabled: true,
        accent: const Color(0xFFF87171),
        onTap: _removeVirtualDisplay,
      ));
    }

    // Pair tiles into 2-column rows
    final gridRows = <Widget>[];
    for (int i = 0; i < gridTiles.length; i += 2) {
      gridRows.add(
        Row(
          children: [
            Expanded(child: gridTiles[i]),
            const SizedBox(width: 8),
            Expanded(
              child: i + 1 < gridTiles.length
                  ? gridTiles[i + 1]
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      );
      if (i + 2 < gridTiles.length) {
        gridRows.add(const SizedBox(height: 8));
      }
    }

    return Container(
      width: 356,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        color: const Color(0xFF111521),
        borderRadius: BorderRadius.circular(14),
      ),
      child: !_loaded
          ? const SizedBox(
              height: 140,
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Row(
                  children: [
                    Text(
                      st('远程显示器'),
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: primaryText,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '$displayCount ${st('块物理屏')}',
                      style: TextStyle(
                        fontSize: 12,
                        color: mutedText,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // 2-column Display Grid
                ...gridRows,
                const SizedBox(height: 14),

                // View Style (moved from Stream Quality)
                _sectionLabel(st('视图比例'), mutedText),
                const SizedBox(height: 6),
                _segmentedRow<String>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: [
                    _DispSegItem('adaptive', st('自适应')),
                    _DispSegItem('original', st('原始 1:1')),
                    _DispSegItem('scroll', st('滚动视图')),
                  ],
                  selected: _viewMode,
                  onTap: _setViewMode,
                ),

                // Remote Resolution selector
                if (curW > 0 && curH > 0) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      _sectionLabel(st('远程分辨率'), mutedText),
                      const Spacer(),
                      Text(
                        '$curW×$curH',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: accent,
                        ),
                      ),
                    ],
                  ),
                  if (resolutions.isNotEmpty &&
                      _currentDisplay != kAllDisplayValue &&
                      !viewOnly) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (currentDisplayObj != null &&
                            currentDisplayObj.originalWidth > 0 &&
                            currentDisplayObj.originalHeight > 0 &&
                            (currentDisplayObj.originalWidth != curW ||
                                currentDisplayObj.originalHeight != curH))
                          _resChip(
                            label:
                                '${st('原始')} (${currentDisplayObj.originalWidth}×${currentDisplayObj.originalHeight})',
                            selected: false,
                            accent: accent,
                            onTap: () => _changeResolution(
                              currentDisplayObj.originalWidth,
                              currentDisplayObj.originalHeight,
                            ),
                          ),
                        ...resolutions.take(6).map((r) {
                          final selected = r.width == curW && r.height == curH;
                          return _resChip(
                            label: '${r.width}×${r.height}',
                            selected: selected,
                            accent: accent,
                            onTap: () => _changeResolution(r.width, r.height),
                          );
                        }),
                      ],
                    ),
                  ],
                ],

                const SizedBox(height: 12),
                Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                const SizedBox(height: 6),

                // Display & Session toggles
                _toggleRow(
                  label: st('以独立窗口打开每个显示器'),
                  value: _individualWindows,
                  enabled: hasMultiDisplay,
                  onChanged:
                      hasMultiDisplay ? _toggleIndividualWindows : null,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('跟随远程鼠标自动切屏'),
                  value: _followRemoteCursor,
                  enabled: hasMultiDisplay,
                  onChanged: hasMultiDisplay ? _toggleFollowCursor : null,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('显示远程鼠标光标'),
                  value: _showRemoteCursor,
                  enabled: !viewOnly,
                  onChanged: viewOnly ? null : _toggleShowRemoteCursor,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('静音被控端扬声器'),
                  value: _muteRemoteSpeakers,
                  enabled: !viewOnly,
                  onChanged: viewOnly ? null : _toggleMuteRemoteSpeakers,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('静音本地播放'),
                  value: _muteAudio,
                  enabled: true,
                  onChanged: _toggleMuteAudio,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('禁用剪贴板同步'),
                  value: _disableClipboard,
                  enabled: !viewOnly,
                  onChanged: viewOnly ? null : _toggleDisableClipboard,
                  accent: accent,
                ),
                _toggleRow(
                  label: st('自适应远程分辨率'),
                  value: _adaptiveResolution,
                  enabled: !viewOnly && _currentDisplay != kAllDisplayValue,
                  onChanged: (!viewOnly && _currentDisplay != kAllDisplayValue)
                      ? _toggleAdaptiveResolution
                      : null,
                  accent: accent,
                ),
                if (widget.ffi.connType == ConnType.defaultConn &&
                    (_pi.features.privacyMode ||
                        privacyModeState.isNotEmpty) &&
                    (widget.ffi.ffiModel.keyboard ||
                        privacyModeState.isNotEmpty)) ...[
                  const SizedBox(height: 6),
                  Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                  const SizedBox(height: 6),
                  _sectionLabel(st('被控端防窥屏'), mutedText),
                  const SizedBox(height: 4),
                  Obx(() {
                    final privacyItems = toolbarPrivacyMode(
                        privacyModeState, context, widget.id, widget.ffi);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final item in privacyItems)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Row(
                              children: [
                                Expanded(
                                  child: DefaultTextStyle.merge(
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: item.onChanged == null
                                          ? mutedText.withOpacity(0.55)
                                          : primaryText,
                                    ),
                                    child: item.child,
                                  ),
                                ),
                                Transform.scale(
                                  scale: 0.78,
                                  alignment: Alignment.centerRight,
                                  child: Switch.adaptive(
                                    value: item.value,
                                    onChanged: item.onChanged == null
                                        ? null
                                        : (v) => item.onChanged!(v),
                                    activeColor: accent,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
                  }),
                ],
              ],
            ),
    );
  }

  Widget _displayTile({
    required String label,
    required bool selected,
    required bool enabled,
    required Color accent,
    String? badge,
    VoidCallback? onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF19203A) : const Color(0xFF151926),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected
                ? accent.withOpacity(0.75)
                : Colors.white.withOpacity(0.10),
            width: selected ? 1.2 : 1,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: !enabled
                      ? const Color(0xFF6B738C)
                      : (selected ? accent : const Color(0xFFE2E6F3)),
                ),
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 4),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.06),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  badge,
                  style: const TextStyle(
                    fontSize: 9.5,
                    color: Color(0xFF8E96B0),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _resChip({
    required String label,
    required bool selected,
    required Color accent,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF1F2740) : const Color(0xFF0C101B),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected
                ? accent.withOpacity(0.65)
                : Colors.white.withOpacity(0.08),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? Colors.white : const Color(0xFFA2A9C2),
          ),
        ),
      ),
    );
  }

  Widget _sectionLabel(String text, Color color) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
        color: color,
      ),
    );
  }

  Widget _segmentedRow<T>({
    required Color bg,
    required Color selectedBg,
    required List<_DispSegItem<T>> items,
    required T? selected,
    required Future<void> Function(T) onTap,
  }) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: Colors.white.withOpacity(0.06)),
      ),
      child: Row(
        children: items.map((item) {
          final isSelected = selected == item.value;
          return Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onTap(item.value),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                decoration: BoxDecoration(
                  color: isSelected ? selectedBg : Colors.transparent,
                  borderRadius: BorderRadius.circular(6.5),
                  border: isSelected
                      ? Border.all(color: Colors.white.withOpacity(0.10))
                      : null,
                ),
                child: Text(
                  item.label,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                    color: isSelected
                        ? const Color(0xFFFFFFFF)
                        : const Color(0xFFA2A9C2),
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _toggleRow({
    required String label,
    required bool value,
    required bool enabled,
    required ValueChanged<bool>? onChanged,
    required Color accent,
    String? badge,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: enabled
                          ? const Color(0xFFE6EAF7)
                          : const Color(0xFF7D859E),
                    ),
                  ),
                ),
                if (badge != null) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.06),
                      borderRadius: BorderRadius.circular(4),
                      border:
                          Border.all(color: Colors.white.withOpacity(0.10)),
                    ),
                    child: Text(
                      badge,
                      style: const TextStyle(
                        fontSize: 10,
                        color: Color(0xFF8E96B0),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Transform.scale(
            scale: 0.78,
            alignment: Alignment.centerRight,
            child: Switch(
              value: value,
              onChanged: enabled ? onChanged : null,
              activeColor: Colors.white,
              activeTrackColor: accent,
              inactiveThumbColor: Colors.white.withOpacity(0.75),
              inactiveTrackColor: Colors.white.withOpacity(0.14),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }
}

class _DispSegItem<T> {
  final T value;
  final String label;

  const _DispSegItem(this.value, this.label);
}
