import 'dart:async';
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/theme/solunar_theme.dart';

/// Semantic tone for status pills and inline banners.
enum SolunarStatusTone {
  ok,
  warn,
  err,
  info,
  muted,
}

/// Visual variant for [SolunarButton].
enum SolunarButtonVariant {
  primary,
  secondary,
  tonal,
  ok,
  danger,
}

/// Flat borderless Palotch-style surface card (`radiusLg` = 18, or `radiusMd` = 14 when [compact]).
class SolunarCard extends StatelessWidget {
  const SolunarCard({
    Key? key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.compact = false,
    this.color,
    this.borderRadius,
    this.border,
    this.width,
  }) : super(key: key);

  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool compact;
  final Color? color;
  final double? borderRadius;
  final BoxBorder? border;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    final radius = borderRadius ??
        (compact ? SolunarTheme.radiusMd : SolunarTheme.radiusLg);
    return Container(
      width: width,
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? c.surface,
        borderRadius: BorderRadius.circular(radius),
        border: border,
      ),
      child: child,
    );
  }
}

/// Horizontal 1px dashed divider matching `.s-dashed`.
class SolunarDashedDivider extends StatelessWidget {
  const SolunarDashedDivider({
    Key? key,
    this.color,
    this.height = 1,
    this.dashWidth = 4,
    this.dashGap = 4,
    this.verticalPadding = 0,
  }) : super(key: key);

  final Color? color;
  final double height;
  final double dashWidth;
  final double dashGap;
  final double verticalPadding;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: verticalPadding),
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(
          painter: _DashedLinePainter(
            color: color ?? c.border,
            strokeWidth: height,
            dashWidth: dashWidth,
            dashGap: dashGap,
          ),
        ),
      ),
    );
  }
}

class _DashedLinePainter extends CustomPainter {
  const _DashedLinePainter({
    required this.color,
    required this.strokeWidth,
    required this.dashWidth,
    required this.dashGap,
  });

  final Color color;
  final double strokeWidth;
  final double dashWidth;
  final double dashGap;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth;
    final y = size.height / 2;
    double x = 0;
    while (x < size.width) {
      final endX = (x + dashWidth).clamp(0.0, size.width);
      canvas.drawLine(Offset(x, y), Offset(endX, y), paint);
      x += dashWidth + dashGap;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedLinePainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.dashWidth != dashWidth ||
        oldDelegate.dashGap != dashGap;
  }
}

/// Pill-shaped button with Palotch variants and subtle hover/press transitions.
class SolunarButton extends StatefulWidget {
  const SolunarButton({
    Key? key,
    required this.label,
    required this.onPressed,
    this.variant = SolunarButtonVariant.primary,
    this.icon,
    this.trailingIcon,
    this.height = 36,
    this.padding,
    this.fontSize = 13,
    this.expand = false,
    this.tooltip,
  }) : super(key: key);

  final String label;
  final VoidCallback? onPressed;
  final SolunarButtonVariant variant;
  final IconData? icon;
  final IconData? trailingIcon;
  final double height;
  final EdgeInsetsGeometry? padding;
  final double fontSize;
  final bool expand;
  final String? tooltip;

  @override
  State<SolunarButton> createState() => _SolunarButtonState();
}

