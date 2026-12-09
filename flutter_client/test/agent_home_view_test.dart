import 'dart:async';
import 'dart:convert';
import 'dart:ui' show CheckedState;

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/application/workbench_controller.dart';
import 'package:codingmatrix_desktop/domain/models/auth_session.dart';
import 'package:codingmatrix_desktop/domain/models/unified_models.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/credential_store.dart';
import 'package:codingmatrix_desktop/presentation/agent_decision_page.dart';
import 'package:codingmatrix_desktop/presentation/workbench_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// The workbench shell opens the `agent` capability first, so pumping
// WorkbenchPage renders AgentHomeView by default.
import 'agent_delivery_test.dart' show question;

AuthController _signedInAuth(CredentialStore store, {http.Client? httpClient}) {
  return AuthController(
    CloudAuthClient(
      baseUrl: 'https://example.com',
      httpClient: httpClient ?? MockClient((_) async => http.Response('', 500)),
      credentialStore: store,
    ),
    store,
    session: const AuthSession(
      username: 'alice',
      permissionLevel: 'normal',
      accessTokenRef: 'ref',
    ),
  );
}

Future<void> _pumpHome(
  WidgetTester tester,
  WorkbenchController workbench, {
  http.Client? httpClient,
  bool useMaterial3 = true,
}) async {
  final store = CredentialStore();
  final container = ProviderContainer(
    overrides: [
      authControllerProvider.overrideWith(
        (_) => _signedInAuth(store, httpClient: httpClient),
      ),
      workbenchControllerProvider.overrideWith((_) => workbench),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: ThemeData(useMaterial3: useMaterial3),
        home: const WorkbenchPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('有待决策时展示入口并可进入决策页', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'awaitingDecision'),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'critical_decisions',
        'data': {
          'decisions': [question],
        },
      })}\n\n',
    );
    expect(workbench.state.decisions, isNotEmpty);

    // Material 3 的 ink_sparkle 着色器在无 GPU 的测试环境不可用，关闭后
    // 点击按钮不会触发该着色器。
    await _pumpHome(tester, workbench, useMaterial3: false);
    expect(find.text('处理架构决策'), findsOneWidget);

    await tester.tap(find.text('处理架构决策'));
    await tester.pumpAndSettle();
    expect(find.byType(AgentDecisionPage), findsOneWidget);
  });

  testWidgets('没有待决策时不展示决策入口', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );

    await _pumpHome(tester, workbench);
    expect(find.text('处理架构决策'), findsNothing);
  });

  testWidgets('文件级 completed 和 files_generated 显示为中文', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'progress',
        'data': {'step': 'completed', 'percentage': 14},
      })}\n\n',
    );

    await _pumpHome(tester, workbench);
    expect(find.text('文件生成完成'), findsWidgets);
    expect(find.text('completed'), findsNothing);

    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'progress',
        'data': {'step': 'files_generated', 'percentage': 85},
      })}\n\n',
    );
    await tester.pumpAndSettle();
    expect(find.text('文件已生成'), findsWidgets);
    expect(find.text('files_generated'), findsNothing);
  });

  testWidgets('逐文件进度和阶段只前进不回退', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void progress(Map<String, dynamic> data) {
      workbench.ingestSseChunk(
        'data: ${jsonEncode({'type': 'progress', 'data': data})}\n\n',
      );
    }

    progress({'step': 'specs_completed', 'percentage': 33});
    progress({
      'step': 'start',
      'percentage': 12,
      'current': 1,
      'total': 8,
      'file_path': 'src/main.py',
    });
    expect(workbench.state.task?.progress, 33);
    expect(workbench.state.task?.stage, 'start');

    progress({'step': 'files_generated', 'percentage': 87});
    progress({
      'step': 'start',
      'percentage': 25,
      'current': 2,
      'total': 8,
      'file_path': 'src/app.py',
    });
    expect(workbench.state.task?.progress, 87);
    expect(workbench.state.task?.stage, 'files_generated');

    await _pumpHome(tester, workbench);
    final overview = find.byKey(const Key('agentOverviewCard'));
    expect(
      find.descendant(of: overview, matching: find.text('文件已生成')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: overview, matching: find.text('87%')),
      findsOneWidget,
    );
    expect(find.text('start'), findsNothing);
  });

  testWidgets('文件级 completed 进度不把运行中任务标成已完成', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'progress',
        'data': {'step': 'completed', 'phase': 'analyzing', 'current': 1, 'total': 7, 'percentage': 14.3, 'file_path': 'app/command.py'},
      })}\n\n',
    );

    await _pumpHome(tester, workbench);
    final overview = find.byKey(const Key('agentOverviewCard'));
    expect(
      find.descendant(of: overview, matching: find.text('文件生成完成')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: overview, matching: find.text('已完成')),
      findsNothing,
    );
    expect(
      find.descendant(of: overview, matching: find.text('运行中')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: overview, matching: find.text('14%')),
      findsOneWidget,
    );
  });

  testWidgets('模型与性能事件渲染为可读文本而不是原始 JSON', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'model_info',
        'data': {'agent': '<app.agent.backend_engineer.BackendEngineer object at 0x7f118d560290>', 'model': 'Qwen/Qwen3.5-4B'},
      })}\n\n',
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'performance_metrics',
        'data': {
          'files_generated': 3,
          'llm_calls': 4,
          'total_duration': 12.3,
          'cost': {'total_tokens': 1234, 'completion_tokens': 456, 'total_cost_usd': 0.0012},
        },
      })}\n\n',
    );

    await _pumpHome(tester, workbench);
    expect(find.textContaining('模型 · Qwen/Qwen3.5-4B · 后端工程师'), findsWidgets);
    expect(
      find.textContaining('性能 · 3 个文件 · 12.3s · 4 次调用 · 1234 tokens'),
      findsWidgets,
    );
    expect(find.textContaining('object at 0x'), findsNothing);
    expect(find.textContaining('completion_tokens'), findsNothing);
    expect(find.textContaining('total_cost_usd'), findsNothing);
  });

  testWidgets('性能行文件数取最终产出而不是中途快照', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    // 中途快照只统计到 2 个文件。
    ingest({
      'type': 'performance_metrics',
      'data': {
        'files_generated': 2,
        'llm_calls': 4,
        'total_duration': 12.3,
        'cost': {'total_tokens': 1234},
      },
    });
    // 完成事件给出最终产出 3 个文件。
    ingest({
      'type': 'done',
      'data': {'total_files_created': 3},
    });

    await _pumpHome(tester, workbench);
    expect(find.textContaining('性能 · 3 个文件'), findsWidgets);
    expect(find.textContaining('性能 · 2 个文件'), findsNothing);
  });

  testWidgets('思考碎片合并为段落并保留模型与性能摘要', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    ingest({
      'type': 'model_info',
      'data': {
        'agent':
            '<app.agent.backend_engineer.BackendEngineer object at 0x7f00>',
        'model': 'Qwen/Qwen3.5-4B',
      },
    });
    ingest({
      'type': 'performance_metrics',
      'data': {
        'files_generated': 3,
        'llm_calls': 4,
        'total_duration': 12.3,
        'cost': {'total_tokens': 1234, 'total_cost_usd': 0.0012},
      },
    });
    ingest({
      'type': 'thinking',
      'data': {'agent': 'Architect', 'message': '截为'},
    });
    ingest({
      'type': 'thinking',
      'data': {'agent': 'Architect', 'message': '字符串。'},
    });
    ingest({
      'type': 'thinking',
      'data': {'agent': 'Architect', 'message': '使用相对路径。'},
    });
    // Retried frames with the same stage/percentage must not duplicate rows.
    ingest({
      'type': 'progress',
      'data': {'step': 'integrity_validated', 'percentage': 87},
    });
    ingest({
      'type': 'progress',
      'data': {'step': 'integrity_validated', 'percentage': 87},
    });

    final thinking = workbench.state.events.where(
      (event) => event.type == 'thinking',
    );
    expect(thinking.length, 1);
    expect(thinking.single.data?['message'], '截为字符串。使用相对路径。');
    expect(
      workbench.state.events.where(
        (event) =>
            event.type == 'progress' &&
            event.data?['step'] == 'integrity_validated',
      ),
      hasLength(1),
    );

    await _pumpHome(tester, workbench);
    expect(find.textContaining('思考 · 截为字符串。'), findsOneWidget);
    expect(find.byKey(const Key('agentEventHighlights')), findsOneWidget);
    expect(find.textContaining('模型 · Qwen/Qwen3.5-4B · 后端工程师'), findsWidgets);
    expect(
      find.textContaining('性能 · 3 个文件 · 12.3s · 4 次调用 · 1234 tokens'),
      findsWidgets,
    );
  });

  test('模型与性能事件不会被进度洪流挤出事件日志', () {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    ingest({
      'type': 'model_info',
      'data': {'agent': 'Architect', 'model': 'Qwen/Qwen3.5-4B'},
    });
    ingest({
      'type': 'performance_metrics',
      'data': {'files_generated': 3, 'total_duration': 12.3},
    });
    for (var index = 0; index < 150; index++) {
      ingest({
        'type': 'progress',
        'data': {
          'step': 'start',
          'percentage': 12 + index % 5,
          'current': index,
          'total': 200,
          'file_path': 'lib/file_$index.dart',
        },
      });
    }

    final types = workbench.state.events.map((event) => event.type).toSet();
    expect(types, contains('model_info'));
    expect(types, contains('performance_metrics'));
    expect(workbench.state.events.length, WorkbenchController.maxEvents);
  });

  test('事件行百分比与进度条共用单调源', () {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    ingest({
      'type': 'progress',
      'data': {'step': 'specs_completed', 'percentage': 33},
    });
    ingest({
      'type': 'progress',
      'data': {
        'step': 'start',
        'percentage': 12,
        'current': 1,
        'total': 8,
        'file_path': 'src/main.py',
      },
    });

    // The per-file restart must not rewind the event row either.
    expect(
      workbench.state.events
          .where((event) => event.type == 'progress')
          .map((event) => event.data?['percentage']),
      [33, 33],
    );
  });

  test('思考碎片跨进度帧拼成整句再提交', () {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    ingest({
      'type': 'thinking',
      'data': {'agent': 'Architect', 'message': 'the core, ** command'},
    });
    ingest({
      'type': 'progress',
      'data': {'step': 'start', 'percentage': 40},
    });
    ingest({
      'type': 'thinking',
      'data': {'agent': 'Architect', 'message': ' handlingkwargs) logic for.'},
    });

    final thinking = workbench.state.events
        .where((event) => event.type == 'thinking')
        .toList();
    expect(thinking, hasLength(1));
    expect(
      thinking.single.data?['message'],
      'the core, ** command handlingkwargs) logic for.',
    );
  });

  testWidgets('断线后展示重新连接按钮', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'disconnected'),
    );

    await _pumpHome(tester, workbench);
    expect(find.byKey(const Key('agentReconnectButton')), findsOneWidget);
    expect(find.text('重新连接'), findsOneWidget);
  });

  testWidgets('点击重新连接立即展示正在重连提示', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'disconnected'),
    );
    final completer = Completer<http.Response>();
    await _pumpHome(
      tester,
      workbench,
      httpClient: MockClient((_) => completer.future),
      // Material 3 的 ink_sparkle 着色器在无 GPU 的测试环境不可用，关闭后
      // 点击按钮不会触发该着色器，从而能验证重连反馈。
      useMaterial3: false,
    );

    await tester.tap(find.byKey(const Key('agentReconnectButton')));
    await tester.pump();

    expect(find.text('正在重连…'), findsWidgets);

    completer.complete(http.Response('', 500));
    await tester.pumpAndSettle();
  });

  testWidgets('有项目产物时展示查看入口', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(
        taskId: 't1',
        sessionId: 's1',
        status: 'success',
        resultJson: {'project_path': '1/demo'},
      ),
    );

    await _pumpHome(tester, workbench);
    expect(find.text('查看项目文件'), findsOneWidget);
  });

  testWidgets('没有项目产物时不展示查看入口', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'success'),
    );

    await _pumpHome(tester, workbench);
    expect(find.text('查看项目文件'), findsNothing);
  });

  testWidgets('超长事件正文被截断而不是整体渲染', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    const marker = 'TAIL_MARKER_MUST_NOT_RENDER';
    final frame = jsonEncode({
      'type': 'log',
      'data': {'message': 'x' * 2600 + marker},
    });
    workbench.ingestSseChunk('data: $frame\n\n');

    await _pumpHome(tester, workbench);
    expect(find.textContaining('（已截断'), findsOneWidget);
    expect(find.textContaining(marker), findsNothing);
  });

  testWidgets('运行中展示状态标签、运行 ID 和实时输出', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(
        taskId: 'local-1',
        sessionId: 'run-123',
        status: 'running',
        stage: 'coding',
        progress: 35,
      ),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'progress',
        'data': {'step': 'coding', 'percentage': 35},
      })}\n\n',
    );

    await _pumpHome(tester, workbench);

    expect(find.byKey(const Key('agentRunStatus')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('agentRunStatusChip')),
        matching: find.text('运行中'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('agentRunStageChip')),
        matching: find.text('编码'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('agentOverviewStageChip')),
        matching: find.text('编码'),
      ),
      findsOneWidget,
    );
    expect(find.text('run-123'), findsNWidgets(2));
    expect(find.byKey(const Key('agentOutputStream')), findsOneWidget);
    expect(find.textContaining('进度 · 编码 · 35%'), findsOneWidget);
  });

  testWidgets('完成事件后概览显示中文终态而不是停留生成中', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(
        taskId: 'local-1',
        sessionId: 'run-123',
        status: 'running',
        stage: 'generating_file',
        progress: 90,
      ),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'done',
        'data': {'total_files_created': 2},
      })}\n\n',
    );

    await _pumpHome(tester, workbench);

    final overview = find.byKey(const Key('agentOverviewCard'));
    expect(
      find.descendant(of: overview, matching: find.text('已完成')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: overview, matching: find.text('完成')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: overview, matching: find.text('正在生成文件')),
      findsNothing,
    );
  });

  testWidgets('手机键盘弹出时可滚动查看任务概览并收起键盘', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(
        taskId: 'local-1',
        sessionId: 'run-123',
        status: 'running',
        stage: 'generating_file',
        progress: 35,
      ),
    );

    await _pumpHome(tester, workbench);
    await tester.tap(find.byKey(const Key('requirementField')));
    await tester.pump();
    final focusNode = FocusManager.instance.primaryFocus;
    expect(focusNode?.hasFocus, isTrue);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    final scroll = find.byKey(const Key('agentHomeCompactScroll'));
    // Keep the drag on the outer scroll view; the events card has its own list.
    final dragOrigin = tester.getTopLeft(scroll) + const Offset(8, 40);
    await tester.dragFrom(dragOrigin, const Offset(0, -500));
    await tester.pumpAndSettle();

    expect(focusNode?.hasFocus, isFalse);
    final overview = find.byKey(const Key('agentOverviewCard'));
    for (var i = 0; i < 5; i++) {
      if (tester.getBottomRight(overview).dy <= 340) break;
      await tester.dragFrom(dragOrigin, const Offset(0, -500));
      await tester.pumpAndSettle();
    }
    final bottom = tester.getBottomRight(overview).dy;
    expect(bottom, lessThanOrEqualTo(340));

    // The overview sits at the end of the page; dragging on it must move the
    // outer page instead of being swallowed by a nested scroll view.
    final outer = tester.state<ScrollableState>(
      find.descendant(of: scroll, matching: find.byType(Scrollable)).first,
    );
    final before = outer.position.pixels;
    await tester.dragFrom(tester.getCenter(overview), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(outer.position.pixels, lessThan(before));
    expect(tester.takeException(), isNull);
  });

  testWidgets('任务需求和项目名称在无障碍树中有标签', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await _pumpHome(tester, WorkbenchController());

      expect(
        tester.getSemantics(find.byKey(const Key('requirementField'))).label,
        contains('任务需求'),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('projectNameField'))).label,
        contains('项目名称'),
      );
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('项目名称占位文案保持完整', (tester) async {
    await _pumpHome(tester, WorkbenchController());
    expect(find.text('项目名称（可选）'), findsOneWidget);
    expect(find.textContaining('留空自动生成'), findsNothing);
  });

  testWidgets('空闲时不渲染只有占位文字的运行状态卡', (tester) async {
    await _pumpHome(tester, WorkbenchController());
    expect(find.byKey(const Key('agentRunStatus')), findsNothing);
    expect(find.text('尚未分配'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成选项明确标注可调整并用图标提升可发现性', (tester) async {
    await _pumpHome(tester, WorkbenchController());
    final panel = find.byKey(const Key('generationFlagsPanel'));
    expect(
      find.descendant(of: panel, matching: find.text('可调整')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.byIcon(Icons.tune)),
      findsOneWidget,
    );
  });

  testWidgets('生成选项暴露 checked 语义并可在启用与停用间切换', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      // Material 3 的 ink_sparkle 着色器在无 GPU 的测试环境不可用，关闭后
      // 点击按钮不会触发该着色器。
      await _pumpHome(tester, WorkbenchController(), useMaterial3: false);
      await tester.tap(find.textContaining('生成选项 · 已启用'));
      await tester.pumpAndSettle();

      const flags = <String, String>{
        'review': '代码审查',
        'validation': '结果校验',
        'errorRecovery': '错误恢复',
        'memory': '记忆',
        'skills': 'Skills 技能',
        'specFirst': '先写规格',
        'dependencyGraph': '依赖图',
      };
      for (final entry in flags.entries) {
        final node = tester.getSemantics(
          find.byKey(Key('generationFlag_${entry.key}')),
        );
        expect(node.label, contains(entry.value));
        expect(node.flagsCollection.isButton, isTrue);
        expect(node.flagsCollection.isChecked, CheckedState.isTrue);
      }

      await tester.tap(find.byKey(const Key('generationFlag_review')));
      await tester.pump();
      final review = tester.getSemantics(
        find.byKey(const Key('generationFlag_review')),
      );
      expect(review.flagsCollection.isChecked, CheckedState.isFalse);
      expect(find.text('生成选项 · 已启用 6/7'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('手机首屏展开生成选项后依赖图 chip 完整可见', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // Material 3 的 ink_sparkle 着色器在无 GPU 的测试环境不可用，关闭后
    // 点击按钮不会触发该着色器。
    await _pumpHome(tester, WorkbenchController(), useMaterial3: false);
    await tester.tap(find.textContaining('生成选项 · 已启用'));
    await tester.pumpAndSettle();

    final chip = find.byKey(const Key('generationFlag_dependencyGraph'));
    final card = find
        .ancestor(
          of: find.byKey(const Key('generationFlagsPanel')),
          matching: find.byType(Card),
        )
        .first;
    final chipRect = tester.getRect(chip);
    final cardRect = tester.getRect(card);
    final screenRect = tester.getRect(find.byType(Scaffold).first);
    expect(chipRect.bottom, lessThanOrEqualTo(cardRect.bottom));
    expect(chipRect.bottom, lessThanOrEqualTo(screenRect.bottom));
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成选项标题可点按展开与收起', (tester) async {
    // Material 3 的 ink_sparkle 着色器在无 GPU 的测试环境不可用，关闭后
    // 点击按钮不会触发该着色器。
    await _pumpHome(tester, WorkbenchController(), useMaterial3: false);

    final toggle = find.text('生成选项 · 已启用 7/7');
    expect(toggle, findsOneWidget);
    expect(find.byKey(const Key('generationFlag_review')), findsNothing);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('generationFlag_review')), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('generationFlag_review')), findsNothing);
  });

  testWidgets('生成选项按 3+2+2 排布，依赖图不再单独落单', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _pumpHome(tester, WorkbenchController(), useMaterial3: false);
    await tester.tap(find.textContaining('生成选项 · 已启用'));
    await tester.pumpAndSettle();

    final rows = <double, List<String>>{};
    const flags = <String, String>{
      'review': '代码审查',
      'validation': '结果校验',
      'errorRecovery': '错误恢复',
      'memory': '记忆',
      'skills': 'Skills 技能',
      'specFirst': '先写规格',
      'dependencyGraph': '依赖图',
    };
    for (final entry in flags.entries) {
      final rect = tester.getRect(
        find.byKey(Key('generationFlag_${entry.key}')),
      );
      rows.putIfAbsent(rect.top, () => <String>[]).add(entry.value);
    }
    expect(rows.length, 3);
    final widths = [for (final row in rows.values) row.length]..sort();
    expect(widths, [2, 2, 3]);
    final lastRow = rows.entries.reduce((a, b) => a.key > b.key ? a : b).value;
    expect(lastRow, containsAll(['先写规格', '依赖图']));
    expect(tester.takeException(), isNull);
  });

  testWidgets('工作台开始按钮与需求输入框高度接近', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _pumpHome(tester, WorkbenchController());

    final field = tester.getRect(find.byKey(const Key('requirementField')));
    final button = tester.getRect(
      find.byKey(const Key('startGenerationButton')),
    );
    expect(button.height, greaterThanOrEqualTo(field.height - 8));
    expect(button.height, lessThanOrEqualTo(field.height + 8));
    expect(tester.takeException(), isNull);
  });

  testWidgets('思考事件中的工具调用片段折叠为详情卡片', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    ingest({
      'type': 'thinking',
      'data': {
        'agent': 'Architect',
        'message':
            '我需要先看看项目结构。{"tool": "list_files", "params": {"directory": "."}}',
      },
    });
    // `done` flushes the sentence buffer so the whole thinking message lands
    // in one event.
    ingest({
      'type': 'done',
      'data': {'total_files_created': 0},
    });

    await _pumpHome(tester, workbench);
    // Raw tool-call JSON must never reach the run details.
    expect(find.textContaining('"tool"'), findsNothing);
    expect(find.textContaining('"params"'), findsNothing);
    expect(find.byKey(const Key('agentToolCallDetail')), findsOneWidget);
    expect(find.text('思考 · 工具调用详情'), findsOneWidget);

    await tester.tap(find.text('思考 · 工具调用详情'));
    await tester.pumpAndSettle();
    expect(find.textContaining('工具: list_files'), findsOneWidget);
    expect(find.textContaining('参数: directory=.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ReAct 事件类型映射为中文且不泄漏 react_ 前缀', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    void ingest(Map<String, dynamic> frame) {
      workbench.ingestSseChunk('data: ${jsonEncode(frame)}\n\n');
    }

    ingest({
      'type': 'react_tool_call',
      'data': {
        'message': '调用工具 list_files',
        'tool': 'list_files',
        'params': {'directory': '.'},
        'round': 1,
      },
    });
    ingest({
      'type': 'react_tool_result',
      'data': {
        'message': '工具返回 33 字符',
        'tool': 'list_files',
        'result_count': 0,
        'result_size': 33,
        'round': 1,
      },
    });
    ingest({'type': 'react_unknown_internal', 'data': {}});

    await _pumpHome(tester, workbench);
    expect(find.textContaining('react_'), findsNothing);
    expect(find.textContaining('调用工具 · list files'), findsOneWidget);
    expect(
      find.textContaining('工具结果 · list files · 工具返回 33 字符'),
      findsOneWidget,
    );
    expect(find.text('事件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pipeline_mode 事件显示中文生成模式且不泄漏原始字段名', (tester) async {
    final workbench = WorkbenchController();
    workbench.bindTask(
      const Task(taskId: 't1', sessionId: 's1', status: 'running'),
    );
    workbench.ingestSseChunk(
      'data: ${jsonEncode({
        'type': 'pipeline_mode',
        'data': {'type': 'pipeline_mode', 'engine': 'legacy', 'requested_engine': null, 'incremental': true, 'spec_first': true, 'enable_skills': true, 'skills_injected': true, 'tools': 'frozen', 'frozen_contract': true, 'message': '引擎 legacy · 增量 · 工具 冻结后直写 · Skill 已注入', 'timestamp': 1},
      })}\n\n',
    );

    await _pumpHome(tester, workbench);
    expect(find.textContaining('pipeline_mode'), findsNothing);
    expect(find.textContaining('legacy'), findsNothing);
    expect(
      find.textContaining('生成模式 · 传统引擎 · 模式 增量 · 工具 冻结后直写 · Skill 已注入'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
