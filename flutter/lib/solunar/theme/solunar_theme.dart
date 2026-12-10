import 'dart:io' show Platform;
import 'package:flutter/material.dart';

/// SolunarDesk Design Tokens — Lunar (Dark) & Solar (Light)
class SolunarColors extends ThemeExtension<SolunarColors> {
  const SolunarColors({
    required this.isDark,
    required this.bgWindow,
    required this.bgSidebar,
    required this.bgSurface,
    required this.bgSurfaceHover,
    required this.bgSurfaceElevated,
    required this.bgInput,
    required this.bgGlass,
    required this.borderSubtle,
    required this.borderDefault,
    required this.borderStrong,
    required this.borderAccent,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.accentPrimary,
    required this.accentPrimarySoft,
    required this.accentSolar,
    required this.accentSolarSoft,
    required this.statusOnline,
    required this.statusOnlineSoft,
    required this.statusDanger,
    required this.statusDangerSoft,
    required this.statusOffline,
  });

  final bool isDark;
  final Color bgWindow;
  final Color bgSidebar;
  final Color bgSurface;
  final Color bgSurfaceHover;
  final Color bgSurfaceElevated;
  final Color bgInput;
  final Color bgGlass;

  final Color borderSubtle;
  final Color borderDefault;
  final Color borderStrong;
  final Color borderAccent;

  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;

  final Color accentPrimary;
  final Color accentPrimarySoft;
  final Color accentSolar;
  final Color accentSolarSoft;

  final Color statusOnline;
  final Color statusOnlineSoft;
  final Color statusDanger;
  final Color statusDangerSoft;
  final Color statusOffline;

  LinearGradient get brandGradient => const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF7C8CFF), Color(0xFFA47CFF), Color(0xFFF5B963)],
      );

  LinearGradient get primaryBtnGradient => LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: isDark
            ? const [Color(0xFF6B7CFF), Color(0xFF866DFF)]
            : const [Color(0xFF5465F0), Color(0xFF725EF2)],
      );

  static const lunar = SolunarColors(
    isDark: true,
    bgWindow: Color(0xFF0D1017),
    bgSidebar: Color(0xFF0A0C13),
    bgSurface: Color(0xFF131824),
    bgSurfaceHover: Color(0xFF192030),
    bgSurfaceElevated: Color(0xFF1C2335),
    bgInput: Color(0xFF0B0E16),
    bgGlass: Color(0xEB0C101A),
    borderSubtle: Color(0x0FFFFFFF),
    borderDefault: Color(0x1AFFFFFF),
    borderStrong: Color(0x29FFFFFF),
    borderAccent: Color(0x737C8CFF),
    textPrimary: Color(0xFFEEF1F8),
    textSecondary: Color(0xFF98A2B8),
    textTertiary: Color(0xFF616B82),
    accentPrimary: Color(0xFF7C8CFF),
    accentPrimarySoft: Color(0x247C8CFF),
    accentSolar: Color(0xFFF5B963),
    accentSolarSoft: Color(0x24F5B963),
    statusOnline: Color(0xFF34D399),
    statusOnlineSoft: Color(0x2434D399),
    statusDanger: Color(0xFFF87171),
    statusDangerSoft: Color(0x24F87171),
    statusOffline: Color(0xFF525C72),
  );

  static const solar = SolunarColors(
    isDark: false,
    bgWindow: Color(0xFFF7F8FB),
    bgSidebar: Color(0xFFEEF1F7),
    bgSurface: Color(0xFFFFFFFF),
    bgSurfaceHover: Color(0xFFF3F5FA),
    bgSurfaceElevated: Color(0xFFFFFFFF),
    bgInput: Color(0xFFF1F4F9),
    bgGlass: Color(0xF5FFFFFF),
    borderSubtle: Color(0x100F172A),
    borderDefault: Color(0x1A0F172A),
    borderStrong: Color(0x2E0F172A),
    borderAccent: Color(0x665465F0),
    textPrimary: Color(0xFF111827),
    textSecondary: Color(0xFF4B5568),
    textTertiary: Color(0xFF7C879C),
    accentPrimary: Color(0xFF5465F0),
    accentPrimarySoft: Color(0x1A5465F0),
    accentSolar: Color(0xFFD98A1C),
    accentSolarSoft: Color(0x1FD98A1C),
    statusOnline: Color(0xFF10B981),
    statusOnlineSoft: Color(0x1F10B981),
    statusDanger: Color(0xFFEF4444),
    statusDangerSoft: Color(0x1AEF4444),
    statusOffline: Color(0xFF9CA3AF),
  );

  @override
  SolunarColors copyWith({bool? isDark}) => this;

  @override
  SolunarColors lerp(ThemeExtension<SolunarColors>? other, double t) {
    if (other is! SolunarColors) return this;
    return t < 0.5 ? this : other;
  }
}