class _SolunarButtonState extends State<SolunarButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    final enabled = widget.onPressed != null;

    Color bg;
    Color fg;
    Border? border;
    FontWeight weight;

    if (!enabled) {
      bg = c.surface2;
      fg = c.muted;
      border = null;
      weight = FontWeight.w600;
    } else {
      switch (widget.variant) {
        case SolunarButtonVariant.primary:
          bg = _hovered ? c.primaryHover : c.primary;
          fg = c.onPrimary;
          border = null;
          weight = FontWeight.w700;
          break;
        case SolunarButtonVariant.secondary:
          bg = _hovered ? c.surface2 : c.surface;
          fg = c.text;
          border = Border.all(color: c.borderStrong, width: 1);
          weight = FontWeight.w600;
          break;
        case SolunarButtonVariant.tonal:
          bg = _hovered ? c.primarySoft.withOpacity(0.85) : c.primarySoft;
          fg = c.onPrimarySoft;
          border = null;
          weight = FontWeight.w600;
          break;
        case SolunarButtonVariant.ok:
          bg = _hovered ? c.okSolid.withOpacity(0.9) : c.okSolid;
          fg = c.onOkSolid;
          border = null;
          weight = FontWeight.w700;
          break;
        case SolunarButtonVariant.danger:
          bg = _hovered ? c.err.withOpacity(0.88) : c.err;
          fg = c.onPrimary;
          border = null;
          weight = FontWeight.w700;
          break;
      }
    }

    final defaultPadding = EdgeInsets.symmetric(
      horizontal: widget.height <= 30 ? 12 : 16,
    );

    Widget content = AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      height: widget.height,
      width: widget.expand ? double.infinity : null,
      padding: widget.padding ?? defaultPadding,
      transform: Matrix4.translationValues(0, _pressed && enabled ? 1.0 : 0.0, 0),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusPill),
        border: border,
      ),
      child: Row(
        mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (widget.icon != null) ...[
            Icon(widget.icon, size: widget.fontSize + 2, color: fg),
            if (widget.label.isNotEmpty) const SizedBox(width: 6),
          ],
          if (widget.label.isNotEmpty)
            Flexible(
              child: Text(
                widget.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: fg,
                  fontSize: widget.fontSize,
                  fontWeight: weight,
                  height: 1.1,
                ),
              ),
            ),
          if (widget.trailingIcon != null) ...[
            if (widget.label.isNotEmpty) const SizedBox(width: 6),
            Icon(widget.trailingIcon, size: widget.fontSize + 2, color: fg),
          ],
        ],
      ),
    );

    content = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
        onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
        onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
        onTap: widget.onPressed,
        child: content,
      ),
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      return Tooltip(message: widget.tooltip!, child: content);
    }
    return content;
  }
}

/// Palotch 38×22 pill switch with spring-like knob animation.
class SolunarSwitch extends StatelessWidget {
  const SolunarSwitch({
    Key? key,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  }) : super(key: key);

  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    final interactive = enabled && onChanged != null;

    return MouseRegion(
      cursor: interactive ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: interactive ? () => onChanged!(!value) : null,
        child: Opacity(
          opacity: interactive ? 1.0 : 0.5,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOut,
            width: 38,
            height: 22,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: value ? c.switchOn : c.switchOff,
              borderRadius: BorderRadius.circular(SolunarTheme.radiusPill),
            ),
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutBack,
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.25),
                      blurRadius: 2,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Palotch code-card displaying a local device ID in 3 raised digit tiles
/// with a full-width copy button that turns green (`已复制 ✓`) on copy.
class SolunarCodeCard extends StatefulWidget {
  const SolunarCodeCard({
    Key? key,
    required this.deviceId,
    this.title = '本机设备码',
    this.subtitle = '可发给对方连接',
    this.copyLabel = '复制本机 ID',
    this.copiedLabel = '已复制 ✓',
    this.copyText,
    this.onCopied,
  }) : super(key: key);

  final String deviceId;
  final String title;
  final String subtitle;
  final String copyLabel;
  final String copiedLabel;

  /// Optional override for the exact string copied to clipboard.
  /// Defaults to [deviceId] stripped of whitespace.
  final String? copyText;

  /// Optional callback fired after the ID is copied.
  final VoidCallback? onCopied;

  @override
  State<SolunarCodeCard> createState() => _SolunarCodeCardState();
}

class _SolunarCodeCardState extends State<SolunarCodeCard> {
  bool _copied = false;
  Timer? _resetTimer;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  List<String> _splitGroups(String raw) {
    final clean = raw.replaceAll(RegExp(r'\s+'), '');
    if (clean.isEmpty || clean == '-') {
      return const ['---', '---', '---'];
    }
    if (clean.length <= 3) {
      return [clean, '---', '---'];
    }
    if (clean.length <= 6) {
      return [clean.substring(0, 3), clean.substring(3), '---'];
    }
    if (clean.length == 9) {
      return [
        clean.substring(0, 3),
        clean.substring(3, 6),
        clean.substring(6, 9),
      ];
    }
    final part = (clean.length / 3).floor();
    return [
      clean.substring(0, part),
      clean.substring(part, part * 2),
      clean.substring(part * 2),
    ];
  }

