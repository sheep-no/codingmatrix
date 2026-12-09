import 'dart:async';
import 'dart:io';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/model/model_client.dart';
import 'package:codingmatrix_desktop/presentation/model_list_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

const modelItem = {
  'id': 'm1',
  'name': 'GLM-4',
  'model_key': 'glm-4',
  'description': '通用对话',
  'capabilities': ['chat', 'code'],
  'is_default': true,
};

void main() {
  test('列出模型解析 models 字段', () async {
    final client = ModelClient(
      DeliveryApi((path, method, body) async {
        expect(path, '/api/v1/models/');
        expect(method, 'GET');
        return {
          'models': [modelItem],
        };
      }),
    );
    final items = await client.list();
    expect(items.single.name, 'GLM-4');
    expect(items.single.isDefault, isTrue);
    expect(items.single.capabilities, ['chat', 'code']);
  });

  test('列出模型网络断开会失败', () async {
    final client = ModelClient(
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

  test('切换默认模型调用超管接口', () async {
    String? path;
    String? method;
    Object? body;
    final client = ModelClient(
      DeliveryApi((requestPath, requestMethod, requestBody) async {
        path = requestPath;
        method = requestMethod;
        body = requestBody;
        return {'success': true};
      }),
    );
    await client.switchDefault('m2');
    expect(path, '/api/v2/models/default');
    expect(method, 'POST');
    expect(body, {'model_id': 'm2'});
  });

  testWidgets('加载后显示默认模型', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'models': [modelItem],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('GLM-4'), findsOneWidget);
    expect(find.textContaining('通用对话'), findsOneWidget);
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('模型配置只读'), findsOneWidget);
    expect(find.textContaining('当前账号仅可查看'), findsOneWidget);
    await tester.tap(find.byKey(const Key('modelSwitchDefaultAction')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('modelSwitchPermissionDialog')),
      findsOneWidget,
    );
    expect(find.text('默认模型由超级管理员统一配置，当前账号只有查看权限。'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
  });

  testWidgets('超管可通过操作栏切换默认模型', (tester) async {
    var defaultId = 'm1';
    Map<String, Object?> model(String id, String name, bool isDefault) => {
      'id': id,
      'name': name,
      'model_key': id,
      'description': '$name 描述',
      'capabilities': const ['chat'],
      'is_default': isDefault,
    };
    final auth = ModuleAuth(Fixture())
      ..switchAccount('root', level: 'superadmin');
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((path, method, body) async {
            if (path == '/api/v1/models/') {
              return {
                'models': [
                  model('m1', 'GLM-4', defaultId == 'm1'),
                  model('m2', 'Qwen3', defaultId == 'm2'),
                ],
              };
            }
            expect(path, '/api/v2/models/default');
            expect(method, 'POST');
            expect(body, {'model_id': 'm2'});
            defaultId = 'm2';
            return {'success': true};
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('modelSwitchDefaultAction')), findsOneWidget);
    expect(find.textContaining('可通过右上角切换'), findsOneWidget);

    await tester.tap(find.byKey(const Key('modelSwitchDefaultAction')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('modelSwitchDialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('modelDefaultOption_m2')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('modelDefaultConfirm')));
    await tester.pumpAndSettle();

    expect(defaultId, 'm2');
    expect(find.text('默认模型已切换为 Qwen3'), findsOneWidget);
    final oldCard = find.ancestor(
      of: find.text('GLM-4'),
      matching: find.byType(Card),
    );
    final newCard = find.ancestor(
      of: find.text('Qwen3'),
      matching: find.byType(Card),
    );
    expect(
      find.descendant(of: oldCard, matching: find.text('默认')),
      findsNothing,
    );
    expect(
      find.descendant(of: newCard, matching: find.text('默认')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换账号清空旧模型并重新拉列表', (tester) async {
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
                    'models': [
                      {
                        'id': 'old',
                        'name': '旧模型',
                        'model_key': 'old',
                        'description': '旧',
                      },
                    ],
                  }
                : {
                    'models': [modelItem],
                  };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('旧模型'), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pumpAndSettle();

    expect(find.text('旧模型'), findsNothing);
    expect(find.text('GLM-4'), findsOneWidget);
    expect(lists, 2);
  });

  testWidgets('切换账号关闭默认模型弹窗并收回切换权限', (tester) async {
    final auth = ModuleAuth(Fixture())
      ..switchAccount('root', level: 'superadmin');
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi(
            (_, __, ___) async => {
              'models': [modelItem],
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('modelSwitchDefaultAction')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('modelSwitchDialog')), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('modelSwitchDialog')), findsNothing);
    expect(find.textContaining('当前账号仅可查看'), findsOneWidget);

    await tester.tap(find.byKey(const Key('modelSwitchDefaultAction')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('modelSwitchPermissionDialog')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换账号时旧账号未完成的加载不会卡住新账号', (tester) async {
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
              'models': [modelItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    expect(find.text('GLM-4'), findsOneWidget);
    expect(lists, 2);

    pending.complete({
      'models': [
        {'id': 'old', 'name': '旧模型', 'model_key': 'old', 'description': '旧'},
      ],
    });
    await tester.pump();
    await tester.pump();

    expect(find.text('旧模型'), findsNothing);
    expect(find.text('GLM-4'), findsOneWidget);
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
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('GLM-4'), findsNothing);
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
              'models': [modelItem],
            };
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开模型列表'))),
      ),
    );
    await tester.pump();
    pending.complete({
      'models': [
        {'id': 'old', 'name': '旧模型', 'model_key': 'old', 'description': '应丢弃'},
      ],
    });
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('GLM-4'), findsOneWidget);
    expect(find.text('旧模型'), findsNothing);
    expect(calls, 2);
  });

  testWidgets('刷新进行中无法再次触发并发请求', (tester) async {
    var calls = 0;
    final pending = Completer<Object?>();
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          DeliveryApi((_, __, ___) async {
            calls++;
            if (calls == 1) {
              return {
                'models': [modelItem],
              };
            }
            return pending.future;
          }),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ModelListPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('GLM-4'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.refresh));
    await tester.tap(find.byIcon(Icons.refresh), warnIfMissed: false);
    await tester.pump();
    expect(calls, 2);

    pending.complete({
      'models': [modelItem],
    });
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
