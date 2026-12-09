import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../auth/authenticated_client.dart';

class AgentProjectClient {
  AgentProjectClient(this.api, {Future<Directory> Function()? directory})
    : directory = directory ?? getApplicationDocumentsDirectory;

  final AuthenticatedClient api;
  final Future<Directory> Function() directory;

  Future<void> decide(String sessionId, Map<String, String> choices) async {
    final result = await api.requestJson(
      '/api/v1/agent/session/${Uri.encodeComponent(sessionId)}/decision',
      method: 'POST',
      body: choices,
    );
    if (result is! Map || result['status'] != 'submitted') {
      throw StateError('决策等待已结束，请查看任务进度');
    }
  }

  /// Reads the persisted session state.
  ///
  /// The SSE stream can stay open past the run's final frame (a proxy may hold
  /// the response), so the live connection alone cannot prove a run finished.
  /// The workbench polls this endpoint to converge on the server's status.
  Future<Map<String, dynamic>> sessionStatus(String sessionId) async {
    final result = await api.requestJson(
      '/api/v1/agent/sessions/${Uri.encodeComponent(sessionId)}',
    );
    if (result is! Map) {
      throw StateError('会话状态响应格式异常');
    }
    return Map<String, dynamic>.from(result);
  }

  Future<List<String>> files(String project) async {
    final result = await api.requestJson(
      Uri(
        path: '/api/v1/agent/generate/files',
        queryParameters: {'project_path': project},
      ).toString(),
    );
    final entries = (result as Map)['files'] as List;
    return entries.map((entry) => (entry as Map)['path'] as String).toList()
      ..sort();
  }

  Future<String> read(String project, String path) async {
    final result = await api.requestJson(
      Uri(
        path: '/api/v1/agent/generate/read',
        queryParameters: {'project_path': project, 'file_path': path},
      ).toString(),
    );
    return (result as Map)['content'] as String;
  }

  Future<String> download(
    String project,
    void Function(int) progress, {
    bool Function()? active,
    String? fileName,
  }) async {
    final ref = api.auth.session?.accessTokenRef;
    final folder = await directory();
    final uri = Uri.parse(api.auth.baseUrl).resolve(
      '/api/v1/agent/generate/download/${project.split('/').map(Uri.encodeComponent).join('/')}',
    );
    final request = http.Request('GET', uri);
    // 预览代理可能压缩 ZIP 响应，压缩后的 Content-Length 与解压后的字节数
    // 不一致，会让我们把完整 ZIP 误判为不完整。强制要求原始编码。
    request.headers['Accept-Encoding'] = 'identity';
    final response = await api.send(request);
    const limit = 200 * 1024 * 1024;
    if (response.statusCode != 200 || (response.contentLength ?? 0) > limit) {
      await response.stream.take(0).drain<void>();
      throw StateError('项目包不可下载或超过 200 MB');
    }
    final baseName = _safeZipName(fileName) ??
        'project-${DateTime.now().microsecondsSinceEpoch}';
    final file = File('${folder.path}/$baseName.zip.part');
    final sink = await file.open(mode: FileMode.write);
    var bytes = 0;
    var complete = false;
    final prefix = <int>[];
    try {
      await for (final chunk in await _decodeBody(response)) {
        if (active?.call() == false ||
            api.auth.session?.accessTokenRef != ref) {
          throw StateError('下载已取消');
        }
        bytes += chunk.length;
        if (bytes > limit) throw StateError('项目包超过 200 MB');
        prefix.addAll(chunk.take(4 - prefix.length));
        await sink.writeFrom(chunk);
        progress(bytes);
      }
      await sink.flush();
      if (bytes < 22 ||
          prefix.length < 4 ||
          prefix[0] != 0x50 ||
          prefix[1] != 0x4b ||
          !((prefix[2] == 3 && prefix[3] == 4) ||
              (prefix[2] == 5 && prefix[3] == 6))) {
        throw StateError('项目包不完整');
      }
      if (active?.call() == false || api.auth.session?.accessTokenRef != ref) {
        throw StateError('下载已取消');
      }
      complete = true;
    } finally {
      await sink.close();
      if (!complete && await file.exists()) await file.delete();
    }
    if (active?.call() == false || api.auth.session?.accessTokenRef != ref) {
      throw StateError('下载已取消');
    }
    final saved = await file.rename(
      file.path.substring(0, file.path.length - 5),
    );
    return saved.path;
  }

  /// 代理可能无视 identity 继续返回 gzip。Dart 通常会自动解压，但不同平台
  /// 的 http 实现行为不一致，这里按魔数再做一次流式兜底。
  Future<Stream<List<int>>> _decodeBody(http.StreamedResponse response) async {
    final iterator = StreamIterator<List<int>>(response.stream);
    if (!await iterator.moveNext()) return const Stream<List<int>>.empty();
    final first = iterator.current;
    Stream<List<int>> remaining() async* {
      yield first;
      while (await iterator.moveNext()) {
        yield iterator.current;
      }
    }

    if (first.length >= 2 && first[0] == 0x1f && first[1] == 0x8b) {
      return remaining().transform(gzip.decoder);
    }
    return remaining();
  }

  /// Keeps the downloaded ZIP recognisable in the user's Downloads folder.
  /// A task title like "build a login page" becomes `build-a-login-page.zip`
  /// instead of an opaque `project-1795....zip`; unusable or empty titles fall
  /// back to the timestamp name in the caller.
  String? _safeZipName(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    var name = trimmed
        .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-')
        .replaceAll(RegExp(r'-{2,}'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (name.length > 60) name = name.substring(0, 60).replaceAll(RegExp(r'-+$'), '');
    return name.isEmpty ? null : name;
  }
}
