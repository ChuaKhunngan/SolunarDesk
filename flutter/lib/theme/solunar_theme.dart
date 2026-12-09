import 'package:flutter/material.dart';

/// SolunarDesk design system color tokens.
///
/// Mirrors the approved Light (soft purple) and Dark (obsidian-moonlight)
/// palettes from the SolunarDesk UI specification.
@immutable
class SolunarColors extends ThemeExtension<SolunarColors> {
  const SolunarColors({
    required this.bg,
    required this.surface,
    required this.surface2,
    required this.fieldBg,
    required this.text,
    required this.muted,
    required this.placeholder,
    required this.border,
    required this.borderStrong,
    required this.accent,
    required this.primary,
    required this.primaryHover,
    required this.onPrimary,
    required this.primarySoft,
    required this.onPrimarySoft,
    required this.link,
    required this.ok,
    required this.okBg,
    required this.okFg,
    required this.okSolid,
    required this.onOkSolid,
    required this.warn,
    required this.warnBg,
    required this.warnFg,
    required this.err,
    required this.errBg,
    required this.errFg,
    required this.info,
    required this.infoBg,
    required this.infoFg,
    required this.proBg,
    required this.proFg,
    required this.proBorder,
    required this.proIcon,
    required this.codeBg,
    required this.tileBg,
    required this.codeFg,
    required this.seatOff,
    required this.switchOff,
    required this.switchOn,
    required this.toastBg,
    required this.toastFg,
  });

  final Color bg;
  final Color surface;
  final Color surface2;
  final Color fieldBg;
  final Color text;
  final Color muted;
  final Color placeholder;
  final Color border;
  final Color borderStrong;
  final Color accent;
  final Color primary;
  final Color primaryHover;
  final Color onPrimary;
  final Color primarySoft;
  final Color onPrimarySoft;
  final Color link;
  final Color ok;
  final Color okBg;
  final Color okFg;
  final Color okSolid;
  final Color onOkSolid;
  final Color warn;
  final Color warnBg;
  final Color warnFg;
  final Color err;
  final Color errBg;
  final Color errFg;
  final Color info;
  final Color infoBg;
  final Color infoFg;
  final Color proBg;
  final Color proFg;
  final Color proBorder;
  final Color proIcon;
  final Color codeBg;
  final Color tileBg;
  final Color codeFg;
  final Color seatOff;
  final Color switchOff;
  final Color switchOn;
  final Color toastBg;
  final Color toastFg;