  Future<void> _handleCopy() async {
    final textToCopy =
        (widget.copyText ?? widget.deviceId).replaceAll(RegExp(r'\s+'), '');
    if (textToCopy.isEmpty || textToCopy == '-') return;

    await Clipboard.setData(ClipboardData(text: textToCopy));
    widget.onCopied?.call();

    _resetTimer?.cancel();
    if (!mounted) return;
    setState(() => _copied = true);
    _resetTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) {
        setState(() => _copied = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    final groups = _splitGroups(widget.deviceId);
    final hasId = widget.deviceId.replaceAll(RegExp(r'\s+'), '').isNotEmpty &&
        widget.deviceId.trim() != '-';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusLg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                widget.title,
                style: TextStyle(
                  color: c.codeFg.withOpacity(0.9),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                widget.subtitle,
                style: TextStyle(
                  color: c.codeFg.withOpacity(0.75),
                  fontSize: 12,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              for (int i = 0; i < groups.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                Expanded(child: _CodeTile(text: groups[i])),
              ],
            ],
          ),
          const SizedBox(height: 12),
          SolunarButton(
            label: _copied ? widget.copiedLabel : widget.copyLabel,
            icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
            variant: _copied
                ? SolunarButtonVariant.ok
                : SolunarButtonVariant.primary,
            height: 36,
            fontSize: 12,
            expand: true,
            onPressed: hasId ? _handleCopy : null,
          ),
        ],
      ),
    );
  }
}

class _CodeTile extends StatelessWidget {
  const _CodeTile({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    return Container(
      height: 48,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: c.tileBg,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(SolunarTheme.radiusTileTop),
          bottom: Radius.circular(SolunarTheme.radiusTileBottom),
        ),
        border: Border(
          bottom: BorderSide(color: c.seatOff, width: 3),
        ),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Text(
            text,
            style: TextStyle(
              color: c.codeFg,
              fontSize: 20,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.2,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}

/// Ready / connection status pill with optional animated pulsing indicator dot.
class SolunarStatusPill extends StatefulWidget {
  const SolunarStatusPill({
    Key? key,
    required this.label,
    this.tone = SolunarStatusTone.ok,
    this.showDot = true,
    this.pulsing = true,
    this.onTap,
    this.tooltip,
  }) : super(key: key);

  final String label;
  final SolunarStatusTone tone;
  final bool showDot;
  final bool pulsing;
  final VoidCallback? onTap;
  final String? tooltip;

  @override
  State<SolunarStatusPill> createState() => _SolunarStatusPillState();
}

class _SolunarStatusPillState extends State<SolunarStatusPill>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
    if (widget.pulsing && widget.showDot) {
      _controller.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant SolunarStatusPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    final shouldPulse = widget.pulsing && widget.showDot;
    if (shouldPulse && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!shouldPulse && _controller.isAnimating) {
      _controller.stop();
      _controller.reset();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    final Color bg;
    final Color fg;
    final Color dotColor;

    switch (widget.tone) {
      case SolunarStatusTone.ok:
        bg = c.okBg;
        fg = c.okFg;
        dotColor = c.ok;
        break;
      case SolunarStatusTone.warn:
        bg = c.warnBg;
        fg = c.warnFg;
        dotColor = c.warn;
        break;
      case SolunarStatusTone.err:
        bg = c.errBg;
        fg = c.errFg;
        dotColor = c.err;
        break;
      case SolunarStatusTone.info:
        bg = c.infoBg;
        fg = c.infoFg;
        dotColor = c.info;
        break;
      case SolunarStatusTone.muted:
        bg = c.surface2;
        fg = c.muted;
        dotColor = c.muted;
        break;
    }

    Widget pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.showDot) ...[
            AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                final t = _controller.value;
                final spread = widget.pulsing ? (t * 6.0).clamp(0.0, 6.0) : 0.0;
                final alpha =
                    widget.pulsing ? ((1.0 - t) * 0.45).clamp(0.0, 0.45) : 0.0;
                return Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                    boxShadow: widget.pulsing
                        ? [
                            BoxShadow(
                              color: dotColor.withOpacity(alpha),
                              spreadRadius: spread,
                              blurRadius: 0,
                            ),
                          ]
                        : null,
                  ),
                );
              },
            ),
            const SizedBox(width: 6),
          ],
          Text(
            widget.label,
            style: TextStyle(
              color: fg,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              height: 1.2,
            ),
          ),
        ],
      ),
    );

    if (widget.onTap != null) {
      pill = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(onTap: widget.onTap, child: pill),
      );
    }
    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      pill = Tooltip(message: widget.tooltip!, child: pill);
    }
    return pill;
  }
}

