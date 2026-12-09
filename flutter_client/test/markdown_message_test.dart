import 'package:codingmatrix_desktop/presentation/markdown_message.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parseMarkdownBlocks recognizes headings, lists, code and quotes', () {
    final blocks = parseMarkdownBlocks(
      '## 总结\n\n'
      '**重点**和`代码`\n\n'
      '- 项目一\n'
      '- 项目二\n\n'
      '1. 第一\n'
      '2. 第二\n\n'
      '```dart\n'
      'final value = 1;\n'
      '```\n\n'
      '> 引用\n\n'
      '---\n',
    );

    expect(blocks.map((block) => block.type).toList(), [
      MarkdownBlockType.heading,
      MarkdownBlockType.paragraph,
      MarkdownBlockType.bullet,
      MarkdownBlockType.bullet,
      MarkdownBlockType.ordered,
      MarkdownBlockType.ordered,
      MarkdownBlockType.code,
      MarkdownBlockType.quote,
      MarkdownBlockType.divider,
    ]);
    expect(blocks.first.level, 2);
    expect(blocks.first.text, '总结');
    expect(blocks[4].level, 1);
    expect(blocks[5].level, 2);
    expect(blocks[6].text, 'final value = 1;');
    expect(blocks[6].language, 'dart');
  });

  test('buildMarkdownSpans applies bold, inline code, italic and links', () {
    final spans = buildMarkdownSpans(
      '**粗体**、`代码`、*斜体*、[链接](https://example.com)',
      const TextStyle(fontSize: 14),
      codeBackground: const Color(0xFFEEEEEE),
      linkColor: const Color(0xFF1565C0),
    );

    final textSpans = spans.whereType<TextSpan>().toList();
    expect(
      textSpans.firstWhere((span) => span.text == '粗体').style?.fontWeight,
      FontWeight.bold,
    );
    expect(
      textSpans.firstWhere((span) => span.text == '代码').style?.fontFamily,
      'monospace',
    );
    expect(
      textSpans.firstWhere((span) => span.text == '斜体').style?.fontStyle,
      FontStyle.italic,
    );
    expect(
      textSpans.firstWhere((span) => span.text == '链接').style?.decoration,
      TextDecoration.underline,
    );
    expect(
      textSpans.any((span) => span.text == ' (https://example.com)'),
      isTrue,
    );
  });

  test('parseMarkdownBlocks keeps indented list continuations', () {
    final blocks = parseMarkdownBlocks(
      '- 第一行\n'
      '  第二行\n'
      '1. 有序第一行\n'
      '   有序第二行\n',
    );

    expect(blocks, hasLength(2));
    expect(blocks[0].text, '第一行\n第二行');
    expect(blocks[1].text, '有序第一行\n有序第二行');
  });

  testWidgets('MarkdownMessage renders readable blocks without raw markers', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: MarkdownMessage(
            '## 总结\n\n'
            '**重点**和`代码`\n\n'
            '- 项目一\n'
            '- 项目二\n\n'
            '1. 第一\n'
            '2. 第二\n\n'
            '```dart\n'
            'final value = 1;\n'
            '```',
          ),
        ),
      ),
    );

    expect(find.text('总结'), findsOneWidget);
    expect(find.text('重点和代码'), findsOneWidget);
    expect(find.text('项目一'), findsOneWidget);
    expect(find.text('项目二'), findsOneWidget);
    expect(find.text('1.'), findsOneWidget);
    expect(find.text('2.'), findsOneWidget);
    expect(find.text('final value = 1;'), findsOneWidget);
    expect(find.textContaining('##'), findsNothing);
    expect(find.textContaining('**'), findsNothing);
    expect(find.textContaining('`代码`'), findsNothing);

    final heading = tester.widget<SelectableText>(
      find.byWidgetPredicate(
        (widget) =>
            widget is SelectableText && widget.textSpan?.toPlainText() == '总结',
      ),
    );
    expect(heading.textSpan?.style?.fontWeight, FontWeight.w700);

    final paragraph = tester.widget<SelectableText>(
      find.byWidgetPredicate(
        (widget) =>
            widget is SelectableText &&
            widget.textSpan?.toPlainText() == '重点和代码',
      ),
    );
    final inlineSpans = paragraph.textSpan!.children!.whereType<TextSpan>();
    expect(
      inlineSpans.firstWhere((span) => span.text == '重点').style?.fontWeight,
      FontWeight.bold,
    );
    expect(
      inlineSpans.firstWhere((span) => span.text == '代码').style?.fontFamily,
      'monospace',
    );
  });

  testWidgets('代码块提供复制按钮并写入剪贴板', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: MarkdownMessage('```dart\nfinal value = 1;\n```')),
      ),
    );

    expect(find.byKey(const Key('markdownCodeCopy')), findsOneWidget);
    await tester.tap(find.byKey(const Key('markdownCodeCopy')));
    await tester.pump();
    expect(copied, 'final value = 1;');
    expect(find.text('代码已复制'), findsOneWidget);
  });

  testWidgets('纯文本代码块角标显示 text 而不是代码', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: MarkdownMessage('```\nHello World\n```')),
      ),
    );

    expect(find.text('text'), findsOneWidget);
    expect(find.text('代码'), findsNothing);
  });

  testWidgets('plaintext 语言角标归一为 text', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: MarkdownMessage('```plaintext\nHello World\n```')),
      ),
    );

    expect(find.text('text'), findsOneWidget);
    expect(find.text('plaintext'), findsNothing);
  });

  test('normalizeLatexMath 把常见命令转为可读符号', () {
    expect(normalizeLatexMath(r'12 \times 12 = 144'), '12 × 12 = 144');
    expect(normalizeLatexMath(r'x^2 + y^2'), 'x² + y²');
    expect(normalizeLatexMath(r'\frac{a}{b}'), '(a)/(b)');
    expect(normalizeLatexMath(r'\sqrt{16}'), '√(16)');
    expect(normalizeLatexMath(r'a \leq b \neq c'), 'a ≤ b ≠ c');
    expect(normalizeLatexMath(r'\left(x\right)'), '(x)');
  });

  test('buildMarkdownSpans 渲染美元包裹的公式而不是保留原始 LaTeX', () {
    final spans = buildMarkdownSpans(
      r'结果是 $12 \times 12 = 144$，也就是 $12^2$。',
      const TextStyle(fontSize: 14),
    );
    final plain = spans.map((span) => span.toPlainText()).join();
    expect(plain, contains('12 × 12 = 144'));
    expect(plain, contains('12²'));
    expect(plain, isNot(contains(r'\times')));
    expect(plain, isNot(contains(r'^2')));
    expect(plain, isNot(contains(r'$')));
  });

  test('buildMarkdownSpans 不把单个金额美元当成公式', () {
    final spans = buildMarkdownSpans(r'价格是 $5 一份', const TextStyle());
    final plain = spans.map((span) => span.toPlainText()).join();
    expect(plain, r'价格是 $5 一份');
  });

  testWidgets('MarkdownMessage 把公式渲染为可读文本', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: MarkdownMessage(r'$12 \times 12 = 144$ 和 $12^2$')),
      ),
    );
    expect(find.textContaining('12 × 12 = 144'), findsOneWidget);
    expect(find.textContaining('12²'), findsOneWidget);
    expect(find.textContaining(r'\times'), findsNothing);
  });

  testWidgets('自定义选择菜单会传给可选中文本', (tester) async {
    Widget builder(BuildContext context, EditableTextState state) =>
        const SizedBox.shrink();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MarkdownMessage('第一段回复', contextMenuBuilder: builder),
        ),
      ),
    );

    final paragraph = tester.widget<SelectableText>(
      find.byType(SelectableText),
    );
    expect(paragraph.contextMenuBuilder, same(builder));
  });
}