  /// Unified soft purple light palette.
  static const SolunarColors light = SolunarColors(
    bg: Color(0xFFF2EFF5),
    surface: Color(0xFFFCF9FE),
    surface2: Color(0xFFE7E2EE),
    fieldBg: Color(0xFFFFFFFF),
    text: Color(0xFF1A1822),
    muted: Color(0xFF494458),
    placeholder: Color(0xFF757086),
    border: Color(0xFFCDC7D8),
    borderStrong: Color(0xFF7A738C),
    accent: Color(0xFF7C5CFF),
    primary: Color(0xFF6346D9),
    primaryHover: Color(0xFF5338C2),
    onPrimary: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFE9E2FF),
    onPrimarySoft: Color(0xFF3B248F),
    link: Color(0xFF5B3FD1),
    ok: Color(0xFF006E1C),
    okBg: Color(0xFFD5E8CF),
    okFg: Color(0xFF005313),
    okSolid: Color(0xFF006E1C),
    onOkSolid: Color(0xFFFFFFFF),
    warn: Color(0xFF8B5000),
    warnBg: Color(0xFFFFDCBE),
    warnFg: Color(0xFF693C00),
    err: Color(0xFFBA1A1A),
    errBg: Color(0xFFFFDAD6),
    errFg: Color(0xFF93000A),
    info: Color(0xFF6346D9),
    infoBg: Color(0xFFF1ECFF),
    infoFg: Color(0xFF3B248F),
    proBg: Color(0xFFFFF2DD),
    proFg: Color(0xFF694F00),
    proBorder: Color(0xFF967200),
    proIcon: Color(0xFFA57E00),
    codeBg: Color(0xFFE9E2FF),
    tileBg: Color(0xFFFFFFFF),
    codeFg: Color(0xFF3B248F),
    seatOff: Color(0xFFCFC6E6),
    switchOff: Color(0xFF7A738C),
    switchOn: Color(0xFF7C5CFF),
    toastBg: Color(0xFF292636),
    toastFg: Color(0xFFF2EEFF),
  );

  /// Deep obsidian-moonlight dark palette.
  static const SolunarColors dark = SolunarColors(
    bg: Color(0xFF0F0E13),
    surface: Color(0xFF1A1822),
    surface2: Color(0xFF252230),
    fieldBg: Color(0xFF121018),
    text: Color(0xFFF2F0FA),
    muted: Color(0xFFA9A4BC),
    placeholder: Color(0xFF746F88),
    border: Color(0xFF332F42),
    borderStrong: Color(0xFF5D5775),
    accent: Color(0xFF8E75FF),
    primary: Color(0xFF7B5FF0),
    primaryHover: Color(0xFF8C73F5),
    onPrimary: Color(0xFFFFFFFF),
    primarySoft: Color(0xFF272042),
    onPrimarySoft: Color(0xFFDCD4FF),
    link: Color(0xFFA996FF),
    ok: Color(0xFF5FD378),
    okBg: Color(0xFF1B3123),
    okFg: Color(0xFF8BE89E),
    okSolid: Color(0xFF2E8B46),
    onOkSolid: Color(0xFFFFFFFF),
    warn: Color(0xFFF2B26B),
    warnBg: Color(0xFF36281A),
    warnFg: Color(0xFFFFD6A6),
    err: Color(0xFFFF8E88),
    errBg: Color(0xFF3B1B1D),
    errFg: Color(0xFFFFC7C4),
    info: Color(0xFFA996FF),
    infoBg: Color(0xFF201B36),
    infoFg: Color(0xFFD8CEFF),
    proBg: Color(0xFF2B2415),
    proFg: Color(0xFFF5CE78),
    proBorder: Color(0xFF8C6D24),
    proIcon: Color(0xFFE0B24B),
    codeBg: Color(0xFF241D3D),
    tileBg: Color(0xFF171422),
    codeFg: Color(0xFFE2DAFF),
    seatOff: Color(0xFF352E4D),
    switchOff: Color(0xFF554F6B),
    switchOn: Color(0xFF8E75FF),
    toastBg: Color(0xFF242130),
    toastFg: Color(0xFFF2F0FA),
  );

  /// Safe lookup from [BuildContext]. Falls back to [light] or [dark]
  /// according to [Theme.of(context).brightness] if the extension is absent.
  static SolunarColors of(BuildContext context) {
    final theme = Theme.of(context);
    final ext = theme.extension<SolunarColors>();
    if (ext != null) return ext;
    return theme.brightness == Brightness.dark ? dark : light;
  }

  @override
  SolunarColors copyWith({
    Color? bg,
    Color? surface,
    Color? surface2,
    Color? fieldBg,
    Color? text,
    Color? muted,
    Color? placeholder,
    Color? border,
    Color? borderStrong,
    Color? accent,
    Color? primary,
    Color? primaryHover,
    Color? onPrimary,
    Color? primarySoft,
    Color? onPrimarySoft,
    Color? link,
    Color? ok,
    Color? okBg,
    Color? okFg,
    Color? okSolid,
    Color? onOkSolid,
    Color? warn,
    Color? warnBg,
    Color? warnFg,
    Color? err,
    Color? errBg,
    Color? errFg,
    Color? info,
    Color? infoBg,
    Color? infoFg,
    Color? proBg,
    Color? proFg,
    Color? proBorder,
    Color? proIcon,
    Color? codeBg,
    Color? tileBg,
    Color? codeFg,
    Color? seatOff,
    Color? switchOff,
    Color? switchOn,
    Color? toastBg,
    Color? toastFg,
  }) {
    return SolunarColors(
      bg: bg ?? this.bg,
      surface: surface ?? this.surface,
      surface2: surface2 ?? this.surface2,
      fieldBg: fieldBg ?? this.fieldBg,
      text: text ?? this.text,
      muted: muted ?? this.muted,
      placeholder: placeholder ?? this.placeholder,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      accent: accent ?? this.accent,
      primary: primary ?? this.primary,
      primaryHover: primaryHover ?? this.primaryHover,
      onPrimary: onPrimary ?? this.onPrimary,
      primarySoft: primarySoft ?? this.primarySoft,
      onPrimarySoft: onPrimarySoft ?? this.onPrimarySoft,
      link: link ?? this.link,
      ok: ok ?? this.ok,
      okBg: okBg ?? this.okBg,
      okFg: okFg ?? this.okFg,
      okSolid: okSolid ?? this.okSolid,
      onOkSolid: onOkSolid ?? this.onOkSolid,
      warn: warn ?? this.warn,
      warnBg: warnBg ?? this.warnBg,
      warnFg: warnFg ?? this.warnFg,
      err: err ?? this.err,
      errBg: errBg ?? this.errBg,
      errFg: errFg ?? this.errFg,
      info: info ?? this.info,
      infoBg: infoBg ?? this.infoBg,
      infoFg: infoFg ?? this.infoFg,
      proBg: proBg ?? this.proBg,
      proFg: proFg ?? this.proFg,
      proBorder: proBorder ?? this.proBorder,
      proIcon: proIcon ?? this.proIcon,
      codeBg: codeBg ?? this.codeBg,
      tileBg: tileBg ?? this.tileBg,
      codeFg: codeFg ?? this.codeFg,
      seatOff: seatOff ?? this.seatOff,
      switchOff: switchOff ?? this.switchOff,
      switchOn: switchOn ?? this.switchOn,
      toastBg: toastBg ?? this.toastBg,
      toastFg: toastFg ?? this.toastFg,
    );
  }

  @override
  SolunarColors lerp(ThemeExtension<SolunarColors>? other, double t) {
    if (other is! SolunarColors) return this;
    return SolunarColors(
      bg: Color.lerp(bg, other.bg, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surface2: Color.lerp(surface2, other.surface2, t)!,
      fieldBg: Color.lerp(fieldBg, other.fieldBg, t)!,
      text: Color.lerp(text, other.text, t)!,
      muted: Color.lerp(muted, other.muted, t)!,
      placeholder: Color.lerp(placeholder, other.placeholder, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      primaryHover: Color.lerp(primaryHover, other.primaryHover, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      primarySoft: Color.lerp(primarySoft, other.primarySoft, t)!,
      onPrimarySoft: Color.lerp(onPrimarySoft, other.onPrimarySoft, t)!,
      link: Color.lerp(link, other.link, t)!,
      ok: Color.lerp(ok, other.ok, t)!,
      okBg: Color.lerp(okBg, other.okBg, t)!,
      okFg: Color.lerp(okFg, other.okFg, t)!,
      okSolid: Color.lerp(okSolid, other.okSolid, t)!,
      onOkSolid: Color.lerp(onOkSolid, other.onOkSolid, t)!,
      warn: Color.lerp(warn, other.warn, t)!,
      warnBg: Color.lerp(warnBg, other.warnBg, t)!,
      warnFg: Color.lerp(warnFg, other.warnFg, t)!,
      err: Color.lerp(err, other.err, t)!,
      errBg: Color.lerp(errBg, other.errBg, t)!,
      errFg: Color.lerp(errFg, other.errFg, t)!,
      info: Color.lerp(info, other.info, t)!,
      infoBg: Color.lerp(infoBg, other.infoBg, t)!,
      infoFg: Color.lerp(infoFg, other.infoFg, t)!,
      proBg: Color.lerp(proBg, other.proBg, t)!,
      proFg: Color.lerp(proFg, other.proFg, t)!,
      proBorder: Color.lerp(proBorder, other.proBorder, t)!,
      proIcon: Color.lerp(proIcon, other.proIcon, t)!,
      codeBg: Color.lerp(codeBg, other.codeBg, t)!,
      tileBg: Color.lerp(tileBg, other.tileBg, t)!,
      codeFg: Color.lerp(codeFg, other.codeFg, t)!,
      seatOff: Color.lerp(seatOff, other.seatOff, t)!,
      switchOff: Color.lerp(switchOff, other.switchOff, t)!,
      switchOn: Color.lerp(switchOn, other.switchOn, t)!,
      toastBg: Color.lerp(toastBg, other.toastBg, t)!,
      toastFg: Color.lerp(toastFg, other.toastFg, t)!,
    );
  }
}

/// SolunarDesk geometry constants and [ThemeData] builders.
class SolunarTheme {
  SolunarTheme._();

  // Palotch A-sofa-v2 border radii.
  static const double radiusSm = 10.0;
  static const double radiusMd = 14.0;
  static const double radiusLg = 18.0;
  static const double radiusPill = 999.0;
  static const double radiusTileTop = 12.0;
  static const double radiusTileBottom = 6.0;

  /// Builds a standalone light [ThemeData] configured with SolunarDesk tokens.
  static ThemeData lightTheme({
    Iterable<ThemeExtension<dynamic>>? extraExtensions,
  }) {
    return applyToTheme(
      ThemeData(useMaterial3: false, brightness: Brightness.light),
      isDark: false,
      extraExtensions: extraExtensions,
    );
  }

  /// Builds a standalone dark [ThemeData] configured with SolunarDesk tokens.
  static ThemeData darkTheme({
    Iterable<ThemeExtension<dynamic>>? extraExtensions,
  }) {
    return applyToTheme(
      ThemeData(useMaterial3: false, brightness: Brightness.dark),
      isDark: true,
      extraExtensions: extraExtensions,
    );
  }

  /// Applies SolunarDesk desktop styling onto an existing [base] [ThemeData],
  /// preserving any existing [ThemeExtension]s (such as `ColorThemeExtension`
  /// and `TabbarTheme`) while registering [SolunarColors].
  static ThemeData applyToTheme(
    ThemeData base, {
    required bool isDark,
    Iterable<ThemeExtension<dynamic>>? extraExtensions,
  }) {
    final c = isDark ? SolunarColors.dark : SolunarColors.light;

    final overrideTypes = <Object>{
      SolunarColors,
      if (extraExtensions != null)
        for (final ext in extraExtensions) ext.type,
    };
    Iterable<ThemeExtension<dynamic>> mergedExtensions = base.extensions.values
        .where((ext) => !overrideTypes.contains(ext.type))
        .followedBy(<SolunarColors>[c]);
    if (extraExtensions != null) {
      mergedExtensions = mergedExtensions.followedBy(extraExtensions);
    }

    final colorScheme = isDark
        ? ColorScheme.dark(
            primary: c.primary,
            onPrimary: c.onPrimary,
            secondary: c.accent,
            onSecondary: c.onPrimary,
            surface: c.surface,
            onSurface: c.text,
            error: c.err,
            onError: c.onPrimary,
          )
        : ColorScheme.light(
            primary: c.primary,
            onPrimary: c.onPrimary,
            secondary: c.accent,
            onSecondary: c.onPrimary,
            surface: c.surface,
            onSurface: c.text,
            error: c.err,
            onError: c.onPrimary,
          );

    return base.copyWith(
      brightness: isDark ? Brightness.dark : Brightness.light,
      scaffoldBackgroundColor: c.bg,
      canvasColor: c.surface,
      cardColor: c.surface,
      dialogBackgroundColor: c.surface,
      hoverColor: c.surface2,
      hintColor: c.placeholder,
      dividerColor: c.border,
      colorScheme: colorScheme,
      appBarTheme: base.appBarTheme.copyWith(
        backgroundColor: c.bg,
        foregroundColor: c.text,
        elevation: 0,
        shadowColor: Colors.transparent,
      ),
      dialogTheme: base.dialogTheme.copyWith(
        backgroundColor: c.surface,
        elevation: isDark ? 18 : 12,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusLg),
          side: BorderSide(color: c.border, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: c.fieldBg,
        isDense: true,
        hintStyle: TextStyle(color: c.placeholder, fontSize: 13),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusSm),
          borderSide: BorderSide(color: c.borderStrong, width: 1),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusSm),
          borderSide: BorderSide(color: c.borderStrong, width: 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusSm),
          borderSide: BorderSide(color: c.accent, width: 2),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusSm),
          borderSide: BorderSide(color: c.err, width: 1),
        ),
      ),
      textTheme: base.textTheme.copyWith(
        titleLarge: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w800,
          color: c.text,
        ),
        titleMedium: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w700,
          color: c.text,
        ),
        titleSmall: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: c.text,
        ),
        bodyMedium: TextStyle(
          fontSize: 13,
          color: c.text,
          height: 1.35,
        ),
        bodySmall: TextStyle(
          fontSize: 12,
          color: c.muted,
          height: 1.35,
        ),
        labelLarge: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: c.primary,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: c.primary,
          foregroundColor: c.onPrimary,
          disabledBackgroundColor: c.surface2,
          disabledForegroundColor: c.muted,
          elevation: 0,
          shadowColor: Colors.transparent,
          shape: const StadiumBorder(),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          backgroundColor: c.surface,
          foregroundColor: c.text,
          disabledForegroundColor: c.muted,
          side: BorderSide(color: c.borderStrong, width: 1),
          shape: const StadiumBorder(),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: c.link,
          splashFactory: NoSplash.splashFactory,
          shape: const StadiumBorder(),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: c.surface,
        elevation: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMd),
          side: BorderSide(color: c.border, width: 1),
        ),
      ),
      extensions: mergedExtensions,
    );
  }
}
