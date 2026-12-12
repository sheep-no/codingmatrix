import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/application/workflow_controller.dart';
import 'package:codingmatrix_desktop/domain/models/workflow_models.dart';
import 'package:codingmatrix_desktop/infrastructure/export/downloads_saver.dart';
import 'package:codingmatrix_desktop/infrastructure/workflow/workflow_cache.dart';
import 'package:codingmatrix_desktop/infrastructure/workflow/workflow_client.dart';
import 'package:codingmatrix_desktop/presentation/workflow_page.dart';

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

const graph = {
  'event': 'task_graph_generated',
  'workflow_id': 'w1',
  'nodes': [
    {
      'id': 'n1',
      'type': 'data_transform',
      'params': {'value': '中文'},
      'depends_on': [],
    },
    {
      'id': 'n2',
      'type': 'chart_generation',
      'depends_on': ['n1'],
    },
  ],
};

class WorkflowApi extends DeliveryApi {
  WorkflowApi(this.bytes, {this.statusResult})
    : super((_, __, ___) async => null);
  final Stream<List<int>> bytes;
  final Future<Object?>? statusResult;
  int posts = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    posts++;
    expect(request.method, 'POST');
    expect(request.url.path, '/api/v1/workflow/execute');
    expect(request.headers['Accept'], 'text/event-stream');
    // The backend labels this NDJSON stream as gzip while sending plain text,
    // so the request must opt out of compression to keep the stream decodable.
    expect(request.headers['Accept-Encoding'], 'identity');
    expect(jsonDecode((request as http.Request).body), {
      'natural_language_request': '任务',
      'timeout': 1800,
      'export_workflow': false,
    });
    return http.StreamedResponse(bytes, 200);
  }

  @override
  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) {
    expect(path, '/api/v1/workflow/status/w1');
    expect(method, 'GET');
    return statusResult ??
        Future.value({
          'workflow_id': 'w1',
          'status': 'completed',
          'task_graph': {'nodes': graph['nodes']},
          'summary': {'completed_nodes': 2},
        });
  }
}

List<int> line(Map<String, Object?> event) =>
    utf8.encode('${jsonEncode(event)}\n');
Future<void> tick() => Future<void>.delayed(Duration.zero);

class ThrowingSendApi extends DeliveryApi {
  ThrowingSendApi() : super((_, __, ___) async => null);
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw const SocketException('connection lost');
  }
}

class MemoryWorkflowCache implements WorkflowCache {
  MemoryWorkflowCache([this.entry]);
  WorkflowCacheEntry? entry;
  final Map<String, WorkflowCacheEntry> writes = {};

  @override
  Future<WorkflowCacheEntry?> read(String scope) async => entry;

  @override
  Future<void> write(String scope, WorkflowCacheEntry value) async {
    writes[scope] = value;
    entry = value;
  }

  @override
  Future<void> clear(String scope) async {
    writes.remove(scope);
    entry = null;
  }
}

class _RecordingSaver extends DownloadsSaver {
  _RecordingSaver({this.saved});
  final String? saved;
  String? sourcePath;
  String? fileName;
  String? mimeType;

  @override
  bool get isSupported => true;

  @override
  Future<DownloadsSaveResult?> save(
    String sourcePath, {
    required String fileName,
    required String mimeType,
  }) async {
    this.sourcePath = sourcePath;
    this.fileName = fileName;
    this.mimeType = mimeType;
    final result = saved;
    if (result == null) return null;
    return DownloadsSaveResult(
      path: result,
      fileName: result.split(RegExp(r'[\\/]')).last,
    );
  }
}

