import 'dart:ui';
import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';

class RemoteView extends StatefulWidget {
  const RemoteView({super.key, required this.state});
  final SolunarAppState state;

  @override
  State<RemoteView> createState() => _RemoteViewState();
}

class _RemoteViewState extends State<RemoteView> {
  String? _openPopover; // telemetry | monitor | display | actions | input | chat
  final _chatCtrl = TextEditingController();

  void _togglePop(String id) {
    setState(() => _openPopover = _openPopover == id ? null : id);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;

    return GestureDetector(
      onTap: () {
        if (_openPopover != null) setState(() => _openPopover = null);
      },
      child: Container(
        color: const Color(0xFF06080D),
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Simulated Remote Desktop Canvas
            FractionallySizedBox(
              widthFactor: s.isRemoteFullscreen ? 1.0 : 0.96,
              heightFactor: s.isRemoteFullscreen ? 1.0 : 0.92,
              child: ClipRRect(
                borderRadius: s.isRemoteFullscreen
                    ? BorderRadius.zero
                    : BorderRadius.circular(10),
                child: Container(
                  decoration: BoxDecoration(
                    border: s.isRemoteFullscreen
                        ? null
                        : Border.all(
                            color: Colors.white.withOpacity(0.1)),
                    gradient: const RadialGradient(
                      center: Alignment(-0.6, -0.5),
                      radius: 1.3,
                      colors: [Color(0xFF1F2747), Color(0xFF111522)],
                    ),
                  ),
                  child: Column(
                    children: [
                      // Remote macOS menu bar mockup
                      Container(
                        height: 26,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        color: Colors.black.withOpacity(0.45),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              '   VS Code · solunar_capture.rs',
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.white.withOpacity(0.72),
                              ),
                            ),
                            Text(
                              'Mac Studio · 3840×2160 · ${s.targetFps}Hz',
                              style: TextStyle(
                                fontFamily: SolunarTheme.monoFont,
                                fontSize: 11,
                                color: Colors.white.withOpacity(0.72),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Stack(
                          children: [
                            // Simulated Editor Window
                            Center(
                              child: Container(
                                width: 620,
                                padding: const EdgeInsets.all(22),
                                decoration: BoxDecoration(
                                  color: const Color(0xE00C0F18),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                      color: Colors.white
                                          .withOpacity(0.09)),
                                  boxShadow: [
                                    BoxShadow(
                                      color:
                                          Colors.black.withOpacity(0.45),
                                      blurRadius: 48,
                                      offset: const Offset(0, 20),
                                    )
                                  ],
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '// SolunarDesk · Low-Latency Capture & QUIC Transport Pipeline',
                                      style: TextStyle(
                                        fontFamily: SolunarTheme.monoFont,
                                        fontSize: 12,
                                        color: const Color(0xFF5D677E),
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      'pub async fn start_stream(peer: &str, cfg: StreamConfig) -> Result<Session> {\n'
                                      '  let link = SolunarQuic::punch_zero_rtt(peer).await?;\n'
                                      '  let cap = ScreenCaptureKit::new(cfg.fps_mode, cfg.hdr10)?;\n'
                                      '  Ok(Session::pipe(cap, link, Codec::H265Hardware))\n'
                                      '}',
                                      style: TextStyle(
                                        fontFamily: SolunarTheme.monoFont,
                                        fontSize: 12.5,
                                        height: 1.75,
                                        color: const Color(0xFFC8D2EB),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),

                            // Moonlight-style Persistent Performance Overlay
                            if (s.showPerfOverlay)
                              Positioned(
                                top: 14,
                                left: 14,
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(99),
                                  child: BackdropFilter(
                                    filter: ImageFilter.blur(
                                        sigmaX: 12, sigmaY: 12),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 11, vertical: 5),
                                      decoration: BoxDecoration(
                                        color: const Color(0xB8080A10),
                                        borderRadius: BorderRadius.circular(99),
                                        border: Border.all(
                                            color: Colors.white
                                                .withOpacity(0.12)),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Container(
                                            width: 6,
                                            height: 6,
                                            decoration: const BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: Color(0xFF34D399),
                                            ),
                                          ),
                                          const SizedBox(width: 7),
                                          Text(
                                            s.perfOverlaySummary,
                                            style: TextStyle(
                                              fontFamily: SolunarTheme.monoFont,
                                              fontSize: 11,
                                              color: Color(0xE0EEF1F8),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                            // Privacy Mode Banner
                            if (s.privacyMode)
                              Positioned(
                                bottom: 14,
                                right: 14,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: const Color(0x2EF5B963),
                                    borderRadius: BorderRadius.circular(99),
                                    border: Border.all(
                                        color: const Color(0x66F5B963)),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.lock_outline,
                                          size: 13, color: Color(0xFFF5B963)),
                                      const SizedBox(width: 6),
                                      Text(
                                        st('隐私模式已开启 · 对方物理屏幕已黑屏'),
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: Color(0xFFF5B963),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Top Floating Frosted HUD Pill
            Positioned(
              top: 12,
              child: GestureDetector(
                onTap: () {}, // Prevent canvas tap from closing immediately
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
                      decoration: BoxDecoration(
                        color: const Color(0xE00C0F18),
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                            color: Colors.white.withOpacity(0.14)),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.5),
                            blurRadius: 28,
                            offset: const Offset(0, 10),
                          )
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _hudStatusPill(s),
                          if (!s.hudCompact) ...[
                            _hudSep(),
                            _hudBtn('显示器', Icons.desktop_mac_outlined,
                                active: _openPopover == 'monitor',
                                onTap: () => _togglePop('monitor')),
                            _hudBtn('串流画质', Icons.bolt_rounded,
                                active: _openPopover == 'display',
                                onTap: () => _togglePop('display')),
                            _hudBtn('操作', Icons.tune_rounded,
                                active: _openPopover == 'actions',
                                onTap: () => _togglePop('actions')),
                            _hudBtn('键鼠手柄', Icons.sports_esports_outlined,
                                active: _openPopover == 'input',
                                onTap: () => _togglePop('input')),
                            _hudBtn('聊天', Icons.chat_bubble_outline_rounded,
                                active: _openPopover == 'chat',
                                onTap: () => _togglePop('chat')),
                            _hudBtn('文件', Icons.folder_outlined,
                                onTap: () => s.setView(AppView.files)),
                            _hudBtn('终端', Icons.terminal_rounded,
                                onTap: () => s.setView(AppView.terminal)),
                            _hudSep(),
                            _hudIconBtn(
                              s.remoteAudioMuted
                                  ? Icons.volume_off_outlined
                                  : Icons.volume_up_outlined,
                              active: s.remoteAudioMuted,
                              danger: s.remoteAudioMuted,
                              onTap: () {
                                s.remoteAudioMuted = !s.remoteAudioMuted;
                                s.showToast(s.remoteAudioMuted
                                    ? st('已静音远程音频')
                                    : st('已开启远程音频'));
                              },
                            ),
                            _hudIconBtn(
                              Icons.camera_alt_outlined,
                              onTap: () => s.showToast(st('已截取远程屏幕并存入剪贴板')),
                            ),
                            _hudBtn(
                              s.recording ? '00:12' : '录屏',
                              Icons.fiber_manual_record,
                              danger: s.recording,
                              onTap: () {
                                s.recording = !s.recording;
                                s.showToast(s.recording
                                    ? st('开始录制远程会话')
                                    : st('录屏已保存至 ~/Movies/SolunarDesk'));
                              },
                            ),
                            _hudBtn(
                              s.isRemoteFullscreen ? '退出全屏' : '全屏',
                              s.isRemoteFullscreen
                                  ? Icons.fullscreen_exit_rounded
                                  : Icons.fullscreen_rounded,
                              active: s.isRemoteFullscreen,
                              onTap: () {
                                setState(() => _openPopover = null);
                                s.toggleRemoteFullscreen();
                              },
                            ),
                            _hudBtn(
                              '断开',
                              null,
                              danger: true,
                              onTap: () {
                                setState(() => _openPopover = null);
                                s.setView(AppView.home);
                                s.showToast(st('已断开远程会话'));
                              },
                            ),
                          ],
                          if (s.hudCompact && s.isRemoteFullscreen) ...[
                            _hudSep(),
                            _hudIconBtn(
                              Icons.fullscreen_exit_rounded,
                              active: true,
                              onTap: () => s.setRemoteFullscreen(false),
                            ),
                          ],
                          _hudSep(),
                          _hudIconBtn(
                            s.hudCompact
                                ? Icons.keyboard_arrow_down_rounded
                                : Icons.keyboard_arrow_up_rounded,
                            onTap: () {
                              s.hudCompact = !s.hudCompact;
                              if (s.hudCompact) _openPopover = null;
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Active HUD Popover
            if (_openPopover != null)
              Positioned(
                top: 54,
                child: GestureDetector(
                  onTap: () {},
                  child: _buildPopover(context, s),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _hudStatusPill(SolunarAppState s) {
    final active = _openPopover == 'telemetry';
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => _togglePop('telemetry'),
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: active
                ? Colors.white.withOpacity(0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(99),
          ),
          child: Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Color(0xFF34D399),
                ),
              ),
              const SizedBox(width: 7),
              const Text(
                'Mac Studio',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFEEF1F8),
                ),
              ),
              const SizedBox(width: 7),
              Text(
                s.hudMetricSummary,
                style: TextStyle(
                  fontFamily: SolunarTheme.monoFont,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF34D399),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _hudSep() => Container(
        width: 1,
        height: 16,
        margin: const EdgeInsets.symmetric(horizontal: 3),
        color: Colors.white.withOpacity(0.12),
      );

  Widget _hudBtn(
    String label,
    IconData? icon, {
    bool active = false,
    bool danger = false,
    required VoidCallback onTap,
  }) {
    final fg = danger
        ? const Color(0xFFF87171)
        : (active ? const Color(0xFFC7D0FF) : const Color(0xFFCBD5E1));
    final bg = active
        ? const Color(0x407C8CFF)
        : (danger && icon != null ? const Color(0x33F87171) : Colors.transparent);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(99),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 13, color: fg),
                const SizedBox(width: 5),
              ],
              Text(
                st(label),
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _hudIconBtn(
    IconData icon, {
    bool active = false,
    bool danger = false,
    required VoidCallback onTap,
  }) {
    final fg = danger
        ? const Color(0xFFF87171)
        : (active ? const Color(0xFFC7D0FF) : const Color(0xFFCBD5E1));
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: active ? const Color(0x33F87171) : Colors.transparent,
            borderRadius: BorderRadius.circular(99),
          ),
          child: Icon(icon, size: 14, color: fg),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context, SolunarAppState s) {
    final c = context.solunar;
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
        child: Container(
          width: (_openPopover == 'display' || _openPopover == 'telemetry')
              ? 392
              : 344,
          constraints: const BoxConstraints(maxHeight: 560),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: c.bgGlass,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.borderDefault),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.55),
                blurRadius: 40,
                offset: const Offset(0, 16),
              )
            ],
          ),
          child: SingleChildScrollView(
            child: switch (_openPopover) {
              'telemetry' => _telemetryContent(c, s),
              'display' => _displayContent(c, s),
              'monitor' => _monitorContent(c, s),
              'actions' => _actionsContent(c, s),
              'input' => _inputContent(c, s),
              'chat' => _chatContent(c, s),
              _ => const SizedBox.shrink(),
            },
          ),
        ),
      ),
    );
  }

  Widget _telemetryContent(SolunarColors c, SolunarAppState s) {
    final isVfr = s.fpsMode == FpsMode.vfr;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(st('串流遥测与管线耗时'),
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary)),
            const PillTag(label: 'E2E NaCl · QUIC', online: true),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            _telCell(c, '采集', '2.1 ms'),
            const SizedBox(width: 6),
            _telCell(c, '编码', '3.4 ms'),
            const SizedBox(width: 6),
            _telCell(c, '网络', '6.8 ms', highlight: true),
            const SizedBox(width: 6),
            _telCell(c, '解码', '1.9 ms'),
          ],
        ),
        const SizedBox(height: 12),
        _popRow(
          c,
          '帧率模式',
          isVfr ? '可变帧率 (VFR · 省流)' : '固定帧率 (CFR · 恒定)',
          color: c.accentPrimary,
        ),
        _popRow(c, '端到端总延迟', '14.2 ms', color: c.statusOnline, mono: true),
        _popRow(
          c,
          '帧率 / 丢帧率',
          isVfr
              ? st('实时 {live} / 上限 {max} fps · 0.0%',
                  {'live': '${s.liveVfrFps}', 'max': '${s.targetFps}'})
              : st('恒定 {fps}.0 fps · 0.0%', {'fps': '${s.targetFps}'}),
          mono: true,
        ),
        _popRow(c, '硬件管线', 'H.265 10-bit · VideoToolbox', mono: true),
        _popRow(c, '分辨率 / 实时码率', '3840×2160 · ${s.maxBitrateMbps}.0 Mbps',
            mono: true),
        Divider(color: c.borderSubtle, height: 18),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(st('画面常驻性能浮层 (HUD)'),
                style: TextStyle(fontSize: 12.5, color: c.textPrimary)),
            SolunarSwitch(
              value: s.showPerfOverlay,
              onChanged: (v) {
                s.showPerfOverlay = v;
                s.showToast(v ? st('已开启画面常驻性能浮层') : st('已隐藏性能浮层'));
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _telCell(SolunarColors c, String label, String val,
      {bool highlight = false}) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: c.bgInput,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.borderSubtle),
        ),
        child: Column(
          children: [
            Text(st(label), style: TextStyle(fontSize: 10.5, color: c.textTertiary)),
            const SizedBox(height: 2),
            Text(
              val,
              style: TextStyle(
                fontFamily: SolunarTheme.monoFont,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: highlight ? c.statusOnline : c.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _displayContent(SolunarColors c, SolunarAppState s) {
    final isVfr = s.fpsMode == FpsMode.vfr;
    const presetLabels = {
      StreamPreset.office: '办公节能',
      StreamPreset.balanced: '均衡',
      StreamPreset.editing: '剪辑 4:4:4',
      StreamPreset.gaming: '游戏低延迟',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(st('串流与画质'),
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary)),
            PillTag(label: isVfr ? 'VFR 省流' : 'CFR 恒定'),
          ],
        ),
        const SizedBox(height: 12),
        Text(st('场景预设（自动匹配帧率模式与码率）'),
            style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(height: 6),
        SolunarSegment(
          compact: true,
          options: presetLabels.values.toList(),
          selected: presetLabels[s.streamPreset]!,
          onSelected: (label) {
            final entry =
                presetLabels.entries.firstWhere((e) => e.value == label);
            s.applyStreamPreset(entry.key);
          },
        ),
        const SizedBox(height: 12),
        Text(st('帧率模式'), style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(height: 6),
        SolunarSegment(
          compact: true,
          options: const ['可变帧率 (VFR · 省流)', '固定帧率 (CFR · 恒定)'],
          selected: isVfr ? '可变帧率 (VFR · 省流)' : '固定帧率 (CFR · 恒定)',
          onSelected: (v) =>
              s.setFpsMode(v.startsWith('可变') ? FpsMode.vfr : FpsMode.cfr),
        ),
        const SizedBox(height: 6),
        Text(
          isVfr
              ? st('画面静止时自动降帧省流量，动态操作最高至帧率上限（RustDesk 风格）')
              : st('恒定帧率持续推流，消除帧间隔抖动，适合游戏与剪辑（Moonlight 风格）'),
          style: TextStyle(fontSize: 11, color: c.textTertiary, height: 1.4),
        ),
        const SizedBox(height: 12),
        Text(isVfr ? st('帧率上限') : st('目标帧率'),
            style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(height: 6),
        SolunarSegment(
          compact: true,
          options: const ['30 fps', '60 fps', '120 fps', '144 fps'],
          selected: '${s.targetFps} fps',
          onSelected: (v) => s.setTargetFps(int.parse(v.split(' ').first)),
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(st('码率上限'), style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
            Text('${s.maxBitrateMbps} Mbps',
                style: TextStyle(
                    fontFamily: SolunarTheme.monoFont,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.accentPrimary)),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            activeTrackColor: c.accentPrimary,
            inactiveTrackColor: c.bgInput,
            thumbColor: c.accentPrimary,
            trackHeight: 4,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
          ),
          child: Slider(
            min: 5,
            max: 150,
            divisions: 29,
            value: s.maxBitrateMbps.toDouble(),
            onChanged: (v) => s.setMaxBitrate(v.round()),
          ),
        ),
        Text(st('视频编码'), style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(height: 6),
        SolunarSegment(
          compact: true,
          options: const ['自动', 'AV1', 'H.265', 'VP9', 'H.264'],
          selected: s.sessionCodec,
          onSelected: (v) {
            s.sessionCodec = v;
            s.showToast(st('已切换视频编码：{codec}', {'codec': st(v)}));
          },
        ),
        Divider(color: c.borderSubtle, height: 20),
        _switchRow(c, 'HDR10 高动态范围', s.hdr10Enabled, (v) {
          s.hdr10Enabled = v;
          s.showToast(v ? st('已开启 HDR10') : st('已关闭 HDR10'));
        }),
        const SizedBox(height: 8),
        _switchRow(c, '真彩色无损色度 (YUV 4:4:4)', s.chroma444Enabled, (v) {
          s.chroma444Enabled = v;
          s.showToast(v ? st('已开启 YUV 4:4:4') : st('已关闭 YUV 4:4:4'));
        }),
      ],
    );
  }

  Widget _monitorContent(SolunarColors c, SolunarAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(st('远程显示器 (2 块物理屏)'),
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: c.textPrimary)),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            SolunarButton(
                label: '显示器 1（主）',
                small: true,
                variant: SolunarButtonVariant.primary,
                onPressed: () => s.showToast(st('已切换至显示器 1'))),
            SolunarButton(
                label: '显示器 2',
                small: true,
                onPressed: () => s.showToast(st('已切换至显示器 2'))),
            SolunarButton(
                label: '全部显示器',
                small: true,
                onPressed: () => s.showToast(st('已合并显示全部显示器'))),
            SolunarButton(
                label: '+ 虚拟显示器',
                small: true,
                onPressed: () => s.showToast(st('已创建远程虚拟显示器'))),
          ],
        ),
      ],
    );
  }

  Widget _actionsContent(SolunarColors c, SolunarAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(st('远程控制操作'),
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: c.textPrimary)),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final act in [
              'Ctrl + Alt + Del',
              '锁定屏幕',
              '剪贴板模拟键入',
              '交换控制方',
              '请求提权 (UAC)',
              '白板批注',
              '强制刷新画面',
              '重启远程设备',
            ])
              SolunarButton(
                label: act,
                small: true,
                onPressed: () => s.showToast(st('已执行：{act}', {'act': st(act)})),
              ),
          ],
        ),
        Divider(color: c.borderSubtle, height: 20),
        _switchRow(c, '隐私模式（对方黑屏）', s.privacyMode, (v) {
          s.privacyMode = v;
          s.showToast(v ? st('已开启隐私模式（对方黑屏）') : st('已关闭隐私模式'));
        }),
      ],
    );
  }

  Widget _inputContent(SolunarColors c, SolunarAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(st('键鼠与手柄输入'),
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: c.textPrimary)),
        const SizedBox(height: 12),
        _switchRow(c, '相对鼠标锁定（游戏模式）', s.mouseLockEnabled, (v) {
          s.mouseLockEnabled = v;
          s.showToast(v ? st('已开启相对鼠标锁定') : st('已关闭相对鼠标锁定'));
        }),
        const SizedBox(height: 10),
        _switchRow(c, '手柄透传 (Xbox / DualSense)', s.gamepadPassthrough, (v) {
          s.gamepadPassthrough = v;
          s.showToast(v ? st('已开启手柄透传') : st('已关闭手柄透传'));
        }),
      ],
    );
  }

