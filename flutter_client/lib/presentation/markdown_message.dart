import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

enum MarkdownBlockType {
  heading,
  paragraph,
  bullet,
  ordered,
  code,
  quote,
  divider,
}

class MarkdownBlock {
  const MarkdownBlock({
    required this.type,
    this.text = '',
    this.level = 1,
    this.language = '',
  });

  final MarkdownBlockType type;
  final String text;
  final int level;
  final String language;
}

final _headingPattern = RegExp(r'^ {0,3}(#{1,6})\s+(.*)$');
final _unorderedPattern = RegExp(r'^ {0,3}[-*+]\s+(.*)$');
final _orderedPattern = RegExp(r'^ {0,3}(\d{1,9})[.)]\s+(.*)$');
final _quotePattern = RegExp(r'^ {0,3}>\s?(.*)$');
final _fencePattern = RegExp(r'^ {0,3}(`{3,}|~{3,})\s*([\w+-]*)\s*$');
final _dividerPattern = RegExp(
  r'^ {0,3}(?:(?:\*\s*){3,}|(?:-\s*){3,}|(?:_\s*){3,})$',
);

/// A151：代码块角标语言。纯文本/未知语言统一显示 `text`，避免纯文本附件
/// 的代码块角标显示成中文「代码」而与 `json` 等具体语言不一致。
String _codeLanguageLabel(String language) {
  final normalized = language.trim().toLowerCase();
  if (normalized.isEmpty ||
      normalized == 'plaintext' ||
      normalized == 'plain' ||
      normalized == 'text') {
    return 'text';
  }
  return language;
}

/// Parses the block-level subset of Markdown used by chat replies.
///
/// The renderer intentionally stays small: headings, paragraphs, ordered and
/// unordered lists, fenced code, blockquotes and horizontal rules. Inline
/// emphasis is handled by [buildMarkdownSpans].
List<MarkdownBlock> parseMarkdownBlocks(String source) {
  final lines = source
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n');
  final blocks = <MarkdownBlock>[];
  var index = 0;
  while (index < lines.length) {
    final line = lines[index];
    if (line.trim().isEmpty) {
      index++;
      continue;
    }

    final fence = _fencePattern.firstMatch(line);
    if (fence != null) {
      final marker = fence.group(1)!;
      final language = fence.group(2) ?? '';
      index++;
      final code = <String>[];
      while (index < lines.length) {
        final closing = _fencePattern.firstMatch(lines[index]);
        if (closing != null &&
            closing.group(1)![0] == marker[0] &&
            closing.group(1)!.length >= marker.length) {
          index++;
          break;
        }
        code.add(lines[index]);
        index++;
      }
      blocks.add(
        MarkdownBlock(
          type: MarkdownBlockType.code,
          text: code.join('\n'),
          language: language,
        ),
      );
      continue;
    }

    final heading = _headingPattern.firstMatch(line);
    if (heading != null) {
      blocks.add(
        MarkdownBlock(
          type: MarkdownBlockType.heading,
          level: heading.group(1)!.length,
          text: _stripTrailingHashes(heading.group(2)!.trim()),
        ),
      );
      index++;
      continue;
    }

    if (_dividerPattern.hasMatch(line)) {
      blocks.add(const MarkdownBlock(type: MarkdownBlockType.divider));
      index++;
      continue;
    }

    final quote = _quotePattern.firstMatch(line);
    if (quote != null) {
      final quoteLines = <String>[];
      while (index < lines.length) {
        final next = _quotePattern.firstMatch(lines[index]);
        if (next == null) break;
        quoteLines.add(next.group(1)!.trim());
        index++;
      }
      blocks.add(
        MarkdownBlock(
          type: MarkdownBlockType.quote,
          text: quoteLines.join('\n'),
        ),
      );
      continue;
    }

    final unordered = _unorderedPattern.firstMatch(line);
    if (unordered != null) {
      final text = StringBuffer(unordered.group(1)!.trimRight());
      index++;
      while (index < lines.length &&
          lines[index].trim().isNotEmpty &&
          lines[index].startsWith('  ') &&
          !_startsBlock(lines[index])) {
        text.write('\n${lines[index].trim()}');
        index++;
      }
      blocks.add(
        MarkdownBlock(type: MarkdownBlockType.bullet, text: text.toString()),
      );
      continue;
    }

    final ordered = _orderedPattern.firstMatch(line);
    if (ordered != null) {
      final text = StringBuffer(ordered.group(2)!.trimRight());
      index++;
      while (index < lines.length &&
          lines[index].trim().isNotEmpty &&
          lines[index].startsWith('  ') &&
          !_startsBlock(lines[index])) {
        text.write('\n${lines[index].trim()}');
        index++;
      }
      blocks.add(
        MarkdownBlock(
          type: MarkdownBlockType.ordered,
          level: int.tryParse(ordered.group(1)!) ?? 1,
          text: text.toString(),
        ),
      );
      continue;
    }

    final paragraph = <String>[line.trim()];
    index++;
    while (index < lines.length) {
      final next = lines[index];
      if (next.trim().isEmpty || _startsBlock(next)) break;
      paragraph.add(next.trim());
      index++;
    }
    blocks.add(
      MarkdownBlock(
        type: MarkdownBlockType.paragraph,
        text: paragraph.join('\n'),
      ),
    );
  }
  return blocks;
}

