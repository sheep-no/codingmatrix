import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/presentation/model_service_hint.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'agent_delivery_test.dart' show DeliveryApi;

const serverFailure = '请求失败（HTTP 500），请确认任务状态后手动恢复';

Map<String, dynamic> serviceStatus({
  bool configured = false,
  bool defaultAvailable = false,
  String defaultName = 'DeepSeek R1',
  int usableKeys = 0,
  int invalidKeys = 0,
  int dynamicProviders = 0,
}) => {
  'default_channel': {
    'available': defaultAvailable,
    'model_id': 'deepseek-r1',
    'model_name': defaultName,
  },
  'user_channels': {
    'dynamic_providers': dynamicProviders,
    'usable_keys': usableKeys,
    'invalid_keys': invalidKeys,
  },
  'configured': configured,
};

class ProbeApi extends DeliveryApi {
  ProbeApi(this.status)
    : super((path, _, __) async {
        if (path == '/api/v1/models/service-status') return status;
        return null;
      });

  final Object? status;
  final paths = <String>[];

  @override
  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) {
    paths.add(path);
    return super.requestJson(path, method: method, body: body, timeout: timeout);
  }
}

/// Simulates the provider key store (Redis) being down: the dynamic provider
/// probe succeeds with an empty list while the key list answers 503.
class StorageDownApi extends DeliveryApi {
  StorageDownApi()
    : super((path, _, __) async {
        if (path == '/api/v1/models/service-status') {
          throw CloudAuthException(
            'Key 存储服务暂不可用，请稍后重试（HTTP 503，GET /api/v1/models/service-status）',
            statusCode: 503,
          );
        }
        return null;
      });
}

Future<void> pumpHint(WidgetTester tester, DeliveryApi api, String error) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
      child: MaterialApp(home: Scaffold(body: ModelServiceHint(error: error))),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('只把模型服务类失败识别为配置问题', () {
    expect(isModelServiceFailure('服务内部错误，请稍后重试'), isTrue);
    expect(isModelServiceFailure('AI 回复生成失败，请稍后重试'), isTrue);
    expect(
      isModelServiceFailure(
        'LLM 流式调用失败: Qwen/Qwen3-8B - All providers failed. '
        'Last error: Provider siliconflow is not configured',
      ),
      isTrue,
    );
    expect(isModelServiceFailure(serverFailure), isTrue);
    expect(isModelServiceFailure('Bad state: AI 服务暂时不可用，请稍后重试'), isTrue);
    expect(isModelServiceFailure('AI 服务暂时不可用，请稍后重试'), isTrue);
    expect(isModelServiceFailure('connection lost'), isFalse);
    expect(isModelServiceFailure(null), isFalse);
  });

  testWidgets('没有可用 provider 时展示未配置模型服务引导', (tester) async {
    final api = ProbeApi(serviceStatus());
    await pumpHint(tester, api, serverFailure);

    expect(find.text('未配置模型服务'), findsOneWidget);
    expect(find.textContaining('还没有可用的模型服务授权'), findsOneWidget);
    expect(find.byKey(const Key('modelServiceConfigureButton')), findsOneWidget);
    expect(find.byKey(const Key('modelServiceRefreshButton')), findsOneWidget);
    expect(find.text(serverFailure), findsNothing);
    expect(api.paths, ['/api/v1/models/service-status']);
  });

  testWidgets('已启用动态 provider 时保留原始错误', (tester) async {
    final api = ProbeApi(serviceStatus(configured: true, dynamicProviders: 1));
    await pumpHint(tester, api, serverFailure);

    expect(find.text('未配置模型服务'), findsNothing);
    expect(find.text(serverFailure), findsOneWidget);
    expect(api.paths, ['/api/v1/models/service-status']);
  });

  testWidgets('只有停用的动态 provider 时由可用 Key 判定已配置', (tester) async {
    final api = ProbeApi(serviceStatus(configured: true, usableKeys: 1));
    await pumpHint(tester, api, serverFailure);

    expect(find.text('未配置模型服务'), findsNothing);
    expect(find.text(serverFailure), findsOneWidget);
  });

  testWidgets('探测失败时不误报未配置', (tester) async {
    final api = ProbeApi('broken');
    await pumpHint(tester, api, serverFailure);

    expect(find.text('未配置模型服务'), findsNothing);
    expect(find.text(serverFailure), findsOneWidget);
  });

  testWidgets('Key 存储 503 时展示存储不可用而非未配置', (tester) async {
    final api = StorageDownApi();
    await pumpHint(tester, api, serverFailure);

    expect(find.text('Key 存储服务暂不可用'), findsOneWidget);
    expect(find.text('未配置模型服务'), findsNothing);
    expect(
      find.byKey(const Key('modelServiceStorageRetryButton')),
      findsOneWidget,
    );
  });

  testWidgets('其他错误不触发探测并直接展示原文', (tester) async {
    final api = ProbeApi(serviceStatus());
    await pumpHint(tester, api, 'connection lost');

    expect(find.text('connection lost'), findsOneWidget);
    expect(find.text('未配置模型服务'), findsNothing);
    expect(api.paths, isEmpty);
  });

  testWidgets('原始错误卡片使用红色描边而不是默认卡片边框', (tester) async {
    final api = ProbeApi(serviceStatus(configured: true));
    await pumpHint(tester, api, serverFailure);

    final card = tester.widget<Card>(
      find.descendant(
        of: find.byType(ModelServiceHint),
        matching: find.byType(Card),
      ).first,
    );
    final shape = card.shape! as RoundedRectangleBorder;
    final side = shape.side;
    final error = Theme.of(
      tester.element(find.byType(ModelServiceHint)),
    ).colorScheme.error;
    expect(side.color.r, closeTo(error.r, 0.001));
    expect(side.color.g, closeTo(error.g, 0.001));
    expect(side.color.b, closeTo(error.b, 0.001));
  });
}