void main() {
  test('NDJSON handles split UTF8, CRLF, blank lines and final unterminated event', () async {
    final bytes = utf8.encode(
      '${jsonEncode(graph)}\r\n\n{"event":"workflow_completed","status":"completed"}',
    );
    final events = await WorkflowClient.parse(
      Stream.fromIterable(bytes.map((b) => [b])),
    ).toList();
    expect(events.length, 2);
    expect(events.first['nodes'], graph['nodes']);
  });
  test('NDJSON rejects malformed and oversized records', () async {
    for (final text in ['{"broken":', '{}', 'x' * (1024 * 1024 + 1)]) {
      await expectLater(
        WorkflowClient.parse(Stream.value(utf8.encode(text))).drain<void>(),
        throwsFormatException,
      );
    }
  });
  test('workflow_error 透出服务端阶段与可读原因', () async {
    final source = StreamController<List<int>>();
    final api = WorkflowApi(source.stream);
    final controller = WorkflowController(WorkflowClient(api));
    await controller.execute('任务');
    source.add(line({'event': 'workflow_started', 'workflow_id': 'pending'}));
    source.add(
      line({
        'event': 'workflow_error',
        'error': 'decomposition_failed',
        'message': '任务分解失败，请检查输入后重试',
      }),
    );
    await tick();

    expect(controller.state.snapshot.status, 'failed');
    expect(controller.state.error, '任务分解失败，请检查输入后重试');
    expect(controller.state.active, false);
    expect(
      controller.state.events.map((event) => event.type),
      contains('workflow_error'),
    );
    final errorEvent = controller.state.events.last;
    expect(errorEvent.label, '工作流执行失败');
    expect(errorEvent.timeLabel, matches(RegExp(r'\d{2}:\d{2}:\d{2}$')));
    expect(errorEvent.payload['message'], '任务分解失败，请检查输入后重试');
    await source.close();
  });
  test('分解阶段心跳把状态切到正在拆解且不进入事件列表', () async {
    final source = StreamController<List<int>>();
    final api = WorkflowApi(source.stream);
    final controller = WorkflowController(WorkflowClient(api));
    await controller.execute('任务');
    source.add(line({'event': 'workflow_started', 'workflow_id': 'pending'}));
    source.add(
      line({
        'event': 'heartbeat',
        'workflow_id': 'pending',
        'stage': 'decomposing',
      }),
    );
    await tick();

    expect(controller.state.active, true);
    expect(controller.state.snapshot.status, 'decomposing');
    expect(workflowStatusLabel(controller.state.snapshot.status), '正在拆解任务');
    expect(
      controller.state.events.map((event) => event.type),
      isNot(contains('heartbeat')),
    );
    await source.close();
  });
  test(
    'incremental nodes and terminal result absorb late events with one POST',
    () async {
      final source = StreamController<List<int>>();
      final api = WorkflowApi(source.stream);
      final controller = WorkflowController(WorkflowClient(api));
      await controller.execute('任务');
      await controller.execute('任务');
      expect(api.posts, 1);
      source.add(line(graph));
      source.add(line({'event': 'node_started', 'node_id': 'n1'}));
      await tick();
      expect(controller.state.snapshot.nodes.first.status, 'running');
      source.add(
        line({
          'event': 'node_completed',
          'node_id': 'n1',
          'success': true,
          'data': {'value': 3},
        }),
      );
      await tick();
      expect(controller.state.snapshot.nodes.first.result, {'value': 3});
      source.add(
        line({
          'event': 'workflow_completed',
          'status': 'failed',
          'summary': {'failed_nodes': 1},
        }),
      );
      source.add(line({'event': 'node_started', 'node_id': 'n1'}));
      await tick();
      expect(controller.state.active, false);
      expect(controller.state.snapshot.status, 'failed');
      expect(controller.state.snapshot.nodes.first.status, 'completed');
      await source.close();
      controller.dispose();
    },
  );
  test(
    'local disconnect preserves graph and status recovers without POST',
    () async {
      final source = StreamController<List<int>>();
      final api = WorkflowApi(source.stream);
      final controller = WorkflowController(WorkflowClient(api));
      await controller.execute('任务');
      source.add(line(graph));
      await tick();
      await controller.disconnect();
      expect(controller.state.snapshot.id, 'w1');
      expect(controller.state.snapshot.status, 'disconnected');
      await controller.refresh();
      expect(controller.state.snapshot.status, 'completed');
      expect(api.posts, 1);
      controller.dispose();
      await source.close();
    },
  );
  test(
    'early EOF is disconnected; late status after disposal is ignored',
    () async {
      final pending = Completer<Object?>();
      final controller = WorkflowController(
        WorkflowClient(
          WorkflowApi(Stream.value(line(graph)), statusResult: pending.future),
        ),
      );
      await controller.execute('任务');
      await tick();
      expect(controller.state.snapshot.status, 'disconnected');
      final refresh = controller.refresh();
      controller.dispose();
      pending.complete({'workflow_id': 'w1', 'status': 'completed'});
      await refresh;
    },
  );
  test('local disconnect survives a stream that fails to cancel', () async {
    final source = StreamController<List<int>>(
      onCancel: () => throw const SocketException('connection lost'),
    );
    final api = WorkflowApi(source.stream);
    final controller = WorkflowController(WorkflowClient(api));
    await controller.execute('任务');
    await tick();
    await controller.disconnect();
    expect(controller.state.snapshot.status, 'disconnected');
    controller.dispose();
  });
  testWidgets(
    'compact workflow renders dependencies, errors and local disconnect',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final source = StreamController<List<int>>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            workflowControllerProvider.overrideWith(
              (_) => WorkflowController(
                WorkflowClient(WorkflowApi(source.stream)),
              ),
            ),
          ],
          child: const MaterialApp(home: WorkflowPage()),
        ),
      );
      await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
      await tester.tap(find.byKey(const Key('workflowExecute')));
      await tester.pump();
      source.add(line(graph));
      await tester.pump();
      await tester.pump();
      expect(find.text('依赖：n1'), findsOneWidget);
      await tester.tap(find.text('断开本地连接'));
      await tester.pumpAndSettle();
      expect(find.textContaining('本地连接已断开'), findsOneWidget);
      // 断开只切断本地订阅，任务描述必须保留，供「查询状态」或恢复后复用。
      final editable = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('workflowInput')),
          matching: find.byType(EditableText),
        ),
      );
      expect(editable.controller.text, '任务');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      expect(source.hasListener, false);
      unawaited(source.close());
      await tester.pump();
    },
  );

  testWidgets('失败节点展示具体原因且摘要不再自相矛盾', (tester) async {
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = StreamController<List<int>>();
    final controller = WorkflowController(
      WorkflowClient(WorkflowApi(source.stream)),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [workflowControllerProvider.overrideWith((_) => controller)],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(
      line({
        'event': 'task_graph_generated',
        'workflow_id': 'w1',
        'nodes': [
          {
            'id': 'node_1',
            'type': 'file_processing',
            'params': {'operation': 'create', 'path': 'hello.txt'},
          },
        ],
      }),
    );
    source.add(line({'event': 'node_started', 'node_id': 'node_1'}));
    source.add(
      line({
        'event': 'node_failed',
        'node_id': 'node_1',
        'success': false,
        'error': 'Invalid params: Invalid operation: create',
      }),
    );
    source.add(
      line({
        'event': 'workflow_error',
        'error': 'execution_failed',
        'message': 'Invalid params: Invalid operation: create',
        'summary': {
          'total_nodes': 1,
          'completed_nodes': 0,
          'pending_nodes': 0,
          'successful_nodes': 0,
          'failed_nodes': 1,
          'skipped_nodes': 0,
          'completion_rate': 0.0,
        },
      }),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.textContaining('节点执行失败：Invalid params: Invalid operation: create'),
      findsOneWidget,
    );
    expect(find.text('已完成节点：0'), findsOneWidget);
    expect(find.text('完成率：0.0%'), findsOneWidget);
    expect(find.text('失败节点：1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('节点任务输入与执行结果都把正文和路由字段分开渲染', (tester) async {
    final source = StreamController<List<int>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workflowControllerProvider.overrideWith(
            (_) =>
                WorkflowController(WorkflowClient(WorkflowApi(source.stream))),
          ),
        ],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(
      line({
        'event': 'task_graph_generated',
        'workflow_id': 'w1',
        'nodes': [
          {
            'id': 'n1',
            'type': 'llm_call',
            'params': {
              'content': '请总结下面的需求并输出要点',
              'model': 'Qwen/Qwen3-8B',
              'output_variable': 'summary',
            },
            'result': {
              'content': '要点：先完成登录，再完成列表。',
              'model': 'Qwen/Qwen3-8B',
              'output_variable': 'summary',
            },
            'depends_on': [],
          },
        ],
      }),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('任务输入'));
    // The execute stream stays active, so the indeterminate progress bar never
    // settles; pump the expansion animation directly instead.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('请总结下面的需求并输出要点'), findsOneWidget);
    expect(find.text('模型：Qwen/Qwen3-8B'), findsNWidgets(2));
    expect(find.text('输出变量：summary'), findsNWidgets(2));
    expect(find.text('要点：先完成登录，再完成列表。'), findsOneWidget);
    expect(find.text('执行结果'), findsOneWidget);
    expect(find.textContaining('"content"'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('执行结果列出产物并支持内联预览', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = StreamController<List<int>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workflowControllerProvider.overrideWith(
            (_) =>
                WorkflowController(WorkflowClient(WorkflowApi(source.stream))),
          ),
        ],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(
      line({
        'event': 'task_graph_generated',
        'workflow_id': 'w1',
        'nodes': [
          {
            'id': 'n1',
            'type': 'code_execution',
            'params': {'code': 'open("hello.txt", "w").write("Hello, World!")'},
            'result': {
              'stdout': '',
              'stderr': '',
              'exit_code': 0,
              'language': 'python',
              'artifacts': [
                {
                  'name': 'hello.txt',
                  'size': 13,
                  'mime': 'text/plain',
                  'path': 'n1_abc/hello.txt',
                  'content': 'Hello, World!',
                },
              ],
            },
            'depends_on': [],
          },
        ],
      }),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('产物（1）'), findsOneWidget);
    expect(find.text('hello.txt'), findsOneWidget);
    expect(find.text('13 B'), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);
    expect(find.text('保存到下载目录'), findsOneWidget);
    expect(find.textContaining('"artifacts"'), findsNothing);

    await tester.ensureVisible(find.text('预览'));
    await tester.tap(find.text('预览'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Hello, World!'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('超长执行结果放在有界内部滚动区并提供复制按钮', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = StreamController<List<int>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workflowControllerProvider.overrideWith(
            (_) =>
                WorkflowController(WorkflowClient(WorkflowApi(source.stream))),
          ),
        ],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    final longText = List.generate(400, (i) => '第 $i 行输出内容').join('\n');
    source.add(
      line({
        'event': 'task_graph_generated',
        'workflow_id': 'w1',
        'nodes': [
          {
            'id': 'n1',
            'type': 'code_execution',
            'params': {'code': 'print(...)'},
            'result': {'stdout': longText},
            'depends_on': [],
          },
        ],
      }),
    );
    await tester.pump();
    await tester.pump();

    // 复制按钮存在。
    expect(find.byKey(const Key('workflowResultCopy')), findsOneWidget);
    // 结果区有界，且内部可滚动（不会把外层页面高度撑爆、也不会锁死拖拽）。
    final panel = find.byKey(const Key('workflowResultScroll'));
    expect(panel, findsOneWidget);
    final box = tester.getSize(panel);
    expect(box.height, lessThanOrEqualTo(320));
    expect(
      find.descendant(of: panel, matching: find.byType(Scrollable)),
      findsAtLeastNWidgets(1),
    );

    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('工作流结果摘要按字段渲染而不是裸 JSON', (tester) async {
    final source = StreamController<List<int>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workflowControllerProvider.overrideWith(
            (_) =>
                WorkflowController(WorkflowClient(WorkflowApi(source.stream))),
          ),
        ],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(
      line({
        'event': 'task_graph_generated',
        'workflow_id': 'w1',
        'nodes': const [],
      }),
    );
    source.add(
      line({
        'event': 'workflow_completed',
        'status': 'completed',
        'summary': {
          'workflow_id': 'w1',
          'total_nodes': 4,
          'completed_nodes': 4,
          'pending_nodes': 0,
          'successful_nodes': 3,
          'failed_nodes': 0,
          'skipped_nodes': 1,
          'completion_rate': 1.0,
        },
      }),
    );
    for (var index = 0; index < 5; index++) {
      await tester.pump();
    }

    expect(find.text('结果摘要'), findsOneWidget);
    expect(find.text('工作流 ID：w1'), findsOneWidget);
    expect(find.text('节点总数：4'), findsOneWidget);
    expect(find.text('完成率：100.0%'), findsOneWidget);
    expect(find.textContaining('"total_nodes"'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('空任务不会发起执行', (tester) async {
    final container = ProviderContainer(
      overrides: [
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(ThrowingSendApi())),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    expect(find.text('请输入任务描述'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('填入合法任务描述后清掉「请输入任务描述」红字', (tester) async {
    final container = ProviderContainer(
      overrides: [
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(ThrowingSendApi())),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    expect(find.text('请输入任务描述'), findsOneWidget);

    // 用户开始输入后应即时重新校验，红字消失。
    await tester.enterText(find.byKey(const Key('workflowInput')), '有效任务');
    await tester.pump();
    expect(find.text('请输入任务描述'), findsNothing);
  });

  testWidgets('提交后主动收起焦点，不会跳到超时秒输入框', (tester) async {
    final source = StreamController<List<int>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workflowControllerProvider.overrideWith(
            (_) =>
                WorkflowController(WorkflowClient(WorkflowApi(source.stream))),
          ),
        ],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('workflowInput')));
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);

    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    // 提交后输入框被禁用，焦点应被主动收起，而不是顺移到超时秒输入框
    // 并弹出数字键盘。
    expect(tester.testTextInput.isVisible, isFalse);

    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('堆叠表单项之间保留间距，浮动标签不压住上方边框', (tester) async {
    final source = StreamController<List<int>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workflowControllerProvider.overrideWith(
            (_) =>
                WorkflowController(WorkflowClient(WorkflowApi(source.stream))),
          ),
        ],
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(2));
    final rects = [for (var i = 0; i < 2; i++) tester.getRect(fields.at(i))]
      ..sort((a, b) => a.top.compareTo(b.top));
    expect(rects[1].top - rects[0].bottom, greaterThanOrEqualTo(8));
    await tester.pumpWidget(const SizedBox());
    unawaited(source.close());
    await tester.pump();
  });

  testWidgets('执行请求网络断开显示未知结果', (tester) async {
    final container = ProviderContainer(
      overrides: [
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(ThrowingSendApi())),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    await tester.pump();
    // The failure now names the root cause (network dropped) instead of a
    // generic line, while still warning that the server side is unknown.
    expect(find.textContaining('网络连接中断'), findsOneWidget);
    expect(find.textContaining('执行结果未知'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('执行中退出再进入不会保留任务图', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = WorkflowApi(source.stream);
    final container = ProviderContainer(
      overrides: [
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(api)),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('状态：连接中'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开工作流'))),
      ),
    );
    await tester.pump();
    expect(source.hasListener, false);
    try {
      source.add(line(graph));
    } on StateError catch (_) {}
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.pump();
    expect(find.text('状态：未开始'), findsOneWidget);
    expect(find.text('依赖：n1'), findsNothing);
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('workflowInput')))
          .controller
          ?.text,
      isEmpty,
    );
  });

  test('读取历史网络断开会失败', () async {
    final api = DeliveryApi(
      (_, __, ___) async => throw const SocketException('connection lost'),
    );
    await expectLater(
      WorkflowClient(api).history(),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
  });

  test('删除历史网络断开会失败', () async {
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/workflow/history/w1');
      expect(method, 'DELETE');
      throw const SocketException('connection lost');
    });
    await expectLater(
      WorkflowClient(api).deleteHistory('w1'),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
  });

  Future<ProviderContainer> pumpWorkflow(
    WidgetTester tester,
    DeliveryApi api, {
    WorkflowCache? cache,
    DownloadsSaver? saver,
  }) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(api),
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(api), cache: cache),
        ),
        if (saver != null) downloadsSaverProvider.overrideWithValue(saver),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    return container;
  }

  Future<void> submitImport(WidgetTester tester) async {
    await tester.tap(find.text('导入工作流'));
    await tester.pump();
    await tester.pump();
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      '{"nodes":[]}',
    );
    await tester.tap(find.text('导入'));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('导入失败保留弹窗与用户输入并显示原文', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/workflow/import');
      expect(method, 'POST');
      expect(body, {'nodes': []});
      throw const SocketException('connection lost');
    });
    await pumpWorkflow(tester, api);
    await submitImport(tester);
    expect(find.text('导入工作流 JSON'), findsOneWidget);
    expect(find.textContaining('导入失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
    );
    expect(field.controller?.text, '{"nodes":[]}');
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入非法 JSON 保持弹窗并提示格式错误', (tester) async {
    var calls = 0;
    final api = DeliveryApi((_, __, ___) async {
      calls++;
      return const <String, Object?>{};
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.text('导入工作流'));
    await tester.pump();
    await tester.pump();
    final field = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(field, '{invalid json');
    await tester.tap(find.text('导入'));
    await tester.pump();

    expect(calls, 0);
    expect(find.text('导入工作流 JSON'), findsOneWidget);
    expect(find.text('JSON 格式错误'), findsOneWidget);
    expect(find.text('请检查括号、引号和逗号'), findsOneWidget);
    expect(find.textContaining('FormatException'), findsNothing);
    final editable = tester.widget<TextField>(field);
    expect(editable.controller?.text, '{invalid json');
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入空内容与非对象 JSON 停留在弹窗', (tester) async {
    final api = DeliveryApi((_, __, ___) async {
      fail('invalid JSON must not reach the backend');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.text('导入工作流'));
    await tester.pump();
    await tester.pump();
    final field = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );

    await tester.tap(find.text('导入'));
    await tester.pump();
    expect(find.text('请输入工作流 JSON'), findsOneWidget);

    await tester.enterText(field, '[1, 2]');
    await tester.tap(find.text('导入'));
    await tester.pump();
    expect(find.text('工作流必须是 JSON 对象'), findsOneWidget);
    expect(find.text('导入工作流 JSON'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入弹窗不再用伪 JSON 占位符冒充已填内容', (tester) async {
    final api = DeliveryApi((_, __, ___) async {
      fail('opening the import dialog must not call the backend');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.text('导入工作流'));
    await tester.pump();
    await tester.pump();

    expect(find.text('{"nodes":[]}'), findsNothing);
    expect(find.text('工作流 JSON'), findsOneWidget);
    expect(find.text('粘贴包含 nodes 的 JSON 对象'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入 JSON 校验失败后修改输入立即清掉提示', (tester) async {
    final api = DeliveryApi((_, __, ___) async {
      fail('invalid JSON must not reach the backend');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.text('导入工作流'));
    await tester.pump();
    await tester.pump();
    final field = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(field, '{invalid json');
    await tester.tap(find.text('导入'));
    await tester.pump();
    expect(find.text('JSON 格式错误'), findsOneWidget);

    await tester.enterText(field, '{"nodes":[]}');
    await tester.pump();
    expect(find.text('JSON 格式错误'), findsNothing);
    expect(find.text('请检查括号、引号和逗号'), findsNothing);
    expect(find.text('导入工作流 JSON'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入成功写回工作流名并关闭弹窗', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/workflow/import');
      expect(method, 'POST');
      expect(body, {'nodes': []});
      return const <String, Object?>{'requirement': '导入的任务'};
    });
    await pumpWorkflow(tester, api);
    await submitImport(tester);
    await tester.pumpAndSettle();

    expect(find.text('导入工作流 JSON'), findsNothing);
    final editable = tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const Key('workflowInput')),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.controller.text, '导入的任务');
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/workflow/import') return pending.future;
      fail('unexpected $path');
    });
    final container = await pumpWorkflow(tester, api);
    await submitImport(tester);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          key: UniqueKey(),
          home: const Scaffold(body: Text('离开工作流')),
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
        child: MaterialApp(key: UniqueKey(), home: const WorkflowPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('导入失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  DeliveryApi streamingApi(
    Stream<List<int>> bytes,
    Future<Object?> Function(String, String, Object?) json,
  ) => DeliveryApi(
    json,
    sendHandle: (request) async {
      expect(request.url.path, '/api/v1/workflow/execute');
      return http.StreamedResponse(bytes, 200);
    },
  );

  Future<void> executeUntilId(
    WidgetTester tester,
    StreamController<List<int>> source,
  ) async {
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(line(graph));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('工作流 ID：w1'), findsOneWidget);
  }

  testWidgets('进度事件显示时间、中文名并可展开 payload', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      fail('unexpected $path');
    });
    await pumpWorkflow(tester, api);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(
      line({
        'event': 'workflow_started',
        'workflow_id': 'w1',
        'timestamp': '2026-11-19T03:20:00',
        'session_id': 's1',
      }),
    );
    source.add(
      line({
        'event': 'workflow_error',
        'workflow_id': 'w1',
        'timestamp': '2026-11-19T03:20:01',
        'error': 'decomposition_failed',
        'message': '任务分解失败',
      }),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('状态：失败'), findsOneWidget);
    final eventsTitle = find.textContaining('进度事件');
    await tester.ensureVisible(eventsTitle);
    await tester.tap(eventsTitle);
    await tester.pumpAndSettle();

    expect(find.text('工作流已启动'), findsOneWidget);
    expect(find.text('工作流执行失败'), findsOneWidget);
    expect(find.textContaining('03:20:00'), findsOneWidget);
    expect(find.textContaining('03:20:01'), findsOneWidget);

    final errorTitle = find.text('工作流执行失败');
    await tester.ensureVisible(errorTitle);
    await tester.tap(errorTitle);
    await tester.pumpAndSettle();
    expect(find.textContaining('decomposition_failed'), findsWidgets);
  });

  testWidgets('导出工作流网络断开显示失败原文', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      expect(path, '/api/v1/workflow/export/w1');
      expect(method, 'GET');
      throw const SocketException('connection lost');
    });
    await pumpWorkflow(tester, api);
    await executeUntilId(tester, source);
    await tester.ensureVisible(find.text('导出工作流'));
    await tester.tap(find.text('导出工作流'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('导出失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('工作流导出'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出中退出再进入会丢掉错误', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final pending = Completer<Object?>();
    final api = streamingApi(source.stream, (path, _, __) async {
      if (path == '/api/v1/workflow/export/w1') return pending.future;
      fail('unexpected $path');
    });
    final container = await pumpWorkflow(tester, api);
    await executeUntilId(tester, source);
    await tester.ensureVisible(find.text('导出工作流'));
    await tester.tap(find.text('导出工作流'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          key: UniqueKey(),
          home: const Scaffold(body: Text('离开工作流')),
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
        child: MaterialApp(key: UniqueKey(), home: const WorkflowPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('导出失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.textContaining('工作流 ID：w1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出工作流可保存到文件', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      expect(path, '/api/v1/workflow/export/w1');
      expect(method, 'GET');
      return {
        'workflow_id': 'w1',
        'nodes': [
          {'id': 'n1', 'type': 'data_transform'},
        ],
      };
    });
    final saver = _RecordingSaver(saved: 'Download/workflow-w1.json');
    await pumpWorkflow(tester, api, saver: saver);
    await executeUntilId(tester, source);
    await tester.ensureVisible(find.text('导出工作流'));
    await tester.tap(find.text('导出工作流'));
    await tester.pump();
    await tester.pump();

    expect(find.text('工作流导出'), findsOneWidget);
    // The save path writes a real temp file, so run the tap in the real zone.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('workflowExportSaveButton')));
      // Poll instead of a fixed delay: the real temp-file write can take
      // longer than 100ms when the whole suite runs loaded.
      for (var i = 0; i < 100 && saver.mimeType == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
    await tester.pump();

    expect(saver.mimeType, 'application/json');
    expect(saver.fileName, endsWith('.json'));
    expect(
      find.textContaining('已保存到 Download/workflow-w1.json'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('查询状态网络断开显示笼统错误', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      expect(path, '/api/v1/workflow/status/w1');
      expect(method, 'GET');
      throw const SocketException('connection lost');
    });
    await pumpWorkflow(tester, api);
    await executeUntilId(tester, source);
    await tester.tap(find.text('断开本地连接'));
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.text('查询状态'));
    await tester.tap(find.text('查询状态'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('状态查询失败'), findsOneWidget);
    expect(find.textContaining('网络连接中断'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('查询状态 404 展示服务端可读原因', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      expect(path, '/api/v1/workflow/status/w1');
      expect(method, 'GET');
      throw StateError('工作流状态不存在或已超过 24 小时保留期（HTTP 404）');
    });
    await pumpWorkflow(tester, api);
    await executeUntilId(tester, source);
    await tester.tap(find.text('断开本地连接'));
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.text('查询状态'));
    await tester.tap(find.text('查询状态'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('状态查询失败'), findsOneWidget);
    expect(find.textContaining('24 小时保留期'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有工作流历史时弹层给出空状态', (tester) async {
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/workflow/history') return {'items': <Object?>[]};
      fail('unexpected $path');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('暂无工作流历史'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('读取历史网络断开显示失败原文', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/workflow/history');
      expect(method, 'GET');
      throw const SocketException('connection lost');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('历史读取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切账号后旧账号的历史弹层不会弹出', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/workflow/history') return pending.future;
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(api)),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete({
      'items': [
        {'workflow_id': 'w1', 'name': '上一账号的工作流', 'status': 'done'},
      ],
    });
    await tester.pumpAndSettle();

    expect(find.text('上一账号的工作流'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切账号后旧账号导入的工作流名不会写进输入框', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/workflow/import') return pending.future;
      fail('unexpected $path');
    });
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(api)),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );
    await submitImport(tester);

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete(const <String, Object?>{'requirement': '上一账号导入的任务'});
    await tester.pumpAndSettle();

    expect(find.text('上一账号导入的任务'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('读取历史中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, _, __) async {
      if (path == '/api/v1/workflow/history') return pending.future;
      fail('unexpected $path');
    });
    final container = await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          key: UniqueKey(),
          home: const Scaffold(body: Text('离开工作流')),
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
        child: MaterialApp(key: UniqueKey(), home: const WorkflowPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('历史读取失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除历史进行中无法再次触发并发请求', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var deletes = 0;
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/workflow/history') {
        return {
          'items': [
            {'workflow_id': 'w1', 'name': '历史一', 'status': 'completed'},
          ],
        };
      }
      expect(path, '/api/v1/workflow/history/w1');
      expect(method, 'DELETE');
      deletes++;
      return pending.future;
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('删除历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除历史'));
    await tester.pump();
    expect(deletes, 1);
    await tester.tap(find.byTooltip('删除历史'), warnIfMissed: false);
    await tester.pump();
    expect(deletes, 1);
    pending.complete(null);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除历史成功后弹层关闭不会带走工作流页', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/workflow/history') {
        return {
          'items': [
            {'workflow_id': 'w1', 'name': '历史一', 'status': 'completed'},
          ],
        };
      }
      expect(path, '/api/v1/workflow/history/w1');
      expect(method, 'DELETE');
      return pending.future;
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('删除历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除历史'));
    await tester.pump();

    // 用户先关掉弹层，删除请求才成功返回。
    Navigator.of(tester.element(find.byTooltip('删除历史'))).pop();
    await tester.pumpAndSettle();
    expect(find.text('历史一'), findsNothing);
    pending.complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(WorkflowPage), findsOneWidget);
    expect(find.byKey(const Key('workflowInput')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除历史网络断开显示失败原文', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/workflow/history') {
        return {
          'items': [
            {'workflow_id': 'w1', 'name': '历史一', 'status': 'completed'},
          ],
        };
      }
      expect(path, '/api/v1/workflow/history/w1');
      expect(method, 'DELETE');
      throw const SocketException('connection lost');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    expect(find.text('历史一'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('删除历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除历史'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('删除失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除历史中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/workflow/history') {
        return {
          'items': [
            {'workflow_id': 'w1', 'name': '历史一', 'status': 'completed'},
          ],
        };
      }
      if (path == '/api/v1/workflow/history/w1') return pending.future;
      fail('unexpected $path');
    });
    final container = await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('删除历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除历史'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          key: UniqueKey(),
          home: const Scaffold(body: Text('离开工作流')),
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
        child: MaterialApp(key: UniqueKey(), home: const WorkflowPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('删除失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('断开本地连接后未完成节点统一标记为已取消', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      fail('unexpected $path');
    });
    await pumpWorkflow(tester, api);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(line(graph));
    source.add(line({'event': 'node_started', 'node_id': 'n1'}));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('断开本地连接'));
    await tester.pump();
    await tester.pump();

    // 已结束的任务图里不再残留「执行中」「等待中」节点。
    expect(find.textContaining('执行中'), findsNothing);
    expect(find.textContaining('等待中'), findsNothing);
    expect(find.textContaining('已取消'), findsNWidgets(2));
    expect(find.textContaining('2/2 已结束'), findsOneWidget);
    expect(find.textContaining('服务端可能仍在运行'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('断开前无工作流 ID 时仍展示查询状态按钮', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      fail('unexpected $path');
    });
    await pumpWorkflow(tester, api);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    // 只发 workflow_started（id 仍为 pending），尚未生成任务图。
    source.add(line({'event': 'workflow_started', 'workflow_id': 'pending'}));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('断开本地连接'));
    await tester.pump();
    await tester.pump();

    // 文案说暂无工作流 ID，但查询入口仍可见（禁用），不再出现「只有两个按钮」。
    expect(find.textContaining('暂无工作流 ID'), findsOneWidget);
    expect(find.text('查询状态'), findsOneWidget);
    final button = tester.widget<OutlinedButton>(
      find.ancestor(
        of: find.text('查询状态'),
        matching: find.byType(OutlinedButton),
      ),
    );
    expect(button.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('App 重启后恢复上次已完成工作流并展示缓存横幅', (tester) async {
    final cache = MemoryWorkflowCache(
      WorkflowCacheEntry(
        snapshot: const WorkflowSnapshot(
          id: 'wf_restored',
          status: 'completed',
          nodes: [
            WorkflowNode(id: 'n1', type: 'llm_call', status: 'completed'),
          ],
          summary: {'completed_nodes': 1},
        ),
        events: [
          WorkflowEvent(
            type: 'workflow_completed',
            timestamp: DateTime(2026, 11, 27, 13),
            payload: const {'event': 'workflow_completed'},
          ),
        ],
        savedAt: DateTime(2026, 11, 27, 13),
        input: '任务',
      ),
    );
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/workflow/status/wf_restored');
      return {
        'workflow_id': 'wf_restored',
        'status': 'completed',
        'task_graph': {
          'nodes': [
            {'id': 'n1', 'type': 'llm_call', 'status': 'completed'},
          ],
        },
        'summary': {'completed_nodes': 1},
      };
    });
    final container = await pumpWorkflow(tester, api, cache: cache);
    await tester.pumpAndSettle();

    final restored = container.read(workflowControllerProvider);
    expect(restored.events.length, 1);
    expect(restored.snapshot.status, 'completed');
    expect(restored.restoredAt, DateTime(2026, 11, 27, 13));
    expect(find.textContaining('已恢复自本地缓存'), findsOneWidget);
    expect(find.text('状态：已完成'), findsOneWidget);
    expect(find.text('任务图：1/1 已结束'), findsOneWidget);
  });

  testWidgets('恢复执行中的工作流后进入轮询并展示断开入口', (tester) async {
    final cache = MemoryWorkflowCache(
      WorkflowCacheEntry(
        snapshot: const WorkflowSnapshot(
          id: 'wf_running',
          status: 'running',
          nodes: [WorkflowNode(id: 'n1', type: 'llm_call', status: 'running')],
        ),
        events: const [],
        savedAt: DateTime.now(),
        input: '任务',
      ),
    );
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/workflow/status/wf_running');
      return {
        'workflow_id': 'wf_running',
        'status': 'running',
        'task_graph': {
          'nodes': [
            {'id': 'n1', 'type': 'llm_call', 'status': 'running'},
          ],
        },
      };
    });
    await pumpWorkflow(tester, api, cache: cache);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('状态：执行中'), findsOneWidget);
    expect(find.text('断开本地连接'), findsOneWidget);
    expect(find.textContaining('已恢复自本地缓存'), findsOneWidget);
  });

  testWidgets('已断开态提供恢复按钮并重新查询服务端', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() => source.close());
    var statusCalls = 0;
    final api = streamingApi(source.stream, (path, method, body) async {
      statusCalls++;
      expect(path, '/api/v1/workflow/status/wf_recover');
      return {
        'workflow_id': 'wf_recover',
        'status': 'completed',
        'task_graph': {'nodes': []},
        'summary': {'completed_nodes': 1},
      };
    });
    await pumpWorkflow(tester, api);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(
      line({'event': 'workflow_started', 'workflow_id': 'wf_recover'}),
    );
    await tester.pump();
    await tester.tap(find.text('断开本地连接'));
    await tester.pump();
    await tester.pump();

    expect(find.text('状态：已断开'), findsOneWidget);
    expect(find.text('恢复'), findsOneWidget);

    await tester.tap(find.text('恢复'));
    await tester.pump();
    await tester.pump();

    expect(statusCalls, 1);
    expect(find.text('状态：已完成'), findsOneWidget);
  });

  testWidgets('失败态提供重试按钮并重新执行原输入', (tester) async {
    var posts = 0;
    final api = DeliveryApi(
      (path, method, body) async => fail('unexpected $path'),
      sendHandle: (request) async {
        posts++;
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              '${jsonEncode({'event': 'workflow_error', 'error': 'execution_failed', 'message': '工作流执行失败，请稍后重试'})}\n',
            ),
          ),
          200,
        );
      },
    );
    await pumpWorkflow(tester, api);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('状态：失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();

    expect(posts, 2);
  });

  testWidgets('点击历史条目进入详情页', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/workflow/history') {
        return {
          'items': [
            {'workflow_id': 'wf_abc', 'name': '历史一', 'status': 'completed'},
          ],
        };
      }
      if (path == '/api/v1/workflow/history/wf_abc') {
        return {
          'workflow_id': 'wf_abc',
          'status': 'completed',
          'request': '写一个 hello world',
          'task_graph': {
            'workflow_id': 'wf_abc',
            'nodes': [
              {'id': 'node_1', 'type': 'llm_call', 'status': 'completed'},
              {
                'id': 'node_2',
                'type': 'file_processing',
                'status': 'completed',
              },
            ],
          },
          'result_summary': '{"completed_nodes": 2, "total_nodes": 2}',
        };
      }
      fail('unexpected $path');
    });
    await pumpWorkflow(tester, api);
    await tester.tap(find.byIcon(Icons.history));
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.text('历史一'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史一'));
    await tester.pumpAndSettle();

    expect(find.textContaining('工作流 wf_abc'), findsOneWidget);
    expect(find.textContaining('写一个 hello world'), findsOneWidget);
    expect(find.textContaining('node_1'), findsOneWidget);
    expect(find.textContaining('node_2'), findsOneWidget);
    expect(find.text('结果摘要'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('执行完成后清空任务描述输入框', (tester) async {
    final source = StreamController<List<int>>();
    addTearDown(() {
      unawaited(source.close());
    });
    final api = streamingApi(source.stream, (path, method, body) async {
      fail('unexpected $path');
    });
    await pumpWorkflow(tester, api);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(line(graph));
    await tester.pump();
    await tester.pump();
    source.add(
      line({
        'event': 'workflow_completed',
        'workflow_id': 'w1',
        'status': 'completed',
        'summary': {'completed_nodes': 2},
      }),
    );
    await tester.pump();
    await tester.pump();

    final editable = tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const Key('workflowInput')),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.controller.text, isEmpty);
    // 程序性清空不应触发「请输入任务描述」红字。
    expect(find.text('请输入任务描述'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('任务描述为空时「执行工作流」按钮置灰，输入后恢复', (tester) async {
    final container = ProviderContainer(
      overrides: [
        workflowControllerProvider.overrideWith(
          (_) => WorkflowController(WorkflowClient(ThrowingSendApi())),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkflowPage()),
      ),
    );

    Opacity buttonOpacity() => tester.widget<Opacity>(
      find
          .ancestor(
            of: find.byKey(const Key('workflowExecute')),
            matching: find.byType(Opacity),
          )
          .first,
    );

    expect(buttonOpacity().opacity, 0.5);
    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.pump();
    expect(buttonOpacity().opacity, 1);
  });
}
