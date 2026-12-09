import 'dart:convert';

import 'package:http/http.dart' as http;

import '../auth/cloud_auth_client.dart';
import '../auth/credential_store.dart';
import '../errors/failure_text.dart';

class AgentStreamException implements Exception {
  AgentStreamException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// Opens the authenticated Agent orchestration SSE stream.
class AgentStreamClient {
  AgentStreamClient({
    required this.baseUrl,
    required this.httpClient,
    required this.credentialStore,
    this.streamPath = '/api/v1/agent/orchestrate/stream',
  });

  final String baseUrl;
  final http.Client httpClient;
  final CredentialStore credentialStore;
  final String streamPath;

  /// Opens the SSE response and returns its decoded chunks.
  ///
  /// Unlike [generate], a rejected request (for example a 409 because the task
  /// ended or another subscription is still attached) throws here instead of
  /// surfacing later on the stream, so callers can report the failure.
  Future<Stream<String>> open({
    required String accessTokenRef,
    required String requirement,
    String? projectName,
    String? sessionId,
    bool isResume = false,
    bool enableReview = true,
    bool enableValidation = true,
    bool enableErrorRecovery = true,
    bool enableMemory = true,
    bool enableSkills = true,
    bool specFirst = true,
    bool dependencyGraph = true,
    bool incremental = false,
    String? engine,
    String? projectPath,
    String? apiKeyToken,
    String? providerId,
  }) async {
    final token = credentialStore.read(accessTokenRef);
    if (token == null || token.isEmpty) {
      throw AgentStreamException('登录凭据已失效，请重新登录');
    }

    final request = http.Request('POST', _join(streamPath))
      ..headers['Authorization'] = 'Bearer $token'
      ..headers['Accept'] = 'text/event-stream'
      ..headers['Cache-Control'] = 'no-cache'
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(<String, dynamic>{
        'requirement': requirement,
        'project_name': projectName,
        'session_id': sessionId,
        'is_resume': isResume,
        'enable_review': enableReview,
        'enable_validation': enableValidation,
        'enable_error_recovery': enableErrorRecovery,
        'enable_memory': enableMemory,
        'enable_skills': enableSkills,
        'spec_first': specFirst,
        'dependency_graph': dependencyGraph,
        'incremental': incremental,
        if (engine != null) 'engine': engine,
        if (projectPath != null) 'project_path': projectPath,
        if (apiKeyToken != null) 'api_key_token': apiKeyToken,
        if (providerId != null) 'provider_id': providerId,
      });

    final http.StreamedResponse response;
    try {
      response = await httpClient.send(request);
    } on CloudAuthException catch (error) {
      // AuthenticatedClient has already parsed the backend detail (for example
      // a 507 disk-space rejection). Keep it instead of collapsing the failure
      // into a generic "connection lost" message upstream.
      throw AgentStreamException(error.message, statusCode: error.statusCode);
    }
    if (response.statusCode != 200) {
      // Keep the backend message (for example "磁盘空间不足（可用：0.78 GB）").
      var body = '';
      try {
        body = utf8.decode(
          await response.stream.toBytes(),
          allowMalformed: true,
        );
      } catch (_) {
        body = '';
      }
      final detail = serverFailureDetail(body);
      throw AgentStreamException(
        'Agent ${mutationFailureText(response.statusCode, detail)}',
        statusCode: response.statusCode,
      );
    }

    return response.stream.transform(utf8.decoder);
  }

  Stream<String> generate({
    required String accessTokenRef,
    required String requirement,
    String? projectName,
    String? sessionId,
    bool isResume = false,
    bool enableReview = true,
    bool enableValidation = true,
    bool enableErrorRecovery = true,
    bool enableMemory = true,
    bool enableSkills = true,
    bool specFirst = true,
    bool dependencyGraph = true,
    bool incremental = false,
    String? engine,
    String? projectPath,
    String? apiKeyToken,
    String? providerId,
  }) async* {
    yield* await open(
      accessTokenRef: accessTokenRef,
      requirement: requirement,
      projectName: projectName,
      sessionId: sessionId,
      isResume: isResume,
      enableReview: enableReview,
      enableValidation: enableValidation,
      enableErrorRecovery: enableErrorRecovery,
      enableMemory: enableMemory,
      enableSkills: enableSkills,
      specFirst: specFirst,
      dependencyGraph: dependencyGraph,
      incremental: incremental,
      engine: engine,
      projectPath: projectPath,
      apiKeyToken: apiKeyToken,
      providerId: providerId,
    );
  }

  Future<void> stop({
    required String accessTokenRef,
    required String sessionId,
  }) async {
    final token = credentialStore.read(accessTokenRef);
    if (token == null || token.isEmpty) {
      throw AgentStreamException('登录凭据已失效，请重新登录');
    }

    final response = await httpClient.post(
      _join('/api/v1/agent/stop/$sessionId'),
      headers: <String, String>{
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
      },
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AgentStreamException(
        'Agent 停止失败（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
  }

  Uri _join(String path) {
    final normalizedBase = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    return Uri.parse('$normalizedBase$path');
  }
}
