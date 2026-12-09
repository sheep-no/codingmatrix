import '../auth/authenticated_client.dart';
import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

final pptStorageDirectoryProvider = Provider<Future<Directory> Function()>(
  (ref) => getApplicationDocumentsDirectory,
);

class PptClient {
  PptClient(this.api, {Future<Directory> Function()? directoryProvider})
    : directoryProvider = directoryProvider ?? getApplicationDocumentsDirectory;

  final AuthenticatedClient api;
  final Future<Directory> Function() directoryProvider;

  Future<String> generate(String topic) async {
    final result = await api.requestJson(
      '/api/v1/pptx/generate_task',
      method: 'POST',
      body: {'topic': topic, 'output_format': 'pptx'},
    );
    final map = Map<String, dynamic>.from(result as Map);
    return (map['task_id'] ?? map['id'] ?? '').toString();
  }

  Future<Map<String, dynamic>> task(String taskId) async {
    final result = await api.requestJson(
      '/api/v1/tasks/${Uri.encodeComponent(taskId)}',
    );
    return Map<String, dynamic>.from(result as Map);
  }

  Future<Map<String, dynamic>> waitForCompletion(
    String taskId, {
    bool Function()? active,
  }) async {
    while (active?.call() != false) {
      final value = await task(taskId);
      final status = value['status']?.toString().toLowerCase();
      if (status == 'completed' ||
          status == 'success' ||
          status == 'failed' ||
          status == 'error' ||
          status == 'cancelled') {
        return value;
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw StateError('任务查询已取消');
  }

  Future<String> download(
    String pptId,
    void Function(int) progress, {
    bool Function()? active,
    String format = 'pptx',
  }) {
    return _download(pptId, progress, active: active, format: format);
  }

  Future<String> _download(
    String pptId,
    void Function(int) progress, {
    bool Function()? active,
    String format = 'pptx',
  }) async {
    final ref = api.auth.session?.accessTokenRef;
    // The `?format=pdf` branch only serves a pre-existing `.pdf`; PPT tasks
    // created with `output_format: 'pptx'` never write one. Only the dedicated
    // `/pdf` route converts the PPTX on demand.
    final target = format == 'pdf'
        ? '/api/v1/pptx/download/${Uri.encodeComponent(pptId)}/pdf'
        : '/api/v1/pptx/download/${Uri.encodeComponent(pptId)}'
              '?format=${Uri.encodeQueryComponent(format)}';
    final response = await api.send(
      http.Request('GET', Uri.parse(api.auth.baseUrl).resolve(target)),
    );
    const limit = 200 * 1024 * 1024;
    if (response.statusCode != 200 || (response.contentLength ?? 0) > limit) {
      await response.stream.drain<void>();
      throw StateError('PPTX 不可下载或超过 200 MB');
    }
    final folder = await directoryProvider();
    final fileName = _safeFileName(_downloadFileName(response, format), format);
    final partFile = File('${folder.path}/$fileName.part');
    final sink = await partFile.open(mode: FileMode.write);
    var bytes = 0;
    var complete = false;
    final prefix = <int>[];
    try {
      await for (final chunk in response.stream) {
        if (active?.call() == false ||
            api.auth.session?.accessTokenRef != ref) {
          throw StateError('下载已取消');
        }
        bytes += chunk.length;
        if (bytes > limit) {
          throw StateError('PPTX 超过 200 MB');
        }
        prefix.addAll(chunk.take(4 - prefix.length));
        await sink.writeFrom(chunk);
        progress(bytes);
      }
      await sink.flush();
      if (format == 'pptx' &&
          (bytes < 4 || prefix[0] != 0x50 || prefix[1] != 0x4b)) {
        throw StateError('PPTX 不完整');
      }
      complete = true;
    } finally {
      await sink.close();
      if (!complete && await partFile.exists()) await partFile.delete();
    }
    return (await partFile.rename(
      partFile.path.substring(0, partFile.path.length - '.part'.length),
    )).path;
  }

  String _downloadFileName(http.StreamedResponse response, String format) {
    final header = response.headers['content-disposition'];
    if (header == null) return '演示文稿.$format';
    final encoded = RegExp(
      r"filename\*=UTF-8''([^;]+)",
      caseSensitive: false,
    ).firstMatch(header);
    if (encoded != null) {
      try {
        return Uri.decodeComponent(encoded.group(1)!.trim());
      } on FormatException {
        // Fall through to the plain filename when the header is malformed.
      }
    }
    final plain = RegExp(
      r'filename=(?!\*)"?([^";]+)"?',
      caseSensitive: false,
    ).firstMatch(header);
    return plain?.group(1)?.trim() ?? '演示文稿.$format';
  }

  String _safeFileName(String raw, String format) {
    var name = raw.split(RegExp(r'[\\/]')).last.trim();
    name = name.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_').trim();
    name = name.replaceAll(RegExp(r'[. ]+$'), '');
    if (name.isEmpty) name = '演示文稿';
    final extension = '.$format';
    if (!name.toLowerCase().endsWith(extension)) name = '$name$extension';
    return name;
  }

  Future<Map<String, dynamic>> qualityReport(String taskId) async {
    final result = await api.requestJson('/api/v1/pptx/$taskId/quality-report');
    return Map<String, dynamic>.from(result as Map);
  }

  Future<List<Map<String, dynamic>>> history() async {
    final value = await api.requestJson('/api/v1/pptx/history');
    // The backend wraps the history page in `records`, not `items`/`history`.
    final list = value is Map
        ? value['records'] ?? value['items'] ?? value['history']
        : value;
    return [
      for (final item in (list as List? ?? const []))
        Map<String, dynamic>.from(item),
    ];
  }

  Future<Map<String, dynamic>> createOutline(String topic) async =>
      Map<String, dynamic>.from(
        await api.requestJson(
          '/api/v1/pptx/outlines',
          method: 'POST',
          body: {'topic': topic},
        ) as Map,
      );
  Future<Map<String, dynamic>> updateOutline(
    String id, {
    int? numSlides,
    String? templateId,
    String? scenario,
  }) async {
    final body = <String, dynamic>{
      if (numSlides != null) 'num_slides': numSlides,
      if (templateId != null) 'template_id': templateId,
      if (scenario != null) 'scenario': scenario,
    };
    return Map<String, dynamic>.from(
      await api.requestJson(
        '/api/v1/pptx/outlines/${Uri.encodeComponent(id)}',
        method: 'PATCH',
        body: body,
      ) as Map,
    );
  }

  Future<Map<String, dynamic>> approveOutline(String id) async =>
      Map<String, dynamic>.from(
        await api.requestJson(
          '/api/v1/pptx/outlines/${Uri.encodeComponent(id)}/approve',
          method: 'POST',
        ) as Map,
      );
  Future<Map<String, dynamic>> generateFromOutline(String id) async =>
      Map<String, dynamic>.from(
        await api.requestJson(
          '/api/v1/pptx/outlines/${Uri.encodeComponent(id)}/generate',
          method: 'POST',
          body: {'quality_mode': 'standard'},
        ) as Map,
      );

  Future<void> deleteHistory(String id) async => api.requestJson(
    '/api/v1/pptx/history/${Uri.encodeComponent(id)}',
    method: 'DELETE',
  );

  String downloadUrl(String pptId) => Uri.parse(api.auth.baseUrl)
      .resolve(
        '/api/v1/pptx/download/${Uri.encodeComponent(pptId)}?format=pptx',
      )
      .toString();

  String previewUrl(String pptId) => Uri.parse(api.auth.baseUrl)
      .resolve('/api/v1/pptx/preview/${Uri.encodeComponent(pptId)}?format=pptx')
      .toString();

  /// Returns the full slide list (cover included) and the real page count.
  Future<Map<String, dynamic>> slides(String pptId) async =>
      Map<String, dynamic>.from(
        await api.requestJson(
          '/api/v1/pptx/${Uri.encodeComponent(pptId)}/slides',
        ) as Map,
      );
}