class SolunarTheme {
  static String get uiFont => Platform.isWindows
      ? 'Microsoft YaHei UI'
      : (Platform.isMacOS ? '.AppleSystemUIFont' : 'Noto Sans CJK SC');

  static List<String> get uiFontFallback => Platform.isWindows
      ? const [
          'Microsoft YaHei UI',
          'Microsoft YaHei',
          'Segoe UI',
          'Yu Gothic UI',
          'Malgun Gothic',
          'sans-serif',
        ]
      : Platform.isMacOS
          ? const [
              'PingFang SC',
              'PingFang TC',
              'Hiragino Sans',
              'Apple SD Gothic Neo',
              'Helvetica Neue',
            ]
          : const [
              'Noto Sans CJK SC',
              'Noto Sans CJK TC',
              'Noto Sans CJK JP',
              'Noto Sans CJK KR',
              'DejaVu Sans',
              'sans-serif',
            ];

  static String get monoFont => Platform.isWindows
      ? 'Consolas'
      : (Platform.isMacOS ? 'Menlo' : 'monospace');

  static List<String> get monoFontFallback => Platform.isWindows
      ? const ['Cascadia Mono', 'Consolas', 'Microsoft YaHei UI', 'monospace']
      : Platform.isMacOS
          ? const ['SF Mono', 'Menlo', 'PingFang SC', 'monospace']
          : const ['JetBrains Mono', 'DejaVu Sans Mono', 'Noto Sans CJK SC', 'monospace'];

  static ThemeData build(bool isDark) {
    final c = isDark ? SolunarColors.lunar : SolunarColors.solar;
    final fallback = uiFontFallback;
    return ThemeData(
      brightness: isDark ? Brightness.dark : Brightness.light,
      scaffoldBackgroundColor: c.bgWindow,
      canvasColor: c.bgSurface,
      colorScheme: ColorScheme(
        brightness: isDark ? Brightness.dark : Brightness.light,
        primary: c.accentPrimary,
        onPrimary: Colors.white,
        secondary: c.accentSolar,
        onSecondary: Colors.black,
        error: c.statusDanger,
        onError: Colors.white,
        surface: c.bgSurface,
        onSurface: c.textPrimary,
      ),
      fontFamily: uiFont,
      fontFamilyFallback: fallback,
      textTheme: TextTheme(
        bodyLarge: TextStyle(
          color: c.textPrimary,
          fontSize: 14,
          fontFamily: uiFont,
          fontFamilyFallback: fallback,
        ),
        bodyMedium: TextStyle(
          color: c.textPrimary,
          fontSize: 13.5,
          height: 1.45,
          fontFamily: uiFont,
          fontFamilyFallback: fallback,
        ),
        bodySmall: TextStyle(
          color: c.textSecondary,
          fontSize: 12,
          fontFamily: uiFont,
          fontFamilyFallback: fallback,
        ),
        labelLarge: TextStyle(
          color: c.textPrimary,
          fontFamily: uiFont,
          fontFamilyFallback: fallback,
        ),
        labelMedium: TextStyle(
          color: c.textSecondary,
          fontFamily: uiFont,
          fontFamilyFallback: fallback,
        ),
        titleMedium: TextStyle(
          color: c.textPrimary,
          fontFamily: uiFont,
          fontFamilyFallback: fallback,
        ),
      ),
      dividerColor: c.borderSubtle,
      extensions: [c],
    );
  }
}

extension SolunarThemeContext on BuildContext {
  SolunarColors get solunar =>
      Theme.of(this).extension<SolunarColors>() ?? SolunarColors.lunar;
}
