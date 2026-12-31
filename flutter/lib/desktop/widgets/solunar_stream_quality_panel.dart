import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/solunar/i18n/solunar_i18n.dart';
import 'package:flutter_hbb/solunar/state/settings_registry.dart';

class SolunarStreamQualityPanel extends StatefulWidget {
  final String id;
  final FFI ffi;

  const SolunarStreamQualityPanel({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<SolunarStreamQualityPanel> createState() =>
      _SolunarStreamQualityPanelState();
}

class _SolunarStreamQualityPanelState extends State<SolunarStreamQualityPanel> {
  static const _kOptFpsMode = 'solunar-fps-mode';
  static const _kOptMaxBitrateKbps = 'solunar-max-bitrate-kbps';
  static const _kOptScenePolicy = 'solunar-scene-policy';
  static const List<int> _kBitrateStopsMbps = [
    0, 3, 4, 5, 10, 15, 20, 25, 30, 40, 50, 60, 80, 100, 125, 150, 200, 250, 300,
    400, 500, 600, 750, 1000,
  ];
  static const List<int> _kFpsStops = [30, 60, 90, 120, 144, 240, 360, 480];

  static int _snapFps(int fps) {
    int best = _kFpsStops.first;
    int bestDist = (fps - best).abs();
    for (final stop in _kFpsStops) {
      final d = (fps - stop).abs();
      if (d < bestDist) {
        bestDist = d;
        best = stop;
      }
    }
    return best;
  }

  static int _snapBitrateMbps(int mbps) {
    int best = _kBitrateStopsMbps.first;
    int bestDist = (mbps - best).abs();
    for (final stop in _kBitrateStopsMbps) {
      final d = (mbps - stop).abs();
      if (d < bestDist) {
        bestDist = d;
        best = stop;
      }
    }
    return best;
  }

  static int _bitrateToIndex(int mbps) {
    final snapped = _snapBitrateMbps(mbps);
    final idx = _kBitrateStopsMbps.indexOf(snapped);
    return idx < 0 ? 0 : idx;
  }

  bool _loaded = false;
  String _fpsMode = 'vfr'; // 'vfr' | 'cfr'
  int _fpsCap = 60; // 30 | 60 | 120 | 144
  int _bitrateMbps = 25; // 0 = auto, 5..100
  String _codec = 'auto'; // 'auto' | 'av1' | 'h265' | 'vp9' | 'h264'
  Map<String, bool> _codecSupport = const {
    'auto': true,
    'av1': false,
    'h265': false,
    'vp9': true,
    'h264': false,
  };
  bool _i444 = false;
  bool _hdr10 = true;
  bool _sdr10bit = true;
  bool _framePacing = SolunarDirectMetalBridge.framePacingEnabled;
  // Probe-driven end-to-end hardware capability intersection (Host Encode ∩ Client Decode)
  bool _hwHdr10 = true;
  bool _hwSdr10 = true;
  bool _hwI444Any = true;
  bool _hwI44410Bit = false;
  bool _canCoexistHdr10I444 = false;
  bool _hwH265 = false;
  bool _hwAv1 = false;
  String _hdr10Reason = '';
  String _sdr10Reason = '';
  String _i444Reason = '';

  SessionID get _sessionId => widget.ffi.sessionId;

  @override
  void initState() {
    super.initState();
    _loadCurrentState();
  }

  Future<void> _loadCurrentState() async {
    try {
      final peerFpsMode =
          await bind.sessionGetOption(sessionId: _sessionId, arg: _kOptFpsMode);
      final fpsModeRaw = (peerFpsMode != null && peerFpsMode.isNotEmpty)
          ? peerFpsMode
          : await bind.mainGetOption(key: _kOptFpsMode);
      final peerFps =
          await bind.sessionGetOption(sessionId: _sessionId, arg: 'custom-fps');
      final fpsRaw = (peerFps != null && peerFps.isNotEmpty)
          ? peerFps
          : await bind.mainGetOption(key: 'custom-fps');
      final peerBitrate = await bind.sessionGetOption(
          sessionId: _sessionId, arg: _kOptMaxBitrateKbps);
      final bitrateRaw = (peerBitrate != null && peerBitrate.isNotEmpty)
          ? peerBitrate
          : await bind.mainGetOption(key: _kOptMaxBitrateKbps);
      final codecRaw = await bind.sessionGetOption(
          sessionId: _sessionId, arg: kOptionCodecPreference);
      final altCodecsRaw =
          await bind.sessionAlternativeCodecs(sessionId: _sessionId);
      final i444 = bind.sessionGetToggleOptionSync(
          sessionId: _sessionId, arg: 'i444');
      final hdr10Raw = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-hdr10');
      final hdr10 = hdr10Raw == null || hdr10Raw.isEmpty
          ? true
          : (hdr10Raw == 'Y' || hdr10Raw.toLowerCase() == 'true');
      final peerAllow8bit = await bind.sessionGetOption(
          sessionId: _sessionId, arg: 'solunar-allow-8bit-fallback');
      final allow8bitRaw = (peerAllow8bit != null && peerAllow8bit.isNotEmpty)
          ? peerAllow8bit
          : await bind.mainGetOption(key: 'solunar-allow-8bit-fallback');
      final force8bit =
          allow8bitRaw == 'Y' || allow8bitRaw.toLowerCase() == 'true';
      final sdr10bit = !force8bit;
      if (!SolunarDirectMetalBridge.framePacingInitialized) {
        final localPacing =
            bind.mainGetLocalOption(key: 'solunar-frame-pacing');
        final pacingRaw = localPacing.isNotEmpty
            ? localPacing
            : (await bind.mainGetOption(key: 'solunar-frame-pacing') ?? '');
        final pacing =
            !(pacingRaw == 'N' || pacingRaw.toLowerCase() == 'false');
        await SolunarDirectMetalBridge.setFramePacing(pacing);
      }
      final framePacing = SolunarDirectMetalBridge.framePacingEnabled;
      widget.ffi.qualityMonitorModel.setFramePacing(framePacing);

      final parsedFps = int.tryParse(fpsRaw ?? '') ?? 60;
      final snappedFps = _snapFps(parsedFps);

      int bitrateMbps = 0;
      if (bitrateRaw != null && bitrateRaw.isNotEmpty) {
        final kbps = int.tryParse(bitrateRaw) ?? 0;
        bitrateMbps = _snapBitrateMbps((kbps / 1000).round().clamp(0, 1000));
      }

      final support = <String, bool>{
        'auto': true,
        'av1': false,
        'h265': false,
        'vp9': true,
        'h264': false,
      };
      bool hwHdr10 = true;
      bool hwSdr10 = true;
      bool hwI444Any = true;
      bool hwI44410Bit = false;
      bool canCoexistHdr10I444 = false;
      bool hwH265 = false;
      bool hwAv1 = false;
      String hdr10Reason = '';
      String sdr10Reason = '';
      String i444Reason = '';
      try {
        final decoded = jsonDecode(altCodecsRaw);
        if (decoded is Map) {
          support['av1'] = decoded['av1'] == true;
          support['h265'] = decoded['h265'] == true;
          support['h264'] = decoded['h264'] == true;
          final hm = decoded['hw_matrix'];
          if (hm is Map) {
            hwHdr10 = hm['hw_hdr10'] != false;
            hwSdr10 = hm['hw_sdr10'] != false;
            hwI444Any = hm['hw_i444_any'] != false;
            hwI44410Bit = hm['hw_i444_10bit'] == true;
            canCoexistHdr10I444 = hm['can_coexist_hdr10_i444'] == true;
            hwH265 = hm['hw_h265'] == true;
            hwAv1 = hm['hw_av1'] == true;
            final hwH264 = hm['hw_h264'] == true;
            // Gate codec buttons strictly on probed hardware intersection so
            // unsupported codecs (e.g. AV1 on M1/M2) are grayed out instead of
            // falling back to CPU software decoders (dav1d).
            support['av1'] = hwAv1;
            support['h265'] = hwH265;
            support['h264'] = hwH264;
            final reasons = hm['reasons'];
            if (reasons is Map) {
              hdr10Reason = (reasons['hdr10'] ?? '').toString();
              sdr10Reason = (reasons['sdr10'] ?? '').toString();
              i444Reason = (reasons['i444'] ?? '').toString();
            }
          }
        }
      } catch (_) {}

      if (!mounted) return;
      final loadedCodec =
          (codecRaw == null || codecRaw.isEmpty) ? 'auto' : codecRaw;
      setState(() {
        _fpsMode = (fpsModeRaw?.toLowerCase() == 'cfr') ? 'cfr' : 'vfr';
        _fpsCap = snappedFps;
        _bitrateMbps = bitrateMbps;
        _codec = (support[loadedCodec] == true) ? loadedCodec : 'auto';
        _codecSupport = support;
        _i444 = i444 && hwI444Any;
        _hdr10 = hdr10 && hwHdr10;
        _sdr10bit = sdr10bit && hwSdr10;
        _hwHdr10 = hwHdr10;
        _hwSdr10 = hwSdr10;
        _hwI444Any = hwI444Any;
        _hwI44410Bit = hwI44410Bit;
        _canCoexistHdr10I444 = canCoexistHdr10I444;
        _hwH265 = hwH265;
        _hwAv1 = hwAv1;
        _hdr10Reason = hdr10Reason;
        _sdr10Reason = sdr10Reason;
        _i444Reason = i444Reason;
        _framePacing = framePacing;
        _loaded = true;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _loaded = true);
      }
    }
  }

  String? get _activePreset {
    for (final s in StreamSceneRegistry.all) {
      if (_fpsMode == s.fpsMode &&
          _fpsCap == s.fpsCap &&
          _bitrateMbps == s.bitrateMbps &&
          _i444 == s.i444) {
        return s.id;
      }
    }
    return null;
  }

  Future<void> _applyPreset(String preset) async {
    final spec = StreamSceneRegistry.byId(preset);
    String wantCodec = spec.codec;
    if (spec.id == 'gaming') {
      if (_codecSupport['h265'] == true) {
        wantCodec = 'h265';
      } else if (_codecSupport['h264'] == true) {
        wantCodec = 'h264';
      } else {
        wantCodec = 'auto';
      }
    }
    final wantQuality = switch (spec.imageQuality) {
      'best' => kRemoteImageQualityBest,
      'low' => kRemoteImageQualityLow,
      _ => kRemoteImageQualityBalanced,
    };

    final needToggleI444 = _i444 != spec.i444;
    final wantSdr10bit = spec.sdr10bit;
    setState(() {
      _fpsMode = spec.fpsMode;
      _fpsCap = spec.fpsCap;
      _bitrateMbps = spec.bitrateMbps;
      _i444 = spec.i444;
      _hdr10 = spec.hdr10;
      _sdr10bit = wantSdr10bit;
      _framePacing = spec.framePacing;
      _codec = wantCodec;
    });

    await bind.sessionPeerOption(
        sessionId: _sessionId, name: _kOptScenePolicy, value: spec.id);
    await bind.sessionSetImageQuality(
        sessionId: _sessionId, value: wantQuality);
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: _kOptFpsMode, value: spec.fpsMode);
    await bind.sessionSetCustomFps(sessionId: _sessionId, fps: spec.fpsCap);
    await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: _kOptMaxBitrateKbps,
        value: '${spec.bitrateMbps * 1000}');
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: kOptionCodecPreference, value: wantCodec);
    widget.ffi.qualityMonitorModel.setHdr10(spec.hdr10);
    await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: 'solunar-hdr10',
        value: spec.hdr10 ? 'Y' : 'N');
    await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: 'solunar-allow-8bit-fallback',
        value: wantSdr10bit ? 'N' : 'Y');
    // Sync Solunar-Phase switch to both client pacer and host controller.
    await SolunarDirectMetalBridge.setFramePacing(spec.framePacing);
    widget.ffi.qualityMonitorModel.setFramePacing(spec.framePacing);
    await bind.mainSetLocalOption(
      key: 'solunar-frame-pacing',
      value: spec.framePacing ? 'Y' : 'N',
    );
    if (needToggleI444) {
      await bind.sessionToggleOption(sessionId: _sessionId, value: 'i444');
      widget.ffi.qualityMonitorModel.setI444(spec.i444);
    }
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _setFpsMode(String mode) async {
    if (_fpsMode == mode) return;
    setState(() => _fpsMode = mode);
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: _kOptFpsMode, value: mode);
  }

  Future<void> _setFpsCap(int fps) async {
    if (_fpsCap == fps) return;
    setState(() => _fpsCap = fps);
    await bind.sessionSetCustomFps(sessionId: _sessionId, fps: fps);
  }

  Future<void> _commitBitrateMbps(int mbps) async {
    await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: _kOptMaxBitrateKbps,
        value: '${mbps * 1000}');
  }

  Future<void> _setCodec(String codec) async {
    if (_codec == codec) return;
    if (_codecSupport[codec] != true) return;
    setState(() => _codec = codec);
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: kOptionCodecPreference, value: codec);
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _toggleHdr10(bool value) async {
    if (!_hwHdr10 && value) return;
    String nextCodec = _codec;
    if (value && (_codec == 'h264' || _codec == 'vp9')) {
      nextCodec = _hwH265 ? 'h265' : (_hwAv1 ? 'av1' : 'auto');
    }
    setState(() {
      _hdr10 = value;
      _codec = nextCodec;
    });
    widget.ffi.qualityMonitorModel.setHdr10(value);
    if (nextCodec != _codec || value) {
      await bind.sessionPeerOption(
          sessionId: _sessionId, name: kOptionCodecPreference, value: nextCodec);
    }
    await bind.sessionPeerOption(
      sessionId: _sessionId,
      name: 'solunar-hdr10',
      value: value ? 'Y' : 'N',
    );
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _toggleSdr10bit(bool value) async {
    if (!_hwSdr10 && value) return;
    String nextCodec = _codec;
    if (value && (_codec == 'h264' || _codec == 'vp9')) {
      nextCodec = _hwH265 ? 'h265' : (_hwAv1 ? 'av1' : 'auto');
    }
    setState(() {
      _sdr10bit = value;
      _codec = nextCodec;
    });
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: kOptionCodecPreference, value: nextCodec);
    await bind.sessionPeerOption(
      sessionId: _sessionId,
      name: 'solunar-allow-8bit-fallback',
      value: value ? 'N' : 'Y',
    );
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _toggleI444(bool value) async {
    if (!_hwI444Any && value) return;
    if (_i444 == value) return;
    String nextCodec = _codec;
    // Link codec to hardware 4:4:4 capable codec (never drop to VP9/AV1 SW).
    if (value && (_codec == 'av1' || _codec == 'vp9')) {
      nextCodec = _hwH265 ? 'h265' : 'auto';
    }
    setState(() {
      _i444 = value;
      _codec = nextCodec;
    });
    widget.ffi.qualityMonitorModel.setI444(value);
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: kOptionCodecPreference, value: nextCodec);
    await bind.sessionToggleOption(sessionId: _sessionId, value: 'i444');
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _toggleFramePacing(bool value) async {
    if (_framePacing == value) return;
    setState(() => _framePacing = value);
    widget.ffi.qualityMonitorModel.setFramePacing(value);
    await SolunarDirectMetalBridge.setFramePacing(value);
    await bind.mainSetLocalOption(
      key: 'solunar-frame-pacing',
      value: value ? 'Y' : 'N',
    );
  }

  @override
  Widget build(BuildContext context) {
    final accent = const Color(0xFF818CF8);
    final surfaceCard = const Color(0xFF0C101B);
    final selectedBg = const Color(0xFF1F2740);
    final mutedText = const Color(0xFF8E96B0);
    final primaryText = const Color(0xFFF1F4FD);

    return Container(
      width: 368,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: const Color(0xFF111521),
        borderRadius: BorderRadius.circular(14),
      ),
      child: !_loaded
          ? const SizedBox(
              height: 160,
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
                      st('串流与画质'),
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: primaryText,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 9, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E2442),
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                          color: accent.withOpacity(0.35),
                        ),
                      ),
                      child: Text(
                        _fpsMode == 'cfr' ? st('CFR 恒定') : st('VFR 省流'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: accent,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Scene presets
                _sectionLabel(st('场景预设 (自动匹配帧率模式与码率)'), mutedText),
                const SizedBox(height: 6),
                _segmentedRow<String>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: [
                    _SegItem('office', st('办公')),
                    _SegItem('editing', st('剪辑')),
                    _SegItem('cinema', st('电影')),
                    _SegItem('gaming', st('游戏')),
                  ],
                  selected: _activePreset,
                  onTap: _applyPreset,
                ),
                const SizedBox(height: 12),

                // FPS Mode
                _sectionLabel(st('帧率模式'), mutedText),
                const SizedBox(height: 6),
                _segmentedRow<String>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: [
                    _SegItem('vfr', st('可变帧率 (VFR · 省流)')),
                    _SegItem('cfr', st('固定帧率 (CFR · 恒定)')),
                  ],
                  selected: _fpsMode,
                  onTap: _setFpsMode,
                ),
                const SizedBox(height: 5),
                Text(
                  _fpsMode == 'cfr'
                      ? st('恒定帧率持续推送，适合游戏与高帧率流畅操作')
                      : st('画面静止时自动降帧省流量，动态操作最高至帧率上限'),
                  style: TextStyle(
                    fontSize: 11,
                    color: mutedText.withOpacity(0.85),
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 12),

                // FPS Cap (30 / 60 / 90 / 120 / 144 / 240 / 360 / 480 Hz)
                _sectionLabel(st('帧率上限'), mutedText),
                const SizedBox(height: 6),
                _segmentedRow<int>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: const [
                    _SegItem(30, '30 fps'),
                    _SegItem(60, '60 fps'),
                    _SegItem(90, '90 fps'),
                    _SegItem(120, '120 fps'),
                  ],
                  selected: _fpsCap,
                  onTap: _setFpsCap,
                ),
                const SizedBox(height: 6),
                _segmentedRow<int>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: const [
                    _SegItem(144, '144 fps'),
                    _SegItem(240, '240 fps'),
                    _SegItem(360, '360 fps'),
                    _SegItem(480, '480 fps'),
                  ],
                  selected: _fpsCap,
                  onTap: _setFpsCap,
                ),
                const SizedBox(height: 12),

                // Bitrate Cap
                Row(
                  children: [
                    _sectionLabel(st('码率上限'), mutedText),
                    const Spacer(),
                    Text(
                      _bitrateMbps == 0 ? st('自动') : '$_bitrateMbps Mbps',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: accent,
                      ),
                    ),
                  ],
                ),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    activeTrackColor: accent,
                    inactiveTrackColor: Colors.white.withOpacity(0.12),
                    thumbColor: const Color(0xFFFFFFFF),
                    overlayColor: accent.withOpacity(0.16),
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 7),
                    overlayShape:
                        const RoundSliderOverlayShape(overlayRadius: 14),
                  ),
                  child: Slider(
                    value: _bitrateToIndex(_bitrateMbps).toDouble(),
                    min: 0,
                    max: (_kBitrateStopsMbps.length - 1).toDouble(),
                    divisions: _kBitrateStopsMbps.length - 1,
                    onChanged: (v) {
                      final idx = v.round().clamp(0, _kBitrateStopsMbps.length - 1);
                      setState(() => _bitrateMbps = _kBitrateStopsMbps[idx]);
                    },
                    onChangeEnd: (v) {
                      final idx = v.round().clamp(0, _kBitrateStopsMbps.length - 1);
                      _commitBitrateMbps(_kBitrateStopsMbps[idx]);
                    },
                  ),
                ),
                const SizedBox(height: 4),

                // Video Codec
                _sectionLabel(st('视频编码'), mutedText),
                const SizedBox(height: 6),
                _segmentedRow<String>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: [
                    _SegItem('auto', st('自动'), enabled: true),
                    _SegItem('av1', 'AV1',
                        enabled: _codecSupport['av1'] == true),
                    _SegItem('h265', 'H.265',
                        enabled: _codecSupport['h265'] == true),
                    _SegItem('vp9', 'VP9', enabled: true),
                    _SegItem('h264', 'H.264',
                        enabled: _codecSupport['h264'] == true),
                  ],
                  selected: _codec,
                  onTap: _setCodec,
                ),
                const SizedBox(height: 12),

                Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                const SizedBox(height: 8),

                // Bottom toggles (encoding-specific only; display/cursor moved to Display panel)
                _toggleRow(
                  label: st('HDR10 高动态范围'),
                  value: _hdr10,
                  enabled: _hwHdr10,
                  onChanged: _hwHdr10 ? _toggleHdr10 : null,
                  accent: accent,
                ),
                if (!_hwHdr10 && _hdr10Reason.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      st(_hdr10Reason),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: mutedText.withOpacity(0.75),
                        height: 1.3,
                      ),
                    ),
                  ),
                _toggleRow(
                  label: st('10-bit 色深 (SDR)'),
                  value: _sdr10bit,
                  enabled: _hwSdr10,
                  onChanged: _hwSdr10 ? _toggleSdr10bit : null,
                  accent: accent,
                ),
                if (!_hwSdr10 && _sdr10Reason.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      st(_sdr10Reason),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: mutedText.withOpacity(0.75),
                        height: 1.3,
                      ),
                    ),
                  ),
                _toggleRow(
                  label: st('真彩色无损色度 (YUV 4:4:4)'),
                  value: _i444,
                  enabled: _hwI444Any,
                  onChanged: _hwI444Any ? _toggleI444 : null,
                  accent: accent,
                  badge: _hwI44410Bit ? '10-bit' : null,
                ),
                if (!_hwI444Any && _i444Reason.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      st(_i444Reason),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: mutedText.withOpacity(0.75),
                        height: 1.3,
                      ),
                    ),
                  ),
                if (_hdr10 && _i444)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      _canCoexistHdr10I444
                          ? st('两端均支持 10-bit 4:4:4 硬编解，HDR10 与 4:4:4 可同时生效')
                          : st('HDR10 激活时使用 10-bit 4:2:0 (P010)，SDR 桌面自动启用 4:4:4'),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: _canCoexistHdr10I444
                            ? accent.withOpacity(0.92)
                            : mutedText.withOpacity(0.85),
                        height: 1.35,
                      ),
                    ),
                  ),
                _toggleRow(
                  label: st('Solunar-Phase 智能闭环引擎'),
                  value: _framePacing,
                  enabled: true,
                  onChanged: _toggleFramePacing,
                  accent: accent,
                ),
              ],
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
    required List<_SegItem<T>> items,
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
          final enabled = item.enabled;
          return Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled ? () => onTap(item.value) : null,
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
                    fontWeight:
                        isSelected ? FontWeight.w600 : FontWeight.w500,
                    color: !enabled
                        ? Colors.white.withOpacity(0.24)
                        : (isSelected
                            ? const Color(0xFFFFFFFF)
                            : const Color(0xFFA2A9C2)),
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
      padding: const EdgeInsets.symmetric(vertical: 3),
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
                      border: Border.all(color: Colors.white.withOpacity(0.10)),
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

class _SegItem<T> {
  final T value;
  final String label;
  final bool enabled;

  const _SegItem(this.value, this.label, {this.enabled = true});
}
