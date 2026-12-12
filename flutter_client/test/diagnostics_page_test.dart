import 'dart:convert';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/presentation/diagnostics_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'agent_delivery_test.dart' show DeliveryApi;

void main() {
  testWidgets('诊断页展示设备、服务端与原始时间戳', (tester) async {
    final transport = MockClient((request) async {
      expect(request.url.path, '/api/v1/health');
      return http.Response(
        jsonEncode({
          'status': 'healthy',
          'timestamp': '2026-11-27T00:20:23.307076+00:00',
          'version': '5.15.0',
        }),
        200,
      );
    });
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/agent/sessions');
      return {
        'sessions': [
          {
            'session_id': 's1',
            'requirement': 'make a hello world script',
            'updated_at': '2026-11-27T00:20:23.307076',
          },
        ],
      };
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiBaseUrlProvider.overrideWith((ref) => 'https://example.com'),
          httpClientProvider.overrideWithValue(transport),
          authenticatedClientProvider.overrideWithValue(api),
        ],
        child: const MaterialApp(home: DiagnosticsPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('系统诊断'), findsOneWidget);
    expect(find.text('设备'), findsOneWidget);
    expect(find.text('服务端'), findsOneWidget);
    expect(find.text('时间戳原始值'), findsOneWidget);
    expect(
      find.text('2026-11-27T00:20:23.307076+00:00'),
      findsOneWidget,
    );
    expect(find.text('2026-11-27T00:20:23.307076'), findsOneWidget);
    expect(find.text('make a hello world script'), findsOneWidget);
  });
}