bool _startsBlock(String line) =>
    _fencePattern.hasMatch(line) ||
    _headingPattern.hasMatch(line) ||
    _dividerPattern.hasMatch(line) ||
    _quotePattern.hasMatch(line) ||
    _unorderedPattern.hasMatch(line) ||
    _orderedPattern.hasMatch(line);

String _stripTrailingHashes(String value) =>
    value.replaceFirst(RegExp(r'\s+#+\s*$'), '').trim();

/// Converts the common LaTeX math commands into readable Unicode so model
/// replies such as `$12 \times 12 = 144$` do not show raw backslashes. The app
/// ships no typesetting engine and must stay offline, so this covers the
/// operations that actually appear in chat answers instead of full LaTeX.
String normalizeLatexMath(String source) {
  var text = source;
  // \frac{a}{b} -> (a)/(b); the nested-brace variants are rare in chat math.
  for (var guard = 0; guard < 20; guard++) {
    final next = text.replaceAllMapped(
      RegExp(r'\\[dt]?frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}'),
      (match) => '(${match[1]})/(${match[2]})',
    );
    if (next == text) break;
    text = next;
  }
  text = text.replaceAllMapped(
    RegExp(r'\\sqrt\s*\{([^{}]*)\}'),
    (match) => '√(${match[1]})',
  );
  const symbols = <String, String>{
    r'\times': '×',
    r'\cdot': '·',
    r'\div': '÷',
    r'\pm': '±',
    r'\mp': '∓',
    r'\leq': '≤',
    r'\le': '≤',
    r'\geq': '≥',
    r'\ge': '≥',
    r'\neq': '≠',
    r'\ne': '≠',
    r'\approx': '≈',
    r'\equiv': '≡',
    r'\infty': '∞',
    r'\sum': '∑',
    r'\prod': '∏',
    r'\int': '∫',
    r'\partial': '∂',
    r'\pi': 'π',
    r'\alpha': 'α',
    r'\beta': 'β',
    r'\gamma': 'γ',
    r'\delta': 'δ',
    r'\theta': 'θ',
    r'\lambda': 'λ',
    r'\mu': 'μ',
    r'\sigma': 'σ',
    r'\omega': 'ω',
    r'\to': '→',
    r'\rightarrow': '→',
    r'\leftarrow': '←',
    r'\Rightarrow': '⇒',
    r'\left': '',
    r'\right': '',
    r'\%': '%',
  };
  // Longest command first so `\le` never eats the start of `\leq`.
  final commands = symbols.keys.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final command in commands) {
    text = text.replaceAll(command, symbols[command]!);
  }
  text = text.replaceAllMapped(
    RegExp(r'\^\{([^{}]*)\}'),
    (match) => _superscript(match[1]!),
  );
  text = text.replaceAllMapped(
    RegExp(r'\^(\-?\d+)'),
    (match) => _superscript(match[1]!),
  );
  text = text.replaceAllMapped(
    RegExp(r'_\{([^{}]*)\}'),
    (match) => _subscript(match[1]!),
  );
  text = text.replaceAllMapped(
    RegExp(r'_(\-?\d+)'),
    (match) => _subscript(match[1]!),
  );
  // Drop the remaining spacing/formatting commands that have no visual value
  // in plain text, then collapse the leftover braces around simple groups.
  text = text.replaceAll(
    RegExp(r'\\(?:text|mathrm|mathbf|mathit|operatorname)\s*\{([^{}]*)\}'),
    r'$1',
  );
  text = text.replaceAll(RegExp(r'\\[,;:! ]'), ' ');
  text = text.replaceAll('{', '').replaceAll('}', '');
  text = text.replaceAll(RegExp(r'  +'), ' ');
  return text.trim();
}

