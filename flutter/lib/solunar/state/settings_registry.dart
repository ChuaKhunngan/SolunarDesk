/// Single source of truth for SolunarDesk settings storage routing,
/// Auto-mode ownership, kernel visibility, and the 4 streaming scene presets.
///
/// Storage Layers (Single Source of Truth):
/// - [SettingStorageLayer.serviceL1]: `SolunarDesk2.toml` (System service / global host & node config)
/// - [SettingStorageLayer.localL2]: `SolunarDesk_local.toml` (Current user local client UI & pipeline prefs)
/// - [SettingStorageLayer.userDefaultL3]: `SolunarDesk_default.toml` (Defaults for newly connected peers)
/// - [SettingStorageLayer.dualL1AndL3]: Written to both L3 and L1 for backward compatibility (`custom-fps`)
enum SettingStorageLayer {
  serviceL1,
  localL2,
  userDefaultL3,
  dualL1AndL3,
}

class SettingSpec {
  const SettingSpec({
    required this.key,
    required this.layer,
    this.defaultTrue = false,
    this.autoManaged = false,
    this.rustDeskNativeOnly = false,
    this.inverted = false,
  });

  final String key;
  final SettingStorageLayer layer;
  final bool defaultTrue;
  final bool autoManaged;
  final bool rustDeskNativeOnly;
  final bool inverted;
}

class SettingsRegistry {
  SettingsRegistry._();

