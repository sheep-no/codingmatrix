import '../auth/authenticated_client.dart';

/// One complete view of the user's task queue.
///
/// `total` is the count reported by the server. [tasks] may be shorter when a
/// page request is capped or a later page cannot be read, so the UI can show
/// "loaded / total" instead of silently ending on an incomplete list.
class TaskListResult {
  const TaskListResult({required this.total, required this.tasks});

  final int total;
  final List<Map<String, dynamic>> tasks;
}

class TaskClient {
  TaskClient(this.api);
  final AuthenticatedClient api;

  /// Task types the queue can contain. Used only as a recovery path when the
  /// paged request cannot reach the server-reported total.
  static const _knownTypes = [
    'agent_graph',
    'ppt_generation',
    'ppt_generate',
    'workflow',
    'project_generate',
    'code_generate',
    'modify_with_test',
    'image_generation',
    'file_process',
    'analyze',
  ];

  /// Reads every page of the task queue.
  ///
  /// The queue used to be a single fixed `page_size=50` request. When a proxy
  /// or an older backend capped the page, the page silently rendered a subset
  /// (for example, no PPT group) and scrolling stopped at the last returned
  /// row. Following the server's `total` keeps the client and backend counts
  /// aligned and makes any remaining mismatch visible in the UI.
  Future<TaskListResult> list() async {
    const pageSize = 100;
    final tasks = <Map<String, dynamic>>[];
    final seen = <String>{};
    var total = 0;

    for (var page = 1; page <= 100; page++) {
      final data = Map<String, dynamic>.from(
        await api.requestJson(
              '/api/v1/tasks?page=$page&page_size=$pageSize',
            )
            as Map,
      );
      final reported = (data['total'] as num?)?.toInt();
      if (reported != null) total = reported;
      final batch = [
        for (final item in (data['tasks'] as List? ?? const []))
          Map<String, dynamic>.from(item as Map),
      ];
      if (batch.isEmpty) break;

      final before = tasks.length;
      for (final task in batch) {
        final id = '${task['task_id'] ?? ''}'.trim();
        // A page can repeat rows when the underlying list changes between
        // requests; keep the first copy so counts stay comparable to `total`.
        if (id.isNotEmpty && !seen.add(id)) continue;
        tasks.add(task);
      }
      if (reported == null) {
        // Older responses omit `total`; one page is all we can trust then.
        total = tasks.length;
        break;
      }
      if (total <= tasks.length) break;
      // No progress means the server keeps returning the same page. Stop
      // instead of issuing up to 100 identical requests.
      if (tasks.length == before) break;
    }
    if (total > tasks.length) {
      // Some gateways ignore `page` and always return page 1. Asking by
      // task_type lets the client reach rows the broken pagination hides,
      // which is what previously left the UI without the PPT group.
      await _fillByType(tasks, seen, total);
    }
    if (total < tasks.length) total = tasks.length;
    return TaskListResult(total: total, tasks: tasks);
  }

  Future<void> _fillByType(
    List<Map<String, dynamic>> tasks,
    Set<String> seen,
    int total,
  ) async {
    final present = {
      for (final task in tasks)
        '${task['task_type'] ?? ''}'.trim().toLowerCase(),
    };
    for (final type in _knownTypes) {
      if (tasks.length >= total) return;
      if (present.contains(type)) continue;
      final data = Map<String, dynamic>.from(
        await api.requestJson(
              '/api/v1/tasks?page=1&page_size=100'
              '&task_type=${Uri.encodeQueryComponent(type)}',
            )
            as Map,
      );
      for (final item in (data['tasks'] as List? ?? const [])) {
        final task = Map<String, dynamic>.from(item as Map);
        final id = '${task['task_id'] ?? ''}'.trim();
        if (id.isNotEmpty && !seen.add(id)) continue;
        tasks.add(task);
      }
    }
  }

  Future<void> cancel(String id) async => api.requestJson(
    '/api/v1/tasks/${Uri.encodeComponent(id)}',
    method: 'DELETE',
  );
  Future<void> retry(String id) async => api.requestJson(
    '/api/v1/tasks/${Uri.encodeComponent(id)}/retry',
    method: 'POST',
  );

  Future<List<Map<String, dynamic>>> events(String id) async {
    final value = Map<String, dynamic>.from(
      await api.requestJson('/api/v1/tasks/${Uri.encodeComponent(id)}/events')
          as Map,
    );
    return [
      for (final item in (value['events'] as List? ?? const []))
        Map<String, dynamic>.from(item),
    ];
  }
}