const _superscriptMap = <String, String>{
  '0': '⁰',
  '1': '¹',
  '2': '²',
  '3': '³',
  '4': '⁴',
  '5': '⁵',
  '6': '⁶',
  '7': '⁷',
  '8': '⁸',
  '9': '⁹',
  '-': '⁻',
  '+': '⁺',
  'n': 'ⁿ',
  'i': 'ⁱ',
  '(': '⁽',
  ')': '⁾',
};

const _subscriptMap = <String, String>{
  '0': '₀',
  '1': '₁',
  '2': '₂',
  '3': '₃',
  '4': '₄',
  '5': '₅',
  '6': '₆',
  '7': '₇',
  '8': '₈',
  '9': '₉',
  '-': '₋',
  '+': '₊',
  '(': '₍',
  ')': '₎',
};

String _superscript(String value) =>
    value.split('').map((char) => _superscriptMap[char] ?? char).join();

String _subscript(String value) =>
    value.split('').map((char) => _subscriptMap[char] ?? char).join();

/// Converts inline Markdown (bold, italic, strikethrough, code and links) into
/// spans that can be rendered by [SelectableText.rich].
List<InlineSpan> buildMarkdownSpans(
  String text,
  TextStyle style, {
  Color? codeBackground,
  Color? linkColor,
}) {
  final spans = <InlineSpan>[];
  final buffer = StringBuffer();

  void flush() {
    if (buffer.isEmpty) return;
    spans.add(TextSpan(text: buffer.toString(), style: style));
    buffer.clear();
  }

  var index = 0;
  while (index < text.length) {
    final char = text[index];

    // Render `$...$` (and inline `$$...$$`) as readable math instead of
    // leaking raw LaTeX. The delimiters are stripped and the body is mapped to
    // Unicode symbols by normalizeLatexMath.
    if (char == r'$') {
      final doubleDelimited = text.startsWith(r'$$', index);
      final delimiter = doubleDelimited ? r'$$' : r'$';
      final start = index + delimiter.length;
      final end = text.indexOf(delimiter, start);
      if (end > start) {
        final expression = text.substring(start, end);
        // A lone currency dollar (e.g. "$5") is not math: require a backslash
        // command, an operator, or a caret/subscript before treating it so.
        final looksLikeMath =
            doubleDelimited ||
            RegExp(r'\\[a-zA-Z]+').hasMatch(expression) ||
            RegExp(r'[\^_=×÷·+\-*/<>≤≥]').hasMatch(expression);
        if (looksLikeMath) {
          flush();
          spans.add(
            TextSpan(
              text: normalizeLatexMath(expression),
              style: style.copyWith(fontFamily: 'monospace'),
            ),
          );
          index = end + delimiter.length;
          continue;
        }
      }
    }

    if (char == '\\' && index + 1 < text.length) {
      buffer.write(text[index + 1]);
      index += 2;
      continue;
    }

    if (char == '`') {
      final end = text.indexOf('`', index + 1);
      if (end > index + 1) {
        flush();
        spans.add(
          TextSpan(
            text: text.substring(index + 1, end),
            style: style.copyWith(
              fontFamily: 'monospace',
              backgroundColor: codeBackground,
            ),
          ),
        );
        index = end + 1;
        continue;
      }
    }

    if (text.startsWith('***', index) || text.startsWith('___', index)) {
      final marker = text.substring(index, index + 3);
      final end = text.indexOf(marker, index + 3);
      if (end > index + 3) {
        flush();
        spans.addAll(
          buildMarkdownSpans(
            text.substring(index + 3, end),
            style.copyWith(
              fontWeight: FontWeight.bold,
              fontStyle: FontStyle.italic,
            ),
            codeBackground: codeBackground,
            linkColor: linkColor,
          ),
        );
        index = end + 3;
        continue;
      }
    }

    if (char == '*' || char == '_') {
      final marker = text.startsWith('$char$char', index) ? '$char$char' : char;
      final end = text.indexOf(marker, index + marker.length);
      if (end > index + marker.length) {
        flush();
        final innerStyle = marker.length == 2
            ? style.copyWith(fontWeight: FontWeight.bold)
            : style.copyWith(fontStyle: FontStyle.italic);
        spans.addAll(
          buildMarkdownSpans(
            text.substring(index + marker.length, end),
            innerStyle,
            codeBackground: codeBackground,
            linkColor: linkColor,
          ),
        );
        index = end + marker.length;
        continue;
      }
    }

    if (text.startsWith('~~', index)) {
      final end = text.indexOf('~~', index + 2);
      if (end > index + 2) {
        flush();
        spans.addAll(
          buildMarkdownSpans(
            text.substring(index + 2, end),
            style.copyWith(decoration: TextDecoration.lineThrough),
            codeBackground: codeBackground,
            linkColor: linkColor,
          ),
        );
        index = end + 2;
        continue;
      }
    }

    if (char == '[') {
      final close = text.indexOf(']', index + 1);
      if (close > index + 1 &&
          close + 1 < text.length &&
          text[close + 1] == '(') {
        final urlEnd = text.indexOf(')', close + 2);
        if (urlEnd > close + 2) {
          flush();
          final label = text.substring(index + 1, close);
          final url = text.substring(close + 2, urlEnd).trim();
          final linkStyle = style.copyWith(
            color: linkColor,
            decoration: TextDecoration.underline,
          );
          spans.addAll(
            buildMarkdownSpans(
              label.isEmpty ? url : label,
              linkStyle,
              codeBackground: codeBackground,
              linkColor: linkColor,
            ),
          );
          if (label.isNotEmpty && url.isNotEmpty && label != url) {
            spans.add(
              TextSpan(
                text: ' ($url)',
                style: style.copyWith(color: linkColor),
              ),
            );
          }
          index = urlEnd + 1;
          continue;
        }
      }
    }

    buffer.write(char);
    index++;
  }
  flush();
  return spans;
}

