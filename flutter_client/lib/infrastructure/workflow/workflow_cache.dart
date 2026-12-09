import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/workflow_models.dart';

/// A persisted workflow run: the last snapshot, its event stream and the input
/// that produced it. Restored on page mount so a finished run survives an app
/// restart for as long as the page promises (24h).
class WorkflowCacheEntry {
  const WorkflowCacheEntry({
    required this.snapshot,
    required this.events,
    required this.savedAt,
    this.input = '',
  });

  factory WorkflowCacheEntry.fromJson(Map<String, dynamic> json) {
    final snapshot = json['snapshot'] is Map
        ? Map<String, dynamic>.from(json['snapshot'] as Map)
        : const <String, dynamic>{};
    final rawNodes = snapshot['task_graph'] is Map
        ? (snapshot['task_graph'] as Map)['nodes']
        : snapshot['nodes'];
    return WorkflowCacheEntry(
      snapshot: WorkflowSnapshot(
        id: snapshot['workflow_id'] as String? ?? snapshot['id'] as String?,
        status: snapshot['status'] as String? ?? 'idle',
        nodes: (rawNodes as List? ?? const [])
            .whereType<Map>()
            .map((e) => WorkflowNode.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        summary: snapshot['summary'],
      ),
      events: (json['events'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => WorkflowEvent.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      savedAt:
          DateTime.tryParse(json['saved_at']?.toString() ?? '')?.toLocal() ??
          DateTime.now(),
      input: json['input'] as String? ?? '',
    );
  }

  final WorkflowSnapshot snapshot;
  final List<WorkflowEvent> events;
  final DateTime savedAt;
  final String input;

  Map<String, dynamic> toJson() => {
    'snapshot': snapshot.toJson(),
    'events': [for (final event in events) event.toJson()],
    'saved_at': savedAt.toUtc().toIso8601String(),
    'input': input,
  };
}

abstract interface class WorkflowCache {
  Future<WorkflowCacheEntry?> read(String scope);
  Future<void> write(String scope, WorkflowCacheEntry entry);
  Future<void> clear(String scope);
}

class SharedPreferencesWorkflowCache implements WorkflowCache {
  const SharedPreferencesWorkflowCache();

  static const _prefix = 'codingmatrix.workflow.cache.v1:';
  static const retention = Duration(hours: 24);

  @override
  Future<WorkflowCacheEntry?> read(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_prefix$scope');
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final entry = WorkflowCacheEntry.fromJson(decoded);
      if (DateTime.now().difference(entry.savedAt) > retention) {
        await prefs.remove('$_prefix$scope');
        return null;
      }
      return entry;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String scope, WorkflowCacheEntry entry) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefix$scope', jsonEncode(entry.toJson()));
  }

  @override
  Future<void> clear(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_prefix$scope');
  }
}

final workflowCacheProvider = Provider<WorkflowCache>((ref) {
  return const SharedPreferencesWorkflowCache();
});
