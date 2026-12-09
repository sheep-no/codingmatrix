import 'dart:async';
import 'dart:io';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/export/downloads_saver.dart';
import 'package:codingmatrix_desktop/infrastructure/ppt/ppt_client.dart';
import 'package:codingmatrix_desktop/presentation/ppt_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

/// PPT secondary actions now live behind the "更多" menu; open it before
/// tapping the item by label.
Future<void> _tapPptMoreAction(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const Key('pptMoreActions')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pump();
}

class _FakeDownloadsSaver extends DownloadsSaver {
  _FakeDownloadsSaver(this.result, {this.overwritten = false})
    : super(isSupported: () => true);

  final String? result;
  final bool overwritten;
  String? sourcePath;
  String? fileName;
  String? mimeType;

  @override
  Future<DownloadsSaveResult?> save(
    String sourcePath, {
    required String fileName,
    required String mimeType,
  }) async {
    this.sourcePath = sourcePath;
    this.fileName = fileName;
    this.mimeType = mimeType;
    final saved = result;
    if (saved == null) return null;
    return DownloadsSaveResult(
      path: saved,
      fileName: saved.split(RegExp(r'[\\/]')).last,
      overwritten: overwritten,
    );
  }
}

class _FakePptClient extends PptClient {
  _FakePptClient()
    : super(DeliveryApi((path, _, __) async => fail('unexpected $path')));

  @override
  Future<String> generate(String topic) async => 't1';

  @override
  Future<Map<String, dynamic>> waitForCompletion(
    String taskId, {
    bool Function()? active,
  }) async => {
    'status': 'completed',
    'result': {'ppt_id': 'p1'},
  };

  @override
  Future<String> download(
    String pptId,
    void Function(int) progress, {
    bool Function()? active,
    String format = 'pptx',
  }) async {
    progress(20);
    return '/tmp/opencode/ppt-$pptId.$format';
  }
}