/// Golden pro / recommended / net-kernel badge (`s-badge-pro`).
class SolunarProBadge extends StatelessWidget {
  const SolunarProBadge({
    Key? key,
    required this.label,
    this.icon,
    this.onTap,
    this.tooltip,
    this.padding = const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
  }) : super(key: key);

  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    Widget badge = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: c.proBg,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusPill),
        border: Border.all(color: c.proBorder, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: c.proIcon),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(
              color: c.proFg,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              height: 1.2,
            ),
          ),
        ],
      ),
    );

    if (onTap != null) {
      badge = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(onTap: onTap, child: badge),
      );
    }
    if (tooltip != null && tooltip!.isNotEmpty) {
      badge = Tooltip(message: tooltip!, child: badge);
    }
    return badge;
  }
}

/// Soft rounded-14 inline info/notice box (`s-badge-info`).
class SolunarInfoBanner extends StatelessWidget {
  const SolunarInfoBanner({
    Key? key,
    this.text,
    this.child,
    this.tone = SolunarStatusTone.info,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
  })  : assert(text != null || child != null,
            'Provide either text or child to SolunarInfoBanner'),
        super(key: key);

  final String? text;
  final Widget? child;
  final SolunarStatusTone tone;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    final Color bg;
    final Color fg;

    switch (tone) {
      case SolunarStatusTone.ok:
        bg = c.okBg;
        fg = c.okFg;
        break;
      case SolunarStatusTone.warn:
        bg = c.warnBg;
        fg = c.warnFg;
        break;
      case SolunarStatusTone.err:
        bg = c.errBg;
        fg = c.errFg;
        break;
      case SolunarStatusTone.info:
        bg = c.infoBg;
        fg = c.infoFg;
        break;
      case SolunarStatusTone.muted:
        bg = c.surface2;
        fg = c.muted;
        break;
    }

    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusMd),
      ),
      child: child ??
          Text(
            text!,
            style: TextStyle(
              color: fg,
              fontSize: 12,
              height: 1.45,
            ),
          ),
    );
  }
}

/// Styled input field matching `.s-input` (`fieldBg`, `borderStrong`, `accent` focus ring, radius 10).
class SolunarTextField extends StatelessWidget {
  const SolunarTextField({
    Key? key,
    this.controller,
    this.focusNode,
    this.hintText,
    this.onChanged,
    this.onSubmitted,
    this.monospace = false,
    this.height = 40,
    this.fontSize = 14,
    this.readOnly = false,
    this.obscureText = false,
    this.prefixIcon,
    this.suffixIcon,
    this.inputFormatters,
    this.textInputAction,
    this.keyboardType,
    this.selectAllOnFocus,
  }) : super(key: key);

  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? hintText;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool monospace;
  final double height;
  final double fontSize;
  final bool readOnly;
  final bool obscureText;
  final Widget? prefixIcon;
  final Widget? suffixIcon;
  final List<TextInputFormatter>? inputFormatters;
  final TextInputAction? textInputAction;
  final TextInputType? keyboardType;

  /// Accepted for Flutter 3.44+ compatibility when CI source patches inject
  /// `selectAllOnFocus` on desktop text fields (omitted from `TextField` to
  /// remain compatible with Flutter 3.24.5).
  final bool? selectAllOnFocus;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    return SizedBox(
      height: height,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
        readOnly: readOnly,
        obscureText: obscureText,
        inputFormatters: inputFormatters,
        textInputAction: textInputAction,
        keyboardType: keyboardType,
        selectAllOnFocus: selectAllOnFocus,
        style: TextStyle(
          color: c.text,
          fontSize: fontSize,
          fontFamily: monospace ? 'monospace' : null,
          letterSpacing: monospace ? 0.6 : null,
        ),
        cursorColor: c.accent,
        decoration: InputDecoration(
          hintText: hintText,
          hintStyle: TextStyle(
            color: c.placeholder,
            fontSize: fontSize,
            fontFamily: monospace ? 'monospace' : null,
          ),
          filled: true,
          fillColor: c.fieldBg,
          isDense: true,
          prefixIcon: prefixIcon,
          suffixIcon: suffixIcon,
          contentPadding: EdgeInsets.symmetric(
            horizontal: 14,
            vertical: ((height - fontSize * 1.3) / 2).clamp(6.0, 14.0),
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(SolunarTheme.radiusSm),
            borderSide: BorderSide(color: c.borderStrong, width: 1),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(SolunarTheme.radiusSm),
            borderSide: BorderSide(color: c.borderStrong, width: 1),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(SolunarTheme.radiusSm),
            borderSide: BorderSide(color: c.accent, width: 2),
          ),
        ),
      ),
    );
  }
}

