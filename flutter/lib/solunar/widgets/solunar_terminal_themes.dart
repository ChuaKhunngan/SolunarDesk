import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

/// Metadata + xterm palette for a modern SolunarDesk terminal theme.
class SolunarTerminalThemePreset {
  const SolunarTerminalThemePreset({
    required this.id,
    required this.label,
    required this.isDark,
    required this.surfaceColor,
    required this.chromeColor,
    required this.borderColor,
    required this.textColor,
    required this.mutedColor,
    required this.accentColor,
    required this.theme,
  });

  final String id;
  final String label;
  final bool isDark;
  final Color surfaceColor;
  final Color chromeColor;
  final Color borderColor;
  final Color textColor;
  final Color mutedColor;
  final Color accentColor;
  final TerminalTheme theme;
}

class SolunarTerminalThemes {
  static const String lunarId = 'solunar-lunar';
  static const String solarId = 'solunar-solar';

  static final List<SolunarTerminalThemePreset> presets = [
    SolunarTerminalThemePreset(
      id: lunarId,
      label: 'Solunar Lunar',
      isDark: true,
      // Translucent obsidian black aligned with SolunarColors.lunar
      surfaceColor: const Color(0xFF06070B),
      chromeColor: const Color(0xFF0C0E15),
      borderColor: const Color(0x2B7C8CFF),
      textColor: const Color(0xFFEEF1F8),
      mutedColor: const Color(0xFF7E88A0),
      accentColor: const Color(0xFF7C8CFF),
      theme: const TerminalTheme(
        // Semi-transparent Lunar accent cursor so text beneath stays crisp
        cursor: Color(0x8A7C8CFF),
        selection: Color(0x407C8CFF),
        foreground: Color(0xFFEEF1F8),
        background: Color(0xFF06070B),
        black: Color(0xFF151B2B),
        red: Color(0xFFFF6B7A),
        green: Color(0xFF34D399),
        yellow: Color(0xFFF5B963),
        blue: Color(0xFF6B9BFF),
        magenta: Color(0xFFB794F6),
        cyan: Color(0xFF56D4DD),
        white: Color(0xFFD5DDF0),
        brightBlack: Color(0xFF5C6782),
        brightRed: Color(0xFFFF8C97),
        brightGreen: Color(0xFF5FE3B2),
        brightYellow: Color(0xFFFAD08A),
        brightBlue: Color(0xFF8FB4FF),
        brightMagenta: Color(0xFFCDB4FF),
        brightCyan: Color(0xFF7DE4EC),
        brightWhite: Color(0xFFF4F7FF),
        searchHitBackground: Color(0x55F5B963),
        searchHitBackgroundCurrent: Color(0xBBF5B963),
        searchHitForeground: Color(0xFF06070B),
      ),
    ),
    SolunarTerminalThemePreset(
      id: solarId,
      label: 'Solunar Solar',
      isDark: false,
      surfaceColor: const Color(0xFFF9FAFD),
      chromeColor: const Color(0xFFF1F4FA),
      borderColor: const Color(0x265465F0),
      textColor: const Color(0xFF111827),
      mutedColor: const Color(0xFF64708A),
      accentColor: const Color(0xFF5465F0),
      theme: const TerminalTheme(
        cursor: Color(0x805465F0),
        selection: Color(0x2B5465F0),
        foreground: Color(0xFF111827),
        background: Color(0xFFF9FAFD),
        black: Color(0xFF283044),
        red: Color(0xFFD63B52),
        green: Color(0xFF0E9F6E),
        yellow: Color(0xFFB7791F),
        blue: Color(0xFF3457D5),
        magenta: Color(0xFF7E49D8),
        cyan: Color(0xFF0E8A9E),
        white: Color(0xFFDCE2EE),
        brightBlack: Color(0xFF64708A),
        brightRed: Color(0xFFE54D63),
        brightGreen: Color(0xFF16B37E),
        brightYellow: Color(0xFFC98A2B),
        brightBlue: Color(0xFF4F6EF7),
        brightMagenta: Color(0xFF9362E6),
        brightCyan: Color(0xFF18A1B7),
        brightWhite: Color(0xFF111726),
        searchHitBackground: Color(0x55F5B963),
        searchHitBackgroundCurrent: Color(0xCCF5B963),
        searchHitForeground: Color(0xFF111827),
      ),
    ),
  ];

  static SolunarTerminalThemePreset byId(String id) {
    for (final p in presets) {
      if (p.id == id) return p;
    }
    return presets.first;
  }
}
