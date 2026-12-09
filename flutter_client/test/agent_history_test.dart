import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:codingmatrix_desktop/application/agent_session_providers.dart';
import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/domain/models/auth_session.dart';
import 'package:codingmatrix_desktop/infrastructure/agent/agent_session_client.dart';
import 'package:codingmatrix_desktop/infrastructure/agent/agent_stream_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/credential_store.dart';
import 'package:codingmatrix_desktop/presentation/agent_history_page.dart';
import 'package:codingmatrix_desktop/presentation/shell_scaffold.dart';
import 'package:codingmatrix_desktop/presentation/snapshot_files_page.dart';

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

void main() {
  final payload = {
    'session_id': 's1',
    'requirement': '历史项目',
    'status': 'completed',
    'output_dir': '42/project',
    'files_generated': 2,
    'files_total': 2,
    'reconnectable': false,
    'updated_at': '2026-01-02T03:04:05.123456',
  };
  AuthController signedIn({bool withSession = true}) {
    final store = CredentialStore();
    return AuthController(
      CloudAuthClient(
        baseUrl: 'https://example.com',
        httpClient: MockClient((_) async => http.Response('', 500)),
        credentialStore: store,
      ),
      store,
      session: withSession
          ? const AuthSession(
              username: 'alice',
              permissionLevel: 'normal',
              accessTokenRef: 'ref',
            )
          : null,
    );
  }

  Map<String, Object> livePayload() => {...payload, 'reconnectable': true};
  test(
    'account change ignores late history from the previous account',
    () async {
      final fixture = Fixture();
      final oldResponse = Completer<http.Response>();
      fixture.business = (_) => oldResponse.future;
      final container = ProviderContainer(
        overrides: [
          credentialStoreProvider.overrideWithValue(fixture.store),
          httpClientProvider.overrideWithValue(fixture.transport),
          cloudAuthClientProvider.overrideWithValue(fixture.auth),
        ],
      );
      addTearDown(container.dispose);
      final auth = container.read(authControllerProvider.notifier);
      await Future<void>.delayed(Duration.zero);
      await auth.login(email: 'alice@example.com', password: 'test-password');
      final subscription = container.listen(agentSessionsProvider, (_, _) {});
      addTearDown(subscription.close);
      await Future<void>.delayed(Duration.zero);
      await auth.logout();
      expect(await container.read(agentSessionsProvider.future), isEmpty);
      fixture.subject = '2';
      fixture.business = (_) async => http.Response('{"sessions":[]}', 200);
      await auth.login(
        email: 'bob@example.com',
        password: 'test-password',
        serviceUrl: 'https://two.example',
      );
      expect(await container.read(agentSessionsProvider.future), isEmpty);
      oldResponse.complete(
        http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'sessions': [payload],
            }),
          ),
          200,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(container.read(agentSessionsProvider).value, isEmpty);
    },
  );
  test('history and detail use authenticated session endpoints', () async {
    final client = AgentSessionClient(
      DeliveryApi((path, method, body) async {
        expect(method, 'GET');
        if (path.contains('/sessions?') || path.endsWith('/sessions')) {
          return {
            'sessions': [payload],
          };
        }
        expect(path, '/api/v1/agent/sessions/s1');
        return payload;
      }),
    );
    expect((await client.list()).single.id, 's1');
    final detail = await client.detail('s1');
    expect(detail.projectPath, '42/project');
    expect(detail.reconnectable, false);
  });

  test(
    'explicit reconnect sends selected session once and never falls back',
    () async {
      final store = CredentialStore();
      final token = store.storeAccessToken('access');
      var calls = 0;
      final client = AgentStreamClient(
        baseUrl: 'https://example.com',
        credentialStore: store,
        httpClient: MockClient((request) async {
          calls++;
          final body = jsonDecode(request.body) as Map;
          expect(body['is_resume'], true);
          expect(body['session_id'], 'chosen-session');
          return http.Response('{}', 409);
        }),
      );
      await expectLater(
        client
            .generate(
              accessTokenRef: token,
              requirement: 'reconnect',
              sessionId: 'chosen-session',
              isResume: true,
            )
            .toList(),
        throwsA(isA<AgentStreamException>()),
      );
      expect(calls, 1);
    },
  );

  testWidgets(
    'history opens finished detail with files and disabled reconnect',
    (tester) async {
      final session = AgentSession.fromJson(payload);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            agentSessionsProvider.overrideWith((_) async => [session]),
            agentSessionDetailProvider('s1').overrideWith((_) async => session),
          ],
          child: const MaterialApp(home: AgentHistoryPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('历史项目'));
      await tester.pumpAndSettle();
      expect(find.text('查看项目文件'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '恢复实时进度'),
      );
      expect(button.onPressed, isNull);
      expect(find.textContaining('状态：已完成'), findsOneWidget);
      expect(find.textContaining('文件：已生成 2/2 个文件'), findsOneWidget);
      expect(find.text('会话已完成，实时进度已结束，可查看项目文件。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('失败会话在列表和详情展示失败原因', (tester) async {
    final failed = AgentSession.fromJson({
      ...payload,
      'status': 'failed',
      'error_message': '模型服务未配置',
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          agentSessionsProvider.overrideWith((_) async => [failed]),
          agentSessionDetailProvider('s1').overrideWith((_) async => failed),
        ],
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('失败原因：模型服务未配置'), findsOneWidget);
    await tester.tap(find.text('历史项目'));
    await tester.pumpAndSettle();
    expect(find.text('失败原因：模型服务未配置'), findsOneWidget);
  });

  testWidgets('加载中网络断开显示重试且不泄露错误', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith(
          (_) async => throw const SocketException('connection lost'),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('加载失败，点击重试'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('历史项目'), findsNothing);
  });

  testWidgets('加载后显示会话标题', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith(
          (_) async => [AgentSession.fromJson(payload)],
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('历史项目'), findsOneWidget);
    expect(find.textContaining('已完成'), findsOneWidget);
    expect(find.textContaining('已生成 2/2 个文件'), findsOneWidget);
    expect(find.textContaining('2026-01-02 03:04'), findsOneWidget);
    expect(find.textContaining('completed'), findsNothing);
    expect(find.textContaining('.123456'), findsNothing);
  });

  testWidgets('取消会话显示中文状态和语义化文件数量', (tester) async {
    final cancelled = AgentSession.fromJson({
      ...payload,
      'status': 'cancelled',
      'files_generated': 0,
      'files_total': 0,
    });
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => [cancelled]),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('已取消'), findsOneWidget);
    expect(find.textContaining('暂无文件产出'), findsOneWidget);
    expect(find.textContaining('0/0'), findsNothing);
    expect(find.textContaining('cancelled'), findsNothing);
  });

  testWidgets('尚未产出的会话不显示 0/1 原始计数', (tester) async {
    final running = AgentSession.fromJson({
      ...payload,
      'status': 'running',
      'files_generated': 0,
      'files_total': 1,
    });
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => [running]),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('待生成 1 个文件'), findsOneWidget);
    expect(find.textContaining('0/1'), findsNothing);
  });

  testWidgets('运行中的会话详情轮询刷新，结束后停止轮询', (tester) async {
    var calls = 0;
    final running = AgentSession.fromJson({
      ...payload,
      'status': 'running',
      'files_generated': 1,
      'files_total': 2,
    });
    final completed = AgentSession.fromJson({
      ...payload,
      'status': 'completed',
      'files_generated': 2,
      'files_total': 2,
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          agentSessionDetailProvider('s1').overrideWith((_) async {
            calls++;
            return calls == 1 ? running : completed;
          }),
        ],
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('运行中'), findsOneWidget);
    expect(find.textContaining('已生成 1/2 个文件'), findsOneWidget);
    expect(calls, 1);

    // 3 秒轮询触发一次刷新，状态收敛到已完成
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('状态：已完成'), findsOneWidget);
    expect(find.textContaining('已生成 2/2 个文件'), findsOneWidget);
    expect(calls, 2);

    // 终态后定时器已取消，不再继续请求
    await tester.pump(const Duration(seconds: 6));
    expect(calls, 2);
  });

  testWidgets('需求文本只是探测 ID 时使用短会话名', (tester) async {
    final probe = AgentSession.fromJson({
      ...payload,
      'session_id': 'desktop-probe-1795165980',
      'requirement': 'desktop-probe-1795165980',
    });
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => [probe]),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('会话 1795165980'), findsOneWidget);
    expect(find.text('desktop-probe-1795165980'), findsNothing);
  });

  testWidgets('其他设备运行的会话说明本机无法恢复并隐藏内部提示', (tester) async {
    final remote = AgentSession.fromJson({
      ...livePayload(),
      'status': 'running',
      'reconnectable': false,
      'recovery_note': '仅重连当前进程的存活任务；已消费事件、决策重放和进程重启续跑暂不支持',
    });
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1').overrideWith((_) async => remote),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('该会话正在其他设备或服务进程中运行，本机只能查看历史，无法恢复实时进度。'), findsOneWidget);
    expect(find.textContaining('仅重连当前进程'), findsNothing);
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '恢复实时进度'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('加载中退出再进入会重新拉取列表', (tester) async {
    var calls = 0;
    final pending = Completer<List<AgentSession>>();
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async {
          calls++;
          if (calls == 1) return pending.future;
          return [AgentSession.fromJson(payload)];
        }),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开会话历史'))),
      ),
    );
    await tester.pump();
    pending.complete([
      AgentSession.fromJson({
        ...payload,
        'session_id': 'old',
        'requirement': '旧会话',
      }),
    ]);
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('历史项目'), findsOneWidget);
    expect(find.text('旧会话'), findsNothing);
    expect(calls, 2);
  });

  testWidgets('详情加载网络断开显示重试且不泄露错误', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1').overrideWith(
          (_) async => throw const SocketException('connection lost'),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('状态查询失败，点击重试'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('历史项目'), findsNothing);
  });

  testWidgets('详情加载 401 提示登录过期而不是状态查询失败', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1').overrideWith(
          (_) async => throw CloudAuthException('登录已失效，请重新登录', statusCode: 401),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('登录已过期，请重新登录'), findsOneWidget);
    expect(find.text('状态查询失败，点击重试'), findsNothing);
  });

  testWidgets('详情加载中退出再进入会重新拉取', (tester) async {
    var calls = 0;
    final pending = Completer<AgentSession>();
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1').overrideWith((_) async {
          calls++;
          if (calls == 1) return pending.future;
          return AgentSession.fromJson(payload);
        }),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开会话详情'))),
      ),
    );
    await tester.pump();
    pending.complete(AgentSession.fromJson({...payload, 'requirement': '旧详情'}));
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('历史项目'), findsOneWidget);
    expect(find.text('旧详情'), findsNothing);
    expect(calls, 2);
  });

  testWidgets('统计进行中无法再次触发并发请求', (tester) async {
    var calls = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            calls++;
            return pending.future;
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('Agent 统计'));
    await tester.pump();
    expect(calls, 4);
    await tester.tap(find.byTooltip('Agent 统计'));
    await tester.pump();
    expect(calls, 4);
    pending.complete(const <String, Object?>{'ok': true});
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('切账号关闭已打开的统计弹层', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => const <String, Object?>{'tokens': '上一账号的统计'},
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('Agent 统计'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Agent 统计'), findsOneWidget);
    expect(find.textContaining('上一账号的统计'), findsWidgets);

    auth.switchAccount('bob');
    await tester.pumpAndSettle();

    expect(find.text('Agent 统计'), findsNothing);
    expect(find.textContaining('上一账号的统计'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切账号后旧账号的统计弹层不会弹出', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async => pending.future),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('Agent 统计'));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete(const <String, Object?>{'tokens': '上一账号的统计'});
    await tester.pumpAndSettle();

    expect(find.text('Agent 统计'), findsNothing);
    expect(find.textContaining('上一账号的统计'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统计读取网络断开会带上异常原文', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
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
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('Agent 统计'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('统计读取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
  });

  testWidgets('清理缓存网络断开会带上异常原文', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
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
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('清理缓存'));
    await tester.pump();
    await tester.tap(find.text('清理'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('缓存清理失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
  });

  testWidgets('切账号后旧账号的缓存清理完成提示不会出现', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, _) async {
            if (path == '/api/v1/agent/cache/clear') return pending.future;
            throw StateError('unexpected $method $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('清理缓存'));
    await tester.pump();
    await tester.tap(find.text('清理'));
    await tester.pump();
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete(const <String, Object?>{});
    await tester.pumpAndSettle();

    expect(find.text('缓存清理请求已提交'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('查看快照进行中无法再次触发并发请求', (tester) async {
    var calls = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path.contains('/snapshots/')) {
              calls++;
              return pending.future;
            }
            throw StateError('unexpected $method $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    expect(calls, 1);
    // Slow snapshot listing (the backend can take >20s) must show progress
    // instead of leaving the button looking idle.
    expect(find.text('正在读取快照…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    // Disabled while busy, so a second tap must not start another request.
    await tester.tap(
      find.byKey(const Key('snapshotButton')),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(calls, 1);
    pending.complete({
      'snapshots': [
        {'tag': 't1', 'id': 't1'},
      ],
    });
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有快照时弹层给出空状态', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, _, __) async {
            if (path.contains('/snapshots/')) return {'snapshots': <Object?>[]};
            throw StateError('unexpected $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('暂无快照'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长快照 ID 单行截断且 tooltip 保留完整值', (tester) async {
    const fullTag = 'agent-desktop-1795415396973-110317-3ff48a86';
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, _, __) async {
            if (path.contains('/snapshots/s1/files')) {
              return {
                'files': ['app/main.py'],
              };
            }
            if (path.contains('/snapshots/s1')) {
              return {
                'snapshots': [
                  {'tag': fullTag, 'message': '会话完成时的项目基线快照'},
                ],
              };
            }
            throw StateError('unexpected $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    const shortTag = 'agent-deskto…3ff48a86';
    expect(find.text(fullTag), findsNothing);
    expect(find.text(shortTag), findsOneWidget);
    final title = tester.widget<Text>(
      find.descendant(of: find.byType(ListTile), matching: find.text(shortTag)),
    );
    expect(title.maxLines, 1);
    expect(title.overflow, TextOverflow.ellipsis);
    final tooltip = tester.widget<Tooltip>(
      find.ancestor(of: find.text(shortTag), matching: find.byType(Tooltip)),
    );
    expect(tooltip.message, fullTag);

    // The snapshot file page must show the same short form instead of wrapping
    // the full tag onto multiple lines (A158).
    await tester.tap(find.text(shortTag));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('快照文件'), findsOneWidget);
    expect(find.text(shortTag), findsOneWidget);
    expect(find.text(fullTag), findsNothing);
    final headerTooltip = tester.widget<Tooltip>(
      find.ancestor(of: find.text(shortTag), matching: find.byType(Tooltip)),
    );
    expect(headerTooltip.message, fullTag);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照卡片可点开查看文件树并预览文件', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, _, __) async {
            if (path.contains('/snapshots/s1/files')) {
              return {
                'files': ['app/main.py', 'requirements.txt'],
              };
            }
            if (path.contains('/snapshots/s1/file')) {
              return {'content': "print('hi')"};
            }
            if (path.contains('/snapshots/s1')) {
              return {
                'snapshots': [
                  {'tag': 'v1', 'message': '会话完成时的项目基线快照'},
                ],
              };
            }
            throw StateError('unexpected $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('v1'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('快照文件'), findsOneWidget);
    expect(find.text('app'), findsOneWidget);
    expect(find.text('requirements.txt'), findsOneWidget);
    await tester.tap(find.text('app'));
    await tester.pumpAndSettle();
    expect(find.text('main.py'), findsOneWidget);
    await tester.tap(find.text('main.py'));
    await tester.pump();
    await tester.pump();
    expect(find.text("print('hi')"), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照文件页恢复按钮提交回滚', (tester) async {
    String? rolledBackTag;
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, __) async {
            if (path.contains('/snapshots/s1/files')) {
              return {
                'files': ['requirements.txt'],
              };
            }
            if (path.contains('/snapshots/s1')) {
              return {
                'snapshots': [
                  {'tag': 'v1', 'message': '基线快照'},
                ],
              };
            }
            if (path.contains('/rollback/')) {
              rolledBackTag = path;
              return {'success': true};
            }
            throw StateError('unexpected $method $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('v1'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // 「恢复此快照」应为整行宽按钮，与页面其余控件对齐。
    final restoreWidth = tester
        .getSize(find.widgetWithText(FilledButton, '恢复此快照'))
        .width;
    expect(restoreWidth, greaterThan(600));
    await tester.tap(find.text('恢复此快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('确认恢复'));
    await tester.pump();
    await tester.pump();
    expect(rolledBackTag, contains('target_tag=v1'));
    await tester.pumpAndSettle();
    // 快照页已关闭，提示必须由仍存活的会话详情页展示出来。
    expect(find.byType(SnapshotFilesPage), findsNothing);
    expect(find.text('已从快照恢复'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切账号后旧账号的快照弹层不会弹出', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, _, __) async {
            if (path.contains('/snapshots/')) return pending.future;
            throw StateError('unexpected $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    pending.complete({
      'snapshots': [
        {'tag': '上一账号的快照', 'id': 't1'},
      ],
    });
    await tester.pumpAndSettle();

    expect(find.text('上一账号的快照'), findsNothing);
    expect(find.byTooltip('回滚'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照读取网络断开会带上异常原文', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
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
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('快照读取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.byKey(const Key('snapshotRetryButton')), findsOneWidget);
  });

  testWidgets('快照读取失败后点击重试可重新加载', (tester) async {
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, _, __) async {
            if (!path.contains('/snapshots/')) {
              throw StateError('unexpected $path');
            }
            calls += 1;
            if (calls == 1) {
              throw const SocketException('connection lost');
            }
            return {
              'snapshots': [
                {'tag': 'retry-tag', 'message': '重试成功'},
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
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('快照读取失败'), findsOneWidget);

    await tester.tap(find.byKey(const Key('snapshotRetryButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(calls, 2);
    expect(find.text('重试成功'), findsOneWidget);
    expect(find.textContaining('快照读取失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照项目目录不存在时给出可操作提示且不暴露会话 ID', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (path, _, __) async => throw CloudAuthException(
              '该会话的项目目录不存在或已被清理（HTTP 404）',
              statusCode: 404,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('快照不可用'), findsOneWidget);
    expect(find.textContaining('请返回工作台重新运行任务'), findsOneWidget);
    expect(find.textContaining('项目目录不存在'), findsNothing);
    expect(find.textContaining('s1'), findsNothing);
  });

  testWidgets('并发限制网络断开会带上异常原文', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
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
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('并发限制'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump();
    expect(find.text('调整并发限制'), findsOneWidget);
    expect(find.textContaining('更新失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('并发限制输入 0 或非数字停留弹窗并提示正整数', (tester) async {
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            calls++;
            return const <String, Object?>{};
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('并发限制'));
    await tester.pump();

    // 字段区必须可滚动，键盘弹起时也能滚到「限制值」。
    expect(find.byKey(const Key('concurrentLimitScroll')), findsOneWidget);

    final valueField = find.descendant(
      of: find.byKey(const Key('concurrentLimitValueField')),
      matching: find.byType(TextField),
    );
    final roleField = find.descendant(
      of: find.byKey(const Key('concurrentLimitRoleField')),
      matching: find.byType(TextField),
    );
    await tester.enterText(valueField, '0');
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('限制值必须为正整数'), findsOneWidget);
    expect(find.text('调整并发限制'), findsOneWidget);

    await tester.enterText(valueField, 'abc');
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('限制值必须为正整数'), findsOneWidget);

    await tester.enterText(roleField, '');
    await tester.enterText(valueField, '1');
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('请输入角色'), findsOneWidget);
    expect(calls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('并发限制修正输入后立即清掉红字与红边框', (tester) async {
    // 键盘弹起后可用高度很小，弹窗需整体可滚动、标题与「角色」标签不重叠。
    tester.view.physicalSize = const Size(360, 420);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // A159：非法值被拦下后，把值改成合法值应立刻清掉错误提示，而不是等再次保存。
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async => const <String, Object?>{}),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('并发限制'));
    await tester.pump();

    final valueField = find.descendant(
      of: find.byKey(const Key('concurrentLimitValueField')),
      matching: find.byType(TextField),
    );
    await tester.enterText(valueField, 'abc');
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('限制值必须为正整数'), findsOneWidget);

    await tester.enterText(valueField, '2');
    await tester.pump();
    expect(find.text('限制值必须为正整数'), findsNothing);
    expect(find.text('调整并发限制'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('并发限制 403 提示无管理员权限而非恢复任务', (tester) async {
    // A160：权限拒绝要给出管理员指引，不能套用「恢复任务」话术。
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => throw CloudAuthException(
              '当前账号无管理员权限，请联系管理员调整（HTTP 403）',
              statusCode: 403,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('并发限制'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump();

    expect(find.text('调整并发限制'), findsOneWidget);
    expect(find.textContaining('当前账号无管理员权限'), findsOneWidget);
    expect(find.textContaining('请确认任务状态后手动恢复'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('普通账号点并发限制前置拦截不打开弹窗', (tester) async {
    // 与自定义 Provider 页一致：normal 账号不应等到填完保存才吃 403。
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authControllerProvider.overrideWith((_) => signedIn()),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async => const <String, Object?>{}),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byTooltip('并发限制（需管理员权限）'));
    await tester.pump();

    expect(find.text('调整并发限制'), findsNothing);
    expect(find.textContaining('当前账号无管理员权限，无法调整并发限制'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('管理员点并发限制可打开调整弹窗', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authControllerProvider.overrideWith(
          (_) => AuthController(
            CloudAuthClient(
              baseUrl: 'https://example.com',
              httpClient: MockClient((_) async => http.Response('', 500)),
              credentialStore: CredentialStore(),
            ),
            CredentialStore(),
            session: const AuthSession(
              username: 'boss',
              permissionLevel: 'admin',
              accessTokenRef: 'ref',
            ),
          ),
        ),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async => const <String, Object?>{}),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byTooltip('并发限制'));
    await tester.pumpAndSettle();

    expect(find.text('调整并发限制'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('键弹起时限制值字段与保存按钮都可达', (tester) async {
    // 真机回归：键盘弹出后「限制值」被取消/保存按钮压住，对话框又划不动。
    // 这里把可用高度压到明显小于弹窗内容，强制出现滚动，验证内容整体可滚
    // 到「限制值」与保存按钮，而不是仅靠内容恰好放得下蒙混通过。
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);

    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async => const <String, Object?>{}),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('并发限制'));
    await tester.pumpAndSettle();

    // 弹起约 250px 键盘，剩余可用高度不足以完整展示弹窗内容。
    tester.view.viewInsets = const FakeViewPadding(bottom: 250);
    await tester.pumpAndSettle();

    final keyboardTop = 480 - 250;
    final valueField = find.descendant(
      of: find.byKey(const Key('concurrentLimitValueField')),
      matching: find.byType(TextField),
    );
    final save = find.byKey(const Key('concurrentLimitSaveButton'));
    // 内容超出可用高度，先滚动到限制值字段，确认可滚到并落在键盘上方。
    await tester.scrollUntilVisible(
      valueField,
      100,
      scrollable: find
          .descendant(
            of: find.byKey(const Key('concurrentLimitScroll')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(valueField).dy, lessThanOrEqualTo(keyboardTop));
    // 继续滚动到保存按钮，确认按钮在键盘上方且可点击。
    await tester.scrollUntilVisible(
      save,
      100,
      scrollable: find
          .descendant(
            of: find.byKey(const Key('concurrentLimitScroll')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(save).dy, lessThanOrEqualTo(keyboardTop));
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('并发限制保存成功关闭弹窗并提示', (tester) async {
    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            expect(
              path,
              '/api/v1/agent/concurrent-limits?role=default&new_limit=5',
            );
            expect(method, 'PUT');
            return const <String, Object?>{'new_limit': 5};
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('并发限制'));
    await tester.pump();
    await tester.enterText(
      find.descendant(
        of: find.byKey(const Key('concurrentLimitValueField')),
        matching: find.byType(TextField),
      ),
      '5',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('调整并发限制'), findsNothing);
    expect(find.text('并发限制已更新'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照回滚网络断开会带上异常原文', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path.contains('/snapshots/')) {
              return {
                'snapshots': [
                  {'tag': 't1', 'message': 'first', 'id': 't1'},
                ],
              };
            }
            throw const SocketException('connection lost');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.byTooltip('回滚'));
    await tester.tap(find.byTooltip('回滚'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('确认'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('回滚失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
  });

  testWidgets('回滚失败后再次成功打开快照会清除旧错误', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path.contains('/rollback/')) {
              throw const SocketException('connection lost');
            }
            return {
              'snapshots': [
                {'tag': 't1', 'message': 'first', 'id': 't1'},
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
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.byTooltip('回滚'));
    await tester.tap(find.byTooltip('回滚'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('确认'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('回滚失败'), findsOneWidget);
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('回滚失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照差异网络断开会带上异常原文', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path.contains('/snapshots/')) {
              return {
                'snapshots': [
                  {'tag': 't1', 'id': 't1'},
                  {'tag': 't2', 'id': 't2'},
                ],
              };
            }
            throw const SocketException('connection lost');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.text('比较最新两个快照'));
    await tester.tap(find.text('比较最新两个快照'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('差异读取失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
  });

  testWidgets('未登录时恢复不会发请求', (tester) async {
    var details = 0;
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith(
          (_) => signedIn(withSession: false),
        ),
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(livePayload())),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            details += 1;
            throw StateError('unexpected $method $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('恢复实时进度'));
    await tester.pump();
    await tester.pump();
    expect(find.text('断开并重连'), findsNothing);
    expect(find.text('恢复未成功，请刷新详情后重试'), findsNothing);
    expect(details, 0);
  });

  testWidgets('恢复SSE网络断开显示恢复未成功且不泄露错误', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => signedIn()),
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(livePayload())),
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
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('恢复实时进度'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('断开并重连'));
    await tester.pump();
    await tester.pump();
    expect(find.text('恢复未成功，请刷新详情后重试'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('恢复时服务端拒绝显示恢复未成功而不是假装成功', (tester) async {
    final store = CredentialStore();
    final tokenRef = store.storeAccessToken('access');
    var streamCalls = 0;
    final container = ProviderContainer(
      overrides: [
        credentialStoreProvider.overrideWithValue(store),
        authControllerProvider.overrideWith(
          (_) => AuthController(
            CloudAuthClient(
              baseUrl: 'https://example.com',
              httpClient: MockClient((_) async => http.Response('', 500)),
              credentialStore: store,
            ),
            store,
            session: AuthSession(
              username: 'alice',
              permissionLevel: 'normal',
              accessTokenRef: tokenRef,
            ),
          ),
        ),
        agentSessionClientProvider.overrideWithValue(
          AgentSessionClient(DeliveryApi((_, __, ___) async => livePayload())),
        ),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => livePayload(),
            sendHandle: (_) async {
              streamCalls++;
              return http.StreamedResponse(
                const Stream<List<int>>.empty(),
                409,
              );
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('恢复实时进度'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('断开并重连'));
    await tester.pump();
    await tester.pump();
    expect(streamCalls, 1);
    expect(find.text('恢复未成功，请刷新详情后重试'), findsOneWidget);
    expect(find.textContaining('HTTP 409'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('恢复中退出再进入会丢掉错误', (tester) async {
    var details = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => signedIn()),
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(livePayload())),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            details += 1;
            return pending.future;
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('恢复实时进度'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('断开并重连'));
    await tester.pump();
    expect(find.text('正在确认'), findsOneWidget);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开会话详情'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('恢复实时进度'), findsOneWidget);
    expect(find.text('恢复未成功，请刷新详情后重试'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(details, 1);
  });

  testWidgets('快照读取中退出再进入会丢掉错误', (tester) async {
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path.contains('/snapshots/')) return pending.future;
            throw StateError('unexpected $method $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开会话详情'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('快照读取失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('查看快照'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快照差异读取中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        agentSessionDetailProvider('s1')
            .overrideWith((_) async => AgentSession.fromJson(payload)),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path.contains('/snapshots/')) {
              return {
                'snapshots': [
                  {'tag': 't1', 'id': 't1'},
                  {'tag': 't2', 'id': 't2'},
                ],
              };
            }
            if (path.contains('/snapshot/diff')) return pending.future;
            throw StateError('unexpected $method $path');
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('查看快照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.text('比较最新两个快照'));
    await tester.tap(find.text('比较最新两个快照'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开会话详情'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AgentSessionDetailPage(id: 's1')),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('差异读取失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('查看快照'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏 ShellScope 下统计与并发限制图标可点击', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer(
      overrides: [
        agentSessionsProvider.overrideWith((_) async => []),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => const <String, Object?>{'ok': true},
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: ShellScope(child: AgentHistoryPage())),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byTooltip('Agent 统计'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Token 用量'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('并发限制'));
    await tester.pump();
    await tester.pump();
    expect(find.text('调整并发限制'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('失败原因在列表底部完整显示且提示已全部加载', (tester) async {
    final failed = AgentSession.fromJson({
      ...payload,
      'status': 'failed',
      'error_message': '模型服务返回 502：上游网关在生成回复时超时，请检查模型服务地址和密钥后重试',
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          agentSessionsProvider.overrideWith((_) async => [failed]),
        ],
        child: const MaterialApp(home: AgentHistoryPage()),
      ),
    );
    await tester.pumpAndSettle();

    // The row must take the space its failure text needs instead of clipping it
    // to a fixed ListTile height at the bottom of the list.
    expect(find.textContaining('上游网关在生成回复时超时'), findsOneWidget);
    expect(find.byKey(const Key('agentSessionsEnd')), findsOneWidget);
    expect(find.text('已全部加载'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('会话列表按页拉取直到 has_more 为 false', () async {
    final calls = <String>[];
    final client = AgentSessionClient(
      DeliveryApi((path, method, body) async {
        calls.add(path);
        if (path.contains('offset=0')) {
          return {
            'sessions': [
              {...payload, 'session_id': 's1'},
              {...payload, 'session_id': 's2'},
            ],
            'total': 3,
            'has_more': true,
          };
        }
        return {
          'sessions': [
            {...payload, 'session_id': 's3'},
          ],
          'total': 3,
          'has_more': false,
        };
      }),
    );

    final sessions = await client.listAll();
    expect(sessions.map((s) => s.id), ['s1', 's2', 's3']);
    expect(calls, hasLength(2));
    expect(calls.first, contains('offset=0'));
    expect(calls.last, contains('offset=2'));
  });
}