/// Collapsible flat card matching Palotch `details.adv` section.
class SolunarCollapsibleSection extends StatefulWidget {
  const SolunarCollapsibleSection({
    Key? key,
    required this.title,
    required this.child,
    this.subtitle,
    this.initiallyExpanded = false,
    this.expandLabel = '展开 ▾',
    this.collapseLabel = '收起 ▴',
    this.onExpansionChanged,
    this.contentPadding = const EdgeInsets.fromLTRB(20, 12, 20, 20),
  }) : super(key: key);

  final String title;
  final String? subtitle;
  final Widget child;
  final bool initiallyExpanded;
  final String expandLabel;
  final String collapseLabel;
  final ValueChanged<bool>? onExpansionChanged;
  final EdgeInsetsGeometry contentPadding;

  @override
  State<SolunarCollapsibleSection> createState() =>
      _SolunarCollapsibleSectionState();
}

class _SolunarCollapsibleSectionState extends State<SolunarCollapsibleSection> {
  late bool _expanded;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  void _toggle() {
    setState(() => _expanded = !_expanded);
    widget.onExpansionChanged?.call(_expanded);
  }

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(SolunarTheme.radiusLg),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggle,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                color: _hovered ? c.surface2.withOpacity(0.45) : c.surface,
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            style: TextStyle(
                              color: c.text,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (widget.subtitle != null &&
                              widget.subtitle!.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              widget.subtitle!,
                              style: TextStyle(
                                color: c.muted,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      _expanded ? widget.collapseLabel : widget.expandLabel,
                      style: TextStyle(
                        color: c.link,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedCrossFade(
            duration: const Duration(milliseconds: 180),
            sizeCurve: Curves.easeOutCubic,
            crossFadeState: _expanded
                ? CrossFadeState.showSecond
                : CrossFadeState.showFirst,
            firstChild: const SizedBox.shrink(),
            secondChild: Container(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: 1),
                ),
              ),
              padding: widget.contentPadding,
              child: widget.child,
            ),
          ),
        ],
      ),
    );
  }
}

/// SolunarDesk crescent-moon + sun-dot brand mark with optional title.
class SolunarBrandMark extends StatelessWidget {
  const SolunarBrandMark({
    Key? key,
    this.size = 24,
    this.showTitle = true,
    this.title = 'SolunarDesk',
  }) : super(key: key);

  final double size;
  final bool showTitle;
  final String title;

  @override
  Widget build(BuildContext context) {
    final c = SolunarColors.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: c.primary,
            borderRadius: BorderRadius.circular(size * 0.33),
          ),
          child: CustomPaint(
            painter: _SolunarLogoPainter(color: c.onPrimary),
          ),
        ),
        if (showTitle) ...[
          const SizedBox(width: 8),
          Text(
            title,
            style: TextStyle(
              color: c.text,
              fontSize: 14,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.2,
            ),
          ),
        ],
      ],
    );
  }
}

class _SolunarLogoPainter extends CustomPainter {
  const _SolunarLogoPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 24.0;
    final strokePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2 * scale
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // Crescent moon arc matching mockup SVG (viewBox 0 0 24 24).
    final path = Path()
      ..moveTo(19.0 * scale, 13.0 * scale)
      ..arcToPoint(
        Offset(11.0 * scale, 5.0 * scale),
        radius: Radius.circular(7.2 * scale),
        largeArc: true,
        clockwise: true,
      )
      ..arcToPoint(
        Offset(19.0 * scale, 13.0 * scale),
        radius: Radius.circular(5.6 * scale),
        largeArc: false,
        clockwise: false,
      );
    canvas.drawPath(path, strokePaint);

    // Sun dot at upper-right.
    final dotPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    canvas.drawCircle(Offset(17.5 * scale, 6.5 * scale), 2.0 * scale, dotPaint);
  }

  @override
  bool shouldRepaint(covariant _SolunarLogoPainter oldDelegate) {
    return oldDelegate.color != color;
  }
}
