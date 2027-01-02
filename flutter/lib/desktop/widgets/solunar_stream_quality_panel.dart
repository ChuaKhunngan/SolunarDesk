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

  static const Color _kTierPureAsicColor = Color(0xFFF5B963);
  static const Color _kTierHeavyHwColor = Color(0xFF818CF8);
  static const Color _kTierSoftwareColor = Color(0xFF525C72);

  bool _loaded = false;
  String _fpsMode = 'vfr'; // 'vfr' | 'cfr'
  int _fpsCap = 60; // 30 | 60 | 120 | 144
  int _bitrateMbps = 25; // 0 = auto, 5..100
  String _codec = 'auto'; // 'auto' | 'av1' | 'h265' | 'vp9' | 'h264'
  String _scenePolicy = 'cinema'; // 'office' | 'editing' | 'cinema' | 'gaming'
  bool _i444 = false;
  bool _hdr10 = true;
  bool _sdr10bit = true;
  bool _framePacing = SolunarDirectMetalBridge.framePacingEnabled;
  // Probe-driven 3-tier end-to-end hardware capability intersection
  // (0 = Software, 1 = Heavy HW / 3D-Assisted, 2 = Pure ASIC Zero-Copy)
  int _tierH264 = 2;
  int _tierH265 = 2;
  int _tierAv1 = 0;
  int _tierSdr10 = 2;
  int _tierHdr10 = 2;
  int _tierI44410Bit = 0;
  int _tierI444Any = 0;
  bool _canCoexistHdr10I444 = false;
  String _h264Reason = '';
  String _h265Reason = '';
  String _av1Reason = '';
  String _hdr10Reason = '';
  String _sdr10Reason = '';
  String _i444Reason = '';
  String _h264ReasonCode = '';
  String _h265ReasonCode = '';
  String _av1ReasonCode = '';
  String _hdr10ReasonCode = '';
  String _sdr10ReasonCode = '';
  String _i444ReasonCode = '';
  String _policyNotice = '';
  Color _policyNoticeColor = _kTierPureAsicColor;

  SessionID get _sessionId => widget.ffi.sessionId;

  static Color _colorForTier(int tier) {
    if (tier >= 2) return _kTierPureAsicColor;
    if (tier == 1) return _kTierHeavyHwColor;
    return _kTierSoftwareColor;
  }

  static String _tierShortLabel(int tier, {bool allowCpuFallback = true}) {
    if (tier >= 2) return '零拷贝';
    if (tier == 1) return 'GPU';
    return allowCpuFallback ? 'CPU' : '不可用';
  }

  static String _localizedReason(String code, String label, String fallback) {
    switch (code) {
      case 'heavy_hw':
        return st('{codec} 使用 GPU 处理（非零拷贝）', {'codec': label});
      case 'host_unsupported':
        return st('远程主机不支持 {codec} 硬件编码', {'codec': label});
      case 'client_unsupported':
        return st('本机不支持 {codec} 硬件解码', {'codec': label});
      case 'both_unsupported':
        return st('两端均不支持 {codec} 硬件编解码', {'codec': label});
      default:
        return fallback.isNotEmpty ? st(fallback) : '';
    }
  }

  static String _sceneDisplayName(String policy) {
    switch (policy) {
      case 'office':
        return st('办公');
      case 'editing':
        return st('剪辑');
      case 'gaming':
        return st('游戏');
      default:
        return st('电影');
    }
  }

  static String _codecDisplayName(String codec) {
    switch (codec) {
      case 'h265':
        return 'H.265';
      case 'h264':
        return 'H.264';
      case 'av1':
        return 'AV1';
      case 'vp9':
        return 'VP9';
      default:
        return st('自动');
    }
  }

  int _tierForCodec(String codec) {
    switch (codec) {
      case 'h265':
        return _tierH265;
      case 'h264':
        return _tierH264;
      case 'av1':
        return _tierAv1;
      case 'vp9':
        return 0;
      default:
        final best = [_tierH265, _tierH264, _tierAv1]
            .reduce((a, b) => a > b ? a : b);
        return best;
    }
  }

  String _reasonForCodec(String codec) {
    switch (codec) {
      case 'h265':
        return _localizedReason(_h265ReasonCode, 'H.265', _h265Reason);
      case 'h264':
        return _localizedReason(_h264ReasonCode, 'H.264', _h264Reason);
      case 'av1':
        return _localizedReason(_av1ReasonCode, 'AV1', _av1Reason);
      default:
        return '';
    }
  }

  /// Best mutually supported HW codec: prefer Pure ASIC (Tier 2) > Heavy HW (Tier 1),
  /// tie-breaking H.265 > H.264 > AV1. Returns null if no HW intersection exists.
  String? _bestHwCodec() {
    for (final minTier in const [2, 1]) {
      if (_tierH265 >= minTier) return 'h265';
      if (_tierH264 >= minTier) return 'h264';
      if (_tierAv1 >= minTier) return 'av1';
    }
    return null;
  }

  /// Best mutually supported 10-bit HW codec (H.265 > AV1, Tier 2 > Tier 1).
  String? _best10BitHwCodec() {
    for (final minTier in const [2, 1]) {
      if (_tierH265 >= minTier) return 'h265';
      if (_tierAv1 >= minTier) return 'av1';
    }
    return null;
  }

  static int _parseTier(Map hm, String tierKey, String boolKey, int fallback) {
    final raw = hm[tierKey];
    if (raw is num) return raw.toInt().clamp(0, 2);
    final b = hm[boolKey];
    if (b is bool) return b ? 1 : 0;
    return fallback;
  }

  @override
  void initState() {
    super.initState();
    _loadCurrentState();
  }

  Future<void> _loadCurrentState() async {
    try {
      final peerScene = await bind.sessionGetOption(
          sessionId: _sessionId, arg: _kOptScenePolicy);
      final sceneRaw = (peerScene != null && peerScene.isNotEmpty)
          ? peerScene
          : await bind.mainGetOption(key: _kOptScenePolicy);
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

      int tierH264 = 2;
      int tierH265 = 2;
      int tierAv1 = 0;
      int tierSdr10 = 2;
      int tierHdr10 = 2;
      int tierI4448Bit = 0;
      int tierI44410Bit = 0;
      int tierI444Any = 0;
      bool canCoexistHdr10I444 = false;
      String h264Reason = '';
      String h265Reason = '';
      String av1Reason = '';
      String hdr10Reason = '';
      String sdr10Reason = '';
      String i444Reason = '';
      String h264ReasonCode = '';
      String h265ReasonCode = '';
      String av1ReasonCode = '';
      String hdr10ReasonCode = '';
      String sdr10ReasonCode = '';
      String i444ReasonCode = '';
      try {
        final decoded = jsonDecode(altCodecsRaw);
        if (decoded is Map) {
          tierH264 = decoded['h264'] == true ? 2 : 0;
          tierH265 = decoded['h265'] == true ? 2 : 0;
          tierAv1 = decoded['av1'] == true ? 2 : 0;
          final hm = decoded['hw_matrix'];
          if (hm is Map) {
            tierH264 = _parseTier(hm, 'tier_h264', 'hw_h264', tierH264);
            tierH265 = _parseTier(hm, 'tier_h265', 'hw_h265', tierH265);
            tierAv1 = _parseTier(hm, 'tier_av1', 'hw_av1', tierAv1);
            tierSdr10 = _parseTier(hm, 'tier_sdr10', 'hw_sdr10', 2);
            tierHdr10 = _parseTier(hm, 'tier_hdr10', 'hw_hdr10', 2);
            tierI4448Bit = _parseTier(hm, 'tier_i444_8bit', 'hw_i444_8bit', 0);
            tierI44410Bit =
                _parseTier(hm, 'tier_i444_10bit', 'hw_i444_10bit', 0);
            tierI444Any = _parseTier(hm, 'tier_i444_any', 'hw_i444_any',
                tierI4448Bit > tierI44410Bit ? tierI4448Bit : tierI44410Bit);
            canCoexistHdr10I444 = hm['can_coexist_hdr10_i444'] == true;
            final reasons = hm['reasons'];
            if (reasons is Map) {
              h264Reason = (reasons['h264'] ?? '').toString();
              h265Reason = (reasons['h265'] ?? '').toString();
              av1Reason = (reasons['av1'] ?? '').toString();
              hdr10Reason = (reasons['hdr10'] ?? '').toString();
              sdr10Reason = (reasons['sdr10'] ?? '').toString();
              i444Reason = (reasons['i444'] ?? '').toString();
            }
            final reasonCodes = hm['reason_codes'];
            if (reasonCodes is Map) {
              h264ReasonCode = (reasonCodes['h264'] ?? '').toString();
              h265ReasonCode = (reasonCodes['h265'] ?? '').toString();
              av1ReasonCode = (reasonCodes['av1'] ?? '').toString();
              hdr10ReasonCode = (reasonCodes['hdr10'] ?? '').toString();
              sdr10ReasonCode = (reasonCodes['sdr10'] ?? '').toString();
              i444ReasonCode = (reasonCodes['i444'] ?? '').toString();
            }
          }
        }
      } catch (_) {}

      final sceneNorm = (sceneRaw ?? '').trim().toLowerCase();
      final scenePolicy = const {'office', 'editing', 'cinema', 'gaming'}
              .contains(sceneNorm)
          ? sceneNorm
          : 'cinema';

      if (!mounted) return;
      final loadedCodec =
          (codecRaw == null || codecRaw.isEmpty) ? 'auto' : codecRaw;
      setState(() {
        _scenePolicy = scenePolicy;
        _fpsMode = (fpsModeRaw?.toLowerCase() == 'cfr') ? 'cfr' : 'vfr';
        _fpsCap = snappedFps;
        _bitrateMbps = bitrateMbps;
        _codec = loadedCodec;
        _tierH264 = tierH264;
        _tierH265 = tierH265;
        _tierAv1 = tierAv1;
        _tierSdr10 = tierSdr10;
        _tierHdr10 = tierHdr10;
        _tierI44410Bit = tierI44410Bit;
        _tierI444Any = tierI444Any;
        _canCoexistHdr10I444 = canCoexistHdr10I444;
        _h264Reason = h264Reason;
        _h265Reason = h265Reason;
        _av1Reason = av1Reason;
        _hdr10Reason = hdr10Reason;
        _sdr10Reason = sdr10Reason;
        _i444Reason = i444Reason;
        _h264ReasonCode = h264ReasonCode;
        _h265ReasonCode = h265ReasonCode;
        _av1ReasonCode = av1ReasonCode;
        _hdr10ReasonCode = hdr10ReasonCode;
        _sdr10ReasonCode = sdr10ReasonCode;
        _i444ReasonCode = i444ReasonCode;
        _i444 = i444 &&
            (tierI444Any > 0 ||
                scenePolicy == 'editing' ||
                scenePolicy == 'office');
        _hdr10 = hdr10 && tierHdr10 > 0;
        _sdr10bit = sdr10bit && tierSdr10 > 0;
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
      if (_scenePolicy == s.id &&
          _fpsMode == s.fpsMode &&
          _fpsCap == s.fpsCap &&
          _bitrateMbps == s.bitrateMbps) {
        return s.id;
      }
    }
    return null;
  }

  Future<void> _applyPreset(String preset) async {
    final spec = StreamSceneRegistry.byId(preset);
    String wantCodec = spec.codec;
    if (spec.id == 'gaming') {
      wantCodec = _bestHwCodec() ?? 'auto';
    } else if (wantCodec != 'auto' &&
        wantCodec != 'vp9' &&
        _tierForCodec(wantCodec) == 0) {
      wantCodec = _bestHwCodec() ?? 'auto';
    }

    bool wantI444 = spec.i444;
    bool wantHdr10 = spec.hdr10 && _tierHdr10 > 0;
    final wantSdr10bit = spec.sdr10bit && _tierSdr10 > 0;
    String notice = '';
    Color noticeColor = _kTierPureAsicColor;

    // Enforce 4-scene 4:4:4 & HDR10 negotiation contract on preset switch.
    if (wantI444 && _tierI444Any == 0) {
      if (spec.id == 'editing' || spec.id == 'office') {
        notice = st('{scene}模式当前无 4:4:4 硬件编解码，已启用 VP9 4:4:4 CPU 软编解（文字与色彩锐度优先）', {
          'scene': _sceneDisplayName(spec.id),
        });
        noticeColor = _kTierSoftwareColor;
      } else {
        wantI444 = false;
        final i444ReasonText =
            _localizedReason(_i444ReasonCode, '4:4:4', _i444Reason);
        notice = st('{reason}，{scene}模式保持 4:2:0 硬件编解码', {
          'reason': i444ReasonText.isNotEmpty
              ? i444ReasonText
              : st('两端暂不支持 4:4:4 硬件编解码'),
          'scene': _sceneDisplayName(spec.id),
        });
        noticeColor = _kTierPureAsicColor;
      }
    }
    if (wantI444 && wantHdr10 && !_canCoexistHdr10I444) {
      final i444Wins = spec.id == 'editing' || spec.id == 'office';
      if (i444Wins) {
        wantHdr10 = false;
        notice = st('{scene}模式优先 4:4:4 色彩准确度，当前无法与 HDR10 同时开启，已自动关闭 HDR10', {
          'scene': _sceneDisplayName(spec.id),
        });
        noticeColor = _colorForTier(_tierI444Any);
      } else {
        wantI444 = false;
        notice = st('{scene}模式优先 HDR10，已自动关闭 4:4:4', {
          'scene': _sceneDisplayName(spec.id),
        });
        noticeColor = _colorForTier(_tierHdr10);
      }
    }
    if (wantI444 && _tierI444Any == 1 && notice.isEmpty) {
      notice = spec.id == 'gaming'
          ? st('4:4:4 当前使用 GPU 处理（非零拷贝），可能增加显卡负载并影响游戏帧率')
          : st('4:4:4 当前使用 GPU 处理（非零拷贝）');
      noticeColor = _kTierHeavyHwColor;
    }

    final wantQuality = switch (spec.imageQuality) {
      'best' => kRemoteImageQualityBest,
      'low' => kRemoteImageQualityLow,
      _ => kRemoteImageQualityBalanced,
    };

    final needToggleI444 = _i444 != wantI444;
    setState(() {
      _scenePolicy = spec.id;
      _fpsMode = spec.fpsMode;
      _fpsCap = spec.fpsCap;
      _bitrateMbps = spec.bitrateMbps;
      _i444 = wantI444;
      _hdr10 = wantHdr10;
      _sdr10bit = wantSdr10bit;
      _framePacing = spec.framePacing;
      _codec = wantCodec;
      _policyNotice = notice;
      _policyNoticeColor = noticeColor;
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
    widget.ffi.qualityMonitorModel.setHdr10(wantHdr10);
    await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: 'solunar-hdr10',
        value: wantHdr10 ? 'Y' : 'N');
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
      widget.ffi.qualityMonitorModel.setI444(wantI444);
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
    if (codec == 'auto') {
      if (_codec == 'auto') return;
      setState(() {
        _codec = 'auto';
        _policyNotice = '';
      });
      await bind.sessionPeerOption(
          sessionId: _sessionId, name: kOptionCodecPreference, value: 'auto');
      await bind.sessionChangePreferCodec(sessionId: _sessionId);
      return;
    }

    if (codec == 'vp9') {
      final notice = (_hdr10 || _sdr10bit)
          ? st('VP9 为 CPU 软编解且仅支持 8-bit，10-bit 与 HDR10 将自动切换为 8-bit')
          : st('已选择 VP9 CPU 软编解（CPU 占用较高）');
      setState(() {
        _codec = 'vp9';
        _policyNotice = notice;
        _policyNoticeColor = _kTierSoftwareColor;
      });
      await bind.sessionPeerOption(
          sessionId: _sessionId, name: kOptionCodecPreference, value: 'vp9');
      await bind.sessionChangePreferCodec(sessionId: _sessionId);
      return;
    }

    final tier = _tierForCodec(codec);
    if (tier == 0) {
      // Never greyed out: bounce back to the best mutually supported HW codec,
      // falling back to SW ('auto') only when no HW intersection exists.
      final fallback = _bestHwCodec();
      final reason = _reasonForCodec(codec);
      final target = fallback ?? 'auto';
      final msg = fallback != null
          ? st('{reason}，已自动切换至 {codec} 硬件编解码', {
              'reason': reason.isNotEmpty
                  ? reason
                  : st('两端均不支持 {codec} 硬件编解码', {
                      'codec': _codecDisplayName(codec),
                    }),
              'codec': _codecDisplayName(fallback),
            })
          : st('{reason}，已切换至 CPU 软编解', {
              'reason': reason.isNotEmpty
                  ? reason
                  : st('两端暂不支持硬件编解码'),
            });
      setState(() {
        _codec = target;
        _policyNotice = msg;
        _policyNoticeColor =
            fallback != null ? _colorForTier(_tierForCodec(fallback)) : _kTierSoftwareColor;
      });
      await bind.sessionPeerOption(
          sessionId: _sessionId, name: kOptionCodecPreference, value: target);
      await bind.sessionChangePreferCodec(sessionId: _sessionId);
      return;
    }

    String notice = '';
    Color noticeColor = _colorForTier(tier);
    if (codec == 'h264' && (_hdr10 || _sdr10bit)) {
      notice = st('H.264 仅支持 8-bit，HDR10 与 10-bit 将自动切换为 8-bit');
      noticeColor = _kTierPureAsicColor;
    } else if (tier == 1 && _scenePolicy == 'gaming') {
      notice = st('{codec} 当前使用 GPU 处理（非零拷贝），可能增加显卡负载并影响游戏帧率', {
        'codec': _codecDisplayName(codec),
      });
      noticeColor = _kTierHeavyHwColor;
    }

    setState(() {
      _codec = codec;
      _policyNotice = notice;
      _policyNoticeColor = noticeColor;
    });
    await bind.sessionPeerOption(
        sessionId: _sessionId, name: kOptionCodecPreference, value: codec);
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _toggleHdr10(bool value) async {
    if (value && _tierHdr10 == 0) {
      // Never greyed out: bounce back off with exact probe reason.
      final reasonText =
          _localizedReason(_hdr10ReasonCode, 'HDR10', _hdr10Reason);
      setState(() {
        _hdr10 = false;
        _policyNotice = reasonText.isNotEmpty
            ? reasonText
            : st('两端暂不支持 HDR10 硬件编解码，无法开启');
        _policyNoticeColor = _kTierSoftwareColor;
      });
      widget.ffi.qualityMonitorModel.setHdr10(false);
      await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: 'solunar-hdr10',
        value: 'N',
      );
      return;
    }

    bool nextI444 = _i444;
    String nextCodec = _codec;
    String notice = '';
    Color noticeColor = _colorForTier(_tierHdr10);

    if (value && _i444 && !_canCoexistHdr10I444) {
      final i444Wins = _scenePolicy == 'editing' || _scenePolicy == 'office';
      if (i444Wins) {
        // 4:4:4 wins in Editing / Office: bounce HDR10 back off.
        setState(() {
          _hdr10 = false;
          _policyNotice = st('{scene}模式优先 4:4:4 色彩准确度，当前无法与 HDR10 同时开启', {
            'scene': _sceneDisplayName(_scenePolicy),
          });
          _policyNoticeColor = _colorForTier(_tierI444Any);
        });
        widget.ffi.qualityMonitorModel.setHdr10(false);
        await bind.sessionPeerOption(
          sessionId: _sessionId,
          name: 'solunar-hdr10',
          value: 'N',
        );
        return;
      } else {
        // HDR10 wins in Cinema / Gaming: auto-bounce 4:4:4 off.
        nextI444 = false;
        notice = st('{scene}模式优先 HDR10，已自动关闭 4:4:4', {
          'scene': _sceneDisplayName(_scenePolicy),
        });
      }
    }

    if (value && (_codec == 'h264' || _codec == 'vp9')) {
      nextCodec = _best10BitHwCodec() ?? 'auto';
      if (notice.isEmpty) {
        notice = st('已开启 HDR10，编码器自动切换至 {codec}', {
          'codec': _codecDisplayName(nextCodec),
        });
      }
    }

    final needToggleI444 = _i444 != nextI444;
    final codecChanged = _codec != nextCodec;
    setState(() {
      _hdr10 = value;
      _i444 = nextI444;
      _codec = nextCodec;
      _policyNotice = notice;
      _policyNoticeColor = noticeColor;
    });
    widget.ffi.qualityMonitorModel.setHdr10(value);
    if (codecChanged || value) {
      await bind.sessionPeerOption(
          sessionId: _sessionId, name: kOptionCodecPreference, value: nextCodec);
    }
    await bind.sessionPeerOption(
      sessionId: _sessionId,
      name: 'solunar-hdr10',
      value: value ? 'Y' : 'N',
    );
    if (needToggleI444) {
      await bind.sessionToggleOption(sessionId: _sessionId, value: 'i444');
      widget.ffi.qualityMonitorModel.setI444(nextI444);
    }
    await bind.sessionChangePreferCodec(sessionId: _sessionId);
  }

  Future<void> _toggleSdr10bit(bool value) async {
    if (value && _tierSdr10 == 0) {
      final reasonText =
          _localizedReason(_sdr10ReasonCode, '10-bit SDR', _sdr10Reason);
      setState(() {
        _sdr10bit = false;
        _policyNotice = reasonText.isNotEmpty
            ? reasonText
            : st('两端暂不支持 10-bit SDR 硬件编解码，无法开启');
        _policyNoticeColor = _kTierSoftwareColor;
      });
      await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: 'solunar-allow-8bit-fallback',
        value: 'Y',
      );
      return;
    }

    String nextCodec = _codec;
    String notice = '';
    if (value && (_codec == 'h264' || _codec == 'vp9')) {
      nextCodec = _best10BitHwCodec() ?? 'auto';
      notice = st('已开启 10-bit SDR，编码器自动切换至 {codec}', {
        'codec': _codecDisplayName(nextCodec),
      });
    }
    setState(() {
      _sdr10bit = value;
      _codec = nextCodec;
      _policyNotice = notice;
      _policyNoticeColor = _colorForTier(_tierSdr10);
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
    if (_i444 == value) return;

    if (value &&
        _tierI444Any == 0 &&
        _scenePolicy != 'editing' &&
        _scenePolicy != 'office') {
      // Cinema / Gaming disallow SW VP9 4:4:4 fallback -> bounce off with hint.
      final i444ReasonText =
          _localizedReason(_i444ReasonCode, '4:4:4', _i444Reason);
      setState(() {
        _i444 = false;
        _policyNotice = st('{reason}；{scene}模式不启用 CPU 4:4:4，可切换至「办公」或「剪辑」模式使用 VP9 4:4:4', {
          'reason': i444ReasonText.isNotEmpty
              ? i444ReasonText
              : st('两端暂不支持 4:4:4 硬件编解码'),
          'scene': _sceneDisplayName(_scenePolicy),
        });
        _policyNoticeColor = _kTierSoftwareColor;
      });
      return;
    }

    bool nextHdr10 = _hdr10;
    String nextCodec = _codec;
    String notice = '';
    Color noticeColor = _colorForTier(_tierI444Any);

    if (value) {
      if (_hdr10 && !_canCoexistHdr10I444) {
        final i444Wins = _scenePolicy == 'editing' || _scenePolicy == 'office';
        if (!i444Wins) {
          // Cinema / Gaming: HDR10 wins -> bounce 4:4:4 off.
          setState(() {
            _i444 = false;
            _policyNotice = st('{scene}模式优先 HDR10，当前无法与 4:4:4 同时开启（关闭 HDR10 后可开启）', {
              'scene': _sceneDisplayName(_scenePolicy),
            });
            _policyNoticeColor = _colorForTier(_tierHdr10);
          });
          return;
        }
        // Editing / Office: 4:4:4 wins -> auto-bounce HDR10 off.
        nextHdr10 = false;
        notice = st('{scene}模式优先 4:4:4 色彩准确度，已自动关闭 HDR10', {
          'scene': _sceneDisplayName(_scenePolicy),
        });
      }

      if (_tierI444Any > 0) {
        if (_codec == 'av1' || _codec == 'vp9') {
          nextCodec = _tierH265 > 0 ? 'h265' : 'auto';
        }
        if (_tierI444Any == 1) {
          notice = _scenePolicy == 'gaming'
              ? st('4:4:4 当前使用 GPU 处理（非零拷贝），可能增加显卡负载并影响游戏帧率')
              : (notice.isEmpty
                  ? st('4:4:4 当前使用 GPU 处理（非零拷贝）')
                  : notice);
          noticeColor = _kTierHeavyHwColor;
        }
      } else {
        // Editing mode SW VP9 4:4:4 fallback
        if (_codec != 'vp9' && _codec != 'auto') {
          nextCodec = 'auto';
        }
        notice = st('剪辑模式已启用 VP9 4:4:4 CPU 软编解（优先保证色彩准确度，帧率受 CPU 性能影响）');
        noticeColor = _kTierSoftwareColor;
      }
    }

    final hdrChanged = _hdr10 != nextHdr10;
    setState(() {
      _i444 = value;
      _hdr10 = nextHdr10;
      _codec = nextCodec;
      _policyNotice = notice;
      _policyNoticeColor = noticeColor;
    });
    widget.ffi.qualityMonitorModel.setI444(value);
    if (hdrChanged) {
      widget.ffi.qualityMonitorModel.setHdr10(nextHdr10);
      await bind.sessionPeerOption(
        sessionId: _sessionId,
        name: 'solunar-hdr10',
        value: nextHdr10 ? 'Y' : 'N',
      );
    }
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

                // Video Codec (never greyed out; 3-tier color-coded with bounce-back)
                Row(
                  children: [
                    _sectionLabel(st('视频编码'), mutedText),
                    const Spacer(),
                    _tierLegendItem(_kTierPureAsicColor, st('零拷贝')),
                    const SizedBox(width: 8),
                    _tierLegendItem(_kTierHeavyHwColor, st('GPU')),
                    const SizedBox(width: 8),
                    _tierLegendItem(_kTierSoftwareColor, st('CPU')),
                  ],
                ),
                const SizedBox(height: 6),
                _segmentedRow<String>(
                  bg: surfaceCard,
                  selectedBg: selectedBg,
                  items: [
                    _SegItem('auto', st('自动'),
                        tierColor: _colorForTier(_tierForCodec('auto'))),
                    _SegItem('av1', 'AV1',
                        tierColor: _colorForTier(_tierAv1)),
                    _SegItem('h265', 'H.265',
                        tierColor: _colorForTier(_tierH265)),
                    _SegItem('vp9', 'VP9', tierColor: _kTierSoftwareColor),
                    _SegItem('h264', 'H.264',
                        tierColor: _colorForTier(_tierH264)),
                  ],
                  selected: _codec,
                  onTap: _setCodec,
                ),
                if (_policyNotice.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                    decoration: BoxDecoration(
                      color: _policyNoticeColor.withOpacity(0.11),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: _policyNoticeColor.withOpacity(0.36),
                      ),
                    ),
                    child: Text(
                      _policyNotice,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: _policyNoticeColor == _kTierSoftwareColor
                            ? const Color(0xFFC5CCE0)
                            : _policyNoticeColor,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),

                Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                const SizedBox(height: 8),

                // Bottom toggles (never greyed out; bounce-back enforces scene policy)
                _toggleRow(
                  label: st('HDR10 高动态范围'),
                  value: _hdr10,
                  onChanged: _toggleHdr10,
                  accent: _colorForTier(_tierHdr10),
                  badge: st(_tierShortLabel(_tierHdr10, allowCpuFallback: false)),
                  badgeColor: _colorForTier(_tierHdr10),
                ),
                _toggleRow(
                  label: st('10-bit 色深 (SDR)'),
                  value: _sdr10bit,
                  onChanged: _toggleSdr10bit,
                  accent: _colorForTier(_tierSdr10),
                  badge: st(_tierShortLabel(_tierSdr10, allowCpuFallback: false)),
                  badgeColor: _colorForTier(_tierSdr10),
                ),
                _toggleRow(
                  label: st('真彩色无损色度 (YUV 4:4:4)'),
                  value: _i444,
                  onChanged: _toggleI444,
                  accent: _colorForTier(_tierI444Any),
                  badge: _tierI44410Bit > 0
                      ? '10-bit · ${st(_tierShortLabel(_tierI44410Bit))}'
                      : (_tierI444Any > 0
                          ? st(_tierShortLabel(_tierI444Any))
                          : (_i444 ? st('CPU 4:4:4') : st('CPU'))),
                  badgeColor: _colorForTier(_tierI444Any),
                ),
                if (_hdr10 && _i444 && _canCoexistHdr10I444)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      st('两端均支持 10-bit 4:4:4 硬件编解码，HDR10 与 4:4:4 同时生效'),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: _colorForTier(_tierI44410Bit).withOpacity(0.92),
                        height: 1.35,
                      ),
                    ),
                  ),
                _toggleRow(
                  label: st('Solunar-Phase 智能闭环引擎'),
                  value: _framePacing,
                  onChanged: _toggleFramePacing,
                  accent: accent,
                ),
              ],
            ),
    );
  }

  Widget _tierLegendItem(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 5.5,
          height: 5.5,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 3.5),
        Text(
          label,
          style: const TextStyle(
            fontSize: 10,
            color: Color(0xFF8E96B0),
          ),
        ),
      ],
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
          final tc = item.tierColor;
          final activeBg =
              tc != null ? tc.withOpacity(0.18) : selectedBg;
          final activeBorder = tc != null
              ? tc.withOpacity(0.50)
              : Colors.white.withOpacity(0.10);
          final textColor = isSelected
              ? (tc != null && tc != _kTierSoftwareColor
                  ? tc
                  : const Color(0xFFFFFFFF))
              : (tc == _kTierSoftwareColor
                  ? const Color(0xFF8891AA)
                  : const Color(0xFFA2A9C2));
          return Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onTap(item.value),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                decoration: BoxDecoration(
                  color: isSelected ? activeBg : Colors.transparent,
                  borderRadius: BorderRadius.circular(6.5),
                  border: isSelected ? Border.all(color: activeBorder) : null,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (tc != null) ...[
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: tc,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Flexible(
                      child: Text(
                        item.label,
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight:
                              isSelected ? FontWeight.w600 : FontWeight.w500,
                          color: textColor,
                        ),
                      ),
                    ),
                  ],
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
    required ValueChanged<bool> onChanged,
    required Color accent,
    String? badge,
    Color? badgeColor,
  }) {
    final effectiveBadgeColor = badgeColor ?? const Color(0xFF8E96B0);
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
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: Color(0xFFE6EAF7),
                    ),
                  ),
                ),
                if (badge != null) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 5.5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: badgeColor != null
                          ? effectiveBadgeColor.withOpacity(0.14)
                          : Colors.white.withOpacity(0.06),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: badgeColor != null
                            ? effectiveBadgeColor.withOpacity(0.42)
                            : Colors.white.withOpacity(0.10),
                      ),
                    ),
                    child: Text(
                      badge,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        color: badgeColor == _kTierSoftwareColor
                            ? const Color(0xFF9EA6BE)
                            : effectiveBadgeColor,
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
              onChanged: onChanged,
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
  final Color? tierColor;

  const _SegItem(this.value, this.label, {this.tierColor});
}
