import 'package:codingmatrix_desktop/domain/models/workflow_models.dart';
import 'package:codingmatrix_desktop/infrastructure/workflow/workflow_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('写入后能读回完整快照、事件与输入', () async {
    const cache = SharedPreferencesWorkflowCache();
    // Use a recent timestamp so the 24h TTL does not expire this fixture.
    final recent = DateTime.now().subtract(const Duration(hours: 1));
    final entry = WorkflowCacheEntry(
      snapshot: const WorkflowSnapshot(
        id: 'wf_1',
        status: 'completed',
        nodes: [
          WorkflowNode(
            id: 'n1',
            type: 'llm_call',
            status: 'completed',
            result: {'content': 'hi'},
          ),
        ],
        summary: {'completed_nodes': 1},
      ),
      events: [
        WorkflowEvent(
          type: 'workflow_completed',
          timestamp: recent,
          payload: const {'event': 'workflow_completed'},
        ),
      ],
      savedAt: recent,
      input: '任务',
    );

    await cache.write('alice', entry);
    final restored = await cache.read('alice');

    expect(restored, isNotNull);
    expect(restored!.snapshot.id, 'wf_1');
    expect(restored.snapshot.status, 'completed');
    expect(restored.snapshot.nodes.single.id, 'n1');
    expect(restored.snapshot.nodes.single.result, {'content': 'hi'});
    expect(restored.snapshot.summary, {'completed_nodes': 1});
    expect(restored.events.single.type, 'workflow_completed');
    expect(restored.input, '任务');
  });

  test('超过 24 小时的缓存自动清理', () async {
    const cache = SharedPreferencesWorkflowCache();
    await cache.write(
      'alice',
      WorkflowCacheEntry(
        snapshot: const WorkflowSnapshot(id: 'wf_old', status: 'completed'),
        events: const [],
        savedAt: DateTime.now().subtract(const Duration(hours: 25)),
      ),
    );

    expect(await cache.read('alice'), isNull);
  });

  test('不同账号的缓存互不干扰', () async {
    const cache = SharedPreferencesWorkflowCache();
    await cache.write(
      'alice',
      WorkflowCacheEntry(
        snapshot: const WorkflowSnapshot(id: 'wf_alice', status: 'completed'),
        events: const [],
        savedAt: DateTime.now(),
      ),
    );

    expect(await cache.read('bob'), isNull);
  });
}
