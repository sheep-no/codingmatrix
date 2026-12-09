import 'dart:async';
import 'dart:io';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/application/agent_session_providers.dart';
import 'package:codingmatrix_desktop/application/active_capability.dart';
import 'package:codingmatrix_desktop/infrastructure/agent/agent_session_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/task/task_client.dart';
import 'package:codingmatrix_desktop/presentation/agent_history_page.dart';
import 'package:codingmatrix_desktop/presentation/task_queue_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

const taskItem = {
  'task_id': 't1',
  'task_type': 'ppt',
  'status': 'running',
  'progress': 40,
  'progress_message': '生成中',
};

void main() {
  test('列出任务解析 tasks 字段', () async {
    final client = TaskClient(
      DeliveryApi((path, method, body) async {
        expect(path, '/api/v1/tasks?page=1&page_size=100');
        expect(method, 'GET');
        return {
          'total': 1,
          'tasks': [taskItem],
        };
      }),
    );
    final result = await client.list();
    expect(result.total, 1);
    expect(result.tasks.single['task_id'], 't1');
    expect(result.tasks.single['status'], 'running');
  });

  test('任务总数超过单页时按页拉全，不再截断前面的分组', () async {
    final requested = <String>[];
    final client = TaskClient(
      DeliveryApi((path, method, body) async {
        requested.add(path);
        final page = int.parse(
          RegExp(r'page=(\d+)').firstMatch(path)!.group(1)!,
        );
        if (page == 1) {
          return {
            'total': 3,
            'tasks': [
              {
                'task_id': 'wf-1',
                'task_type': 'workflow',
                'status': 'success',
              },
              {
                'task_id': 'agent-1',
                'task_type': 'agent_graph',
                'status': 'success',
              },
            ],
          };
        }
        return {
          'total': 3,
          'tasks': [
            {
              'task_id': 'ppt-1',
              'task_type': 'ppt_generation',
              'status': 'success',
            },
          ],
        };
      }),
    );
    final result = await client.list();
    expect(result.total, 3);
    expect(result.tasks.map((task) => task['task_id']), [
      'wf-1',
      'agent-1',
      'ppt-1',
    ]);
    expect(requested, [
      '/api/v1/tasks?page=1&page_size=100',
      '/api/v1/tasks?page=2&page_size=100',
    ]);
  });

  test('翻页返回重复任务时按 task_id 去重并停止', () async {
    var calls = 0;
    final client = TaskClient(
      DeliveryApi((path, method, body) async {
        calls++;
        return {
          'total': 5,
          'tasks': [
            {
              'task_id': 'same',
              'task_type': 'workflow',
              'status': 'success',
            },
          ],
        };
      }),
    );
    final result = await client.list();
    expect(result.tasks, hasLength(1));
    expect(result.total, 5);
    // 100 页上限不会真的发出：发现没有下一页增长后立即停止，之后只按
    // 类型做有限次兜底补齐。
    expect(calls, lessThanOrEqualTo(12));
  });

  test('网关忽略 page 时按类型补齐，PPT 分组不再丢失', () async {
    final types = <String>[];
    final client = TaskClient(
      DeliveryApi((path, method, body) async {
        final type = RegExp(
          r'task_type=([^&]+)',
        ).firstMatch(path)?.group(1);
        if (type != null) {
          types.add(Uri.decodeQueryComponent(type));
          if (type == 'ppt_generation') {
            return {
              'total': 1,
              'tasks': [
                {
                  'task_id': 'ppt-1',
                  'task_type': 'ppt_generation',
                  'status': 'success',
                },
              ],
            };
          }
          return {'total': 0, 'tasks': <Object?>[]};
        }
        // 模拟忽略 page 参数的网关：任何页都只返回第一页。
        return {
          'total': 3,
          'tasks': [
            {
              'task_id': 'wf-1',
              'task_type': 'workflow',
              'status': 'success',
            },
            {
              'task_id': 'agent-1',
              'task_type': 'agent_graph',
              'status': 'success',
            },
          ],
        };
      }),
    );
    final result = await client.list();
    expect(result.total, 3);
    expect(result.tasks.map((task) => task['task_id']), [
      'wf-1',
      'agent-1',
      'ppt-1',
    ]);
    expect(types, contains('ppt_generation'));
  });

  test('列出任务网络断开会失败', () async {
    final client = TaskClient(
      DeliveryApi(
        (_, __, ___) async => throw const SocketException('connection lost'),
      ),
    );
    await expectLater(
      client.list(),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
  });

  testWidgets('加载后显示运行中的任务', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'tasks': [taskItem],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(find.textContaining('生成中'), findsOneWidget);
  });

  testWidgets('智能体任务与其他任务按类型分组展示', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'tasks': [
                {
                  'task_id': 'agent-1',
                  'task_type': 'agent_graph',
                  'status': 'success',
                  'progress': 100,
                  'progress_message': '已完成，生成 3 个文件',
                  'created_at': '2026-11-21T10:01:00Z',
                },
                {
                  'task_id': 'ppt-1',
                  'task_type': 'ppt_generation',
                  'status': 'success',
                  'progress': 100,
                  'created_at': '2026-11-20T10:01:00Z',
                },
                {
                  'task_id': 'wf-1',
                  'task_type': 'workflow',
                  'status': 'success',
                  'progress': 100,
                  'created_at': '2026-11-20T09:01:00Z',
                },
              ],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('智能体任务 · 1'), findsOneWidget);
    expect(find.text('内容生成 · 1'), findsOneWidget);
    // 工作流之前被归到「其他任务」，与真实类型不符；现在有独立分区。
    expect(find.text('工作流 · 1'), findsOneWidget);
    expect(find.text('其他任务 · 1'), findsNothing);
    expect(find.text('智能体任务'), findsOneWidget);
    expect(find.textContaining('已完成 · 3 个文件'), findsOneWidget);
  });

  testWidgets('智能体任务卡片标题只显示类型且点击进入会话详情', (tester) async {
    final session = AgentSession.fromJson({
      'session_id': 'agent-1',
      'requirement': '生成项目',
      'status': 'completed',
      'output_dir': '1/agent-1',
      'files_generated': 3,
      'files_total': 3,
      'reconnectable': false,
      'updated_at': '2026-11-21T10:01:00Z',
    });
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'tasks': [
                {
                  'task_id': 'agent-1',
                  'task_type': 'agent_graph',
                  'status': 'success',
                  'progress': 100,
                  'progress_message': '已完成，生成 3 个文件',
                  'created_at': '2026-11-21T10:01:00Z',
                },
              ],
            },
          ),
        ),
        agentSessionDetailProvider('agent-1').overrideWith((_) async => session),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    // 标题只留类型，状态交给副标题，避免「已完成」重复。
    expect(find.text('智能体任务'), findsOneWidget);
    expect(find.text('智能体任务 · 已完成'), findsNothing);
    expect(find.textContaining('已完成 · 3 个文件'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('taskCard_agent-1')));
    await tester.pump();
    await tester.pump();

    expect(find.byType(AgentSessionDetailPage), findsOneWidget);
    expect(find.text('会话详情'), findsOneWidget);
  });

  testWidgets('任务卡片标题优先展示完整任务描述并交给两行省略', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'tasks': [
                {
                  'task_id': 'agent-1',
                  'task_type': 'agent_graph',
                  'description': '生成一个待办事项应用，支持增删改查和本地持久化',
                  'status': 'success',
                  'progress': 100,
                  'progress_message': '已完成，生成 3 个文件',
                  'created_at': '2026-11-21T10:01:00Z',
                },
              ],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    // 标题不再按 20 字硬截断，由 Text.maxLines + ellipsis 按实际宽度处理。
    expect(find.text('生成一个待办事项应用，支持增删改查和本地持久化'), findsOneWidget);
    expect(find.text('智能体任务'), findsNothing);
  });

  testWidgets('非智能体任务卡片点击打开任务事件时间线', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              return {
                'events': [
                  {
                    'sequence': 1,
                    'event_type': 'task.updated',
                    'status': 'running',
                    'progress': 40,
                    'created_at': '2026-11-20T03:41:00',
                    'payload': {'progress_message': '正在生成大纲'},
                  },
                ],
              };
            }
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('taskCard_t1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('任务记录'), findsOneWidget);
    expect(find.text('正在生成大纲'), findsOneWidget);
  });

  testWidgets('任务列表用中文类型状态和短标识替代原始字段', (tester) async {
    const raw = {
      'task_id': '11111111-2222-3333-4444-555555555555',
      'task_type': 'ppt_generation',
      'status': 'success',
      'progress': 100,
      'progress_message': 'PPT 生成完成',
      'created_at': '2026-11-20T03:41:00Z',
      'result': {'filename': '11111111-2222-3333-4444-555555555555.pptx'},
    };
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'tasks': [raw],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('PPT 生成'), findsOneWidget);
    expect(find.textContaining('已完成 · 产出：演示文稿.pptx'), findsOneWidget);
    expect(find.textContaining('#55555555'), findsOneWidget);
    expect(find.textContaining('ppt_generation'), findsNothing);
    expect(
      find.textContaining('11111111-2222-3333-4444-555555555555'),
      findsNothing,
    );
    expect(find.textContaining('T03:41:00'), findsNothing);
  });

  testWidgets('取消后的任务不再沿用执行中的进度文案', (tester) async {
    const cancelled = {
      'task_id': 'cancelled-1',
      'task_type': 'ppt_generation',
      'status': 'cancelled',
      'progress': 0,
      'progress_message': '执行中...',
    };
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'tasks': [cancelled],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('PPT 生成'), findsOneWidget);
    expect(find.textContaining('任务已取消，未生成结果'), findsOneWidget);
    expect(find.textContaining('执行中'), findsNothing);
    expect(find.textContaining('0%'), findsNothing);
  });

  testWidgets('刷新按钮能拉到新任务且请求结束后保持可用', (tester) async {
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            calls++;
            return {
              'tasks': [
                {
                  'task_id': calls == 1 ? 'old-1' : 'new-1',
                  'task_type': 'workflow',
                  'status': 'success',
                  'progress': 100,
                  'progress_message': calls == 1 ? '旧任务' : '新任务',
                  'created_at': '2026-12-06T10:00:00Z',
                },
              ],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('旧任务'), findsOneWidget);

    await tester.tap(find.byTooltip('刷新任务列表'));
    await tester.pump();
    await tester.pump();

    expect(calls, 2);
    expect(find.textContaining('新任务'), findsOneWidget);
    expect(find.textContaining('旧任务'), findsNothing);
    final refresh = tester.widget<IconButton>(
      find.ancestor(
        of: find.byIcon(Icons.refresh),
        matching: find.byType(IconButton),
      ).first,
    );
    expect(refresh.onPressed, isNotNull);
  });

  testWidgets('取消任务的时间线不补充生成完成', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              return {'events': <Object?>[]};
            }
            return {
              'tasks': [
                {
                  'task_id': 'wf_cancel',
                  'task_type': 'workflow',
                  'status': 'cancelled',
                  'progress': 0,
                  'progress_message': '任务已取消',
                  'created_at': '2026-12-06T11:07:07',
                  'started_at': '2026-12-06T11:07:07',
                  'completed_at': '2026-12-06T11:07:47',
                },
              ],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('任务记录'), findsOneWidget);
    expect(find.text('任务已取消'), findsOneWidget);
    expect(find.text('生成完成'), findsNothing);
  });

  testWidgets('任务行终态优先于仍显示完成的事件行', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              // 事件表里残留一条 completed 结束帧，但任务最终被取消。
              return {
                'events': [
                  {
                    'sequence': 1,
                    'event_type': 'task.completed',
                    'status': 'success',
                    'created_at': '2026-12-06T11:07:30',
                  },
                ],
              };
            }
            return {
              'tasks': [
                {
                  'task_id': 'wf_mixed',
                  'task_type': 'workflow',
                  'status': 'cancelled',
                  'progress': 0,
                  'progress_message': '任务已取消',
                  'created_at': '2026-12-06T11:07:07',
                  'started_at': '2026-12-06T11:07:07',
                  'completed_at': '2026-12-06T11:07:47',
                },
              ],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('任务记录'), findsOneWidget);
    expect(find.text('任务已取消'), findsOneWidget);
    expect(find.text('生成完成'), findsNothing);
  });

  testWidgets('没有任务时给出空状态而不是空白页', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async => {'tasks': <Object?>[]}),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('暂无任务'), findsOneWidget);
  });

  testWidgets('从其他页切回任务队列会重新拉取列表', (tester) async {
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            calls++;
            return {
              'tasks': [
                {
                  'task_id': 'wf_$calls',
                  'task_type': 'workflow',
                  'status': 'success',
                  'progress': 100,
                  'progress_message': calls == 1 ? '首次任务' : '切回任务',
                  'created_at': '2026-12-06T10:00:00Z',
                },
              ],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeCapabilityProvider.notifier).state = 'tasks';

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('首次任务'), findsOneWidget);

    // 离开任务页后再回来，常驻页面不会重建，但应重新请求。
    container.read(activeCapabilityProvider.notifier).state = 'chat';
    await tester.pump();
    container.read(activeCapabilityProvider.notifier).state = 'tasks';
    await tester.pump();
    await tester.pump();

    expect(calls, 2);
    expect(find.textContaining('切回任务'), findsOneWidget);
  });

  testWidgets('切换账号清空旧任务并重新拉列表', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    var lists = 0;
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            lists++;
            return lists == 1
                ? {
                    'tasks': [
                      {
                        'task_id': 'old',
                        'task_type': 'ppt',
                        'status': 'queued',
                        'progress_message': '旧任务',
                      },
                    ],
                  }
                : {
                    'tasks': [taskItem],
                  };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('旧任务'), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pumpAndSettle();

    expect(find.textContaining('旧任务'), findsNothing);
    expect(find.textContaining('生成中'), findsOneWidget);
    expect(lists, 2);
  });

  testWidgets('切换账号后旧账号的加载结果不会覆盖新列表', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    var lists = 0;
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            lists++;
            if (lists == 1) return pending.future;
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete({
      'tasks': [
        {
          'task_id': 'old',
          'task_type': 'ppt',
          'status': 'queued',
          'progress_message': '旧任务',
        },
      ],
    });
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('旧任务'), findsNothing);
    expect(find.textContaining('生成中'), findsOneWidget);
    expect(lists, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载中网络断开显示错误', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async =>
                throw const SocketException('connection lost'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('PPT 生成'), findsNothing);
  });

  testWidgets('加载中退出再进入会重新拉取列表', (tester) async {
    var calls = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            calls++;
            if (calls == 1) return pending.future;
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开任务队列'))),
      ),
    );
    await tester.pump();
    pending.complete({
      'tasks': [
        {'task_id': 'old', 'task_type': 'old', 'status': 'failed'},
      ],
    });
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(find.byKey(const ValueKey('taskCard_old')), findsNothing);
    expect(calls, 2);
  });

  testWidgets('取消网络断开显示失败原文', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (method == 'DELETE') {
              expect(path, '/api/v1/tasks/t1');
              throw const SocketException('connection lost');
            }
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('取消'));
    await tester.tap(find.byTooltip('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (method == 'DELETE') return pending.future;
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('取消'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开任务队列'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重试进行中无法再次触发并发请求', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const failed = {
      'task_id': 't2',
      'task_type': 'ppt',
      'status': 'failed',
      'progress': 0,
      'progress_message': '失败',
    };
    var retries = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/retry')) {
              retries++;
              return pending.future;
            }
            return {
              'tasks': [failed],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('重试'));
    await tester.tap(find.byTooltip('重试'));
    await tester.pump();
    expect(retries, 1);
    await tester.ensureVisible(find.byTooltip('重试'));
    await tester.tap(find.byTooltip('重试'));
    await tester.pump();
    expect(retries, 1);
    pending.complete(null);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('查看事件进行中无法再次触发并发请求', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var eventCalls = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              eventCalls++;
              return pending.future;
            }
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    expect(eventCalls, 1);
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    expect(eventCalls, 1);
    pending.complete(const <Object?>[]);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有事件时弹层给出空状态', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) return {'events': <Object?>[]};
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('暂无事件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('任务详情用时间线替代原始事件 JSON', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              return {
                'events': [
                  {
                    'sequence': 1,
                    'event_type': 'task.updated',
                    'status': 'running',
                    'progress': 40,
                    'created_at': '2026-11-20T03:41:00',
                    'payload': {'progress_message': '正在生成大纲'},
                  },
                  {
                    'sequence': 2,
                    'event_type': 'completed',
                    'status': 'success',
                    'progress': 100,
                    'created_at': '2026-11-20T03:42:00',
                    'payload': {
                      'filename': '11111111-2222-3333-4444-555555555555.pptx',
                      'source_file': '季度汇报.docx',
                    },
                  },
                ],
              };
            }
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('任务记录'), findsOneWidget);
    expect(find.text('正在生成大纲'), findsOneWidget);
    expect(find.text('进度 40%'), findsOneWidget);
    expect(find.text('生成完成'), findsOneWidget);
    expect(find.text('来源：季度汇报.docx · 产出：演示文稿.pptx'), findsOneWidget);
    expect(find.textContaining('task.updated'), findsNothing);
    expect(find.textContaining('T03:41:00'), findsNothing);
    expect(find.textContaining('filename'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('任务记录合并创建、开始、重试和耗时', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              return {
                'events': [
                  {
                    'sequence': 1,
                    'event_type': 'task.updated',
                    'status': 'running',
                    'progress': 40,
                    'created_at': '2026-11-20T03:41:30',
                    'payload': {'progress_message': '正在生成大纲'},
                  },
                ],
              };
            }
            return {
              'tasks': [
                {
                  'task_id': 't1',
                  'task_type': 'ppt',
                  'status': 'success',
                  'progress': 100,
                  'created_at': '2026-11-20T03:41:00',
                  'started_at': '2026-11-20T03:41:00',
                  'completed_at': '2026-11-20T03:42:00',
                  'retry_count': 1,
                },
              ],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('任务创建'), findsOneWidget);
    expect(find.text('开始执行'), findsOneWidget);
    expect(find.text('重试 1 次'), findsOneWidget);
    expect(find.text('正在生成大纲'), findsOneWidget);
    expect(find.text('生成完成'), findsOneWidget);
    expect(find.text('耗时 1 分钟'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('查看事件网络断开显示失败原文', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) {
              expect(path, '/api/v1/tasks/t1/events');
              throw const SocketException('connection lost');
            }
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('事件读取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('查看事件中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/events')) return pending.future;
            return {
              'tasks': [taskItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('查看事件'));
    await tester.tap(find.byTooltip('查看事件'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开任务队列'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('事件读取失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重试网络断开显示失败原文', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const failed = {
      'task_id': 't2',
      'task_type': 'ppt',
      'status': 'failed',
      'progress': 0,
      'progress_message': '失败',
    };
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/retry')) {
              expect(path, '/api/v1/tasks/t2/retry');
              expect(method, 'POST');
              throw const SocketException('connection lost');
            }
            return {
              'tasks': [failed],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('重试'));
    await tester.tap(find.byTooltip('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重试中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const failed = {
      'task_id': 't2',
      'task_type': 'ppt',
      'status': 'failed',
      'progress': 0,
      'progress_message': '失败',
    };
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path.contains('/retry')) return pending.future;
            return {
              'tasks': [failed],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.byTooltip('重试'));
    await tester.tap(find.byTooltip('重试'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开任务队列'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TaskQueuePage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('PPT 生成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('取消任务的 204 空响应不算失败', () async {
    final f = Fixture();
    await f.login();
    f.business = (request) async {
      expect(request.method, 'DELETE');
      expect(request.url.path, '/api/v1/tasks/t1');
      return http.Response('', 204);
    };

    // The backend cancels with 204 and no body. Decoding that empty body as
    // JSON used to raise "服务响应 JSON 格式错误" even though the cancel had
    // succeeded, so the page reported a failure and kept the stale status.
    await TaskClient(f.api).cancel('t1');
  });

  test('非空但无效的响应体仍是协议错误', () async {
    final f = Fixture();
    await f.login();
    f.business = (_) async => http.Response('not-json', 200);

    await expectLater(
      TaskClient(f.api).cancel('t1'),
      throwsA(
        isA<CloudAuthException>().having(
          (error) => error.message,
          'message',
          '服务响应 JSON 格式错误',
        ),
      ),
    );
  });
}