  static const List<SettingSpec> allSpecs = [
    // --- L1: System / Host / Node / Global Stream Defaults (SolunarDesk2.toml) ---
    SettingSpec(key: 'solunar-theme-mode', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'solunar-wan-mode', layer: SettingStorageLayer.serviceL1, defaultTrue: false),
    SettingSpec(key: 'solunar-allow-control', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'solunar-auto-mode', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'solunar-net-profile', layer: SettingStorageLayer.serviceL1, autoManaged: true),
    SettingSpec(key: 'solunar-net-plugin-path', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'custom-rendezvous-server', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'relay-server', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'api-server', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'key', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'relay-key', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'allow-websocket', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'allow-insecure-tls-fallback', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'disable-udp', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'solunar-bypass-tun', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'enable-hwcodec', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'enable-abr', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'solunar-scene-policy', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'solunar-fps-mode', layer: SettingStorageLayer.serviceL1, autoManaged: true),
    SettingSpec(key: 'solunar-max-bitrate-kbps', layer: SettingStorageLayer.serviceL1, autoManaged: true),
    SettingSpec(key: 'solunar-hdr10', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'solunar-allow-8bit-fallback', layer: SettingStorageLayer.serviceL1, defaultTrue: false, autoManaged: true),
    SettingSpec(key: 'solunar-adaptive-resolution', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'solunar-debug-mode', layer: SettingStorageLayer.serviceL1, defaultTrue: false),
    SettingSpec(key: 'solunar-privacy-wallpaper', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'access-mode', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'approve-mode', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'verification-method', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'temporary-password-length', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'allow-numeric-one-time-password', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: '2fa', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'enable-keyboard', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-clipboard', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-file-transfer', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-audio', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-camera', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-terminal', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-tunnel', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-remote-restart', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-record-session', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'enable-privacy-mode', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'allow-remote-config-modification', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'enable-lan-discovery', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true, inverted: true),
    SettingSpec(key: 'direct-server', layer: SettingStorageLayer.serviceL1, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'allow-auto-disconnect', layer: SettingStorageLayer.serviceL1),
    SettingSpec(key: 'keep-awake-during-incoming-sessions', layer: SettingStorageLayer.serviceL1, defaultTrue: true),
    SettingSpec(key: 'video-save-directory', layer: SettingStorageLayer.serviceL1),

    // --- L2: Local Client Preferences (SolunarDesk_local.toml) ---
    SettingSpec(key: 'lang', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'solunar-lang', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'theme', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'enable-confirm-closing-tabs', layer: SettingStorageLayer.localL2, defaultTrue: true),
    SettingSpec(key: 'enable-open-new-connections-in-tabs', layer: SettingStorageLayer.localL2, defaultTrue: true),
    SettingSpec(key: 'allow-multi-edge-toolbar-dock', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'allow-toolbar-collapse-edge-hide', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'allow-monitor-switch-main-toolbar', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'use-texture-render', layer: SettingStorageLayer.localL2, defaultTrue: true, autoManaged: true),
    SettingSpec(key: 'enable-check-update', layer: SettingStorageLayer.localL2, defaultTrue: true),
    SettingSpec(key: 'enable-tcp-punch', layer: SettingStorageLayer.localL2, defaultTrue: true, rustDeskNativeOnly: true),
    SettingSpec(key: 'enable-udp-punch', layer: SettingStorageLayer.localL2, defaultTrue: true, rustDeskNativeOnly: true),
    SettingSpec(key: 'enable-ipv6-punch', layer: SettingStorageLayer.localL2, defaultTrue: true, rustDeskNativeOnly: true),
    SettingSpec(key: 'enable-port-forward-mux', layer: SettingStorageLayer.localL2, defaultTrue: true, rustDeskNativeOnly: true),
    SettingSpec(key: 'enable-webrtc', layer: SettingStorageLayer.localL2, rustDeskNativeOnly: true),
    SettingSpec(key: 'relay-fallback-delay', layer: SettingStorageLayer.localL2, rustDeskNativeOnly: true),
    SettingSpec(key: 'allow-sync-clipboard-between-sessions', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'keep-awake-during-outgoing-sessions', layer: SettingStorageLayer.localL2, defaultTrue: true),
    SettingSpec(key: 'allow-ask-for-note', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'allow-auto-record-outgoing', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'allow-terminal-clipboard-write', layer: SettingStorageLayer.localL2),
    SettingSpec(key: 'solunar-frame-pacing', layer: SettingStorageLayer.localL2, defaultTrue: true, autoManaged: true),

    // --- Dual L1 + L3 ---
    SettingSpec(key: 'custom-fps', layer: SettingStorageLayer.dualL1AndL3, autoManaged: true),

    // --- L3: New Session Defaults (SolunarDesk_default.toml -> PeerConfig) ---
    SettingSpec(key: 'view_style', layer: SettingStorageLayer.userDefaultL3, autoManaged: true),
    SettingSpec(key: 'scroll_style', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'image_quality', layer: SettingStorageLayer.userDefaultL3, autoManaged: true),
    SettingSpec(key: 'custom_image_quality', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'codec-preference', layer: SettingStorageLayer.userDefaultL3, autoManaged: true),
    SettingSpec(key: 'trackpad-speed', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'keyboard_mode', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'view_only', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'show_monitors_toolbar', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'collapse_toolbar', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'show_remote_cursor', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'follow_remote_cursor', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'follow_remote_window', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'zoom-cursor', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'show_quality_monitor', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'disable_audio', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'enable-file-copy-paste', layer: SettingStorageLayer.userDefaultL3, defaultTrue: true),
    SettingSpec(key: 'disable_clipboard', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'lock_after_session_end', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'privacy_mode', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'i444', layer: SettingStorageLayer.userDefaultL3, autoManaged: true),
    SettingSpec(key: 'reverse_mouse_wheel', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'swap-left-right-mouse', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'displays_as_individual_windows', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'use_all_my_displays_for_the_remote_session', layer: SettingStorageLayer.userDefaultL3),
    SettingSpec(key: 'terminal-persistent', layer: SettingStorageLayer.userDefaultL3),
  ];

  static final Map<String, SettingSpec> _byKey = {
    for (final s in allSpecs) s.key: s,
  };

  static SettingSpec? specFor(String key) => _byKey[key];

  static SettingStorageLayer layerFor(String key) =>
      _byKey[key]?.layer ?? SettingStorageLayer.serviceL1;

