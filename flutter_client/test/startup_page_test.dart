import 'package:codingmatrix_desktop/app.dart';
import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/credential_store.dart';
import 'package:codingmatrix_desktop/presentation/startup_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _RestoringAuth extends AuthController {
  _RestoringAuth(CredentialStore store)
    : super(
        CloudAuthClient(
          baseUrl: 'https://example.com',
          httpClient: MockClient((_) async => http.Response('', 500)),
          credentialStore: store,
        ),
        store,
      ) {
    state = const AuthState(isLoading: true, isRestoring: true);
  }
}

void main() {
  testWidgets('启动页展示品牌、状态文案和骨架屏', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: StartupPage()));

    expect(find.byKey(const Key('startupPage')), findsOneWidget);
    expect(find.byKey(const Key('startupBrand')), findsOneWidget);
    expect(find.text('CodingMatrix Agent'), findsOneWidget);
    expect(find.text('正在恢复登录状态…'), findsOneWidget);
    expect(find.byKey(const Key('startupProgress')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('应用恢复会话时使用启动页而不是空白加载圈', (tester) async {
    final store = CredentialStore();
    final auth = _RestoringAuth(store);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authControllerProvider.overrideWith((_) => auth)],
        child: const CodingMatrixApp(),
      ),
    );
    await tester.pump();

    expect(find.byType(StartupPage), findsOneWidget);
    expect(find.text('CodingMatrix Agent'), findsOneWidget);
    expect(find.text('正在恢复登录状态…'), findsOneWidget);
  });

  testWidgets('深色主题的 Snackbar 使用深底浅字保证对比度', (tester) async {
    final store = CredentialStore();
    final auth = _RestoringAuth(store);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authControllerProvider.overrideWith((_) => auth)],
        child: const CodingMatrixApp(),
      ),
    );
    await tester.pump();

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    final snackBarTheme = app.theme!.snackBarTheme;
    expect(snackBarTheme.backgroundColor, const Color(0xFF1F2430));
    expect(snackBarTheme.contentTextStyle?.color, const Color(0xFFF2F0FF));
  });
}