void main() {
  test('提交生成任务并在完成后返回 ppt_id', () async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/generate_task') {
        expect(method, 'POST');
        expect(body, {'topic': '增长', 'output_format': 'pptx'});
        return {'task_id': 't1'};
      }
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      fail('unexpected $path');
    });
    final client = PptClient(api);
    final id = await client.generate('增长');
    expect(id, 't1');
    final status = await client.waitForCompletion(id);
    expect(status['result']['ppt_id'], 'p1');
  });

  test('生成请求网络断开会失败', () async {
    final api = DeliveryApi(
      (_, __, ___) async => throw const SocketException('connection lost'),
    );
    await expectLater(
      PptClient(api).generate('增长'),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
  });

  testWidgets('空主题点生成不再静默，给出必填红字且输入后消失', (tester) async {
    final api = DeliveryApi(
      (path, method, body) async => fail('should not request $path'),
    );
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    expect(find.text('请输入 PPT 主题与内容要求'), findsOneWidget);
    expect(find.text('下载 PPTX'), findsNothing);

    await tester.enterText(find.byType(TextField), '增长');
    await tester.pump();
    expect(find.text('请输入 PPT 主题与内容要求'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空主题点先生成大纲同样给出必填红字', (tester) async {
    final api = DeliveryApi(
      (path, method, body) async => fail('should not request $path'),
    );
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.text('先生成 PPT 大纲'));
    await tester.pump();
    expect(find.text('请输入 PPT 主题与内容要求'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成完成后可以下载', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/generate_task') {
        return {'task_id': 't1'};
      }
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    expect(find.text('生成完成，可以下载'), findsOneWidget);
    expect(find.text('下载 PPTX'), findsOneWidget);
  });

  testWidgets('生成完成后显示真实页数并可从预览查看每页', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1', 'slide_count': 3},
        };
      }
      if (path == '/api/v1/pptx/p1/slides') {
        return {
          'slide_count': 3,
          'slides': [
            {
              'slide_type': 'cover',
              'title': 'AI in education',
              'is_cover': true,
            },
            {
              'slide_type': 'key_points',
              'title': '机会',
              'key_message': 'AI 改变学习路径',
            },
            {'slide_type': 'summary', 'title': '总结'},
          ],
        };
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('共 3 页'), findsOneWidget);
    await tester.tap(find.byKey(const Key('pptPreviewButton')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pptPreviewSheet')), findsOneWidget);
    expect(find.text('AI in education'), findsWidgets);
    expect(find.text('AI 改变学习路径'), findsOneWidget);
    expect(find.text('封面'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成中网络断开显示失败', (tester) async {
    final api = DeliveryApi(
      (_, __, ___) async => throw const SocketException('connection lost'),
    );
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    expect(find.textContaining('任务失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('下载 PPTX'), findsNothing);
  });

  testWidgets('生成中退出再进入不会保留结果', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/generate_task') {
        return {'task_id': 't1'};
      }
      if (path == '/api/v1/tasks/t1') {
        return pending.future;
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    expect(find.textContaining('任务已提交'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开 PPT'))),
      ),
    );
    await tester.pump();

    pending.complete({
      'status': 'completed',
      'result': {'ppt_id': 'p1'},
    });
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.pump();
    expect(find.text('下载 PPTX'), findsNothing);
    expect(find.text('生成完成，可以下载'), findsNothing);
    expect(find.text('生成 PPT'), findsOneWidget);
  });

  testWidgets('下载PPTX网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      fail('unexpected $path');
    }, sendHandle: (_) async => throw const SocketException('connection lost'));
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('下载 PPTX'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('下载失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Never>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      fail('unexpected $path');
    }, sendHandle: (_) => pending.future);
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('下载 PPTX'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开 PPT'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('下载失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('下载 PPTX'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载PDF网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      fail('unexpected $path');
    }, sendHandle: (_) async => throw const SocketException('connection lost'));
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '下载 PDF');
    await tester.pump();
    expect(find.textContaining('PDF 下载失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('PDF 下载走服务端按需转换的专用端点', () async {
    final urls = <Uri>[];
    final api = DeliveryApi(
      (_, __, ___) async => fail('unexpected requestJson'),
      sendHandle: (request) async {
        urls.add(request.url);
        return http.StreamedResponse(const Stream<List<int>>.empty(), 404);
      },
    );
    await expectLater(
      PptClient(api).download('p1', (_) {}, format: 'pdf'),
      throwsA(isA<StateError>()),
    );
    expect(urls, hasLength(1));
    expect(urls.single.path, '/api/v1/pptx/download/p1/pdf');
    expect(urls.single.query, isEmpty);
  });

  test('下载使用服务端下发的主题文件名', () async {
    final folder = await Directory.systemTemp.createTemp('ppt-download-');
    addTearDown(() => folder.delete(recursive: true));
    final api = DeliveryApi(
      (_, __, ___) async => fail('unexpected requestJson'),
      sendHandle: (request) async => http.StreamedResponse(
        Stream<List<int>>.value(const [0x50, 0x4b, 0x03, 0x04]),
        200,
        headers: {
          'content-disposition':
              "attachment; filename=\"presentation.pptx\"; "
              "filename*=UTF-8''%E5%A2%9E%E9%95%BF%E7%AD%96%E7%95%A5.pptx",
        },
      ),
    );

    final path = await PptClient(
      api,
      directoryProvider: () async => folder,
    ).download('p1', (_) {});

    expect(File(path).uri.pathSegments.last, '增长策略.pptx');
  });

  testWidgets('质量报告进行中无法再次触发并发请求', (tester) async {
    var reports = 0;
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      if (path == '/api/v1/pptx/t1/quality-report') {
        reports++;
        return pending.future;
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '查看质量报告');
    expect(reports, 1);
    expect(find.text('质量报告获取中...'), findsWidgets);
    pending.complete({'pages': 3});
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('质量报告按评分与问题结构化展示', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      if (path == '/api/v1/pptx/t1/quality-report') {
        return {
          'id': 'report-1',
          'task_id': 't1',
          'outline_id': 'o1',
          'outline_version': 2,
          'quality_mode': 'standard',
          'overall_score': 88,
          'slide_scores': {'slide-1': 90, 'slide-2': 86},
          'issues': [
            {
              'issue_type': 'text_overflow',
              'slide_id': 'slide-2',
              'severity': 'high',
              'message': '文字超出文本框边界',
              'fix_action': 'reduce_text_or_switch_layout',
            },
          ],
          'reflow_attempts': {'slide-2': 1},
          'degraded_stage': null,
          'status': 'completed',
          'manual_review_slides': ['slide-2'],
          'slide_count': 6,
        };
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '查看质量报告');
    await tester.pumpAndSettle();

    expect(find.text('质量报告'), findsOneWidget);
    expect(find.text('总体评分'), findsOneWidget);
    expect(find.text('88'), findsOneWidget);
    expect(find.text('标准质量'), findsOneWidget);
    expect(find.text('大纲版本 2'), findsOneWidget);
    expect(find.text('已完成'), findsOneWidget);
    expect(find.text('文本溢出'), findsOneWidget);
    expect(find.text('高优先级'), findsOneWidget);
    expect(find.text('文字超出文本框边界'), findsOneWidget);
    expect(find.text('处理建议：缩短文本或切换版式'), findsOneWidget);
    expect(find.text('第 1 页'), findsOneWidget);
    expect(find.text('第 2 页'), findsWidgets);
    expect(find.text('90'), findsOneWidget);
    expect(find.text('86'), findsOneWidget);
    expect(find.text('第 2 页：1 次'), findsOneWidget);
    expect(find.text('共 6 页'), findsOneWidget);
    expect(find.textContaining('task_id:'), findsNothing);
    expect(find.textContaining('outline_id:'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('质量报告高优先级使用实心强调徽标', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      if (path == '/api/v1/pptx/t1/quality-report') {
        return {
          'overall_score': 90,
          'slide_scores': {'slide-1': 90},
          'issues': [
            {
              'issue_type': 'text_overflow',
              'slide_id': 'slide-1',
              'severity': 'high',
              'message': '文字超出文本框边界',
            },
          ],
          'status': 'completed',
          'slide_count': 2,
        };
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '查看质量报告');
    await tester.pumpAndSettle();

    final badge = tester.widget<Text>(find.text('高优先级'));
    expect(badge.style?.color, Colors.white);
    expect(find.text('共 2 页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载 PPTX 成功后保存到公共下载目录并展示路径', (tester) async {
    final saver = _FakeDownloadsSaver('Download/ppt-p1.pptx');
    final container = ProviderContainer(
      overrides: [
        pptClientProvider.overrideWithValue(_FakePptClient()),
        downloadsSaverProvider.overrideWithValue(saver),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('下载 PPTX'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(saver.fileName, 'ppt-p1.pptx');
    expect(saver.mimeType, contains('presentationml'));
    expect(saver.sourcePath, endsWith('ppt-p1.pptx'));
    expect(
      find.textContaining('PPTX 已保存到：Download/ppt-p1.pptx'),
      findsOneWidget,
    );
    expect(find.text('已保存到 Download/ppt-p1.pptx'), findsOneWidget);
    // A144：下载提示用浮动 SnackBar，避免贴底被遮挡。
    final snackBar = tester.widget<SnackBar>(find.byType(SnackBar));
    expect(snackBar.behavior, SnackBarBehavior.floating);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载 PDF 成功后保存到公共下载目录并展示路径', (tester) async {
    final saver = _FakeDownloadsSaver('Download/ppt-p1.pdf');
    final container = ProviderContainer(
      overrides: [
        pptClientProvider.overrideWithValue(_FakePptClient()),
        downloadsSaverProvider.overrideWithValue(saver),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '下载 PDF');
    await tester.pump();
    await tester.pump();

    expect(saver.fileName, 'ppt-p1.pdf');
    expect(saver.mimeType, 'application/pdf');
    expect(saver.sourcePath, endsWith('ppt-p1.pdf'));
    expect(find.textContaining('PDF 已保存到：Download/ppt-p1.pdf'), findsOneWidget);
    expect(find.text('已保存到 Download/ppt-p1.pdf'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载 PPTX 使用真实落盘文件名展示路径', (tester) async {
    // A157：MediaStore 为用户已有的同名文件自动改名后，toast 必须显示实际
    // 落盘名，而不是本地源文件名。
    final saver = _FakeDownloadsSaver('Download/ppt-p1 (1).pptx');
    final container = ProviderContainer(
      overrides: [
        pptClientProvider.overrideWithValue(_FakePptClient()),
        downloadsSaverProvider.overrideWithValue(saver),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('下载 PPTX'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(saver.fileName, 'ppt-p1.pptx');
    expect(
      find.textContaining('PPTX 已保存到：Download/ppt-p1 (1).pptx'),
      findsOneWidget,
    );
    expect(find.text('已保存到 Download/ppt-p1 (1).pptx'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载 PPTX 覆盖同名文件时提示已覆盖', (tester) async {
    final saver = _FakeDownloadsSaver(
      'Download/ppt-p1.pptx',
      overwritten: true,
    );
    final container = ProviderContainer(
      overrides: [
        pptClientProvider.overrideWithValue(_FakePptClient()),
        downloadsSaverProvider.overrideWithValue(saver),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('下载 PPTX'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('已覆盖同名文件 Download/ppt-p1.pptx'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('质量报告网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      if (path == '/api/v1/pptx/t1/quality-report') {
        throw const SocketException('connection lost');
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '查看质量报告');
    await tester.pump();
    expect(find.textContaining('质量报告获取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换账号后旧账号的质量报告不会写入新账号', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      if (path == '/api/v1/pptx/t1/quality-report') return pending.future;
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '查看质量报告');

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete({'grade': 'A'});
    await tester.pump();
    await tester.pump();

    expect(find.text('质量报告'), findsNothing);
    expect(find.textContaining('quality-report'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('质量报告中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/generate_task') return {'task_id': 't1'};
      if (path == '/api/v1/tasks/t1') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p1'},
        };
      }
      if (path == '/api/v1/pptx/t1/quality-report') return pending.future;
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('生成 PPT'));
    await tester.pump();
    await tester.pump();
    await _tapPptMoreAction(tester, '查看质量报告');

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开 PPT'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('质量报告获取失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.byKey(const Key('pptMoreActions')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史读取进行中无法再次触发并发请求', (tester) async {
    var historyCalls = 0;
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/history') {
        historyCalls++;
        return pending.future;
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    expect(historyCalls, 1);
    await tester.tap(find.byIcon(Icons.history), warnIfMissed: false);
    await tester.pump();
    expect(historyCalls, 1);
    pending.complete({
      'records': [
        {'topic': '增长', 'status': 'completed', 'ppt_id': 'p1'},
      ],
    });
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有历史记录时弹层给出空状态', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/history') return {'records': <Object?>[]};
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('暂无历史记录'), findsOneWidget);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(find.text('暂无历史记录'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史读取网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/history') {
        throw const SocketException('connection lost');
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('历史读取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击历史条目选中 PPT 并显示下载入口', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/history') {
        return {
          'records': [
            {
              'title': '增长',
              'topic': '企业级容器化部署机遇分析',
              'slide_count': 5,
              'created_at': '2026-11-18T10:09:54.792920',
              'status': 'completed',
              'task_id': 'p1',
              'has_file': true,
            },
          ],
        };
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('增长'), findsOneWidget);
    expect(find.text('企业级容器化部署机遇分析'), findsNothing);
    expect(find.textContaining('2026-11-18 10:09'), findsOneWidget);
    expect(find.textContaining('5 页'), findsOneWidget);
    expect(find.textContaining('已完成'), findsOneWidget);

    await tester.tap(find.text('增长'));
    await tester.pumpAndSettle();
    expect(find.text('当前载入：增长'), findsOneWidget);
    // The history row already knows the rendered page count; keep showing it
    // even when the slides preview endpoint is unavailable.
    expect(find.text('共 5 页'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      '增长',
    );
    // Only one load indicator should remain; the old toast/persistent message
    // duplicated the inline "当前载入" line.
    expect(find.text('已载入历史 PPT：增长'), findsNothing);
    expect(find.text('已载入：增长'), findsNothing);
    expect(find.text('下载 PPTX'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史读取中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/history') return pending.future;
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开 PPT'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('历史读取失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大纲创建网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/outlines') {
        expect(method, 'POST');
        expect(body, {'topic': '增长'});
        throw const SocketException('connection lost');
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('先生成 PPT 大纲'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('大纲创建失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大纲创建失败后点击重试会重新提交并清空输入框', (tester) async {
    var attempts = 0;
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/outlines') {
        attempts++;
        if (attempts == 1) throw const SocketException('connection lost');
        return {
          'outline_id': 'o1',
          'title': '重试成功',
          'slides': [
            {'title': '第一页', 'slide_type': 'key_points'},
          ],
        };
      }
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('先生成 PPT 大纲'));
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('大纲创建失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    final editable = tester.widget<EditableText>(
      find.descendant(
        of: find.byType(TextField),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.controller.text, isEmpty);

    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();

    expect(attempts, 2);
    expect(find.text('PPT 大纲'), findsOneWidget);
    expect(find.text('重试成功'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大纲创建中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') return pending.future;
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('先生成 PPT 大纲'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开 PPT'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('大纲创建失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  Future<ProviderContainer> openOutlineDialog(
    WidgetTester tester,
    DeliveryApi api,
  ) async {
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PptPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '增长');
    await tester.tap(find.text('先生成 PPT 大纲'));
    await tester.pump();
    await tester.pump();
    expect(find.text('PPT 大纲'), findsOneWidget);
    return container;
  }

  test('批准大纲网络断开会失败', () async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/outlines/o1/approve') {
        expect(method, 'POST');
        throw const SocketException('connection lost');
      }
      fail('unexpected $path');
    });
    await expectLater(
      PptClient(api).approveOutline('o1'),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
  });

  test('历史读取解析后端 records 字段', () async {
    final api = DeliveryApi((path, method, _) async {
      expect(path, '/api/v1/pptx/history');
      expect(method, 'GET');
      return {
        'records': [
          {'task_id': 'p1', 'title': '增长', 'status': 'completed'},
        ],
        'total': 1,
      };
    });
    final items = await PptClient(api).history();
    expect(items.single['task_id'], 'p1');
  });

  test('大纲创建提交 topic 字段而不是 prompt', () async {
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/pptx/outlines');
      expect(method, 'POST');
      expect(body, {'topic': '增长'});
      return {'outline_id': 'o1'};
    });
    final result = await PptClient(api).createOutline('增长');
    expect(result['outline_id'], 'o1');
  });

  test('按大纲生成网络断开会失败', () async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/outlines/o1/generate') {
        expect(method, 'POST');
        expect(body, {'quality_mode': 'standard'});
        throw const SocketException('connection lost');
      }
      fail('unexpected $path');
    });
    await expectLater(
      PptClient(api).generateFromOutline('o1'),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
  });

  testWidgets('批准并生成进行中无法再次触发并发请求', (tester) async {
    var approves = 0;
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') {
        return {'outline_id': 'o1'};
      }
      if (path == '/api/v1/pptx/outlines/o1/approve') {
        approves++;
        return pending.future;
      }
      if (path == '/api/v1/pptx/outlines/o1/generate') {
        return {'task_id': 't9'};
      }
      if (path == '/api/v1/tasks/t9') {
        return {
          'status': 'completed',
          'result': {'ppt_id': 'p9'},
        };
      }
      fail('unexpected $path');
    });
    await openOutlineDialog(tester, api);
    await tester.tap(find.text('批准并生成'));
    await tester.pump();
    expect(approves, 1);
    await tester.tap(find.text('批准并生成'), warnIfMissed: false);
    await tester.pump();
    expect(approves, 1);
    pending.complete({'ok': true});
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('PPT 大纲'), findsNothing);
    expect(find.text('生成完成，可以下载'), findsOneWidget);
    expect(find.text('下载 PPTX'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('批准并生成后显示进度卡并在完成后提供下载入口', (tester) async {
    final task = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') {
        return {
          'outline_id': 'o1',
          'slides': ['封面'],
        };
      }
      if (path == '/api/v1/pptx/outlines/o1/approve') {
        return {'ok': true};
      }
      if (path == '/api/v1/pptx/outlines/o1/generate') {
        return {'task_id': 't9'};
      }
      if (path == '/api/v1/tasks/t9') return task.future;
      fail('unexpected $path');
    });
    await openOutlineDialog(tester, api);
    await tester.tap(find.text('批准并生成'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('PPT 大纲'), findsNothing);
    expect(find.text('正在生成 PPT，请稍候…'), findsOneWidget);
    expect(find.text('任务编号：t9'), findsOneWidget);
    task.complete({
      'status': 'completed',
      'result': {'ppt_id': 'p9'},
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('生成完成，可以下载'), findsOneWidget);
    expect(find.text('下载 PPTX'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大纲弹窗结构化展示幻灯片而不是输出 Map.toString', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') {
        return {
          'id': 'o1',
          'user_id': '10',
          'version': 1,
          'status': 'draft',
          'title': 'Flutter intro',
          'scenario': 'business',
          'template_id': 'modern',
          'slide_limit': 10,
          'slides': [
            {
              'id': 'slide-1',
              'position': 0,
              'slide_type': 'key_points',
              'narrative_role': 'opportunity_map',
              'title': '为什么选择 Flutter',
              'key_message': '一套代码多端运行',
              'content_blocks': [
                {'type': 'text', 'content': '统一渲染引擎'},
              ],
              'asset_intent': {
                'description': '手机与桌面并排',
                'keywords': ['flutter'],
                'asset_type': 'diagram',
              },
              'speaker_notes': '先讲跨端价值',
            },
          ],
        };
      }
      fail('unexpected $path');
    });

    await openOutlineDialog(tester, api);

    expect(find.text('Flutter intro'), findsOneWidget);
    expect(find.text('为什么选择 Flutter'), findsOneWidget);
    expect(find.text('一套代码多端运行'), findsOneWidget);
    expect(find.text('统一渲染引擎'), findsOneWidget);
    expect(find.text('要点'), findsOneWidget);
    expect(find.text('key_points'), findsNothing);
    expect(find.textContaining('{id:'), findsNothing);
    expect(find.textContaining('user_id'), findsNothing);
    expect(find.textContaining('narrative_role'), findsNothing);
    expect(find.text('批准并生成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大纲弹窗可调整页数/模板/风格并在批准前保存', (tester) async {
    var patches = <String, dynamic>{};
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/pptx/outlines') {
        return {
          'outline_id': 'o1',
          'title': 'AI in education',
          'scenario': 'general',
          'template_id': 'modern',
          'slide_limit': 3,
          'slides': [
            {'title': '首页'},
            {'title': '正文'},
          ],
        };
      }
      if (path == '/api/v1/pptx/outlines/o1' && method == 'PATCH') {
        patches = Map<String, dynamic>.from(body as Map);
        return {
          'outline_id': 'o1',
          'title': 'AI in education',
          'scenario': patches['scenario'] ?? 'general',
          'template_id': patches['template_id'] ?? 'modern',
          'slide_limit': patches['num_slides'] ?? 3,
          'slides': [
            {'title': '首页'},
            {'title': '正文'},
            {'title': '新增页'},
          ],
        };
      }
      fail('unexpected $path');
    });
    await openOutlineDialog(tester, api);

    expect(find.byKey(const Key('outlinePageCount')), findsOneWidget);
    expect(find.byKey(const Key('outlineTemplate')), findsOneWidget);
    expect(find.byKey(const Key('outlineScenario')), findsOneWidget);

    await tester.tap(find.byKey(const Key('outlinePageCount')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('5 页').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('pptOutlineSave')));
    await tester.pump();
    await tester.pump();
    expect(patches['num_slides'], 5);
    expect(tester.takeException(), isNull);
  });

  testWidgets('批准并生成网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') {
        return {'outline_id': 'o1'};
      }
      if (path == '/api/v1/pptx/outlines/o1/approve') {
        throw const SocketException('connection lost');
      }
      fail('unexpected $path');
    });
    await openOutlineDialog(tester, api);
    await tester.tap(find.text('批准并生成'));
    await tester.pump();
    await tester.pump();
    expect(find.text('PPT 大纲'), findsNothing);
    expect(find.textContaining('生成提交失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('批准并生成中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') {
        return {'outline_id': 'o1'};
      }
      if (path == '/api/v1/pptx/outlines/o1/approve') return pending.future;
      fail('unexpected $path');
    });
    final container = await openOutlineDialog(tester, api);
    await tester.tap(find.text('批准并生成'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          key: UniqueKey(),
          home: const Scaffold(body: Text('离开 PPT')),
        ),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(key: UniqueKey(), home: const PptPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('生成提交失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大纲对话框打开后退出再进入会丢掉对话框', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/pptx/outlines') {
        return {'outline_id': 'o1'};
      }
      fail('unexpected $path');
    });
    final container = await openOutlineDialog(tester, api);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          key: UniqueKey(),
          home: const Scaffold(body: Text('离开 PPT')),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('PPT 大纲'), findsNothing);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(key: UniqueKey(), home: const PptPage()),
      ),
    );
    await tester.pump();
    expect(find.text('PPT 大纲'), findsNothing);
    expect(find.text('正在生成 PPT，请稍候…'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