  Widget _chatContent(SolunarColors c, SolunarAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(st('会话聊天'),
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary)),
            SolunarButton(
              label: '语音通话',
              icon: Icons.call_outlined,
              small: true,
              onPressed: () => s.showToast(st('正在发起端到端加密语音通话...')),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Container(
          height: 150,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: c.bgInput,
            borderRadius: BorderRadius.circular(8),
          ),
          child: ListView(
            children: s.chatMessages
                .map((m) => Align(
                      alignment: m.isLocal
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: m.isLocal ? c.accentPrimarySoft : c.bgSurface,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          m.text,
                          style: TextStyle(
                            fontSize: 12,
                            color: m.isLocal ? c.accentPrimary : c.textPrimary,
                          ),
                        ),
                      ),
                    ))
                .toList(),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _chatCtrl,
                onSubmitted: (v) {
                  s.sendChatMessage(v);
                  _chatCtrl.clear();
                },
                style: TextStyle(fontSize: 12.5, color: c.textPrimary),
                decoration: InputDecoration(
                  hintText: st('发送消息给对方...'),
                  isDense: true,
                  filled: true,
                  fillColor: c.bgInput,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: c.borderDefault),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            SolunarButton(
              label: '发送',
              small: true,
              variant: SolunarButtonVariant.primary,
              onPressed: () {
                s.sendChatMessage(_chatCtrl.text);
                _chatCtrl.clear();
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _popRow(SolunarColors c, String label, String val,
      {Color? color, bool mono = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(st(label), style: TextStyle(fontSize: 12, color: c.textTertiary)),
          Text(
            st(val),
            style: TextStyle(
              fontFamily: mono ? SolunarTheme.monoFont : null,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color ?? c.textPrimary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _switchRow(
      SolunarColors c, String label, bool value, ValueChanged<bool> onChanged) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(st(label), style: TextStyle(fontSize: 12.5, color: c.textPrimary)),
        SolunarSwitch(value: value, onChanged: onChanged),
      ],
    );
  }
}
