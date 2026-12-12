import 'package:codingmatrix_desktop/app.dart';
import 'package:codingmatrix_desktop/application/app_error_controller.dart';
import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/credential_store.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/login_draft_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _DraftStore implements LoginDraftStore {
  @override
  Future<LoginDraft?> read() async => null;

  @override
  Future<void> save({required String baseUrl, required String email}) async {}
}

void main() {
  testWidgets('全局错误页替换主界面并支持重新加载', (tester) async {
    final store = CredentialStore();
    final auth = AuthController(
      CloudAuthClient(
        baseUrl: 'https://example.com',
        httpClient: MockClient((_) async => http.Response('', 500)),
        credentialStore: store,
      ),
      store,
    );
    final error = AppErrorController(
      AppErrorState(
        error: StateError('widget tree failed'),
        stackTrace: StackTrace.current,
        reportedAt: DateTime(2026, 11, 20),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appErrorProvider.overrideWith((_) => error),
          authControllerProvider.overrideWith((_) => auth),
          loginDraftStoreProvider.overrideWithValue(_DraftStore()),
        ],
        child: const CodingMatrixApp(),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('appErrorPage')), findsOneWidget);
    expect(find.text('应用界面遇到问题'), findsOneWidget);
    expect(find.textContaining('widget tree failed'), findsOneWidget);

    await tester.tap(find.byKey(const Key('appErrorRetry')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('appErrorPage')), findsNothing);
    expect(find.byKey(const Key('loginButton')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
