import '../auth/authenticated_client.dart';

class AgentSession {
  AgentSession.fromJson(Map<String, dynamic> json)
    : id = json['session_id'] as String,
      requirement = json['requirement'] as String? ?? '',
      status = json['status'] as String? ?? 'unknown',
      projectPath = json['output_dir'] as String?,
      error = json['error_message'] as String?,
      updatedAt = json['updated_at'] as String?,
      generated = (json['files_generated'] as num?)?.toInt() ?? 0,
      total = (json['files_total'] as num?)?.toInt() ?? 0,
      reconnectable = json['reconnectable'] == true;
  final String id, requirement, status;
  final String? projectPath, error, updatedAt;
  final int generated, total;
  final bool reconnectable;
}

class AgentSessionPage {
  const AgentSessionPage({
    required this.items,
    required this.total,
    required this.hasMore,
  });

  final List<AgentSession> items;
  final int total;
  final bool hasMore;
}

class AgentSessionClient {
  AgentSessionClient(this.api);
  final AuthenticatedClient api;

  Future<AgentSessionPage> listPage({int offset = 0, int limit = 50}) async {
    final query = Uri(queryParameters: {'offset': '$offset', 'limit': '$limit'})
        .query;
    final json = await api.requestJson('/api/v1/agent/sessions?$query') as Map;
    final items = (json['sessions'] as List)
        .map(
          (item) =>
              AgentSession.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList();
    final total = (json['total'] as num?)?.toInt() ?? items.length;
    final hasMore = json['has_more'] is bool
        ? json['has_more'] as bool
        : offset + items.length < total;
    return AgentSessionPage(items: items, total: total, hasMore: hasMore);
  }

  Future<List<AgentSession>> list({int offset = 0, int limit = 50}) async =>
      (await listPage(offset: offset, limit: limit)).items;

  /// Loads every page so the history list can tell the user it reached the
  /// end instead of silently stopping at the server's page size.
  Future<List<AgentSession>> listAll({int pageSize = 50}) async {
    final all = <AgentSession>[];
    var offset = 0;
    while (true) {
      final page = await listPage(offset: offset, limit: pageSize);
      all.addAll(page.items);
      if (!page.hasMore || page.items.isEmpty || all.length >= page.total) {
        return all;
      }
      offset += page.items.length;
    }
  }

  Future<AgentSession> detail(String id) async => AgentSession.fromJson(
    Map<String, dynamic>.from(
      await api.requestJson('/api/v1/agent/sessions/${Uri.encodeComponent(id)}')
          as Map,
    ),
  );

  Future<List<Map<String, dynamic>>> snapshots(String id) async {
    final value = await api.requestJson(
      '/api/v1/agent/snapshots/${Uri.encodeComponent(id)}',
    ) as Map;
    return [
      for (final item in (value['snapshots'] as List? ?? const []))
        Map<String, dynamic>.from(item),
    ];
  }

  Future<void> rollback(String id, String tag) async => api.requestJson(
    '/api/v1/agent/rollback/${Uri.encodeComponent(id)}?target_tag=${Uri.encodeQueryComponent(tag)}',
    method: 'POST',
  );

  Future<List<String>> snapshotFiles(String id, String tag) async {
    final value = await api.requestJson(
      '/api/v1/agent/snapshots/${Uri.encodeComponent(id)}/files?tag=${Uri.encodeQueryComponent(tag)}',
    ) as Map;
    return [for (final path in (value['files'] as List? ?? const [])) '$path'];
  }

  Future<String> snapshotFile(String id, String tag, String path) async {
    final value = await api.requestJson(
      '/api/v1/agent/snapshots/${Uri.encodeComponent(id)}/file?tag=${Uri.encodeQueryComponent(tag)}&path=${Uri.encodeQueryComponent(path)}',
    ) as Map;
    return '${value['content'] ?? ''}';
  }

  Future<String> diff(String id, String fromTag, String toTag) async {
    final value = await api.requestJson(
      '/api/v1/agent/snapshot/diff?session_id=${Uri.encodeQueryComponent(id)}&from_tag=${Uri.encodeQueryComponent(fromTag)}&to_tag=${Uri.encodeQueryComponent(toTag)}',
    ) as Map;
    return '${value['diff'] ?? ''}';
  }
}