  static bool isAutoManaged(String key) => _byKey[key]?.autoManaged ?? false;

  static bool isRustDeskNativeOnly(String key) =>
      _byKey[key]?.rustDeskNativeOnly ?? false;
}

/// Unified specification for the 4 SolunarDesk streaming scenes.
/// Shared by both Settings ("串流") and the live session HUD ("串流与画质").
class StreamSceneSpec {
  const StreamSceneSpec({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.fpsMode,
    required this.fpsCap,
    required this.bitrateMbps,
    required this.imageQuality,
    required this.codec,
    required this.i444,
    required this.hdr10,
    required this.sdr10bit,
    required this.abr,
    required this.framePacing,
  });

  /// 'office' | 'editing' | 'cinema' | 'gaming'
  final String id;
  final String title;
  final String subtitle;

  /// 'vfr' | 'cfr'
  final String fpsMode;
  final int fpsCap;
  final int bitrateMbps;

  /// 'best' | 'balanced' | 'low'
  final String imageQuality;

  /// 'auto' | 'h265' | 'h264' | 'av1' | 'vp9'
  final String codec;
  final bool i444;
  final bool hdr10;
  final bool sdr10bit;
  final bool abr;
  final bool framePacing;

  String get summaryBadge =>
      '${fpsMode.toUpperCase()} · ${fpsCap}fps · ${bitrateMbps}Mbps';
}

class StreamSceneRegistry {
  StreamSceneRegistry._();

  static const String defaultSceneId = 'cinema';

  static const StreamSceneSpec office = StreamSceneSpec(
    id: 'office',
    title: '办公',
    subtitle: '极致省流 ≤ 5 Mbps · 静止文字锐利 · 4:2:0 8-bit',
    fpsMode: 'vfr',
    fpsCap: 60,
    bitrateMbps: 4,
    imageQuality: 'balanced',
    codec: 'auto',
    i444: false,
    hdr10: false,
    sdr10bit: false,
    abr: true,
    framePacing: true,
  );

  static const StreamSceneSpec editing = StreamSceneSpec(
    id: 'editing',
    title: '剪辑',
    subtitle: '4:4:4 + 10-bit 精准色彩 · 弱网宁降帧不糊字',
    fpsMode: 'vfr',
    fpsCap: 60,
    bitrateMbps: 150,
    imageQuality: 'best',
    codec: 'auto',
    i444: true,
    hdr10: true,
    sdr10bit: true,
    abr: true,
    framePacing: true,
  );

  static const StreamSceneSpec cinema = StreamSceneSpec(
    id: 'cinema',
    title: '电影',
    subtitle: 'CFR 零掉帧无色带 · 宽 VBV 稳态缓冲 · 抗偶发轻触',
    fpsMode: 'cfr',
    fpsCap: 60,
    bitrateMbps: 150,
    imageQuality: 'balanced',
    codec: 'auto',
    i444: false,
    hdr10: true,
    sdr10bit: true,
    abr: true,
    framePacing: true,
  );

  /// Backward-compatible alias for legacy callers referencing `balanced`.
  static const StreamSceneSpec balanced = cinema;

  static const StreamSceneSpec gaming = StreamSceneSpec(
    id: 'gaming',
    title: '游戏',
    subtitle: 'CFR 锁定高刷 · 短 VBV 极速跟手 · 帧率不断档',
    fpsMode: 'cfr',
    fpsCap: 120,
    bitrateMbps: 200,
    imageQuality: 'balanced',
    codec: 'auto',
    i444: false,
    hdr10: true,
    sdr10bit: true,
    abr: true,
    framePacing: true,
  );

  static const List<StreamSceneSpec> all = [office, editing, cinema, gaming];

  static StreamSceneSpec byId(String? id) {
    switch (id?.trim().toLowerCase()) {
      case 'office':
        return office;
      case 'editing':
        return editing;
      case 'gaming':
        return gaming;
      case 'cinema':
      case 'balanced':
      default:
        return cinema;
    }
  }
}
