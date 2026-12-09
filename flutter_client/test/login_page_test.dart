import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/credential_store.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/login_draft_store.dart';
import 'package:codingmatrix_desktop/presentation/login_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String _jwt(String subject) {
  final exp = DateTime.now().add(const Duration(hours: 1));
  return 'header.${base64Url.encode(utf8.encode(jsonEncode({'sub': subject, 'exp': exp.millisecondsSinceEpoch ~/ 1000}))).replaceAll('=', '')}.signature';
}

class MemoryLoginDraftStore implements LoginDraftStore {
  LoginDraft? draft;
  int saves = 0;

  @override
  Future<LoginDraft?> read() async => draft;

  @override
  Future<void> save({required String baseUrl, required String email}) async {
    saves++;
    draft = LoginDraft(baseUrl: baseUrl, email: email);
  }
}

ProviderContainer loginContainer(
  http.Client httpClient, {
  LoginDraftStore? draftStore,
  CredentialStore? credentialStore,
}) {
  final store = credentialStore ?? CredentialStore();
  return ProviderContainer(
    overrides: [
      credentialStoreProvider.overrideWithValue(store),
      httpClientProvider.overrideWithValue(httpClient),
      loginDraftStoreProvider.overrideWithValue(
        draftStore ?? MemoryLoginDraftStore(),
      ),
      authControllerProvider.overrideWith((ref) {
        return AuthController(
          ref.watch(cloudAuthClientProvider),
          ref.watch(credentialStoreProvider),
        );
      }),
    ],
  );
}

class _CorruptSessionStorage implements SessionStorage {
  @override
  Future<String?> read() async => 'not-json';

  @override
  Future<void> write(String value) async {}

  @override
  Future<void> delete() async {}
}

Future<void> pumpLogin(WidgetTester tester, ProviderContainer container) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: LoginPage()),
    ),
  );
  await tester.pump();
}

Future<void> fillLogin(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const Key('baseUrlField')),
    'http://127.0.0.1:8080',
  );
  await tester.enterText(
    find.byKey(const Key('emailField')),
    'alice@example.com',
  );
  await tester.enterText(find.byKey(const Key('passwordField')), 'secret');
}

void useSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  testWidgets('空邮箱不会发起登录请求', (tester) async {
    var calls = 0;
    final container = loginContainer(
      MockClient((_) async {
        calls++;
        throw const SocketException('connection lost');
      }),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    expect(find.text('请输入有效邮箱'), findsOneWidget);
    expect(calls, 0);
  });

  testWidgets('网络断开显示认证连接失败', (tester) async {
    final container = loginContainer(
      MockClient((_) async => throw const SocketException('connection lost')),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('loginError')), findsOneWidget);
    expect(find.text('认证连接失败，请检查网络后重试'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsNothing);
  });

  testWidgets('登录中显示进度并禁用按钮', (tester) async {
    final pending = Completer<http.Response>();
    final container = loginContainer(MockClient((_) => pending.future));
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('loginButton')))
          .onPressed,
      isNull,
    );
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
  });

  testWidgets('登录进行中回车不会重复发起请求', (tester) async {
    var calls = 0;
    final pending = Completer<http.Response>();
    final container = loginContainer(
      MockClient((_) {
        calls++;
        return pending.future;
      }),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    expect(calls, 1);

    tester
        .widget<TextField>(
          find.descendant(
            of: find.byKey(const Key('passwordField')),
            matching: find.byType(TextField),
          ),
        )
        .onSubmitted
        ?.call('secret');
    await tester.pump();
    expect(calls, 1);

    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
  });

  testWidgets('登录中退出再进入会保留错误、地址和邮箱并清空密码', (tester) async {
    final pending = Completer<http.Response>();
    final container = loginContainer(MockClient((_) => pending.future));
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开登录'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await pumpLogin(tester, container);
    await tester.pump();
    expect(find.text('认证连接失败，请检查网络后重试'), findsOneWidget);
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('baseUrlField')))
          .controller
          ?.text,
      'http://127.0.0.1:8080',
    );
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('emailField')))
          .controller
          ?.text,
      'alice@example.com',
    );
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('passwordField')))
          .controller
          ?.text,
      isEmpty,
    );
  });

  testWidgets('冷启动恢复上次填写的地址和邮箱', (tester) async {
    final drafts = MemoryLoginDraftStore()
      ..draft = const LoginDraft(
        baseUrl: 'https://api.example.com',
        email: 'saved@example.com',
      );
    final container = loginContainer(
      MockClient((_) async => throw const SocketException('unused')),
      draftStore: drafts,
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('baseUrlField')))
          .controller
          ?.text,
      'https://api.example.com',
    );
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('emailField')))
          .controller
          ?.text,
      'saved@example.com',
    );
  });

  testWidgets('会话恢复失败红字在输入密码后立即清除', (tester) async {
    final container = loginContainer(
      MockClient((_) async => throw const SocketException('unused')),
      credentialStore: CredentialStore(storage: _CorruptSessionStorage()),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    // 本地会话内容损坏，恢复抛错后进入「会话恢复失败」错误态。
    await container.read(authControllerProvider.notifier).restore();
    await tester.pump();
    expect(find.text('会话恢复失败，请重新登录'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('passwordField')),
      'DeskTest9876',
    );
    await tester.pump();

    expect(find.text('会话恢复失败，请重新登录'), findsNothing);
    expect(find.byKey(const Key('loginError')), findsNothing);
  });

  testWidgets('登录请求发出前持久化地址和邮箱', (tester) async {
    final pending = Completer<http.Response>();
    final drafts = MemoryLoginDraftStore();
    final container = loginContainer(
      MockClient((_) => pending.future),
      draftStore: drafts,
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();

    expect(drafts.saves, 1);
    expect(drafts.draft?.baseUrl, 'http://127.0.0.1:8080');
    expect(drafts.draft?.email, 'alice@example.com');

    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
  });

  testWidgets('网关错误提示包含 HTTP 状态码和请求路径', (tester) async {
    final container = loginContainer(
      MockClient(
        (_) async => http.Response('<html>origin unreachable</html>', 530),
      ),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('loginError')), findsOneWidget);
    expect(find.textContaining('HTTP 530'), findsOneWidget);
    expect(find.textContaining('/api/v1/csrf-token'), findsOneWidget);
  });

  testWidgets('手机宽度与软键盘弹出时不溢出', (tester) async {
    final container = loginContainer(
      MockClient((_) async => throw const SocketException('connection lost')),
    );
    addTearDown(container.dispose);

    useSize(tester, const Size(360, 640));
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);

    await pumpLogin(tester, container);
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.byKey(const Key('loginButton')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();

    expect(find.text('请输入有效邮箱'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('运行期静默过期进入登录页后输入密码会清除红字', (tester) async {
    final container = loginContainer(
      MockClient((request) async {
        if (request.url.path == '/api/v1/csrf-token') {
          return http.Response(
            '{}',
            200,
            headers: {'set-cookie': 'csrf_token=fresh; Path=/; Max-Age=3600'},
          );
        }
        return http.Response(
          jsonEncode({
            'access_token': _jwt('1'),
            'username': 'alice',
            'permission_level': 'normal',
          }),
          200,
          headers: {
            'set-cookie': 'refresh_token=r; Path=/api/v1; Max-Age=3600',
          },
        );
      }),
    );
    addTearDown(container.dispose);

    // 先处于已登录态，随后会话在无人操作时被清空（刷新失败被踢回登录页）。
    await container
        .read(authControllerProvider.notifier)
        .login(
          email: 'alice@example.com',
          password: 'secret',
          serviceUrl: 'http://127.0.0.1:8080',
        );
    container.read(cloudAuthClientProvider).onSessionChanged?.call(null);
    await tester.pump();

    await pumpLogin(tester, container);
    expect(find.text('登录已过期，请重新登录'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('passwordField')),
      'DeskTest9876',
    );
    await tester.pump();

    expect(find.text('登录已过期，请重新登录'), findsNothing);
    expect(find.byKey(const Key('loginError')), findsNothing);
  });

  testWidgets('密码管理器自动填充（直接写 controller）也会清除红字', (tester) async {
    final container = loginContainer(
      MockClient((_) async => throw const SocketException('unused')),
      credentialStore: CredentialStore(storage: _CorruptSessionStorage()),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await container.read(authControllerProvider.notifier).restore();
    await tester.pump();
    expect(find.text('会话恢复失败，请重新登录'), findsOneWidget);

    // 模拟系统自动填充：直接写入 controller，不产生 onChanged 输入事件。
    tester
            .widget<TextFormField>(find.byKey(const Key('passwordField')))
            .controller
            ?.text =
        'DeskTest9876';
    await tester.pump();

    expect(find.text('会话恢复失败，请重新登录'), findsNothing);
    expect(find.byKey(const Key('loginError')), findsNothing);
  });

  testWidgets('未输入时密码框不显示校验红框', (tester) async {
    final container = loginContainer(
      MockClient((_) async => throw const SocketException('unused')),
    );
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    expect(find.text('请输入密码'), findsNothing);
    expect(find.text('请输入 API 地址'), findsNothing);
    expect(find.text('请输入有效邮箱'), findsNothing);

    // Focusing an untouched field must not surface the error either.
    await tester.tap(find.byKey(const Key('passwordField')));
    await tester.pump();
    expect(find.text('请输入密码'), findsNothing);

    // A submit still validates and shows the missing-password error.
    await fillLogin(tester);
    await tester.enterText(find.byKey(const Key('passwordField')), '');
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();
    expect(find.text('请输入密码'), findsOneWidget);
  });

  testWidgets('登录进行中按钮同时显示转圈和登录文字', (tester) async {
    final pending = Completer<http.Response>();
    final container = loginContainer(MockClient((_) => pending.future));
    addTearDown(container.dispose);

    await pumpLogin(tester, container);
    await fillLogin(tester);
    await tester.tap(find.byKey(const Key('loginButton')));
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('登录'), findsOneWidget);
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
  });
}
