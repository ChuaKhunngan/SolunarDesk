import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../theme/solunar_theme.dart';

/// Lightweight, zero-dependency Markdown renderer styled for SolunarDesk
/// (primarily used for GitHub Release notes in the in-app update dialog).
class SolunarMarkdownView extends StatefulWidget {
  const SolunarMarkdownView({
    super.key,
    required this.data,
    this.onOpenUrl,
  });

  final String data;
  final ValueChanged<String>? onOpenUrl;

  @override
  State<SolunarMarkdownView> createState() => _SolunarMarkdownViewState();
}

class _SolunarMarkdownViewState extends State<SolunarMarkdownView> {
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    _clearRecognizers();
    super.dispose();
  }

  void _clearRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  TapGestureRecognizer _createLinkRecognizer(String url) {
    final r = TapGestureRecognizer()
      ..onTap = () {
        widget.onOpenUrl?.call(url);
      };
    _recognizers.add(r);
    return r;
  }

  static final RegExp _headingRe = RegExp(r'^(#{1,6})\s+(.*)$');
  static final RegExp _hrRe = RegExp(r'^\s*([-*_])(?:\s*\1){2,}\s*$');
  static final RegExp _ulRe = RegExp(r'^(\s*)[-*+]\s+(.*)$');
  static final RegExp _olRe = RegExp(r'^(\s*)(\d+)\.\s+(.*)$');
  static final RegExp _quoteRe = RegExp(r'^\s*>\s?(.*)$');
  static final RegExp _tableSepRe =
      RegExp(r'^\s*\|?(?:\s*:?-{3,}:?\s*\|)+\s*:?-{3,}:?\s*\|?\s*$');

  // Inline tokens in priority order:
  // 1. Inline code: `...`
  // 2. Markdown link: [label](https://...)
  // 3. Bold + italic: ***...***
  // 4. Bold: **...** or __...__
  // 5. Strikethrough: ~~...~~
  // 6. Italic: *...* (non-space edges) or word-bounded _..._
  // 7. Bare http(s) URL
  static final RegExp _inlineRe = RegExp(
    r'`([^`\n]+)`'
    r'|\[([^\]]+)\]\((https?://[^\s)]+)\)'
    r'|\*\*\*([^\*\n]+)\*\*\*'
    r'|\*\*([^\*\n]+)\*\*'
    r'|(?<!\w)__([^_\n]+)__(?!\w)'
    r'|~~([^~\n]+)~~'
    r'|\*(?!\s)([^\*\n]+?)(?<!\s)\*'
    r'|(?<!\w)_(?!\s)([^_\n]+?)(?<!\s)_(?!\w)'
    r'|(https?://[^\s<>()]+)',
  );

  @override
  Widget build(BuildContext context) {
    _clearRecognizers();
    final c = context.solunar;
    final normalized = widget.data
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
    final lines = normalized.split('\n');
    final blocks = _parseBlocks(lines, c);

    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: blocks,
      ),
    );
  }

  List<Widget> _parseBlocks(List<String> lines, SolunarColors c) {
    final widgets = <Widget>[];
    int i = 0;

    void addBlock(Widget w, {double topSpacing = 8}) {
      if (widgets.isNotEmpty && topSpacing > 0) {
        widgets.add(SizedBox(height: topSpacing));
      }
      widgets.add(w);
    }

    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trim();

      if (trimmed.isEmpty) {
        i++;
        continue;
      }

      // Fenced code block
      if (trimmed.startsWith('```')) {
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++; // consume closing ```
        addBlock(_buildCodeBlock(codeLines.join('\n'), c));
        continue;
      }

      // Horizontal rule
      if (_hrRe.hasMatch(line)) {
        addBlock(Divider(height: 1, thickness: 1, color: c.borderSubtle),
            topSpacing: 10);
        i++;
        continue;
      }

      // Heading
      final headingMatch = _headingRe.firstMatch(trimmed);
      if (headingMatch != null) {
        final level = headingMatch.group(1)!.length;
        final text = headingMatch.group(2)!.trim();
        addBlock(
          _buildHeading(level, text, c),
          topSpacing: level <= 2 ? 12 : 9,
        );
        i++;
        continue;
      }

      // GFM Table (header row + separator row)
      if (line.contains('|') &&
          i + 1 < lines.length &&
          _tableSepRe.hasMatch(lines[i + 1])) {
        final headers = _splitTableRow(line);
        i += 2; // skip header & separator
        final rows = <List<String>>[];
        while (i < lines.length &&
            lines[i].trim().isNotEmpty &&
            lines[i].contains('|')) {
          rows.add(_splitTableRow(lines[i]));
          i++;
        }
        addBlock(_buildTable(headers, rows, c));
        continue;
      }

      // Blockquote
      if (_quoteRe.hasMatch(line)) {
        final quoteLines = <String>[];
        while (i < lines.length && _quoteRe.hasMatch(lines[i])) {
          quoteLines.add(_quoteRe.firstMatch(lines[i])!.group(1)!);
          i++;
        }
        addBlock(_buildBlockquote(quoteLines.join('\n'), c));
        continue;
      }

      // Unordered list
      if (_ulRe.hasMatch(line)) {
        final items = <Widget>[];
        while (i < lines.length && _ulRe.hasMatch(lines[i])) {
          final m = _ulRe.firstMatch(lines[i])!;
          final indent = (m.group(1)!.length ~/ 2).clamp(0, 3);
          final content = m.group(2)!.trim();
          items.add(_buildListItem(
            marker: indent == 0 ? '•' : '◦',
            content: content,
            indentLevel: indent,
            c: c,
          ));
          i++;
        }
        addBlock(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: items,
          ),
          topSpacing: 6,
        );
        continue;
      }

      // Ordered list
      if (_olRe.hasMatch(line)) {
        final items = <Widget>[];
        while (i < lines.length && _olRe.hasMatch(lines[i])) {
          final m = _olRe.firstMatch(lines[i])!;
          final indent = (m.group(1)!.length ~/ 2).clamp(0, 3);
          final numStr = m.group(2)!;
          final content = m.group(3)!.trim();
          items.add(_buildListItem(
            marker: '$numStr.',
            content: content,
            indentLevel: indent,
            c: c,
          ));
          i++;
        }
        addBlock(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: items,
          ),
          topSpacing: 6,
        );
        continue;
      }

      // Paragraph (accumulate consecutive plain text lines)
      final paraLines = <String>[];
      while (i < lines.length) {
        final cur = lines[i];
        final curTrim = cur.trim();
        if (curTrim.isEmpty ||
            curTrim.startsWith('```') ||
            _hrRe.hasMatch(cur) ||
            _headingRe.hasMatch(curTrim) ||
            _quoteRe.hasMatch(cur) ||
            _ulRe.hasMatch(cur) ||
            _olRe.hasMatch(cur) ||
            (cur.contains('|') &&
                i + 1 < lines.length &&
                _tableSepRe.hasMatch(lines[i + 1]))) {
          break;
        }
        paraLines.add(curTrim);
        i++;
      }
      if (paraLines.isNotEmpty) {
        addBlock(
          Text.rich(
            TextSpan(
              style: _bodyStyle(c),
              children: _parseInline(paraLines.join('\n'), _bodyStyle(c), c),
            ),
          ),
          topSpacing: 6,
        );
      }
    }

    return widgets;
  }

  TextStyle _bodyStyle(SolunarColors c) => TextStyle(
        fontSize: 12.2,
        height: 1.55,
        color: c.textSecondary,
      );

  Widget _buildHeading(int level, String text, SolunarColors c) {
    final fontSize = switch (level) {
      1 => 15.0,
      2 => 13.5,
      3 => 12.6,
      _ => 12.2,
    };
    final style = TextStyle(
      fontSize: fontSize,
      fontWeight: level <= 2 ? FontWeight.w700 : FontWeight.w600,
      height: 1.35,
      color: c.textPrimary,
    );
    final heading = Text.rich(
      TextSpan(style: style, children: _parseInline(text, style, c)),
    );
    if (level <= 2) {
      return Container(
        padding: const EdgeInsets.only(bottom: 5),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: c.borderSubtle)),
        ),
        child: heading,
      );
    }
    return heading;
  }

  Widget _buildListItem({
    required String marker,
    required String content,
    required int indentLevel,
    required SolunarColors c,
  }) {
    final style = _bodyStyle(c);
    return Padding(
      padding: EdgeInsets.only(left: indentLevel * 14.0, bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: marker.length > 1 ? 22 : 14,
            child: Text(
              marker,
              style: TextStyle(
                fontSize: 12.2,
                height: 1.55,
                fontWeight: FontWeight.w600,
                color: c.accentPrimary,
              ),
            ),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(
                style: style,
                children: _parseInline(content, style, c),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBlockquote(String text, SolunarColors c) {
    final style = _bodyStyle(c).copyWith(color: c.textTertiary);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: c.bgSurface.withOpacity(0.65),
        borderRadius: const BorderRadius.horizontal(right: Radius.circular(6)),
        border: Border(
          left: BorderSide(color: c.accentPrimary, width: 2.5),
        ),
      ),
      child: Text.rich(
        TextSpan(style: style, children: _parseInline(text, style, c)),
      ),
    );
  }

  Widget _buildCodeBlock(String code, SolunarColors c) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: c.borderSubtle),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Text(
          code,
          style: TextStyle(
            fontFamily: SolunarTheme.monoFont,
            fontFamilyFallback: SolunarTheme.monoFontFallback,
            fontSize: 11.5,
            height: 1.45,
            color: c.textPrimary,
          ),
        ),
      ),
    );
  }

  List<String> _splitTableRow(String line) {
    var trimmed = line.trim();
    if (trimmed.startsWith('|')) trimmed = trimmed.substring(1);
    if (trimmed.endsWith('|')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed.split('|').map((s) => s.trim()).toList();
  }

  Widget _buildTable(
    List<String> headers,
    List<List<String>> rows,
    SolunarColors c,
  ) {
    final colCount = headers.length;
    if (colCount == 0) return const SizedBox.shrink();
    final headerStyle = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      height: 1.4,
      color: c.textPrimary,
    );
    final cellStyle = TextStyle(
      fontSize: 11.5,
      height: 1.4,
      color: c.textSecondary,
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(7),
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: c.borderSubtle),
          borderRadius: BorderRadius.circular(7),
        ),
        child: Table(
          border: TableBorder.symmetric(
            inside: BorderSide(color: c.borderSubtle),
          ),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: [
            TableRow(
              decoration: BoxDecoration(color: c.bgSurface),
              children: [
                for (int col = 0; col < colCount; col++)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 6),
                    child: Text.rich(
                      TextSpan(
                        style: headerStyle,
                        children: _parseInline(headers[col], headerStyle, c),
                      ),
                    ),
                  ),
              ],
            ),
            for (final row in rows)
              TableRow(
                children: [
                  for (int col = 0; col < colCount; col++)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 6),
                      child: Text.rich(
                        TextSpan(
                          style: cellStyle,
                          children: _parseInline(
                            col < row.length ? row[col] : '',
                            cellStyle,
                            c,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  List<InlineSpan> _parseInline(
    String text,
    TextStyle baseStyle,
    SolunarColors c,
  ) {
    final spans = <InlineSpan>[];
    int lastEnd = 0;

    for (final m in _inlineRe.allMatches(text)) {
      if (m.start > lastEnd) {
        spans.add(TextSpan(text: text.substring(lastEnd, m.start)));
      }

      if (m.group(1) != null) {
        // Inline code
        spans.add(TextSpan(
          text: ' ${m.group(1)!} ',
          style: baseStyle.copyWith(
            fontFamily: SolunarTheme.monoFont,
            fontFamilyFallback: SolunarTheme.monoFontFallback,
            fontSize: (baseStyle.fontSize ?? 12.2) - 0.8,
            color: c.accentPrimary,
            backgroundColor: c.bgSurface,
          ),
        ));
      } else if (m.group(2) != null && m.group(3) != null) {
        // Markdown link [label](url)
        final label = m.group(2)!;
        final url = m.group(3)!;
        final linkStyle = baseStyle.copyWith(
          color: c.accentPrimary,
          decoration: TextDecoration.underline,
          decorationColor: c.accentPrimary.withOpacity(0.6),
        );
        spans.add(TextSpan(
          text: label,
          style: linkStyle,
          recognizer:
              widget.onOpenUrl != null ? _createLinkRecognizer(url) : null,
        ));
      } else if (m.group(4) != null) {
        // Bold + italic
        final nextStyle = baseStyle.copyWith(
          fontWeight: FontWeight.w700,
          fontStyle: FontStyle.italic,
          color: c.textPrimary,
        );
        spans.add(TextSpan(
          style: nextStyle,
          children: _parseInline(m.group(4)!, nextStyle, c),
        ));
      } else if (m.group(5) != null || m.group(6) != null) {
        // Bold
        final inner = m.group(5) ?? m.group(6)!;
        final nextStyle = baseStyle.copyWith(
          fontWeight: FontWeight.w600,
          color: c.textPrimary,
        );
        spans.add(TextSpan(
          style: nextStyle,
          children: _parseInline(inner, nextStyle, c),
        ));
      } else if (m.group(7) != null) {
        // Strikethrough
        final nextStyle = baseStyle.copyWith(
          decoration: TextDecoration.lineThrough,
          color: c.textTertiary,
        );
        spans.add(TextSpan(
          style: nextStyle,
          children: _parseInline(m.group(7)!, nextStyle, c),
        ));
      } else if (m.group(8) != null || m.group(9) != null) {
        // Italic
        final inner = m.group(8) ?? m.group(9)!;
        final nextStyle = baseStyle.copyWith(fontStyle: FontStyle.italic);
        spans.add(TextSpan(
          style: nextStyle,
          children: _parseInline(inner, nextStyle, c),
        ));
      } else if (m.group(10) != null) {
        // Bare URL
        final rawUrl = m.group(10)!;
        final cleanUrl = rawUrl.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
        final trailing = rawUrl.substring(cleanUrl.length);
        final linkStyle = baseStyle.copyWith(
          color: c.accentPrimary,
          decoration: TextDecoration.underline,
          decorationColor: c.accentPrimary.withOpacity(0.6),
        );
        spans.add(TextSpan(
          text: cleanUrl,
          style: linkStyle,
          recognizer:
              widget.onOpenUrl != null ? _createLinkRecognizer(cleanUrl) : null,
        ));
        if (trailing.isNotEmpty) {
          spans.add(TextSpan(text: trailing));
        }
      }

      lastEnd = m.end;
    }

    if (lastEnd < text.length) {
      spans.add(TextSpan(text: text.substring(lastEnd)));
    }
    return spans;
  }
}
