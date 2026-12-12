import 'package:codingmatrix_desktop/domain/models/girl_companion.dart';
import 'package:codingmatrix_desktop/domain/models/workflow_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('工作流事件的无时区时间戳按 UTC 解析', () {
    final event = WorkflowEvent.fromJson({
      'event': 'node_started',
      'timestamp': '2026-11-27T00:20:23.307076',
    });
    expect(
      event.timestamp.toUtc(),
      DateTime.utc(2026, 11, 27, 0, 20, 23, 307, 76),
    );
  });

  test('GirlAI 历史记录的无时区时间戳按 UTC 解析', () {
    final history = GirlHistory.fromJson({
      'id': '1',
      'role': 'user',
      'content': 'hi',
      'created_at': '2026-11-27T00:20:23.307076',
    });
    expect(
      history.createdAt!.toUtc(),
      DateTime.utc(2026, 11, 27, 0, 20, 23, 307, 76),
    );
  });
}
