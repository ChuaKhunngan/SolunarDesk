import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/services/solunar_display_layout_manager.dart';

/// Shows the visual Display Arrangement dialog (inspired by macOS / Windows
/// Display Settings) allowing users to drag remote displays onto proportional
/// representations of their local physical monitors (including ultrawide).
Future<Map<int, List<int>>?> showSolunarDisplayArrangementDialog({
  required BuildContext context,
  required List<SolunarLocalScreen> localScreens,
  required List<Display> remoteDisplays,
  required Map<int, List<int>> initialAssignments,
}) {
  return showDialog<Map<int, List<int>>>(
    context: context,
    barrierColor: Colors.black.withOpacity(0.65),
    builder: (_) => _SolunarDisplayArrangementDialog(
      localScreens: localScreens,
      remoteDisplays: remoteDisplays,
      initialAssignments: initialAssignments,
    ),
  );
}

class _SolunarDisplayArrangementDialog extends StatefulWidget {
  const _SolunarDisplayArrangementDialog({
    required this.localScreens,
    required this.remoteDisplays,
    required this.initialAssignments,
  });

  final List<SolunarLocalScreen> localScreens;
  final List<Display> remoteDisplays;
  final Map<int, List<int>> initialAssignments;

  @override
  State<_SolunarDisplayArrangementDialog> createState() =>
      _SolunarDisplayArrangementDialogState();
}

