import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../theme/solunar_theme.dart';

/// 36x20px silky animated toggle switch matching SolunarDesk design tokens
class SolunarSwitch extends StatelessWidget {
  const SolunarSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.activeColor,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final Color? activeColor;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final onColor = activeColor ?? c.accentPrimary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => onChanged(!value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          width: 36,
          height: 20,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(99),
            color: value ? onColor : c.bgInput,
            border: Border.all(
              color: value ? onColor : c.borderDefault,
              width: 1,
            ),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: value ? Colors.white : c.textSecondary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum SolunarButtonVariant { primary, secondary, ghost, danger }

class SolunarButton extends StatefulWidget {
  const SolunarButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.variant = SolunarButtonVariant.secondary,
    this.small = false,
    this.unimplemented = false,
    this.unimplementedLabel = '未生效',
  });

  final String label;
  final VoidCallback onPressed;
  final IconData? icon;
  final SolunarButtonVariant variant;
  final bool small;

  /// When true, renders a subtle "未生效" pill on the button so placeholder
  /// controls stay visible during incremental backend migration.
  final bool unimplemented;
  final String unimplementedLabel;

  @override
  State<SolunarButton> createState() => _SolunarButtonState();
}

class _SolunarButtonState extends State<SolunarButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final height = widget.small ? 32.0 : 36.0;
    final hPad = widget.small ? 12.0 : 15.0;

    BoxDecoration deco;
    Color fg;

    switch (widget.variant) {
      case SolunarButtonVariant.primary:
        fg = Colors.white;
        deco = BoxDecoration(
          gradient: c.primaryBtnGradient,
          borderRadius: BorderRadius.circular(9),
          boxShadow: [
            BoxShadow(
              color: c.accentPrimary.withOpacity(_hovered ? 0.38 : 0.24),
              blurRadius: _hovered ? 18 : 12,
              offset: const Offset(0, 4),
            ),
          ],
        );
      case SolunarButtonVariant.secondary:
        fg = c.textPrimary;
        deco = BoxDecoration(
          color: _hovered ? c.bgSurfaceHover : c.bgSurface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: _hovered ? c.borderStrong : c.borderDefault,
          ),
        );
      case SolunarButtonVariant.ghost:
        fg = _hovered ? c.textPrimary : c.textSecondary;
        deco = BoxDecoration(
          color: _hovered ? c.bgSurface : c.bgSurface.withOpacity(0),
          borderRadius: BorderRadius.circular(8),
        );
      case SolunarButtonVariant.danger:
        fg = _hovered ? Colors.white : c.statusDanger;
        deco = BoxDecoration(
          color: _hovered ? c.statusDanger : c.statusDangerSoft,
          borderRadius: BorderRadius.circular(8),
        );
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onPressed,
        child: Opacity(
          opacity: widget.unimplemented ? 0.72 : 1.0,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: height,
            padding: EdgeInsets.symmetric(horizontal: hPad),
            decoration: deco,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (widget.icon != null) ...[
                  Icon(widget.icon, size: widget.small ? 14 : 15, color: fg),
                  const SizedBox(width: 6),
                ],
                Text(
                  st(widget.label),
                  style: TextStyle(
                    fontSize: widget.small ? 12 : 12.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
                if (widget.unimplemented) ...[
                  const SizedBox(width: 6),
                  SolunarUnimplementedTag(
                    label: widget.unimplementedLabel,
                    onPrimary: widget.variant == SolunarButtonVariant.primary,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact "未生效" tag for placeholder buttons, switches, or HUD items.
class SolunarUnimplementedTag extends StatelessWidget {
  const SolunarUnimplementedTag({
    super.key,
    this.label = '未生效',
    this.onPrimary = false,
  });

  final String label;
  final bool onPrimary;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: onPrimary
            ? Colors.black.withOpacity(0.25)
            : c.bgInput,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: onPrimary
              ? Colors.white.withOpacity(0.28)
              : c.borderDefault,
        ),
      ),
      child: Text(
        st(label),
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          color: onPrimary
              ? Colors.white.withOpacity(0.9)
              : c.textTertiary,
        ),
      ),
    );
  }
}

class SolunarIconButton extends StatefulWidget {
  const SolunarIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.size = 30,
    this.iconSize = 15,
    this.active = false,
  });

  final IconData icon;
  final VoidCallback onPressed;
  final String? tooltip;
  final double size;
  final double iconSize;
  final bool active;

  @override
  State<SolunarIconButton> createState() => _SolunarIconButtonState();
}

class _SolunarIconButtonState extends State<SolunarIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final child = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onPressed,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 130),
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: (widget.active || _hovered)
                ? c.bgSurfaceHover
                : c.bgSurfaceHover.withOpacity(0),
            borderRadius: BorderRadius.circular(7),
          ),
          child: Icon(
            widget.icon,
            size: widget.iconSize,
            color: (widget.active || _hovered) ? c.textPrimary : c.textSecondary,
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      return Tooltip(message: st(widget.tooltip!), child: child);
    }
    return child;
  }
}

class PillTag extends StatelessWidget {
  const PillTag({
    super.key,
    required this.label,
    this.online = false,
  });

  final String label;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: online ? c.statusOnlineSoft : c.accentPrimarySoft,
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        st(label),
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: online ? c.statusOnline : c.accentPrimary,
        ),
      ),
    );
  }
}

class SolunarSegment extends StatelessWidget {
  const SolunarSegment({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.compact = false,
  });

  final List<String> options;
  final String selected;
  final ValueChanged<String> onSelected;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      height: compact ? 30 : 34,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: options.map((opt) {
          final isSel = opt == selected;
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => onSelected(opt),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 11),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: isSel
                      ? c.bgSurfaceElevated
                      : c.bgSurfaceElevated.withOpacity(0),
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: isSel
                      ? [
                          BoxShadow(
                            color: Colors.black.withOpacity(c.isDark ? 0.25 : 0.08),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          )
                        ]
                      : null,
                ),
                child: Text(
                  st(opt),
                  style: TextStyle(
                    fontSize: compact ? 11 : 12,
                    fontWeight: isSel ? FontWeight.w600 : FontWeight.w500,
                    color: isSel ? c.textPrimary : c.textSecondary,
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}

class SolunarBrandMark extends StatelessWidget {
  const SolunarBrandMark({super.key, this.size = 22});

  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.27),
        boxShadow: [
          BoxShadow(
            color: c.accentPrimary.withOpacity(0.28),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.27),
        child: Image.asset(
          'assets/solunar_logo.png',
          width: size,
          height: size,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.high,
        ),
      ),
    );
  }
}