/// Renders the Markdown subset used by chat replies.
///
/// User-authored messages stay plain text; assistant replies use this widget so
/// headings, emphasis and lists remain readable while streaming.
class MarkdownMessage extends StatelessWidget {
  const MarkdownMessage(
    this.data, {
    super.key,
    this.style,
    this.textAlign = TextAlign.start,
    this.contextMenuBuilder,
  });

  final String data;
  final TextStyle? style;
  final TextAlign textAlign;

  /// Overrides the selection toolbar, for example to replace the platform's
  /// English "Select all" with localized chat actions.
  final EditableTextContextMenuBuilder? contextMenuBuilder;

  static const _headingScales = <double>[1.6, 1.4, 1.25, 1.15, 1.08, 1.0];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = style ?? DefaultTextStyle.of(context).style;
    final blocks = parseMarkdownBlocks(data);
    if (blocks.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < blocks.length; index++) ...[
          if (index > 0)
            SizedBox(height: _gapBefore(blocks[index - 1], blocks[index])),
          _buildBlock(context, theme, base, blocks[index]),
        ],
      ],
    );
  }

  double _gapBefore(MarkdownBlock previous, MarkdownBlock current) {
    if (current.type == MarkdownBlockType.heading) return 12;
    if (current.type == MarkdownBlockType.divider) return 8;
    if (current.type == MarkdownBlockType.code) return 8;
    if (current.type == MarkdownBlockType.quote) return 8;
    if (current.type == MarkdownBlockType.bullet ||
        current.type == MarkdownBlockType.ordered) {
      return previous.type == current.type ? 4 : 8;
    }
    return 8;
  }

  Widget _buildBlock(
    BuildContext context,
    ThemeData theme,
    TextStyle base,
    MarkdownBlock block,
  ) {
    switch (block.type) {
      case MarkdownBlockType.heading:
        final level = block.level.clamp(1, 6).toInt();
        final headingStyle = base.copyWith(
          fontSize: (base.fontSize ?? 14) * _headingScales[level - 1],
          fontWeight: FontWeight.w700,
          height: 1.3,
        );
        return SelectableText.rich(
          TextSpan(
            style: headingStyle,
            children: buildMarkdownSpans(
              block.text,
              headingStyle,
              codeBackground: theme.colorScheme.surfaceContainerHighest,
              linkColor: theme.colorScheme.primary,
            ),
          ),
          textAlign: textAlign,
          contextMenuBuilder: contextMenuBuilder,
        );
      case MarkdownBlockType.paragraph:
        return SelectableText.rich(
          TextSpan(
            style: base,
            children: buildMarkdownSpans(
              block.text,
              base,
              codeBackground: theme.colorScheme.surfaceContainerHighest,
              linkColor: theme.colorScheme.primary,
            ),
          ),
          textAlign: textAlign,
          contextMenuBuilder: contextMenuBuilder,
        );
      case MarkdownBlockType.bullet:
        return _ListItem(
          marker: '•',
          markerStyle: base.copyWith(fontWeight: FontWeight.bold),
          text: block.text,
          base: base,
          textAlign: textAlign,
          theme: theme,
          contextMenuBuilder: contextMenuBuilder,
        );
      case MarkdownBlockType.ordered:
        return _ListItem(
          marker: '${block.level}.',
          markerStyle: base,
          text: block.text,
          base: base,
          textAlign: textAlign,
          theme: theme,
          contextMenuBuilder: contextMenuBuilder,
        );
      case MarkdownBlockType.code:
        final codeStyle = base.copyWith(
          fontFamily: 'monospace',
          fontSize: (base.fontSize ?? 14) - 0.5,
          height: 1.4,
        );
        return Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest.withValues(
              alpha: 0.55,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _codeLanguageLabel(block.language),
                      style: base.copyWith(
                        fontSize: (base.fontSize ?? 14) - 2,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('markdownCodeCopy'),
                    tooltip: '复制代码',
                    visualDensity: VisualDensity.compact,
                    iconSize: 16,
                    icon: const Icon(Icons.copy),
                    onPressed: () => _copyCode(context, block.text),
                  ),
                ],
              ),
              // Long lines scroll horizontally instead of wrapping, matching
              // how code is normally read.
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.only(left: 10, right: 10, bottom: 10),
                child: Text(block.text, softWrap: false, style: codeStyle),
              ),
            ],
          ),
        );
      case MarkdownBlockType.quote:
        return Container(
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: theme.colorScheme.outline, width: 3),
            ),
          ),
          child: SelectableText.rich(
            TextSpan(
              style: base.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontStyle: FontStyle.italic,
              ),
              children: buildMarkdownSpans(
                block.text,
                base.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontStyle: FontStyle.italic,
                ),
                codeBackground: theme.colorScheme.surfaceContainerHighest,
                linkColor: theme.colorScheme.primary,
              ),
            ),
            textAlign: textAlign,
            contextMenuBuilder: contextMenuBuilder,
          ),
        );
      case MarkdownBlockType.divider:
        return Divider(height: 1, color: theme.colorScheme.outlineVariant);
    }
  }

  Future<void> _copyCode(BuildContext context, String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('代码已复制'), duration: Duration(seconds: 2)),
      );
  }
}

class _ListItem extends StatelessWidget {
  const _ListItem({
    required this.marker,
    required this.markerStyle,
    required this.text,
    required this.base,
    required this.textAlign,
    required this.theme,
    this.contextMenuBuilder,
  });

  final String marker;
  final TextStyle markerStyle;
  final String text;
  final TextStyle base;
  final TextAlign textAlign;
  final ThemeData theme;
  final EditableTextContextMenuBuilder? contextMenuBuilder;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 26,
          child: Text(marker, style: markerStyle, textAlign: TextAlign.right),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: SelectableText.rich(
            TextSpan(
              style: base,
              children: buildMarkdownSpans(
                text,
                base,
                codeBackground: theme.colorScheme.surfaceContainerHighest,
                linkColor: theme.colorScheme.primary,
              ),
            ),
            textAlign: textAlign,
            contextMenuBuilder: contextMenuBuilder,
          ),
        ),
      ],
    );
  }
}
