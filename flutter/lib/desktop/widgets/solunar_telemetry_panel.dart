import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:provider/provider.dart';

class SolunarTelemetryPanel extends StatefulWidget {
  final String id;
  final FFI ffi;

  const SolunarTelemetryPanel({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<SolunarTelemetryPanel> createState() => _SolunarTelemetryPanelState();
}

class _SolunarTelemetryPanelState extends State<SolunarTelemetryPanel> {
  String _fpsMode = 'vfr';
  int _fpsCap = 60;
  int _bitrateCapMbps = 0;
  bool _hdr10Enabled = true;
  bool _hudEnabled = false;
  String _congestionLevel = 'normal';
  String _activeProfile = 'solunar';
  int _congestionTargetKbps = 0;
  int _lossPermille = 0;
  int _videoDropCount = 0;
  Timer? _kernelPollTimer;

  SessionID get _sessionId => widget.ffi.sessionId;

  @override
  void initState() {
    super.initState();
    _loadOptions();
    _pollNetKernelTelemetry();
    _kernelPollTimer = Timer.periodic(
      const Duration(milliseconds: 1500),
      (_) {
        _pollNetKernelTelemetry();
        _loadOptions();
      },
    );
  }

  @override
  void dispose() {
    _kernelPollTimer?.cancel();
    super.dispose();
  }

  Future<void> _pollNetKernelTelemetry() async {
    try {
      final raw = await bind.mainGetOption(key: 'solunar-net-kernel-info');
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final level = (decoded['congestion_level'] as String? ?? 'normal').toLowerCase();
      final profile = (decoded['profile'] as String? ?? 'solunar').toLowerCase();
      final target = (decoded['congestion_target_kbps'] as num?)?.toInt() ?? 0;
      final loss = (decoded['loss_permille'] as num?)?.toInt() ?? 0;
      final drops = (decoded['video_drop_count'] as num?)?.toInt() ?? 0;
      if (!mounted) return;
      if (level != _congestionLevel ||
          profile != _activeProfile ||
          target != _congestionTargetKbps ||
          loss != _lossPermille ||
          drops != _videoDropCount) {
        setState(() {
          _congestionLevel = level;
          _activeProfile = profile;
          _congestionTargetKbps = target;
          _lossPermille = loss;
          _videoDropCount = drops;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadOptions() async {
    try {
      final peerFpsMode = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-fps-mode');
      final fpsModeRaw = (peerFpsMode != null && peerFpsMode.isNotEmpty)
          ? peerFpsMode
          : await bind.mainGetOption(key: 'solunar-fps-mode');
      final peerFps =
          await bind.sessionGetOption(sessionId: _sessionId, arg: 'custom-fps');
      final fpsRaw = (peerFps != null && peerFps.isNotEmpty)
          ? peerFps
          : await bind.mainGetOption(key: 'custom-fps');
      final peerBitrate = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-max-bitrate-kbps');
      final bitrateRaw = (peerBitrate != null && peerBitrate.isNotEmpty)
          ? peerBitrate
          : await bind.mainGetOption(key: 'solunar-max-bitrate-kbps');
      final hdr10Raw = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-hdr10');
      final hdr10 = hdr10Raw == null || hdr10Raw.isEmpty
          ? true
          : (hdr10Raw == 'Y' || hdr10Raw.toLowerCase() == 'true');
      final showHud = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'show-quality-monitor');
      final i444 = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'i444');
      if (!SolunarDirectMetalBridge.framePacingInitialized) {
        final rawPacing = await bind.mainGetOption(key: 'solunar-frame-pacing');
        final pacing = rawPacing == null || rawPacing.isEmpty
            ? true
            : (rawPacing != 'N' && rawPacing.toLowerCase() != 'false');
        await SolunarDirectMetalBridge.setFramePacing(pacing);
      }
      widget.ffi.qualityMonitorModel.setHdr10(hdr10);
      widget.ffi.qualityMonitorModel.setI444(i444);
      widget.ffi.qualityMonitorModel
          .setFramePacing(SolunarDirectMetalBridge.framePacingEnabled);
      final nextFpsMode = (fpsModeRaw?.toLowerCase() == 'cfr') ? 'cfr' : 'vfr';
      final nextFpsCap = int.tryParse(fpsRaw ?? '') ?? 60;
      final kbps = int.tryParse(bitrateRaw ?? '') ?? 0;
      final nextBitrateCapMbps = kbps > 0 ? (kbps / 1000).round() : 0;
      if (!mounted) return;
      if (nextFpsMode != _fpsMode ||
          nextFpsCap != _fpsCap ||
          nextBitrateCapMbps != _bitrateCapMbps ||
          hdr10 != _hdr10Enabled ||
          showHud != _hudEnabled) {
        setState(() {
          _fpsMode = nextFpsMode;
          _fpsCap = nextFpsCap;
          _bitrateCapMbps = nextBitrateCapMbps;
          _hdr10Enabled = hdr10;
          _hudEnabled = showHud;
        });
      }
    } catch (_) {}
  }

  Future<void> _toggleHud(bool value) async {
    if (_hudEnabled == value) return;
    setState(() => _hudEnabled = value);
    await bind.sessionToggleOption(
        sessionId: _sessionId, value: 'show-quality-monitor');
    await widget.ffi.qualityMonitorModel.checkShowQualityMonitor(_sessionId);
  }

  String _formatBitrate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return '—';
    final trimmed = raw.trim();
    final kbps = double.tryParse(trimmed.replaceAll(RegExp(r'[^0-9.]'), ''));
    if (kbps != null && !trimmed.toLowerCase().contains('m')) {
      if (kbps >= 1000) {
        return '${(kbps / 1000).toStringAsFixed(1)} Mbps';
      }
      return '${kbps.round()} kbps';
    }
    return trimmed;
  }

  String _formatChroma(String? raw) {
    final c = (raw ?? '').trim().toUpperCase();
    if (c.contains('444')) return '4:4:4';
    if (c.contains('420')) return '4:2:0';
    if (c.isNotEmpty) return c;
    return '4:2:0';
  }

  String _formatCodec(String? raw) {
    final c = (raw ?? '').trim().toUpperCase();
    if (c == 'H265' || c == 'HEVC') return 'H.265';
    if (c == 'H264' || c == 'AVC') return 'H.264';
    if (c.isEmpty) return '—';
    return c;
  }

  String _formatResolution() {
    try {
      final pi = widget.ffi.ffiModel.pi;
      if (pi.displays.isNotEmpty) {
        final idx = (pi.currentDisplay >= 0 &&
                pi.currentDisplay < pi.displays.length)
            ? pi.currentDisplay
            : 0;
        final d = pi.displays[idx];
        if (d.width > 0 && d.height > 0) {
          return '${d.width}×${d.height}';
        }
      }
    } catch (_) {}
    return '—';
  }

  String _transportBadge() {
    final fm = widget.ffi.ffiModel;
    return formatSolunarTransportLabel(
      fm.direct,
      fm.cachedPeerData.streamType,
      profile: _activeProfile,
    );
  }

  @override
  Widget build(BuildContext context) {
    final accent = const Color(0xFF818CF8);
    final green = const Color(0xFF34D399);
    final mutedText = const Color(0xFF8E96B0);
    final primaryText = const Color(0xFFF1F4FD);

    return ChangeNotifierProvider.value(
      value: widget.ffi.qualityMonitorModel,
      child: Consumer<QualityMonitorModel>(
        builder: (_, qm, __) {
          final fps = (qm.data.fps ?? '').trim();
          final delay = (qm.data.delay ?? '').trim();
          final speed = (qm.data.speed ?? '').trim();
          final targetBitrate = _formatBitrate(qm.data.targetBitrate);
          final codec = _formatCodec(qm.data.codecFormat);
          final chroma = _formatChroma(qm.data.chroma);
          final res = _formatResolution();
          final capLabel =
              _bitrateCapMbps > 0 ? '$_bitrateCapMbps Mbps' : st('自动');

          final delayNum = double.tryParse(delay);
          final delayColor = delayNum == null
              ? primaryText
              : (delayNum < 40
                  ? green
                  : (delayNum < 100
                      ? const Color(0xFFFBBF24)
                      : const Color(0xFFF87171)));
          final isDirect = widget.ffi.ffiModel.direct != false;
          final isSecure = widget.ffi.ffiModel.secure ?? true;
          final badgeFg = isDirect ? green : const Color(0xFFFBBF24);
          final badgeBg = isDirect
              ? const Color(0xFF112A27)
              : const Color(0x24F59E0B);

          return Container(
            width: 356,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            decoration: BoxDecoration(
              color: const Color(0xFF111521),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        st('串流遥测'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: primaryText,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                          color: badgeFg.withOpacity(0.35),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isSecure
                                ? Icons.lock_outline_rounded
                                : Icons.lock_open_rounded,
                            size: 11,
                            color: badgeFg,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _transportBadge(),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: badgeFg,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // 4 metric tiles
                Row(
                  children: [
                    _metricTile(
                      label: st('实时帧率'),
                      value: fps.isNotEmpty ? '$fps fps' : '—',
                      valueColor: green,
                    ),
                    const SizedBox(width: 6),
                    _metricTile(
                      label: st('网络延迟'),
                      value: delay.isNotEmpty ? '$delay ms' : '—',
                      valueColor: delayColor,
                    ),
                    const SizedBox(width: 6),
                    _metricTile(
                      label: st('实时速率'),
                      value: speed.isNotEmpty ? speed : '—',
                      valueColor: primaryText,
                    ),
                    const SizedBox(width: 6),
                    _metricTile(
                      label: st('目标码率'),
                      value: targetBitrate,
                      valueColor: accent,
                    ),
                  ],
                ),
                const SizedBox(height: 10),

                // True per-stage photon pipeline latency breakdown
                _pipelineLatencyCard(
                  qm.data,
                  green: green,
                  accent: accent,
                  mutedText: mutedText,
                  primaryText: primaryText,
                ),
                const SizedBox(height: 10),

                // Detail rows
                _infoRow(
                  label: st('帧率模式'),
                  value: _fpsMode == 'cfr'
                      ? st('固定帧率 (CFR · 恒定)')
                      : st('可变帧率 (VFR · 省流)'),
                  valueColor: accent,
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('帧率 / 上限'),
                  value:
                      '${fps.isNotEmpty ? fps : "—"} / $_fpsCap fps',
                  valueColor: primaryText,
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('视频编码 / 色度'),
                  value: '$codec · $chroma',
                  valueColor: chroma == '4:4:4' ? green : primaryText,
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('动态范围 (HDR)'),
                  value: qm.hdrDetailLabel,
                  valueColor: qm.hdr10Active
                      ? const Color(0xFFFBBF24)
                      : mutedText,
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('自适应帧步调 (AFP)'),
                  value: qm.framePacingLabel,
                  valueColor: qm.framePacingActive ? green : mutedText,
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('分辨率 / 码率上限'),
                  value: '$res · $capLabel',
                  valueColor: primaryText,
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('链路拥塞状态'),
                  value: _congestionSummary(qm.data),
                  valueColor: _congestionColor(qm.data, green),
                  mutedText: mutedText,
                ),
                _infoRow(
                  label: st('丢包率 / 拥塞丢帧'),
                  value: _lossSummary(qm.data),
                  valueColor: _lossColor(qm.data, green),
                  mutedText: mutedText,
                ),

                const SizedBox(height: 8),
                Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                const SizedBox(height: 6),

                // Persistent HUD toggle
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        st('画面常驻性能浮层 (HUD)'),
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFFE6EAF7),
                        ),
                      ),
                    ),
                    Transform.scale(
                      scale: 0.78,
                      alignment: Alignment.centerRight,
                      child: Switch(
                        value: _hudEnabled,
                        onChanged: _toggleHud,
                        activeColor: Colors.white,
                        activeTrackColor: accent,
                        inactiveThumbColor: Colors.white.withOpacity(0.75),
                        inactiveTrackColor: Colors.white.withOpacity(0.14),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  String _congestionSummary(QualityMonitorData d) {
    final level = d.congestionLevel ?? _congestionLevel;
    final targetKbps = d.congestionTargetKbps ?? _congestionTargetKbps;
    final label = level == 'congested'
        ? st('拥塞')
        : (level == 'elevated' ? st('轻度拥塞') : st('正常'));
    if (targetKbps > 0) {
      final mbps = (targetKbps / 1000.0).toStringAsFixed(1);
      return '$label · $mbps Mbps';
    }
    return label;
  }

  Color _congestionColor(QualityMonitorData d, Color green) {
    final level = d.congestionLevel ?? _congestionLevel;
    if (level == 'congested') return const Color(0xFFF87171);
    if (level == 'elevated') return const Color(0xFFFBBF24);
    return green;
  }

  String _lossSummary(QualityMonitorData d) {
    final loss = d.lossPermille ?? _lossPermille;
    final drops = d.videoDropCount ?? _videoDropCount;
    final pct = (loss / 10.0).toStringAsFixed(1);
    return '$pct% · $drops';
  }

  Color _lossColor(QualityMonitorData d, Color green) {
    final loss = d.lossPermille ?? _lossPermille;
    final drops = d.videoDropCount ?? _videoDropCount;
    if (loss >= 30 || drops > 0) return const Color(0xFFF87171);
    if (loss >= 10) return const Color(0xFFFBBF24);
    return green;
  }

  String _fmtStageMs(double? ms) {
    if (ms == null) return '—';
    return '${ms.toStringAsFixed(1)}ms';
  }

  Color _pipelineLatencyColor(double? ms, Color green, Color primaryText) {
    if (ms == null) return primaryText;
    if (ms < 25) return green;
    if (ms < 50) return const Color(0xFFFBBF24);
    return const Color(0xFFF87171);
  }

  Widget _pipelineLatencyCard(
    QualityMonitorData d, {
    required Color green,
    required Color accent,
    required Color mutedText,
    required Color primaryText,
  }) {
    final e2e = d.totalPipelineMs;
    final net1w = d.netOneWayMs;
    final e2eColor = _pipelineLatencyColor(e2e, green, primaryText);

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: const Color(0xFF0C101B),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withOpacity(0.07)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                st('端到端延迟'),
                style: TextStyle(fontSize: 11, color: mutedText),
              ),
              const Spacer(),
              Text(
                e2e != null ? '${e2e.toStringAsFixed(1)} ms' : '—',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: e2eColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              _stageCell(st('采集'), _fmtStageMs(d.captureMs), primaryText, mutedText),
              _stageCell(st('编码'), _fmtStageMs(d.encodeMs), primaryText, mutedText),
              _stageCell(st('网络'), _fmtStageMs(net1w), green, mutedText),
              _stageCell(st('解码'), _fmtStageMs(d.decodeMs), primaryText, mutedText),
              _stageCell(st('渲染'), _fmtStageMs(d.renderMs), primaryText, mutedText),
            ],
          ),
        ],
      ),
    );
  }

  Widget _stageCell(String label, String value, Color valueColor, Color mutedText) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 9.5, color: mutedText),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }

  Widget _metricTile({
    required String label,
    required String value,
    required Color valueColor,
  }) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        decoration: BoxDecoration(
          color: const Color(0xFF0C101B),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: Colors.white.withOpacity(0.07)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 10.5,
                color: Color(0xFF8E96B0),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: valueColor,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoRow({
    required String label,
    required String value,
    required Color valueColor,
    required Color mutedText,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4.5),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: mutedText,
            ),
          ),
          const Spacer(),
          Text(
            value,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }
}
