import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pointycastle/digests/sha256.dart';

import 'package:http/http.dart' as http;

import 'cloud_auth_client.dart';
import '../errors/failure_text.dart';

/// Only GET/HEAD can be replayed once. Mutations always require user recovery.
class AuthenticatedClient extends http.BaseClient {
  AuthenticatedClient(
    this.auth,
    this.transport, {
    this.streamTimeout = const Duration(minutes: 5),
  });
  final CloudAuthClient auth;
  final http.Client transport;
  // A streaming body can stay silent while the server prepares context or waits
  // for the first token; the short request timeout would break those streams.
  final Duration streamTimeout;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return _send(request);
  }

  Future<http.StreamedResponse> _send(
    http.BaseRequest request, {
    Duration? timeout,
    Duration? streamTimeout,
  }) async {
    // Uploads carry a file body, so a fixed 20-second request timeout aborts
    // perfectly healthy transfers on slow mobile networks and reports them as
    // "connection interrupted". Scale the deadline with the body size instead.
    final isUpload = request is http.MultipartRequest;
    final limit = timeout ?? auth.timeout;
    final uploadLimit = isUpload
        ? Duration(
            seconds: (120 + request.contentLength ~/ (64 * 1024)).clamp(
              120,
              1800,
            ),
          )
        : limit;
    final streamLimit = streamTimeout ?? limit;
    final session = auth.session;
    if (session == null) throw CloudAuthException('请重新登录');
    final ref = session.accessTokenRef;
    final headers = await auth.headers(request.url, ref);
    final safe = {'GET', 'HEAD'}.contains(request.method);
    final retry = safe ? http.Request(request.method, request.url) : null;
    request.headers.removeWhere(
      (key, _) => {
        'authorization',
        'cookie',
        'x-csrf-token',
      }.contains(key.toLowerCase()),
    );
    request.headers.addAll(headers);
    request.followRedirects = false;
    retry?.headers.addAll(request.headers);
    // A fresh clone is needed for replaying a dropped connection: once sent, a
    // BaseRequest is finalized and cannot be sent again.
    final connectionRetry = safe
        ? (http.Request(request.method, request.url)
            ..headers.addAll(request.headers)
            ..followRedirects = false)
        : null;
    try {
      final response = await _sendWithRetry(
        request,
        connectionRetry,
        uploadLimit,
      );
      if (auth.session?.accessTokenRef != ref) {
        await response.stream.drain<void>().timeout(limit);
        throw CloudAuthException('认证上下文已切换');
      }
      if (response.statusCode != 401) {
        return await _checked(response, safe, streamLimit);
      }
      await response.stream.drain<void>().timeout(limit);
      if (auth.session?.accessTokenRef != ref) {
        throw CloudAuthException('认证上下文已切换');
      }
      await auth.refresh(rejectedToken: headers['Authorization']!.substring(7));
      if (retry == null) {
        throw CloudAuthException('认证已刷新；请求结果未知，请确认任务状态后手动恢复', statusCode: 401);
      }
      retry.headers.addAll(await auth.headers(retry.url, ref));
      retry.followRedirects = false;
      final retried = await transport.send(retry).timeout(limit);
      if (auth.session?.accessTokenRef != ref) {
        await retried.stream.drain<void>().timeout(limit);
        throw CloudAuthException('认证上下文已切换');
      }
      if (retried.statusCode == 401) {
        await retried.stream.drain<void>().timeout(limit);
        await auth.logout();
        throw CloudAuthException('登录已失效，请重新登录', statusCode: 401);
      }
      return await _checked(retried, safe, streamLimit);
    } on CloudAuthException {
      rethrow;
    } on TimeoutException {
      throw CloudAuthException(
        isUpload
            ? '上传超时，请检查网络后重试'
            : (safe ? '网络请求超时，请重试' : '请求超时，请求结果未知，请确认任务状态后手动恢复'),
      );
    } catch (_) {
      throw CloudAuthException(
        isUpload
            ? '上传中断，请检查网络后重试'
            : (safe ? '网络请求失败，请重试' : '连接中断，请求结果未知，请确认任务状态后手动恢复'),
      );
    }
  }

  /// Sends a request, retrying a safe (GET/HEAD) request once when the
  /// connection fails before the server replies.
  ///
  /// The device and the gateway sometimes drop a reused keep-alive connection
  /// right as the app opens it: the first call reports "网络请求失败" after the
  /// socket closes, and the user's immediate second tap succeeds on a fresh
  /// connection. Those calls are idempotent, so replaying them hides the cold
  /// start hiccup without risking duplicate mutations. Streaming responses are
  /// not retried here because their body has already started once the future
  /// completes.
  Future<http.StreamedResponse> _sendWithRetry(
    http.BaseRequest request,
    http.BaseRequest? retry,
    Duration limit,
  ) async {
    try {
      return await transport.send(request).timeout(limit);
    } on TimeoutException {
      // A timeout already used the full budget; retrying would double the wait
      // instead of rescuing a fast connection reset.
      rethrow;
    } on CloudAuthException {
      rethrow;
    } catch (_) {
      if (retry == null) rethrow;
      // A retried GET/HEAD is cheap and safe: opening a brand-new connection
      // is exactly what a user's manual second attempt does.
      return await transport.send(retry).timeout(limit);
    }
  }

  Future<http.StreamedResponse> _checked(
    http.StreamedResponse response,
    bool safe,
    Duration limit,
  ) async {
    if (response.statusCode >= 300) {
      // The backend's error body names the failing operation (for example
      // "获取 Key 列表失败"); dropping it left pages with a generic line and
      // hid the real cause from the user.
      final body = await _readErrorBody(response.stream, limit);
      final detail = serverFailureDetail(body);
      throw CloudAuthException(
        safe
            ? (detail == null
                  ? httpFailureText(response.statusCode)
                  : '$detail（HTTP ${response.statusCode}）')
            : mutationFailureText(response.statusCode, detail),
        statusCode: response.statusCode,
      );
    }
    return http.StreamedResponse(
      response.stream.timeout(limit).handleError((Object _) {
        throw CloudAuthException('响应连接中断，请确认任务状态后手动恢复');
      }),
      response.statusCode,
      headers: response.headers,
      request: response.request,
      contentLength: response.contentLength,
      reasonPhrase: response.reasonPhrase,
    );
  }

  // Error bodies are only used for their short message; cap the read so a
  // misbehaving or hostile server cannot buffer an unbounded payload.
  static Future<String> _readErrorBody(
    Stream<List<int>> stream,
    Duration limit,
  ) async {
    const maxBytes = 64 * 1024;
    final bytes = <int>[];
    try {
      await for (final chunk in stream.timeout(limit)) {
        // Keep draining after the cap so the connection is released; only the
        // retained prefix stays bounded.
        if (bytes.length < maxBytes) {
          bytes.addAll(chunk.take(maxBytes - bytes.length));
        }
      }
    } catch (_) {
      // Keep whatever arrived; a truncated body just yields no detail.
    }
    if (bytes.isEmpty) return '';
    return utf8.decode(
      bytes.length > maxBytes ? bytes.sublist(0, maxBytes) : bytes,
      allowMalformed: true,
    );
  }

  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) async {
    final request = http.Request(method, Uri.parse(auth.baseUrl).resolve(path));
    request.headers['Accept'] = 'application/json';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await http.Response.fromStream(
      await _send(request, timeout: timeout),
    );
    // 204 and empty-body 2xx responses are valid for delete/action endpoints
    // (the task cancel route replies 204). Only a malformed non-empty body is
    // a real protocol error.
    if (response.body.trim().isEmpty) return null;
    try {
      return jsonDecode(response.body);
    } on FormatException {
      throw CloudAuthException('服务响应 JSON 格式错误');
    }
  }

  Future<Stream<List<int>>> sendJsonStream(String path, Object body) async {
    final request = http.Request('POST', Uri.parse(auth.baseUrl).resolve(path));
    request.headers['Accept'] = 'text/plain';
    request.headers['Content-Type'] = 'application/json';
    request.body = jsonEncode(body);
    final response = await _send(request, streamTimeout: streamTimeout);
    return response.stream;
  }

  // Raw text response (e.g. the SVG avatar endpoint). Kept on the authenticated
  // client so callers inherit the retry, timeout and account-switch guards.
  Future<String> requestText(String path) async {
    final request = http.Request('GET', Uri.parse(auth.baseUrl).resolve(path));
    request.headers['Accept'] = 'text/plain';
    final response = await http.Response.fromStream(await _send(request));
    return response.body;
  }

  /// Uploads one file and reports byte progress. A large attachment can spend
  /// minutes on a slow mobile network, so uploads use a size-scaled timeout
  /// instead of the 20-second request timeout used by ordinary API calls.
  Future<Map<String, dynamic>> uploadFile(
    String path, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final file = File(path);
    final length = await file.length();
    final name = path.split(RegExp(r'[/\\]')).last;
    var sent = 0;
    final stream = file.openRead().transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          sent += chunk.length;
          onProgress?.call(sent, length);
          sink.add(chunk);
        },
      ),
    );
    final request = http.MultipartRequest(
      'POST',
      Uri.parse(auth.baseUrl).resolve('/api/v1/files/upload'),
    );
    request.files.add(
      http.MultipartFile('file', stream, length, filename: name),
    );
    try {
      final response = await http.Response.fromStream(await send(request));
      final decoded = jsonDecode(response.body);
      return Map<String, dynamic>.from(decoded as Map);
    } on TimeoutException {
      throw CloudAuthException('上传超时，请检查网络后重试');
    }
  }

  Future<Map<String, dynamic>> uploadFileResumable(String path) async {
    final file = File(path);
    final length = await file.length();
    final bytes = await file.readAsBytes();
    final digest = SHA256Digest()
        .process(bytes)
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    final name = path.split(Platform.pathSeparator).last;
    final init = await requestJson(
      '/api/v1/files/upload/init?filename=${Uri.encodeQueryComponent(name)}&file_size=$length&file_hash=$digest',
      method: 'POST',
    ) as Map;
    final fileId = '${init['file_id']}';
    if (init['status'] == 'exists') {
      return _flattenFileRecord(init['existing_file']);
    }
    final chunkSize = (init['chunk_size'] as num?)?.toInt() ?? 5 * 1024 * 1024;
    final total =
        (init['total_chunks'] as num?)?.toInt() ??
        ((length + chunkSize - 1) ~/ chunkSize);
    final uploaded = {
      for (final item in (init['uploaded_chunks'] as List? ?? const []))
        (item as num).toInt(),
    };
    for (var index = 0; index < total; index++) {
      if (uploaded.contains(index)) continue;
      final start = index * chunkSize;
      final end = (start + chunkSize).clamp(0, bytes.length);
      final request = http.MultipartRequest(
        'POST',
        Uri.parse(auth.baseUrl).resolve(
          '/api/v1/files/upload/chunk/$fileId/$index?total_chunks=$total',
        ),
      );
      request.files.add(
        http.MultipartFile.fromBytes(
          'chunk',
          bytes.sublist(start, end),
          filename: 'chunk_$index',
        ),
      );
      final response = await http.Response.fromStream(await send(request));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw CloudAuthException('分片上传失败：${response.statusCode}');
      }
    }
    final merged = await requestJson(
      '/api/v1/files/upload/merge/$fileId?filename=${Uri.encodeQueryComponent(name)}&file_hash=$digest&file_size=$length',
      method: 'POST',
    ) as Map;
    return _flattenFileRecord(merged['file'] ?? merged);
  }

  Future<void> deleteFile(int id) async {
    await requestJson('/api/v1/files/$id', method: 'DELETE');
  }

  // Lists the current account's uploaded files (server enforces user scope).
  // Returns the raw `files` records so the page can render them like freshly
  // uploaded ones.
  Future<List<Map<String, dynamic>>> listFiles({
    int page = 1,
    int pageSize = 50,
    int? conversationId,
  }) async {
    final query = StringBuffer('page=$page&page_size=$pageSize');
    if (conversationId != null) {
      query.write('&conversation_id=$conversationId');
    }
    final result = await requestJson('/api/v1/files?$query', method: 'GET');
    final records = result is Map ? result['files'] : result;
    if (records is! List) return const [];
    return records
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  // The resumable endpoints wrap the file record in an envelope; uploadFile
  // returns it flat. Callers always get the same flat shape, whose `id` is the
  // database id used by GET /api/v1/files/{id}/download.
  Map<String, dynamic> _flattenFileRecord(Object? record) =>
      record is Map ? Map<String, dynamic>.from(record) : <String, dynamic>{};

  // The provider owns the shared transport.
  @override
  void close() {}
}
