// Live two-turn chat check.
// Skipped unless LIVE_CHAT_TOKEN is provided, so the default suite stays offline.
import 'dart:convert';
import 'dart:io';

import 'package:codingmatrix_desktop/application/chat_controller.dart';
import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/authenticated_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/credential_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// Uses a real bearer token while bypassing the login/refresh path.
class _LiveChatApi extends AuthenticatedClient {
  _LiveChatApi(this.baseUrl, this.token)
    : super(
        CloudAuthClient(
          baseUrl: baseUrl,
          httpClient: http.Client(),
          credentialStore: CredentialStore(),
        ),
        http.Client(),
      );

  final String baseUrl;
  final String token;
  final _client = http.Client();
  final requests = <Map<String, dynamic>>[];

  @override
  Future<Stream<List<int>>> sendJsonStream(String path, Object body) async {
    requests.add(Map<String, dynamic>.from(body as Map));
    final request = http.Request('POST', Uri.parse('$baseUrl$path'));
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Content-Type'] = 'application/json';
    request.headers['Accept'] = 'text/plain';
    request.body = jsonEncode(body);
    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final error = await response.stream.bytesToString();
      throw StateError('chat HTTP ${response.statusCode}: $error');
    }
    return response.stream;
  }
}

void main() {
  final baseUrl = Platform.environment['LIVE_BACKEND_URL'];
  final token = Platform.environment['LIVE_CHAT_TOKEN'];
  final enabled =
      baseUrl != null &&
      baseUrl.isNotEmpty &&
      token != null &&
      token.isNotEmpty;

  test('two live turns reuse the conversation and finish both streams', () async {
    final api = _LiveChatApi(baseUrl!, token!);
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    final controller = container.read(chatControllerProvider.notifier);

    await controller.send('只回复：甲', streaming: true);
    final first = container.read(chatControllerProvider);
    expect(first.loading, isFalse);
    expect(first.error, isNull);
    expect(first.conversationId, isNotNull);
    expect(first.messages.last.fromUser, isFalse);

    await controller.send('只回复：乙', streaming: true);
    final second = container.read(chatControllerProvider);
    expect(api.requests, hasLength(2));
    expect(api.requests.last['conversation_id'], first.conversationId);
    expect(second.loading, isFalse);
    expect(second.error, isNull);
    expect(second.conversationId, first.conversationId);
    expect(second.messages.where((message) => !message.fromUser), hasLength(2));
  }, skip: enabled ? false : 'set LIVE_BACKEND_URL and LIVE_CHAT_TOKEN');
}