class _SolunarDisplayArrangementDialogState
    extends State<_SolunarDisplayArrangementDialog> {
  late Map<int, List<int>> _assignments;
  int? _hoverLocalIdx;

  @override
  void initState() {
    super.initState();
    _assignments = {
      for (final s in widget.localScreens)
        s.index: List<int>.from(widget.initialAssignments[s.index] ?? const []),
    };
    final anyAssigned = _assignments.values.any((list) => list.isNotEmpty);
    if (!anyAssigned) {
      _resetDefault1to1();
    }
  }

  void _resetDefault1to1() {
    final next = <int, List<int>>{
      for (final s in widget.localScreens) s.index: <int>[],
    };
    final count = math.min(
      widget.localScreens.length,
      widget.remoteDisplays.length,
    );
    for (int i = 0; i < count; i++) {
      next[widget.localScreens[i].index] = [i];
    }
    setState(() => _assignments = next);
  }

  void _assignRemoteToLocal(int remoteIdx, int localIdx) {
    setState(() {
      // Remove remoteIdx from any other local monitor slot first so it moves cleanly.
      for (final entry in _assignments.entries) {
        if (entry.key != localIdx) {
          entry.value.remove(remoteIdx);
        }
      }
      final list = _assignments.putIfAbsent(localIdx, () => <int>[]);
      if (!list.contains(remoteIdx)) {
        list.add(remoteIdx);
        list.sort();
      }
    });
  }

  void _removeRemoteFromLocal(int remoteIdx, int localIdx) {
    setState(() {
      _assignments[localIdx]?.remove(remoteIdx);
    });
  }

  int? _assignedLocalForRemote(int remoteIdx) {
    for (final e in _assignments.entries) {
      if (e.value.contains(remoteIdx)) return e.key;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    const bg = Color(0xFF111521);
    const panelBg = Color(0xFF0B0E17);
    const accent = Color(0xFF818CF8);
    const textPrimary = Color(0xFFF1F4FD);
    const textMuted = Color(0xFF8E96B0);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(28),
      child: Container(
        width: 680,
        constraints: const BoxConstraints(maxHeight: 580),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white.withOpacity(0.12)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.55),
              blurRadius: 32,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Row(
              children: [
                const Icon(Icons.dashboard_customize_rounded,
                    size: 18, color: accent),
                const SizedBox(width: 8),
                Text(
                  st('全屏屏幕编排'),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: textPrimary,
                  ),
                ),
                const Spacer(),
                Text(
                  '${st('本机')} ${widget.localScreens.length} ${st('屏')} · ${st('被控')} ${widget.remoteDisplays.length} ${st('屏')}',
                  style: const TextStyle(fontSize: 12, color: textMuted),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              st('将下方被控端屏幕拖入对应的本机屏幕槽位；同一块带鱼屏可拖入多块远端屏并排显示'),
              style: const TextStyle(fontSize: 12, color: textMuted),
            ),
            const SizedBox(height: 14),

            // Top Canvas: Proportional Local Physical Monitors
            Container(
              height: 230,
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: panelBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white.withOpacity(0.08)),
              ),
              child: LayoutBuilder(
                builder: (context, constraints) =>
                    _buildLocalMonitorCanvas(constraints, accent),
              ),
            ),
            const SizedBox(height: 16),

            // Bottom Tray: Draggable Remote Displays
            Text(
              st('被控端显示器（拖拽到上方本机屏幕）'),
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: textMuted,
              ),
            ),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (int i = 0; i < widget.remoteDisplays.length; i++) ...[
                    _buildRemoteDraggableCard(
                      i,
                      widget.remoteDisplays[i],
                      accent,
                    ),
                    if (i + 1 < widget.remoteDisplays.length)
                      const SizedBox(width: 10),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 18),

            // Footer Buttons
            Row(
              children: [
                TextButton.icon(
                  onPressed: _resetDefault1to1,
                  icon: const Icon(Icons.refresh_rounded, size: 15),
                  label: Text(st('恢复 1:1 默认')),
                  style: TextButton.styleFrom(
                    foregroundColor: textMuted,
                    textStyle: const TextStyle(fontSize: 12.5),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(null),
                  style: TextButton.styleFrom(
                    foregroundColor: textMuted,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                  ),
                  child: Text(st('取消')),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: () {
                    final out = <int, List<int>>{
                      for (final e in _assignments.entries)
                        if (e.value.isNotEmpty) e.key: List<int>.from(e.value),
                    };
                    Navigator.of(context).pop(out);
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 18, vertical: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: Text(st('应用编排')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLocalMonitorCanvas(BoxConstraints constraints, Color accent) {
    final screens = widget.localScreens;
    if (screens.isEmpty) {
      return Center(
        child: Text(
          st('未检测到本机显示器'),
          style: const TextStyle(color: Color(0xFF8E96B0), fontSize: 13),
        ),
      );
    }

    // Compute bounding box of all local screens in real coordinates so
    // ultrawides, portrait monitors, and multi-monitor layouts preserve true proportions.
    double minX = screens.first.rect.left;
    double minY = screens.first.rect.top;
    double maxX = screens.first.rect.right;
    double maxY = screens.first.rect.bottom;
    for (final s in screens) {
      minX = math.min(minX, s.rect.left);
      minY = math.min(minY, s.rect.top);
      maxX = math.max(maxX, s.rect.right);
      maxY = math.max(maxY, s.rect.bottom);
    }
    final totalW = math.max(1.0, maxX - minX);
    final totalH = math.max(1.0, maxY - minY);
    final scale = math.min(
      (constraints.maxWidth - 8) / totalW,
      (constraints.maxHeight - 8) / totalH,
    );
    final offsetX = (constraints.maxWidth - totalW * scale) * 0.5;
    final offsetY = (constraints.maxHeight - totalH * scale) * 0.5;

    return Stack(
      children: [
        for (final s in screens)
          Positioned(
            left: offsetX + (s.rect.left - minX) * scale + 3,
            top: offsetY + (s.rect.top - minY) * scale + 3,
            width: math.max(96.0, s.rect.width * scale - 6),
            height: math.max(72.0, s.rect.height * scale - 6),
            child: _buildLocalMonitorSlot(s, accent),
          ),
      ],
    );
  }

  Widget _buildLocalMonitorSlot(SolunarLocalScreen screen, Color accent) {
    final assigned = _assignments[screen.index] ?? const <int>[];
    final isHover = _hoverLocalIdx == screen.index;

    return DragTarget<int>(
      onWillAcceptWithDetails: (_) {
        if (_hoverLocalIdx != screen.index) {
          setState(() => _hoverLocalIdx = screen.index);
        }
        return true;
      },
      onLeave: (_) {
        if (_hoverLocalIdx == screen.index) {
          setState(() => _hoverLocalIdx = null);
        }
      },
      onAcceptWithDetails: (details) {
        setState(() => _hoverLocalIdx = null);
        _assignRemoteToLocal(details.data, screen.index);
      },
      builder: (context, candidateData, rejectedData) {
        final active = isHover || candidateData.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: active
                ? accent.withOpacity(0.20)
                : (assigned.isNotEmpty
                    ? const Color(0xFF1A2136)
                    : const Color(0xFF131826)),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: active
                  ? accent
                  : (assigned.isNotEmpty
                      ? accent.withOpacity(0.55)
                      : Colors.white.withOpacity(0.14)),
              width: active ? 2 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      screen.name,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFE6EBFA),
                      ),
                    ),
                  ),
                  Text(
                    '${screen.widthPx}×${screen.heightPx}',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      color: Color(0xFF8E96B0),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Expanded(
                child: assigned.isEmpty
                    ? Center(
                        child: Text(
                          st('留空（不占用）'),
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.white.withOpacity(0.32),
                          ),
                        ),
                      )
                    : Row(
                        children: [
                          for (int k = 0; k < assigned.length; k++) ...[
                            Expanded(
                              child: Container(
                                height: double.infinity,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 6),
                                decoration: BoxDecoration(
                                  color: accent.withOpacity(0.24),
                                  borderRadius: BorderRadius.circular(7),
                                  border: Border.all(
                                    color: accent.withOpacity(0.65),
                                  ),
                                ),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        '${st('远端屏')} ${assigned[k] + 1}',
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    GestureDetector(
                                      onTap: () => _removeRemoteFromLocal(
                                          assigned[k], screen.index),
                                      child: Icon(
                                        Icons.close_rounded,
                                        size: 13,
                                        color: Colors.white.withOpacity(0.75),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (k + 1 < assigned.length)
                              const SizedBox(width: 5),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRemoteDraggableCard(int idx, Display disp, Color accent) {
    final ratio = (disp.width > 0 && disp.height > 0)
        ? (disp.width / disp.height).clamp(1.0, 2.6)
        : 1.6;
    const cardH = 62.0;
    final cardW = (cardH * ratio).clamp(104.0, 170.0);
    final assignedLocal = _assignedLocalForRemote(idx);

    Widget buildCard({bool dragging = false}) {
      return Container(
        width: cardW,
        height: cardH,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: dragging
              ? accent.withOpacity(0.32)
              : (assignedLocal != null
                  ? const Color(0xFF1A2238)
                  : const Color(0xFF171C2C)),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: dragging || assignedLocal != null
                ? accent.withOpacity(0.75)
                : Colors.white.withOpacity(0.14),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(
              children: [
                Icon(Icons.monitor_rounded, size: 13, color: accent),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    idx == 0
                        ? st('远端屏 1 (主)')
                        : '${st('远端屏')} ${idx + 1}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFF1F4FD),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              assignedLocal != null
                  ? '${disp.width}×${disp.height} · ${st('已分配屏')} ${assignedLocal + 1}'
                  : '${disp.width}×${disp.height}',
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: Color(0xFF8E96B0),
              ),
            ),
          ],
        ),
      );
    }

    return Draggable<int>(
      data: idx,
      feedback: Material(
        color: Colors.transparent,
        child: buildCard(dragging: true),
      ),
      childWhenDragging: Opacity(opacity: 0.4, child: buildCard()),
      child: buildCard(),
    );
  }
}
